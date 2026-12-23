"""Unit tests for SubRoformer (48 kHz native MLX/ONNX + NumPy DSP) and SCNet Base (`scnet-onnx`)."""
from __future__ import annotations

import importlib.util
import json
import struct
import sys
from pathlib import Path

import numpy as np
import pytest

from aftertake_engine import models, stems, stems_local, subroformer
from aftertake_engine.project import ProjectError, read_json
from test_engine import SR, _stem_project
from test_stems_wave_a import _quiet
from test_stems_wave_b import _music, _scnet_cfg, _Spectral


def _write_synthetic_subroformer(path: Path, cfg: subroformer.SubRoformerConfig) -> None:
    """Build a valid tiny FP16/F32 safetensors file matching `SubRoformer`'s exact parameter keys."""
    rng = np.random.default_rng(11)
    tensors: dict[str, np.ndarray] = {}
    dim_sp, dim, hd = cfg.dim_sp, cfg.dim, cfg.dim_head
    ffn_sp = int(dim_sp * 4 * 2 // 3)
    ffn_main = int(dim * 4 * 2 // 3)

    def add(name: str, shape: tuple[int, ...], dtype: str = "F16", scale: float = 0.05) -> None:
        arr = rng.normal(0, scale, shape).astype(np.float16 if dtype == "F16" else np.float32)
        tensors[name] = arr

    w = np.zeros((cfg.n_bands, cfg.bandpass_filter_len), dtype=np.float32)
    w[:, cfg.bandpass_filter_len // 2] = 1.0
    tensors["sb_filter.w"] = w
    tensors["sb_filter.f_center"] = np.linspace(500.0, 12000.0, cfg.n_bands, dtype=np.float32)
    up = np.zeros((cfg.upsample_filter_len,), dtype=np.float32)
    up[cfg.upsample_filter_len // 2] = 1.0
    tensors["sb_filter.up"] = up

    c_rope, s_rope = subroformer._rope_tables_np(64, hd)
    tensors["rope.w"] = np.stack([c_rope, s_rope], axis=-1).astype(np.float16)

    for grp, count in (("pre_blocks", cfg.n_pre_layers), ("post_blocks", cfg.n_post_layers)):
        for i in range(count):
            p = f"{grp}.{i}"
            add(f"{p}.time_block.pwconv.weight", (dim_sp, 1, 7))
            add(f"{p}.time_block.pwconv.bias", (dim_sp,))
            add(f"{p}.time_block.norm.scale", (dim_sp,), scale=1.0)
            add(f"{p}.time_block.proj.weight", (ffn_sp * 2, dim_sp))
            add(f"{p}.time_block.proj.bias", (ffn_sp * 2,))
            add(f"{p}.time_block.grn.gamma", (1, 1, ffn_sp))
            add(f"{p}.time_block.grn.beta", (1, 1, ffn_sp))
            add(f"{p}.time_block.proj_out.weight", (dim_sp, ffn_sp))
            add(f"{p}.time_block.proj_out.bias", (dim_sp,))

            add(f"{p}.freq_block.norm1.scale", (dim_sp,), scale=1.0)
            add(f"{p}.freq_block.norm2.scale", (dim_sp,), scale=1.0)
            add(f"{p}.freq_block.attn.norm_q.scale", (dim_sp,), scale=1.0)
            add(f"{p}.freq_block.attn.norm_k.scale", (dim_sp,), scale=1.0)
            add(f"{p}.freq_block.attn.qkv_linear.weight", (dim_sp * 3, dim_sp))
            add(f"{p}.freq_block.attn.qkv_linear.bias", (dim_sp * 3,))
            add(f"{p}.freq_block.attn.proj.weight", (dim_sp, dim_sp))
            add(f"{p}.freq_block.attn.proj.bias", (dim_sp,))
            for nm in ("gate_proj", "up_proj"):
                add(f"{p}.freq_block.ffn.{nm}.weight", (ffn_sp, dim_sp))
                add(f"{p}.freq_block.ffn.{nm}.bias", (ffn_sp,))
            add(f"{p}.freq_block.ffn.down_proj.weight", (dim_sp, ffn_sp))
            add(f"{p}.freq_block.ffn.down_proj.bias", (dim_sp,))

    add("down.weight", (dim, dim_sp, cfg.patch_t, cfg.patch_f))
    add("down.bias", (dim,))
    add("up.weight", (dim, dim_sp, cfg.patch_t, cfg.patch_f))
    add("up.bias", (dim_sp,))
    for i in range(cfg.n_layers):
        p = f"blocks.{i}"
        for blk in ("time_block", "freq_block"):
            add(f"{p}.{blk}.norm1.scale", (dim,), scale=1.0)
            add(f"{p}.{blk}.norm2.scale", (dim,), scale=1.0)
            add(f"{p}.{blk}.attn.norm_q.scale", (dim,), scale=1.0)
            add(f"{p}.{blk}.attn.norm_k.scale", (dim,), scale=1.0)
            add(f"{p}.{blk}.attn.qkv_linear.weight", (dim * 3, dim))
            add(f"{p}.{blk}.attn.qkv_linear.bias", (dim * 3,))
            add(f"{p}.{blk}.attn.proj.weight", (dim, dim))
            add(f"{p}.{blk}.attn.proj.bias", (dim,))
            for nm in ("gate_proj", "up_proj"):
                add(f"{p}.{blk}.ffn.{nm}.weight", (ffn_main, dim))
                add(f"{p}.{blk}.ffn.{nm}.bias", (ffn_main,))
            add(f"{p}.{blk}.ffn.down_proj.weight", (dim, ffn_main))
            add(f"{p}.{blk}.ffn.down_proj.bias", (dim,))

    add("fusion.norm_dec.scale", (1, dim_sp, 1, 1), scale=1.0)
    add("fusion.norm_enc.scale", (1, dim_sp, 1, 1), scale=1.0)
    add("fusion.proj_in.weight", (dim_sp * 4, dim_sp * 2, 1, 1))
    add("fusion.proj_in.bias", (dim_sp * 4,))
    add("fusion.proj_out.weight", (dim_sp, dim_sp * 2, 1, 1))
    add("fusion.proj_out.bias", (dim_sp,))
    for s in range(cfg.num_stems):
        add(f"stem_mask_heads.{s}.weight", (dim_sp, dim_sp, 1, 1))
        add(f"stem_mask_heads.{s}.bias", (dim_sp,))

    hdr = {}
    offset = 0
    blobs = []
    dt_map = {np.dtype("float16"): "F16", np.dtype("float32"): "F32"}
    for name, arr in tensors.items():
        raw = np.ascontiguousarray(arr).tobytes()
        hdr[name] = {"dtype": dt_map[arr.dtype], "shape": list(arr.shape), "data_offsets": [offset, offset + len(raw)]}
        offset += len(raw)
        blobs.append(raw)
    hb = json.dumps(hdr, separators=(",", ":")).encode("utf-8")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(struct.pack("<Q", len(hb)) + hb + b"".join(blobs))


def test_safetensors_reader_and_dsp_roundtrip(tmp_path):
    cfg = subroformer.SubRoformerConfig(
        chunk_size=2400, n_bands=4, n_fft=8, stft_hop_length=4,
        dim=16, dim_sp=32, dim_head=8, n_layers=1, n_pre_layers=1, n_post_layers=1,
        bandpass_filter_len=480, upsample_filter_len=240, num_overlap=2,
    )
    sf = tmp_path / "tiny.safetensors"
    _write_synthetic_subroformer(sf, cfg)

    data_offset, hdr = subroformer.read_safetensors_header(sf)
    assert data_offset > 8 and "sb_filter.w" in hdr and "pre_blocks.0.time_block.proj.weight" in hdr
    loaded = subroformer.load_safetensors_tensors(sf, {"sb_filter.f_center", "sb_filter.up"})
    assert loaded["sb_filter.f_center"].shape == (cfg.n_bands,) and loaded["sb_filter.up"].dtype == np.float32

    # Impulse-allpass bank sums flatly with identity complex mask = 1 + 0j
    dsp = subroformer.SubbandDSP.from_safetensors(sf, cfg=cfg)
    audio = np.random.default_rng(3).normal(0, 0.1, (cfg.audio_channels, cfg.chunk_size)).astype(np.float32)
    spec, feat = dsp.analysis(audio)
    assert spec.shape == (cfg.audio_channels, cfg.n_bands, cfg.stft_frames, cfg.n_fft)
    assert feat.shape == cfg.feature_shape
    unit_mask = np.zeros((1, cfg.num_stems, cfg.dim_sp, cfg.stft_frames, cfg.n_bands), dtype=np.float32)
    unit_mask[:, :, 0::2, :, :] = 1.0  # real part = 1, imag part = 0 for all stems
    out = dsp.synthesize(spec, unit_mask)
    assert out.shape == (cfg.num_stems * cfg.audio_channels, cfg.chunk_size) and np.isfinite(out).all()


@pytest.mark.skipif(importlib.util.find_spec("onnxruntime") is None, reason="onnxruntime not installed")
def test_subroformer_onnx_builder_and_mlx_parity(tmp_path):
    cfg = subroformer.SubRoformerConfig(
        chunk_size=2400, n_bands=4, n_fft=8, stft_hop_length=4,
        dim=16, dim_sp=32, dim_head=8, n_layers=1, n_pre_layers=1, n_post_layers=1,
        bandpass_filter_len=480, upsample_filter_len=240, num_overlap=2,
    )
    sf = tmp_path / "model.safetensors"
    _write_synthetic_subroformer(sf, cfg)

    dsp = subroformer.SubbandDSP.from_safetensors(sf, cfg=cfg)
    audio = np.random.default_rng(5).normal(0, 0.1, (cfg.audio_channels, cfg.chunk_size)).astype(np.float32)
    spec, feat = dsp.analysis(audio)

    ort_net = subroformer.SubRoformerOnnxNet(sf, cfg=cfg, sha_hint="unit12345678")
    assert ort_net.onnx_path.is_file() and ort_net.onnx_path.stat().st_size < sf.stat().st_size
    m_ort = ort_net.predict_mask(feat)
    assert m_ort.shape == (1, cfg.num_stems, cfg.dim_sp, cfg.stft_frames, cfg.n_bands) and np.isfinite(m_ort).all()
    synth = dsp.synthesize(spec, m_ort)
    assert np.isfinite(synth).all() and np.max(np.abs(synth)) > 0

    if importlib.util.find_spec("mlx") is not None and importlib.util.find_spec("mlx.core") is not None:
        mlx_net = subroformer.SubRoformerMlxNet(sf, cfg=cfg)
        m_mlx = mlx_net.predict_mask(feat)
        rel = float(np.linalg.norm(m_mlx - m_ort) / max(float(np.linalg.norm(m_ort)), 1e-8))
        assert rel < 1e-3, f"MLX vs ONNX parity drifted: rel={rel}"


def test_separate_local_stems_subroformer_48khz_and_consent(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_MODEL_CACHE", str(tmp_path / "cache"))
    monkeypatch.setenv(stems_local.BACKEND_ENV, "onnx")
    monkeypatch.setattr(stems_local, "_require", lambda *a, **k: None)

    weights_path = tmp_path / "weights" / "subroformer.safetensors"
    weights_path.parent.mkdir(parents=True, exist_ok=True)
    weights_path.write_bytes(b"synthetic-subroformer")
    monkeypatch.setattr(models, "resolve_model", lambda mid, **kw: (models.check_commercial_gate(mid, accept_non_commercial_notice=kw.get("accept_non_commercial_notice", False), require_stored_consent=kw.get("require_stored_consent", False)), weights_path)[1])

    share_air_called = []
    monkeypatch.setattr(stems_local, "_share_air", lambda *a, **k: share_air_called.append(True) or True)

    seen_calls = []

    def fake_run_subroformer(mix, sr, path, *, backend, num_overlap, log=None, cancel_check=None, sha_hint=None, ran=None):
        seen_calls.append((sr, path, backend, num_overlap, sha_hint))
        graph = stems_local._Execution({})
        graph.provider = "DmlExecutionProvider"
        ran[stems_local.SUBROFORMER] = graph
        assert sr == 48000
        return {
            "vocals": mix * np.float32(0.4),
            "drums": mix * np.float32(0.25),
            "bass": mix * np.float32(0.2),
            "other": mix * np.float32(0.15),
        }

    monkeypatch.setattr(subroformer, "run_subroformer", fake_run_subroformer)

    assert SR == 48000
    mix = sum(_music(seconds=1.5, sr=SR).values())
    project, _ = _stem_project(tmp_path / "proj", mix, {})

    # Consent gate applies before resolve/download
    with pytest.raises(ProjectError, match="SubRoformer"):
        stems_local.separate_local_stems(project, "4stems", model="subroformer", allow_download=False, log=_quiet)

    data = stems_local.separate_local_stems(
        project, "4stems", model="subroformer", quality="fast", accept_research_weights=True,
        allow_download=False, log=_quiet,
    )
    assert data == read_json(project.root / "stems.json")
    assert len(seen_calls) == 1 and seen_calls[0][2] == "onnx"
    # Native 48 kHz: project is at 48000 Hz so `_share_air` is skipped (`sr > rate` is False)
    assert share_air_called == []
    src = data["source"]
    assert src["model"] == "subroformer" and src["provider"] == "local-onnx"
    assert src["execution_provider"] == "DmlExecutionProvider" and src["cpu_fallback"] is False
    assert src["license_tier"] == "dataset_notice" and src["commercial_safe"] is False
    assert src["sample_locked"] is True and src["residual_rms_db"] < -100


@pytest.mark.parametrize("breaks, provider, fallback", [
    (None, "DmlExecutionProvider", False), ("raise", "CPUExecutionProvider", True), ("nan", "CPUExecutionProvider", True),
    ("start", "CPUExecutionProvider", True),     # onnxruntime opened it on the CPU by itself
    ("slip", "CPUExecutionProvider", True),      # and here went over to it inside a run
])
def test_the_subroformer_runner_records_what_really_ran(tmp_path, monkeypatch, breaks, provider, fallback):
    from aftertake_engine import melody

    class Session:
        def __init__(self, cpu):
            self.on_gpu = not cpu and breaks != "start"

        def get_providers(self):
            return ["DmlExecutionProvider", "CPUExecutionProvider"] if self.on_gpu else ["CPUExecutionProvider"]

        def run(self, names, feed):
            if self.on_gpu and breaks == "raise":
                raise RuntimeError("synthetic accelerator failure")
            value = np.nan if self.on_gpu and breaks == "nan" else 1.0
            if breaks == "slip":
                self.on_gpu = False
            return [np.full((1, 2), value, np.float32)]

    monkeypatch.setattr(melody, "ort_providers", lambda exclude=(): ["DmlExecutionProvider", "CPUExecutionProvider"])
    monkeypatch.setattr(subroformer, "ensure_subroformer_onnx", lambda *a, **k: tmp_path / "graph.onnx")
    monkeypatch.setattr(stems_local, "_open_session", lambda path, cfg, *, cpu=False: Session(cpu))
    ran = {}
    net = subroformer.SubRoformerOnnxNet(tmp_path / "w.safetensors", ran=ran)
    for _ in range(2):
        assert net.predict_mask(np.zeros((1, 2), np.float32)).tolist() == [[1.0, 1.0]]
    assert list(ran) == [stems_local.SUBROFORMER]
    assert stems_local._executed(ran.values()) == {"execution_provider": provider, "cpu_fallback": fallback}


def test_separate_local_stems_scnet_base_single_stage(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_MODEL_CACHE", str(tmp_path / "cache"))
    monkeypatch.setenv(stems_local.BACKEND_ENV, "mlx")  # `scnet` still forces ONNX single-stage cleanly
    monkeypatch.setattr(stems_local, "_require", lambda *a, **k: None)

    weights_path = tmp_path / "weights" / "scnet.int8.onnx"
    weights_path.parent.mkdir(parents=True, exist_ok=True)
    weights_path.write_bytes(b"synthetic-scnet-base")
    monkeypatch.setattr(models, "resolve_model", lambda mid, **kw: (models.check_commercial_gate(mid, accept_non_commercial_notice=kw.get("accept_non_commercial_notice", False)), weights_path)[1])

    cfg = {**models.get_spec("scnet-onnx")["onnx"], **_scnet_cfg()}
    spec_graph = _Spectral(cfg, [0.25, 0.2, 0.15, 0.4])
    monkeypatch.setattr(stems_local, "_open_session", lambda path, c, *, cpu=False: spec_graph)

    mix = sum(_music(seconds=1.5, sr=SR).values())
    project, _ = _stem_project(tmp_path / "proj-scnet", mix, {})

    with pytest.raises(ProjectError, match="SCNet Base"):
        stems_local.separate_local_stems(project, "4stems", model="scnet", allow_download=False, log=_quiet)

    data = stems_local.separate_local_stems(
        project, "4stems", model="scnet", accept_research_weights=True, allow_download=False, log=_quiet,
    )
    src = data["source"]
    assert src["model"] == "scnet" and src["provider"] == "local-onnx"
    assert src["license_tier"] == "dataset_notice" and src["commercial_safe"] is False
    assert src["sample_locked"] is True and src["residual_rms_db"] < -100


def test_model_override_validation_and_onnx_htdemucs_refusal(tmp_path, monkeypatch):
    monkeypatch.setenv(stems_local.BACKEND_ENV, "onnx")
    mix = sum(_music(seconds=1.0, sr=SR).values())
    project, _ = _stem_project(tmp_path / "proj-val", mix, {})

    with pytest.raises(ProjectError, match="4stems"):
        stems_local.separate_local_stems(project, "vocals", model="subroformer", accept_research_weights=True, log=_quiet)
    with pytest.raises(ProjectError, match="HTDemucs"):
        stems_local.separate_local_stems(project, "4stems", model="htdemucs", accept_research_weights=False, log=_quiet)
