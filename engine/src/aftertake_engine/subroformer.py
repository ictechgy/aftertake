"""SubRoformer (ArchiMickey/SubRoformer, 48 kHz native 4-stem) runtime: pure-NumPy DSP + MLX & ONNX backends.

Zero additional Python dependencies are needed beyond the existing optional runtimes (`mlx` on Apple Silicon
Mac, or `onnxruntime` / `onnxruntime-directml` elsewhere):
- Weights load straight from upstream's pinned FP16 `.safetensors` file via a minimal header parser.
- `SubbandDSP` runs the 128-band polyphase filterbank and short complex STFT/iSTFT in NumPy float32/float64.
- On Apple Silicon MLX, `SubRoformerMlxNet` runs `predict_mask` natively on Metal (FP32 for norms/TimeMix/fusion
  to match upstream's `export_coreml.py` precision guard).
- On ONNX Runtime (Windows DirectML / CPU, Intel Mac), a self-contained pure-Python protobuf builder emits an
  opset-17 `.onnx` graph whose learned weights reference the `.safetensors` file as EXTERNAL data (zero weight
  duplication on disk), cast to FP32 at load for numerical stability across DirectML and CPU drivers.
"""
from __future__ import annotations

import json
import math
import os
import struct
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import Callable

import numpy as np

from . import _os
from .messages import t as tr
from .project import ProjectError

SAMPLE_RATE = 48000
CHUNK_SIZE = 96000
CHANNELS = 2
SB_FACTOR = 60
N_BANDS = 128
N_FFT = 32
STFT_HOP = 8
PATCH_SIZE = (4, 1)
DIM = 576
DIM_SP = 128
DIM_HEAD = 32
N_LAYERS = 12
N_PRE_LAYERS = 1
N_POST_LAYERS = 1
BANDPASS_FILTER_LEN = 48000
UPSAMPLE_FILTER_LEN = 12000
DEFAULT_NUM_OVERLAP = 4
STEMS: tuple[str, ...] = ("vocals", "bass", "drums", "other")

_ONNX_SCHEMA_TAG = "v1"
_SAFETENSORS_DTYPES: dict[str, np.dtype] = {
    "F16": np.dtype("<f2"),
    "F32": np.dtype("<f4"),
    "F64": np.dtype("<f8"),
    "I32": np.dtype("<i4"),
    "I64": np.dtype("<i8"),
    "U8": np.dtype("uint8"),
}


@dataclass(frozen=True)
class SubRoformerConfig:
    """Architecture hyperparameters matching `configs/sbroformer_base_4stem_silu.yaml`."""

    sample_rate: int = SAMPLE_RATE
    chunk_size: int = CHUNK_SIZE
    audio_channels: int = CHANNELS
    num_stems: int = len(STEMS)
    stems: tuple[str, ...] = STEMS
    sb_factor: int = SB_FACTOR
    n_bands: int = N_BANDS
    n_fft: int = N_FFT
    stft_hop_length: int = STFT_HOP
    patch_t: int = PATCH_SIZE[0]
    patch_f: int = PATCH_SIZE[1]
    dim: int = DIM
    dim_sp: int = DIM_SP
    dim_head: int = DIM_HEAD
    n_layers: int = N_LAYERS
    n_pre_layers: int = N_PRE_LAYERS
    n_post_layers: int = N_POST_LAYERS
    bandpass_filter_len: int = BANDPASS_FILTER_LEN
    upsample_filter_len: int = UPSAMPLE_FILTER_LEN
    num_overlap: int = DEFAULT_NUM_OVERLAP
    dsp_chunk: int = 16

    @property
    def sb_samples(self) -> int:
        return self.chunk_size // self.sb_factor

    @property
    def stft_frames(self) -> int:
        return 1 + self.sb_samples // self.stft_hop_length

    @property
    def padded_frames(self) -> int:
        return self.stft_frames + (-self.stft_frames % self.patch_t)

    @property
    def padded_bands(self) -> int:
        return self.n_bands + (-self.n_bands % self.patch_f)

    @property
    def feature_shape(self) -> tuple[int, int, int, int]:
        return (1, self.dim_sp, self.stft_frames, self.n_bands)


DEFAULT_CONFIG = SubRoformerConfig()


def _next_smooth_len(n: int) -> int:
    """Smallest integer >= n factorable by {2, 3, 5} for fast complex FFTs."""
    best = None
    p5 = 1
    while p5 < n * 2:
        p3 = p5
        while p3 < n * 2:
            if p3 >= n:
                if best is None or p3 < best:
                    best = p3
                break
            k = (n + p3 - 1) // p3
            # next power of 2 >= k
            val = p3 * (1 << (k - 1).bit_length())
            if best is None or val < best:
                best = val
            p3 *= 3
        p5 *= 5
    return best if best is not None else n


# -- Safetensors parser ------------------------------------------------------------------------------------
def read_safetensors_header(path: Path) -> tuple[int, dict[str, dict]]:
    """Return `(data_offset, header_entries)` for a `.safetensors` file using stdlib only."""
    with open(path, "rb") as f:
        raw_len = f.read(8)
        if len(raw_len) != 8:
            raise ProjectError(tr("SubRoformer 가중치 파일 헤더를 읽을 수 없어요: {path}", path=path.name))
        header_len = struct.unpack("<Q", raw_len)[0]
        raw_hdr = f.read(header_len)
    if len(raw_hdr) != header_len:
        raise ProjectError(tr("SubRoformer 가중치 파일이 손상되었어요: {path}", path=path.name))
    hdr = json.loads(raw_hdr.decode("utf-8"))
    hdr.pop("__metadata__", None)
    return 8 + header_len, hdr


def load_safetensors_tensors(path: Path, keys: set[str] | tuple[str, ...] | None = None) -> dict[str, np.ndarray]:
    """Load selected tensors from `.safetensors` as NumPy arrays with exact native dtypes."""
    data_start, hdr = read_safetensors_header(path)
    want = set(keys) if keys is not None else set(hdr)
    out: dict[str, np.ndarray] = {}
    with open(path, "rb") as f:
        for name in want:
            info = hdr.get(name)
            if info is None:
                continue
            dtype = _SAFETENSORS_DTYPES.get(info["dtype"])
            if dtype is None:
                raise ProjectError(tr("지원하지 않는 safetensors 텐서 형식입니다: {dtype}", dtype=info["dtype"]))
            s, e = info["data_offsets"]
            f.seek(data_start + int(s))
            raw = f.read(int(e) - int(s))
            out[name] = np.frombuffer(raw, dtype=dtype).reshape(info["shape"]).copy()
    return out


# -- Subband DSP (pure NumPy) ------------------------------------------------------------------------------
class SubbandDSP:
    """Exact NumPy equivalent of SubRoformer's analytic polyphase filterbank and short complex STFT."""

    def __init__(self, w: np.ndarray, f_center: np.ndarray, up: np.ndarray, cfg: SubRoformerConfig = DEFAULT_CONFIG):
        self.cfg = cfg
        self.w = np.asarray(w, dtype=np.float32)
        self.f_center = np.asarray(f_center, dtype=np.float32)
        self.up = np.asarray(up, dtype=np.float32)

        k_bands, bp_len = self.w.shape
        if k_bands != cfg.n_bands or len(self.f_center) != cfg.n_bands:
            raise ValueError(f"DSP bands mismatch: got ({k_bands}, {len(self.f_center)}), expected {cfg.n_bands}")

        stride = cfg.sb_factor
        samples = cfg.sb_samples
        filter_samples = bp_len // stride
        if bp_len != filter_samples * stride:
            raise ValueError(f"bandpass filter length {bp_len} must be divisible by stride {stride}")
        self.filter_samples = filter_samples
        self.samples = samples

        # Precompute polyphase analysis filter FFTs (time-reversed along polyphase axis, per convolve.py).
        full_an = samples + filter_samples - 1
        self.fft_an = _next_smooth_len(full_an)
        w_poly = self.w.astype(np.float64).reshape(k_bands, filter_samples, stride).transpose(0, 2, 1)[:, :, ::-1]
        self.W_fft = np.fft.fft(w_poly, n=self.fft_an, axis=-1).transpose(2, 1, 0).astype(np.complex64)

        # Precompute polyphase synthesis filter FFTs (unflipped, per upsample.py).
        up_len = len(self.up)
        up_samples = up_len // stride
        if up_len != up_samples * stride:
            raise ValueError(f"upsample filter length {up_len} must be divisible by stride {stride}")
        self.up_samples = up_samples
        self.full_syn = samples + up_samples - 1
        self.fft_syn = _next_smooth_len(self.full_syn)
        u_poly = self.up.astype(np.float64).reshape(up_samples, stride).T
        self.U_fft = np.fft.fft(u_poly, n=self.fft_syn, axis=-1).astype(np.complex64)  # (stride, fft_syn)

        # Precompute carrier demodulation/modulation phasors.
        omega = (self.f_center.astype(np.float64) / (cfg.sample_rate / 2.0)) * math.pi
        t_down = np.arange(samples, dtype=np.float64) * stride
        self.demod = np.exp(-1j * omega[:, None] * t_down[None, :]).astype(np.complex64)  # (K, samples)
        t_up = np.arange(cfg.chunk_size, dtype=np.float64)
        self.mod = np.exp(1j * omega[:, None] * t_up[None, :]).astype(np.complex64)      # (K, chunk_size)

        # Precompute periodic Hann window and overlap-add envelope for the short complex STFT/iSTFT.
        n_fft = cfg.n_fft
        hop = cfg.stft_hop_length
        self.hann = (0.5 - 0.5 * np.cos(2.0 * math.pi * np.arange(n_fft, dtype=np.float64) / n_fft))
        self.stft_scale = 1.0 / math.sqrt(n_fft)
        pad = n_fft // 2
        count = cfg.stft_frames
        total_env = n_fft + hop * (count - 1)
        env = np.zeros(total_env, dtype=np.float64)
        w2 = self.hann ** 2
        for t in range(count):
            env[t * hop:t * hop + n_fft] += w2
        self.istft_env = np.where(env[pad:pad + samples] > 1e-11, env[pad:pad + samples], 1.0)

    @classmethod
    def from_safetensors(cls, path: Path, cfg: SubRoformerConfig = DEFAULT_CONFIG) -> SubbandDSP:
        tensors = load_safetensors_tensors(path, {"sb_filter.w", "sb_filter.f_center", "sb_filter.up"})
        missing = {"sb_filter.w", "sb_filter.f_center", "sb_filter.up"} - tensors.keys()
        if missing:
            raise ProjectError(tr("SubRoformer DSP 버퍼가 파일에 없어요: {keys}", keys=", ".join(sorted(missing))))
        return cls(tensors["sb_filter.w"], tensors["sb_filter.f_center"], tensors["sb_filter.up"], cfg=cfg)

    def _real_to_analytic(self, x: np.ndarray) -> np.ndarray:
        """Convert `(C, chunk_size)` real audio to complex analytic signal."""
        length = x.shape[-1]
        spec = np.fft.fft(x.astype(np.float64), axis=-1)
        spec[..., 1:length // 2] *= 2.0
        spec[..., length // 2 + 1:] = 0.0
        return np.fft.ifft(spec, axis=-1).astype(np.complex64)

    def analysis(self, audio: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
        """Analyze `(C, chunk_size)` float audio into `(complex_spec (C, K, T, F), features [1, dim_sp, T, K])`."""
        cfg = self.cfg
        c, stride, samples = cfg.audio_channels, cfg.sb_factor, self.samples
        analytic = self._real_to_analytic(audio)  # (C, chunk_size)

        phases = analytic.reshape(c, samples, stride).transpose(0, 2, 1)  # (C, stride, samples)
        x_fft = np.fft.fft(phases, n=self.fft_an, axis=-1).transpose(2, 0, 1).astype(np.complex64)
        prod = np.matmul(x_fft, self.W_fft).transpose(1, 2, 0)  # (C, K, fft_an)
        filtered = np.fft.ifft(prod, n=self.fft_an, axis=-1)
        start = self.filter_samples // 2 - 1
        subbands = filtered[..., start:start + samples] * self.demod[None, :, :]  # (C, K, samples)

        # Short centered complex STFT (n_fft=32, hop=8, onesided=False, normalized=True)
        pad = cfg.n_fft // 2
        xp = np.pad(subbands, ((0, 0), (0, 0), (pad, pad)), mode="reflect")
        t_frames = cfg.stft_frames
        idx = np.arange(cfg.n_fft)[None, :] + cfg.stft_hop_length * np.arange(t_frames)[:, None]
        frames = xp[:, :, idx] * self.hann  # (C, K, T, n_fft)
        spec = (np.fft.fft(frames, axis=-1) * self.stft_scale).astype(np.complex64)  # (C, K, T, F)

        ri = np.stack([spec.real, spec.imag], axis=-1)  # (C, K, T, F, 2)
        features = ri.transpose(0, 3, 4, 2, 1).reshape(1, c * cfg.n_fft * 2, t_frames, cfg.n_bands)
        return spec, np.ascontiguousarray(features, dtype=np.float32)

    def synthesize(self, complex_spec: np.ndarray, mask: np.ndarray) -> np.ndarray:
        """Synthesize `(S * C, chunk_size)` float32 audio from `(C, K, T, F)` spec & `[1, S, dim_sp, T, K]` mask."""
        cfg = self.cfg
        s_count, c, k_bands = cfg.num_stems, cfg.audio_channels, cfg.n_bands
        t_frames, n_fft, hop = cfg.stft_frames, cfg.n_fft, cfg.stft_hop_length
        samples, stride = self.samples, cfg.sb_factor

        m = np.asarray(mask, dtype=np.float32).reshape(s_count, c, n_fft, 2, t_frames, k_bands)
        m = m.transpose(0, 1, 5, 4, 2, 3)  # (S, C, K, T, F, 2)
        complex_mask = (m[..., 0] + 1j * m[..., 1]).astype(np.complex64)
        est_spec = complex_spec[None, ...] * complex_mask  # (S, C, K, T, F)

        # Inverse centered complex STFT
        inv_frames = np.fft.ifft(est_spec, axis=-1) / self.stft_scale * self.hann  # (S, C, K, T, n_fft)
        total = n_fft + hop * (t_frames - 1)
        pad = n_fft // 2
        ola = np.zeros((s_count, c, k_bands, total), dtype=np.complex128)
        for t in range(t_frames):
            ola[..., t * hop:t * hop + n_fft] += inv_frames[..., t, :]
        subbands = (ola[..., pad:pad + samples] / self.istft_env).astype(np.complex64)  # (S, C, K, samples)

        # Polyphase FFT upsample & modulate in band chunks to keep transient peak small
        up_start = self.up.shape[-1] // 2
        out = np.zeros((s_count, c, cfg.chunk_size), dtype=np.complex128)
        step = max(1, cfg.dsp_chunk)
        for k0 in range(0, k_bands, step):
            k1 = min(k_bands, k0 + step)
            chunk = subbands[:, :, k0:k1, :] * stride  # (S, C, B, samples)
            spec_e = np.fft.fft(chunk, n=self.fft_syn, axis=-1)  # (S, C, B, fft_syn)
            prod = spec_e[:, :, :, None, :] * self.U_fft[None, None, None, :, :]  # (S, C, B, stride, fft_syn)
            expanded = np.fft.ifft(prod, n=self.fft_syn, axis=-1)[..., :self.full_syn]  # (S, C, B, stride, full_syn)
            expanded = expanded.transpose(0, 1, 2, 4, 3).reshape(s_count, c, k1 - k0, self.full_syn * stride)
            expanded = expanded[..., up_start:up_start + cfg.chunk_size]
            modulated = expanded * self.mod[None, None, k0:k1, :]
            out += modulated.sum(axis=2)

        return np.ascontiguousarray(out.real.reshape(s_count * c, cfg.chunk_size), dtype=np.float32)


# -- Apple Silicon MLX Mask Network ------------------------------------------------------------------------
def _rope_tables_np(max_len: int, head_dim: int, base: float = 10000.0) -> tuple[np.ndarray, np.ndarray]:
    theta = 1.0 / (base ** (np.arange(0, head_dim, 2, dtype=np.float64) / head_dim))
    pos_theta = np.outer(np.arange(max_len, dtype=np.float64), theta)
    return np.cos(pos_theta).astype(np.float32), np.sin(pos_theta).astype(np.float32)


class SubRoformerMlxNet:
    """Native Apple Silicon MLX implementation of `SBRoformer.predict_mask`."""

    def __init__(self, weights_path: Path, cfg: SubRoformerConfig = DEFAULT_CONFIG) -> None:
        import mlx.core as mx

        self.mx = mx
        self.cfg = cfg
        raw = mx.load(str(weights_path))
        self.w: dict[str, object] = {}
        for k, v in raw.items():
            if k.startswith("sb_filter."):
                continue
            self.w[k] = v
        # Force explicit FP32 on sensitive modules (matching export_coreml.py).
        for k in list(self.w):
            if any(k.startswith(p) for p in ("pre_blocks.", "post_blocks.", "fusion.")) or ".norm" in k:
                self.w[k] = self.w[k].astype(mx.float32)

        if "rope.w" in self.w:
            rope_w = self.w["rope.w"].astype(mx.float32)
            self.rope_cos = rope_w[:, :, 0]
            self.rope_sin = rope_w[:, :, 1]
        else:
            max_len = max(cfg.padded_frames, cfg.padded_bands, 8192)
            c, s = _rope_tables_np(max_len, cfg.dim_head)
            self.rope_cos = mx.array(c, dtype=mx.float32)
            self.rope_sin = mx.array(s, dtype=mx.float32)

        # Reshape depthwise Conv1d weights from [C, 1, 7] -> MLX [C, 7, 1] and Linear weights to [I, O] via .T later.
        for prefix in (f"pre_blocks.{i}" for i in range(cfg.n_pre_layers)):
            key = f"{prefix}.time_block.pwconv.weight"
            if key in self.w:
                self.w[key] = mx.transpose(self.w[key], (0, 2, 1))
        for prefix in (f"post_blocks.{i}" for i in range(cfg.n_post_layers)):
            key = f"{prefix}.time_block.pwconv.weight"
            if key in self.w:
                self.w[key] = mx.transpose(self.w[key], (0, 2, 1))

    def _rms_norm(self, x, scale_key: str, eps: float = 1e-6):
        mx = self.mx
        in_dtype = x.dtype
        xf = x.astype(mx.float32)
        rms = mx.rsqrt(mx.mean(xf * xf, axis=-1, keepdims=True) + eps)
        return (xf * rms).astype(in_dtype) * self.w[scale_key].astype(in_dtype)

    def _rms_norm2d(self, x, scale_key: str, eps: float = 1e-8):
        """Channel-dim RMSNorm for `(B, C, T, F)` with eps OUTSIDE sqrt."""
        mx = self.mx
        xf = x.astype(mx.float32)
        rms = mx.sqrt(mx.mean(xf * xf, axis=1, keepdims=True))
        return (xf / (rms + eps)) * self.w[scale_key].astype(mx.float32)

    def _linear(self, x, prefix: str):
        w = self.w[f"{prefix}.weight"].astype(x.dtype)
        y = x @ self.mx.transpose(w, (1, 0))
        b_key = f"{prefix}.bias"
        if b_key in self.w:
            y = y + self.w[b_key].astype(x.dtype)
        return y

    def _silu(self, x):
        return x * self.mx.sigmoid(x)

    def _apply_rope(self, x):
        """Interleaved RoPE on `(B, L, n_heads, dim_head)`."""
        mx = self.mx
        seq_len = x.shape[1]
        b, _, n_heads, hd = x.shape
        x_pair = x.reshape(b, seq_len, n_heads, hd // 2, 2)
        x0 = x_pair[..., 0]
        x1 = x_pair[..., 1]
        cos = self.rope_cos[:seq_len][None, :, None, :].astype(x.dtype)
        sin = self.rope_sin[:seq_len][None, :, None, :].astype(x.dtype)
        r0 = cos * x0 - sin * x1
        r1 = sin * x0 + cos * x1
        return mx.stack([r0, r1], axis=-1).reshape(b, seq_len, n_heads, hd)

    def _attn(self, x, prefix: str, n_heads: int):
        mx = self.mx
        b, seq_len, d = x.shape
        hd = d // n_heads
        qkv = self._linear(x, f"{prefix}.qkv_linear")
        q, k, v = mx.split(qkv, 3, axis=2)
        q = self._rms_norm(q, f"{prefix}.norm_q.scale").reshape(b, seq_len, n_heads, hd)
        k = self._rms_norm(k, f"{prefix}.norm_k.scale").reshape(b, seq_len, n_heads, hd)
        v = v.reshape(b, seq_len, n_heads, hd)
        q = self._apply_rope(q)
        k = self._apply_rope(k)
        q = mx.transpose(q, (0, 2, 1, 3))
        k = mx.transpose(k, (0, 2, 1, 3))
        v = mx.transpose(v, (0, 2, 1, 3))
        attn_out = mx.fast.scaled_dot_product_attention(q, k, v, scale=hd ** -0.5)
        attn_out = mx.transpose(attn_out, (0, 2, 1, 3)).reshape(b, seq_len, d)
        return self._linear(attn_out, f"{prefix}.proj")

    def _swiglu(self, x, prefix: str):
        gate = self._silu(self._linear(x, f"{prefix}.gate_proj"))
        up = self._linear(x, f"{prefix}.up_proj")
        return self._linear(gate * up, f"{prefix}.down_proj")

    def _transformer(self, x, prefix: str, n_heads: int):
        x = x + self._attn(self._rms_norm(x, f"{prefix}.norm1.scale"), f"{prefix}.attn", n_heads)
        x = x + self._swiglu(self._rms_norm(x, f"{prefix}.norm2.scale"), f"{prefix}.ffn")
        return x

    def _time_mix(self, x, prefix: str):
        """FP32 TimeMixBlock matching depthwise Conv1d(k=7, pad=3) + RMSNorm + SwiGLU + GRN."""
        mx = self.mx
        xf = x.astype(mx.float32)
        h = mx.conv1d(xf, self.w[f"{prefix}.pwconv.weight"].astype(mx.float32), padding=3, groups=self.cfg.dim_sp)
        h = h + self.w[f"{prefix}.pwconv.bias"].astype(mx.float32)[None, None, :]
        h = self._rms_norm(h, f"{prefix}.norm.scale")
        proj = self._linear(h, f"{prefix}.proj")
        gate, val = mx.split(proj, 2, axis=-1)
        h = self._silu(gate) * val
        # GRN across sequence axis (dim=1) and feature norm across channel axis (dim=-1)
        gx = mx.sqrt(mx.sum(h * h, axis=1, keepdims=True) + 0.0)
        nx = gx / (mx.mean(gx, axis=-1, keepdims=True) + 1e-6)
        gamma = self.w[f"{prefix}.grn.gamma"].astype(mx.float32)
        beta = self.w[f"{prefix}.grn.beta"].astype(mx.float32)
        h = gamma * (h * nx) + beta + h
        return xf + self._linear(h, f"{prefix}.proj_out")

    def _bs_block(self, x, prefix: str, dim: int, *, time_mix: bool):
        mx = self.mx
        n_heads = dim // self.cfg.dim_head
        b, d, t, f = x.shape
        xt = mx.transpose(x, (0, 3, 2, 1)).reshape(b * f, t, d)
        xt = self._time_mix(xt, f"{prefix}.time_block") if time_mix else self._transformer(xt, f"{prefix}.time_block", n_heads)
        x = mx.transpose(xt.reshape(b, f, t, d), (0, 3, 2, 1))
        xf = mx.transpose(x, (0, 2, 3, 1)).reshape(b * t, f, d)
        xf = self._transformer(xf, f"{prefix}.freq_block", n_heads)
        return mx.transpose(xf.reshape(b, t, f, d), (0, 3, 1, 2))

    def _conv1x1(self, x, prefix: str):
        mx = self.mx
        b, c_in, t, f = x.shape
        w = self.w[f"{prefix}.weight"].astype(x.dtype).reshape(-1, c_in)  # [O, I]
        flat = mx.transpose(x, (0, 2, 3, 1)).reshape(b * t * f, c_in)
        y = flat @ mx.transpose(w, (1, 0))
        b_key = f"{prefix}.bias"
        if b_key in self.w:
            y = y + self.w[b_key].astype(x.dtype)
        return mx.transpose(y.reshape(b, t, f, -1), (0, 3, 1, 2))

    def _patch_down(self, x):
        mx = self.mx
        cfg = self.cfg
        b, c_in, t, f = x.shape
        pt = cfg.patch_t
        t_out = t // pt
        # Match Conv2d(I, O, k=(pt, 1), s=(pt, 1)) weight [O, I, pt, 1]
        grouped = mx.transpose(x.reshape(b, c_in, t_out, pt, f), (0, 2, 4, 1, 3)).reshape(b * t_out * f, c_in * pt)
        w = self.w["down.weight"].astype(x.dtype).reshape(cfg.dim, c_in * pt)
        y = grouped @ mx.transpose(w, (1, 0)) + self.w["down.bias"].astype(x.dtype)
        return mx.transpose(y.reshape(b, t_out, f, cfg.dim), (0, 3, 1, 2))

    def _patch_up(self, x):
        mx = self.mx
        cfg = self.cfg
        b, d, t_out, f = x.shape
        pt = cfg.patch_t
        # Match ConvTranspose2d(I=dim, O=dim_sp, k=(pt, 1), s=(pt, 1)) weight [I, O, pt, 1]
        flat = mx.transpose(x, (0, 2, 3, 1)).reshape(b * t_out * f, d)
        w = mx.transpose(self.w["up.weight"].astype(x.dtype).reshape(d, cfg.dim_sp, pt), (0, 2, 1)).reshape(d, pt * cfg.dim_sp)
        y = flat @ w  # (b*t_out*f, pt * dim_sp)
        y = mx.transpose(y.reshape(b, t_out, f, pt, cfg.dim_sp), (0, 4, 1, 3, 2)).reshape(b, cfg.dim_sp, t_out * pt, f)
        return y + self.w["up.bias"].astype(x.dtype)[None, :, None, None]

    def _fusion(self, x_dec, x_enc):
        mx = self.mx
        residual = x_dec.astype(mx.float32)
        nd = self._rms_norm2d(x_dec, "fusion.norm_dec.scale")
        ne = self._rms_norm2d(x_enc, "fusion.norm_enc.scale")
        combined = mx.concatenate([nd, ne], axis=1)
        gv = self._conv1x1(combined, "fusion.proj_in")
        gate, val = mx.split(gv, 2, axis=1)
        hidden = self._silu(gate) * val
        return residual + self._conv1x1(hidden, "fusion.proj_out")

    def predict_mask(self, features: np.ndarray) -> np.ndarray:
        mx = self.mx
        cfg = self.cfg
        _, _, t_orig, f_orig = features.shape
        pad_t = -t_orig % cfg.patch_t
        pad_f = -f_orig % cfg.patch_f
        x = mx.array(features, dtype=mx.float32)
        if pad_t or pad_f:
            x = mx.pad(x, [(0, 0), (0, 0), (0, pad_t), (0, pad_f)])

        for i in range(cfg.n_pre_layers):
            x = self._bs_block(x, f"pre_blocks.{i}", cfg.dim_sp, time_mix=True)
        h = x
        x = self._patch_down(x).astype(mx.float16)
        for i in range(cfg.n_layers):
            x = self._bs_block(x, f"blocks.{i}", cfg.dim, time_mix=False)
        x = self._patch_up(x).astype(mx.float32)
        x = self._fusion(x, h)
        for i in range(cfg.n_post_layers):
            x = self._bs_block(x, f"post_blocks.{i}", cfg.dim_sp, time_mix=True)
        x = x[:, :, :t_orig, :f_orig]
        masks = [self._conv1x1(x, f"stem_mask_heads.{s}") for s in range(cfg.num_stems)]
        out = mx.stack(masks, axis=1).astype(mx.float32)
        mx.eval(out)
        return np.asarray(out, dtype=np.float32)


# -- Pure-Python Opset-17 Protobuf ONNX Builder ------------------------------------------------------------
def _varint(n: int) -> bytes:
    parts = bytearray()
    while n > 0x7F:
        parts.append((n & 0x7F) | 0x80)
        n >>= 7
    parts.append(n)
    return bytes(parts)


def _pb_bytes(field: int, payload: bytes) -> bytes:
    return _varint((field << 3) | 2) + _varint(len(payload)) + payload


def _pb_str(field: int, text: str) -> bytes:
    return _pb_bytes(field, text.encode("utf-8"))


def _pb_int(field: int, val: int) -> bytes:
    if val < 0:
        val &= (1 << 64) - 1
    return _varint((field << 3) | 0) + _varint(val)


def _pb_float(field: int, val: float) -> bytes:
    return _varint((field << 3) | 5) + struct.pack("<f", float(val))


def _onnx_attr_int(name: str, val: int) -> bytes:
    return _pb_str(1, name) + _pb_int(3, val) + _pb_int(20, 2)


def _onnx_attr_float(name: str, val: float) -> bytes:
    return _pb_str(1, name) + _pb_float(2, val) + _pb_int(20, 1)


def _onnx_attr_str(name: str, val: str) -> bytes:
    return _pb_str(1, name) + _pb_bytes(4, val.encode("utf-8")) + _pb_int(20, 3)


def _onnx_attr_ints(name: str, vals: list[int] | tuple[int, ...]) -> bytes:
    body = [_pb_str(1, name), _pb_int(20, 7)]
    # AttributeProto.ints is field 8 (field 7 is floats).
    body.extend(_pb_int(8, v) for v in vals)
    return b"".join(body)


def _onnx_value_info(name: str, elem_type: int, dims: tuple[int, ...]) -> bytes:
    shape_dims = b"".join(_pb_bytes(1, _pb_int(1, d)) for d in dims)
    tensor_type = _pb_int(1, elem_type) + _pb_bytes(2, shape_dims)
    type_proto = _pb_bytes(1, tensor_type)
    return _pb_str(1, name) + _pb_bytes(2, type_proto)


def _onnx_tensor_inline(name: str, arr: np.ndarray) -> bytes:
    type_map = {np.dtype("float32"): 1, np.dtype("float16"): 10, np.dtype("int64"): 7}
    dt = type_map[arr.dtype]
    parts = [_pb_int(1, d) for d in arr.shape]
    parts.append(_pb_int(2, dt))
    parts.append(_pb_str(8, name))
    parts.append(_pb_bytes(9, np.ascontiguousarray(arr).tobytes()))
    return b"".join(parts)


def _onnx_tensor_external(name: str, elem_type: int, shape: list[int], location: str, offset: int, length: int) -> bytes:
    parts = [_pb_int(1, d) for d in shape]
    parts.append(_pb_int(2, elem_type))
    parts.append(_pb_str(8, name))
    for k, v in (("location", location), ("offset", str(offset)), ("length", str(length))):
        parts.append(_pb_bytes(13, _pb_str(1, k) + _pb_str(2, v)))
    parts.append(_pb_int(14, 1))  # data_location = EXTERNAL
    return b"".join(parts)


class _OnnxGraphBuilder:
    """Minimal ONNX opset-17 graph constructor outputting valid protobuf bytes without `onnx` wheel."""

    def __init__(self) -> None:
        self.nodes: list[bytes] = []
        self.initializers: list[bytes] = []
        self.inputs: list[bytes] = []
        self.outputs: list[bytes] = []
        self.seen_consts: dict[tuple, str] = {}
        self.counter = 0

    def _fresh(self, prefix: str = "t") -> str:
        self.counter += 1
        return f"{prefix}_{self.counter}"

    def add_input(self, name: str, elem_type: int, shape: tuple[int, ...]) -> None:
        self.inputs.append(_onnx_value_info(name, elem_type, shape))

    def add_output(self, name: str, elem_type: int, shape: tuple[int, ...]) -> None:
        self.outputs.append(_onnx_value_info(name, elem_type, shape))

    def const(self, arr: np.ndarray, prefix: str = "c") -> str:
        c_arr = np.ascontiguousarray(arr)
        key = (str(c_arr.dtype), tuple(c_arr.shape), c_arr.tobytes())
        if key in self.seen_consts:
            return self.seen_consts[key]
        name = self._fresh(prefix)
        self.initializers.append(_onnx_tensor_inline(name, c_arr))
        self.seen_consts[key] = name
        return name

    def const_i64(self, vals) -> str:
        return self.const(np.asarray(vals, dtype=np.int64), prefix="ci")

    def const_f32(self, vals) -> str:
        return self.const(np.asarray(vals, dtype=np.float32), prefix="cf")

    def external_f32(self, key: str, info: dict, location: str, data_start: int) -> str:
        """Reference FP16 or FP32 tensor in `.safetensors` as external data and Cast to FP32 if needed."""
        s, e = info["data_offsets"]
        raw_name = f"ext::{key}"
        elem_type = 10 if info["dtype"] == "F16" else 1
        self.initializers.append(
            _onnx_tensor_external(raw_name, elem_type, info["shape"], location, data_start + int(s), int(e) - int(s))
        )
        if elem_type == 1:
            return raw_name
        return self.op("Cast", [raw_name], [_onnx_attr_int("to", 1)], prefix="cast")[0]

    def op(self, op_type: str, inputs: list[str], attrs: list[bytes] | None = None, *,
           n_out: int = 1, prefix: str | None = None, out_names: list[str] | None = None) -> list[str]:
        outs = list(out_names) if out_names is not None else [self._fresh(prefix or op_type.lower()) for _ in range(n_out)]
        parts = [_pb_str(1, x) for x in inputs]
        parts.extend(_pb_str(2, y) for y in outs)
        parts.append(_pb_str(3, self._fresh("n")))
        parts.append(_pb_str(4, op_type))
        if attrs:
            parts.extend(_pb_bytes(5, a) for a in attrs)
        self.nodes.append(b"".join(parts))
        return outs

    def build_model_bytes(self) -> bytes:
        graph = bytearray()
        for n in self.nodes:
            graph += _pb_bytes(1, n)
        graph += _pb_str(2, "subroformer_mask")
        for init in self.initializers:
            graph += _pb_bytes(5, init)
        for inp in self.inputs:
            graph += _pb_bytes(11, inp)
        for out in self.outputs:
            graph += _pb_bytes(12, out)
        model = bytearray()
        model += _pb_int(1, 9)  # ir_version = 9 (supported since onnxruntime 1.15)
        model += _pb_str(2, "aftertake-engine")
        model += _pb_str(3, _ONNX_SCHEMA_TAG)
        model += _pb_bytes(8, _pb_int(2, 17))  # opset_import "" v17
        model += _pb_bytes(7, bytes(graph))
        return bytes(model)


def build_subroformer_onnx(weights_path: Path, onnx_path: Path, cfg: SubRoformerConfig = DEFAULT_CONFIG) -> Path:
    """Emit an opset-17 `.onnx` mask graph referencing `weights_path` weights as same-dir external data."""
    data_start, hdr = read_safetensors_header(weights_path)
    loc = weights_path.name
    gb = _OnnxGraphBuilder()
    weights_f32: dict[str, str] = {}

    def W(key: str) -> str:
        if key not in weights_f32:
            if key not in hdr:
                raise ProjectError(tr("SubRoformer 가중치 텐서가 누락되었어요: {key}", key=key))
            weights_f32[key] = gb.external_f32(key, hdr[key], loc, data_start)
        return weights_f32[key]

    gb.add_input("features", 1, cfg.feature_shape)
    t_orig, f_orig = cfg.stft_frames, cfg.n_bands
    t_pad, f_pad = cfg.padded_frames, cfg.padded_bands
    pad_t, pad_f = t_pad - t_orig, f_pad - f_orig

    # Helpers over graph nodes
    def add(a, b):
        return gb.op("Add", [a, b])[0]

    def mul(a, b):
        return gb.op("Mul", [a, b])[0]

    def div(a, b):
        return gb.op("Div", [a, b])[0]

    def silu(a):
        return mul(a, gb.op("Sigmoid", [a])[0])

    def reshape(a, dims):
        return gb.op("Reshape", [a, gb.const_i64(dims)])[0]

    def transpose(a, perm):
        return gb.op("Transpose", [a], [_onnx_attr_ints("perm", perm)])[0]

    def rms_norm(x, scale_key: str, eps: float = 1e-6):
        sq = mul(x, x)
        mean_sq = gb.op("ReduceMean", [sq], [_onnx_attr_ints("axes", [-1]), _onnx_attr_int("keepdims", 1)])[0]
        denom = gb.op("Sqrt", [add(mean_sq, gb.const_f32([eps]))])[0]
        return mul(div(x, denom), W(scale_key))

    def rms_norm2d(x, scale_key: str, eps: float = 1e-8):
        sq = mul(x, x)
        mean_sq = gb.op("ReduceMean", [sq], [_onnx_attr_ints("axes", [1]), _onnx_attr_int("keepdims", 1)])[0]
        rms = gb.op("Sqrt", [mean_sq])[0]
        return mul(div(x, add(rms, gb.const_f32([eps]))), W(scale_key))

    def linear(x, prefix: str):
        w_t = transpose(W(f"{prefix}.weight"), [1, 0])
        y = gb.op("MatMul", [x, w_t])[0]
        if f"{prefix}.bias" in hdr:
            y = add(y, W(f"{prefix}.bias"))
        return y

    # Precompute RoPE cos/sin constants in F32 for time & freq lengths
    if "rope.w" in hdr:
        rope_arr = load_safetensors_tensors(weights_path, {"rope.w"})["rope.w"].astype(np.float32)
        cos_all, sin_all = rope_arr[:, :, 0], rope_arr[:, :, 1]
    else:
        cos_all, sin_all = _rope_tables_np(max(t_pad, f_pad, 8192), cfg.dim_head)
    half_hd = cfg.dim_head // 2
    rope_cache: dict[int, tuple[str, str]] = {}

    def rope_cs(seq_len: int) -> tuple[str, str]:
        if seq_len not in rope_cache:
            c = gb.const_f32(cos_all[:seq_len].reshape(1, seq_len, 1, half_hd, 1))
            s = gb.const_f32(sin_all[:seq_len].reshape(1, seq_len, 1, half_hd, 1))
            rope_cache[seq_len] = (c, s)
        return rope_cache[seq_len]

    def apply_rope(x, batch_attn: int, seq_len: int, n_heads: int):
        xr = reshape(x, [batch_attn, seq_len, n_heads, half_hd, 2])
        x0, x1 = gb.op(
            "Split",
            [xr, gb.const_i64([1, 1])],
            [_onnx_attr_int("axis", 4)],
            n_out=2,
        )
        c, s = rope_cs(seq_len)
        sub_part = gb.op("Sub", [mul(c, x0), mul(s, x1)])[0]
        add_part = add(mul(s, x0), mul(c, x1))
        rot = gb.op("Concat", [sub_part, add_part], [_onnx_attr_int("axis", 4)])[0]
        return reshape(rot, [batch_attn, seq_len, n_heads, cfg.dim_head])

    def self_attn(x, prefix: str, batch_attn: int, seq_len: int, n_heads: int):
        d = n_heads * cfg.dim_head
        qkv = linear(x, f"{prefix}.qkv_linear")
        q, k, v = gb.op("Split", [qkv, gb.const_i64([d, d, d])], [_onnx_attr_int("axis", 2)], n_out=3)
        q = apply_rope(reshape(rms_norm(q, f"{prefix}.norm_q.scale"), [batch_attn, seq_len, n_heads, cfg.dim_head]), batch_attn, seq_len, n_heads)
        k = apply_rope(reshape(rms_norm(k, f"{prefix}.norm_k.scale"), [batch_attn, seq_len, n_heads, cfg.dim_head]), batch_attn, seq_len, n_heads)
        v = reshape(v, [batch_attn, seq_len, n_heads, cfg.dim_head])
        qt = transpose(q, [0, 2, 1, 3])
        kt = transpose(k, [0, 2, 3, 1])
        vt = transpose(v, [0, 2, 1, 3])
        scores = mul(gb.op("MatMul", [qt, kt])[0], gb.const_f32([cfg.dim_head ** -0.5]))
        probs = gb.op("Softmax", [scores], [_onnx_attr_int("axis", -1)])[0]
        ctx = transpose(gb.op("MatMul", [probs, vt])[0], [0, 2, 1, 3])
        return linear(reshape(ctx, [batch_attn, seq_len, d]), f"{prefix}.proj")

    def transformer(x, prefix: str, batch_attn: int, seq_len: int, n_heads: int):
        x = add(x, self_attn(rms_norm(x, f"{prefix}.norm1.scale"), f"{prefix}.attn", batch_attn, seq_len, n_heads))
        n2 = rms_norm(x, f"{prefix}.norm2.scale")
        ff = linear(mul(silu(linear(n2, f"{prefix}.ffn.gate_proj")), linear(n2, f"{prefix}.ffn.up_proj")), f"{prefix}.ffn.down_proj")
        return add(x, ff)

    def time_mix(x, prefix: str, seq_len: int):
        hidden_dim = int(cfg.dim_sp * 4 * 2 // 3)
        # Depthwise Conv1d(dim_sp, dim_sp, k=7, pad=3, groups=dim_sp)
        xt = transpose(x, [0, 2, 1])
        conv = gb.op(
            "Conv",
            [xt, W(f"{prefix}.pwconv.weight"), W(f"{prefix}.pwconv.bias")],
            [_onnx_attr_int("group", cfg.dim_sp), _onnx_attr_ints("pads", [3, 3])],
        )[0]
        h = rms_norm(transpose(conv, [0, 2, 1]), f"{prefix}.norm.scale")
        proj = linear(h, f"{prefix}.proj")
        gate, val = gb.op("Split", [proj, gb.const_i64([hidden_dim, hidden_dim])], [_onnx_attr_int("axis", 2)], n_out=2)
        h = mul(silu(gate), val)
        # GRN: norm along seq axis (axis=1) using ReduceMean(h^2, axes=[1]) * float(seq_len)
        mean_t = gb.op("ReduceMean", [mul(h, h)], [_onnx_attr_ints("axes", [1]), _onnx_attr_int("keepdims", 1)])[0]
        gx = gb.op("Sqrt", [mul(mean_t, gb.const_f32([float(seq_len)]))]) [0]
        gx_mean = gb.op("ReduceMean", [gx], [_onnx_attr_ints("axes", [-1]), _onnx_attr_int("keepdims", 1)])[0]
        nx = div(gx, add(gx_mean, gb.const_f32([1e-6])))
        h = add(add(mul(W(f"{prefix}.grn.gamma"), mul(h, nx)), W(f"{prefix}.grn.beta")), h)
        return add(x, linear(h, f"{prefix}.proj_out"))

    def bs_block(x, prefix: str, dim: int, t_len: int, f_len: int, *, use_time_mix: bool):
        n_heads = dim // cfg.dim_head
        xt = reshape(transpose(x, [0, 3, 2, 1]), [f_len, t_len, dim])
        xt = time_mix(xt, f"{prefix}.time_block", t_len) if use_time_mix else transformer(xt, f"{prefix}.time_block", f_len, t_len, n_heads)
        x = transpose(reshape(xt, [1, f_len, t_len, dim]), [0, 3, 2, 1])
        xf = reshape(transpose(x, [0, 2, 3, 1]), [t_len, f_len, dim])
        xf = transformer(xf, f"{prefix}.freq_block", t_len, f_len, n_heads)
        return transpose(reshape(xf, [1, t_len, f_len, dim]), [0, 3, 1, 2])

    x = "features"
    if pad_t or pad_f:
        x = gb.op("Pad", [x, gb.const_i64([0, 0, 0, 0, 0, 0, pad_t, pad_f])], [_onnx_attr_str("mode", "constant")])[0]

    for i in range(cfg.n_pre_layers):
        x = bs_block(x, f"pre_blocks.{i}", cfg.dim_sp, t_pad, f_pad, use_time_mix=True)
    h = x
    t_down = t_pad // cfg.patch_t
    x = gb.op("Conv", [x, W("down.weight"), W("down.bias")], [_onnx_attr_ints("strides", [cfg.patch_t, cfg.patch_f])])[0]
    for i in range(cfg.n_layers):
        x = bs_block(x, f"blocks.{i}", cfg.dim, t_down, f_pad, use_time_mix=False)
    x = gb.op("ConvTranspose", [x, W("up.weight"), W("up.bias")], [_onnx_attr_ints("strides", [cfg.patch_t, cfg.patch_f])])[0]

    # SiLUFusion
    nd = rms_norm2d(x, "fusion.norm_dec.scale")
    ne = rms_norm2d(h, "fusion.norm_enc.scale")
    comb = gb.op("Concat", [nd, ne], [_onnx_attr_int("axis", 1)])[0]
    gv = gb.op("Conv", [comb, W("fusion.proj_in.weight"), W("fusion.proj_in.bias")])[0]
    fus_dim = cfg.dim_sp * 2
    fg, fv = gb.op("Split", [gv, gb.const_i64([fus_dim, fus_dim])], [_onnx_attr_int("axis", 1)], n_out=2)
    hidden = mul(silu(fg), fv)
    x = add(x, gb.op("Conv", [hidden, W("fusion.proj_out.weight"), W("fusion.proj_out.bias")])[0])

    for i in range(cfg.n_post_layers):
        x = bs_block(x, f"post_blocks.{i}", cfg.dim_sp, t_pad, f_pad, use_time_mix=True)

    if pad_t or pad_f:
        x = gb.op("Slice", [x, gb.const_i64([0, 0]), gb.const_i64([t_orig, f_orig]), gb.const_i64([2, 3])])[0]

    heads = [
        gb.op("Conv", [x, W(f"stem_mask_heads.{s}.weight"), W(f"stem_mask_heads.{s}.bias")])[0]
        for s in range(cfg.num_stems)
    ]
    unsq = [gb.op("Unsqueeze", [hd_out, gb.const_i64([1])])[0] for hd_out in heads]
    gb.op("Concat", unsq, [_onnx_attr_int("axis", 1)], out_names=["mask"])
    gb.add_output("mask", 1, (1, cfg.num_stems, cfg.dim_sp, t_orig, f_orig))

    onnx_path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=f".{onnx_path.name}.", suffix=".tmp", dir=onnx_path.parent)
    os.close(fd)
    tmp_p = Path(tmp)
    try:
        tmp_p.write_bytes(gb.build_model_bytes())
        _os.publish_mode(tmp_p)
        _os.replace(tmp_p, onnx_path)
    except BaseException:
        tmp_p.unlink(missing_ok=True)
        raise
    return onnx_path


def ensure_subroformer_onnx(weights_path: Path, cfg: SubRoformerConfig = DEFAULT_CONFIG, *, sha_hint: str | None = None) -> Path:
    """Return cached opset-17 `.onnx` alongside `weights_path`, building it atomically if absent."""
    tag = (sha_hint or weights_path.stem)[:12]
    suffix = f"{cfg.n_layers}x{cfg.dim}"
    onnx_path = weights_path.with_name(f"subroformer_mask_{_ONNX_SCHEMA_TAG}_{suffix}_{tag}.onnx")
    if onnx_path.is_file() and onnx_path.stat().st_size > 0:
        return onnx_path
    return build_subroformer_onnx(weights_path, onnx_path, cfg=cfg)


class SubRoformerOnnxNet:
    """ONNX Runtime SubRoformer mask runner (DirectML / CPU, with chunk-level CPU fallback on NaN/error). `ran`
    gets what the graph ran on (stems_local._Execution) under the model's id."""

    def __init__(self, weights_path: Path, cfg: SubRoformerConfig = DEFAULT_CONFIG, *, log=None,
                 sha_hint: str | None = None, ran: dict | None = None) -> None:
        self.weights_path, self.cfg, self.log = weights_path, cfg, log
        self.onnx_path = ensure_subroformer_onnx(weights_path, cfg=cfg, sha_hint=sha_hint)
        self.ort_cfg = {"ort_exclude": ["CoreMLExecutionProvider"]}
        from . import stems_local

        self.session = stems_local._open_session(self.onnx_path, self.ort_cfg)
        self.cpu = stems_local._on_cpu(self.session)
        self.ran = stems_local._Execution(self.ort_cfg)
        self.ran.saw(self.session)
        if ran is not None:
            ran[stems_local.SUBROFORMER] = self.ran

    def predict_mask(self, features: np.ndarray) -> np.ndarray:
        from . import stems_local

        feed = {"features": np.ascontiguousarray(features, dtype=np.float32)}
        if not self.cpu:
            try:
                out = np.asarray(self.session.run(["mask"], feed)[0], dtype=np.float32)
                self.ran.saw(self.session)
                if np.isfinite(out).all():
                    return out
                why = "NaN/Inf"
            except Exception as exc:  # noqa: BLE001 - fall back cleanly to CPU EP on driver error
                why = exc
            if self.log is not None:
                self.log(f"GPU 실행이 실패해 CPU로 이어서 분리합니다: {why}")
            self.session = stems_local._open_session(self.onnx_path, self.ort_cfg, cpu=True)
            self.cpu = True
        out = np.asarray(self.session.run(["mask"], feed)[0], dtype=np.float32)
        self.ran.saw(self.session)
        if not np.isfinite(out).all():
            raise ProjectError(tr("로컬 스템에 NaN 또는 Inf 샘플이 있어요."))
        return out


# -- Whole-song runner -------------------------------------------------------------------------------------
def run_subroformer(
    mix: np.ndarray,
    sr: int,
    weights_path: Path,
    *,
    backend: str,
    num_overlap: int = DEFAULT_NUM_OVERLAP,
    cfg: SubRoformerConfig = DEFAULT_CONFIG,
    log=None,
    cancel_check: Callable[[], bool] | None = None,
    sha_hint: str | None = None,
    ran: dict | None = None,
) -> dict[str, np.ndarray]:
    """Separate `mix` `(n, channels)` with SubRoformer at 48 kHz and return `{stem: (n, channels)}` on `sr`.
    `ran`: see SubRoformerOnnxNet."""
    from . import stems_local

    dsp = SubbandDSP.from_safetensors(weights_path, cfg=cfg)
    if backend == "mlx":
        net: SubRoformerMlxNet | SubRoformerOnnxNet = SubRoformerMlxNet(weights_path, cfg=cfg)
    else:
        net = SubRoformerOnnxNet(weights_path, cfg=cfg, log=log, sha_hint=sha_hint, ran=ran)

    def chunk_model(part: np.ndarray) -> np.ndarray:
        spec, features = dsp.analysis(part)
        mask = net.predict_mask(features)
        return dsp.synthesize(spec, mask)

    overlap = int(num_overlap or cfg.num_overlap)
    demix_cfg = {"chunk_size": cfg.chunk_size, "num_overlap": overlap}
    pairs = stems_local._pairs(mix.shape[1], cfg.audio_channels)
    n_rate = int(round(len(mix) * cfg.sample_rate / sr))
    progress = (
        stems_local._Progress(
            log,
            len(pairs) * stems_local._chunks(n_rate, cfg.chunk_size, overlap),
            label=tr("4스템 분리 중…"),
        )
        if log
        else None
    )
    tracks: dict[str, list[np.ndarray]] = {}
    for start in pairs:
        pair = mix[:, start:start + cfg.audio_channels]
        mono = pair.shape[1] == 1
        stereo = np.repeat(pair, cfg.audio_channels, axis=1) if mono else pair
        audio = stems_local._resample_ffmpeg(stereo, sr, cfg.sample_rate)
        out = stems_local._demix(
            np.ascontiguousarray(audio.T, dtype=np.float64),
            demix_cfg,
            chunk_model,
            num_overlap=overlap,
            progress=progress,
            cancel_check=cancel_check,
        )
        out = out.reshape(cfg.num_stems, cfg.audio_channels, -1)
        for i, name in enumerate(cfg.stems):
            tracks.setdefault(name, []).append(stems_local._back(out[i], cfg.sample_rate, sr, len(mix), mono))
    return {name: np.concatenate(parts, axis=1) for name, parts in tracks.items()}
