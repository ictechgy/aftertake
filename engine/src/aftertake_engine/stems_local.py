"""Separate the project mix with verified local weights and keep its sample clock.

Two runtimes run the same Kim MelBand RoFormer checkpoint: MLX on a Mac with Apple silicon (`[ml-mlx]`, also
HTDemucs 4/6 stems) and ONNX Runtime everywhere else (`[ml-onnx]`, or `[ml-win]` for DirectML on Windows).
`AFTERTAKE_STEM_BACKEND` (`mlx` | `onnx`) picks one by hand.

4 stems on ONNX Runtime are a two-stage hybrid (`_run_hybrid`): Kim takes the vocals (stage 1, 0-50 %), then
SCNet-large (`scnet-large-onnx`, MIT weights trained on MUSDB18-HQ: the research notice applies) splits what is
left at the model's rate, mix - vocals, and only its drums and bass are kept (stage 2, 50-100 %): its own vocal
guess is not used, so the vocal stem is Kim's and the rest folds into `other` as ever. On MLX, 4 stems stay
HTDemucs unless `AFTERTAKE_4STEM_BACKEND=hybrid` asks for the same hybrid there (Kim on MLX, SCNet on ONNX
Runtime). 6 stems are HTDemucs-6s on MLX only. The research notice for SCNet-large is checked before either
model is fetched or run, the cancel check runs between the stages too, and Kim's session is let go before
SCNet's runs. On the CPU a 16 s song at 48 kHz took ~14 s for Kim and ~15 s for SCNet-large, with a peak of
~5 GB (Apple silicon, onnxruntime 1.32, `fast`; 2026-12-14).

Both runtimes go through the same path around the network: the bundled ffmpeg's swr resampler to the model's
44.1 kHz and back, and one overlap-add (`_demix`: the song reflected out at both ends, raised-cosine edges,
chunk progress and a cancel check between chunks). On a project above 44.1 kHz the top band the model never
heard (above 20.5 kHz) is shared out between the parts by their share of the 12-20 kHz band (`_share_air`).
"""
from __future__ import annotations

import importlib
import inspect
import os
import random
import subprocess
import time
from pathlib import Path
from typing import Callable

import numpy as np

from . import _os, models, stems
from .messages import t as tr
from .project import Project, ProjectError, decode, ffmpeg, read_json

KIM = "kim-melband-roformer"
MODES = {
    "vocals": (KIM, stems.VOCAL_SPLIT),
    "4stems": ("htdemucs", stems.FOUR_STEM_SPLIT),
    "6stems": ("htdemucs_6s", stems.SIX_STEM_SPLIT),
}
# 빠르게 / 정밀하게. RoFormer: how many chunks cover each sample in the overlap-add (2: every 4 s of an 8 s
# chunk; 4: every 2 s, about twice the time). Demucs: its random time shifts averaged (1 runs it twice, from a
# fixed seed so the same song splits the same way).
QUALITIES = {"fast": {"num_overlap": 2, "shifts": 0}, "precise": {"num_overlap": 4, "shifts": 1}}
# The resampler both runtimes use, as stems.json `source.resampler` names it: flat to 21 kHz, no delay.
RESAMPLER = "ffmpeg-swr"
SWR = "resampler=swr:filter_size=256:phase_shift=10:cutoff=0.985"
# Every registered separation model runs at 44.1 kHz.
MODEL_RATE = 44100
# Above AIR_HZ (a raised-cosine crossover) a part gets its share of the mix, measured in AIR_REF_HZ.
AIR_HZ = (20500.0, 21500.0)
AIR_REF_HZ = (12000.0, 20000.0)
PROGRESS_SECONDS = 1.0
EXTRA = "로컬 스템 분리(MLX)를 쓰려면 [ml-mlx] 선택 패키지가 필요합니다: uv sync --extra ml-mlx"
ONNX_EXTRA = ("로컬 스템 분리(ONNX)를 쓰려면 [ml-onnx] 선택 패키지가 필요합니다: uv sync --extra ml-onnx "
              "(Windows GPU: uv sync --extra ml-win)")

BACKEND_ENV = "AFTERTAKE_STEM_BACKEND"
BACKENDS = ("mlx", "onnx")
# 4 stems on MLX: HTDemucs (the default), hybrid (Kim+SCNet-large), scnet (SCNet Base ONNX), or subroformer
# (48 kHz native MLX). On ONNX Runtime: hybrid (the default), scnet (SCNet Base), or subroformer.
FOUR_STEM_ENV = "AFTERTAKE_4STEM_BACKEND"
FOUR_STEM_BACKENDS = ("htdemucs", "hybrid", "scnet", "subroformer")
# stems.json source.provider per runtime. source.model stays the checkpoint (KIM) for both: the app's direct
# re-sing split checks it, and model_sha names the exact file that ran.
PROVIDERS = {"mlx": "local-mlx", "onnx": "local-onnx"}
assert frozenset(PROVIDERS.values()) == stems.LOCAL_PROVIDERS
# The registry entry that holds each checkpoint's ONNX export. HTDemucs has none (it runs on MLX only).
ONNX_MODELS = {KIM: "kim-melband-roformer-onnx"}
# The hybrid 4-stem split: Kim's vocals, then SCNet-large's drums and bass from what Kim left.
SCNET = "scnet-large"
SCNET_ONNX = "scnet-large-onnx"
SCNET_BASE = "scnet"
SCNET_BASE_ONNX = "scnet-onnx"
SUBROFORMER = "subroformer"
SUBROFORMER_RATE = 48000
HYBRID = f"{KIM}+{SCNET}"
HYBRID_LICENSE = "MIT (KimberleyJSN #18) / MUSDB18+MoisesDB (#3) + MIT/MUSDB18-HQ (SCNet#35)"
HYBRID_STAGE2 = ("drums", "bass")


def _mlx_importable() -> bool:
    if not _os.apple_silicon():
        return False
    try:
        importlib.import_module("mlx.core")
    except Exception:  # noqa: BLE001 - not installed, or a build that cannot load here
        return False
    return True


def _backend() -> str:
    """`AFTERTAKE_STEM_BACKEND` when set, else MLX where it imports (a Mac with Apple silicon and `[ml-mlx]`),
    else ONNX Runtime."""
    want = os.environ.get(BACKEND_ENV, "").strip().lower()
    if want:
        if want not in BACKENDS:
            raise ProjectError(tr("AFTERTAKE_STEM_BACKEND는 mlx 또는 onnx여야 해요: {value}", value=want))
        return want
    return "mlx" if _mlx_importable() else "onnx"


def _four_stem_backend(backend: str, model: str | None = None) -> str:
    """Resolve the 4-stem backend (`htdemucs`, `hybrid`, `scnet`, `subroformer`).

    Explicit `model` overrides `AFTERTAKE_4STEM_BACKEND`. When unset, defaults to `hybrid` on ONNX Runtime
    and `htdemucs` on Apple Silicon MLX; `AFTERTAKE_4STEM_BACKEND=htdemucs` on ONNX Runtime still maps to
    `hybrid` for backwards compatibility unless `model="htdemucs"` is explicitly requested.
    """
    explicit = (model or "").strip().lower()
    if explicit == "auto":
        explicit = ""
    if explicit:
        if explicit not in FOUR_STEM_BACKENDS:
            raise ProjectError(
                tr("4스템 모델은 subroformer, scnet, hybrid 또는 htdemucs여야 해요: {value}", value=explicit)
            )
        return explicit
    want = os.environ.get(FOUR_STEM_ENV, "").strip().lower()
    if want:
        if want not in FOUR_STEM_BACKENDS:
            raise ProjectError(
                tr(
                    "AFTERTAKE_4STEM_BACKEND는 htdemucs, hybrid, scnet 또는 subroformer여야 해요: {value}",
                    value=want,
                )
            )
        return "hybrid" if backend == "onnx" and want == "htdemucs" else want
    return "hybrid" if backend == "onnx" else "htdemucs"


def _hybrid_four(backend: str) -> bool:
    """Whether 4 stems resolve to the Kim + SCNet-large hybrid for `backend`."""
    return _four_stem_backend(backend) == "hybrid"


def _require(package: str, message: str = EXTRA) -> None:
    try:
        importlib.import_module(package)
    except ImportError as exc:
        raise ProjectError(tr(message)) from exc


class StemsCancelled(ProjectError):
    """The split was cancelled between chunks, before anything was published."""

    def __init__(self) -> None:
        super().__init__(tr("스템 분리를 취소했어요."))


def _check(cancel_check: Callable[[], bool] | None) -> None:
    if cancel_check is not None and cancel_check():
        raise StemsCancelled()


class _Progress:
    """Chunk progress lines ("보컬 분리 중… 42% (21/50)"): the first chunk's, then at most one every
    PROGRESS_SECONDS, and always the last. The app shows the engine's last line as the job's detail. A stage of
    a longer split covers `start` to `start + span` percent (the hybrid's vocals 0-50, its drums and bass
    50-100: `drums` names the second)."""

    def __init__(self, log, total: int, *, clock=time.monotonic, start: int = 0, span: int = 100,
                 drums: bool = False, label: str | None = None) -> None:
        self.log, self.total, self.clock = log, max(1, int(total)), clock
        self.start, self.span, self.drums, self.label = int(start), int(span), drums, label
        self.done, self.last = 0, None

    def step(self) -> None:
        self.done += 1
        if self.log is None:
            return
        now = self.clock()
        if self.done >= self.total or self.last is None or now - self.last >= PROGRESS_SECONDS:
            self.last = now
            done = min(self.done, self.total)
            pct = self.start + self.span * done // self.total
            if self.label:
                self.log(f"{self.label} {pct}% ({done}/{self.total})")
            elif self.drums:
                self.log(tr("드럼·베이스 분리 중… {pct}% ({done}/{total})", pct=pct, done=done, total=self.total))
            else:
                self.log(tr("보컬 분리 중… {pct}% ({done}/{total})", pct=pct, done=done, total=self.total))


def _resample_ffmpeg(audio, sr: int, target: int) -> np.ndarray:
    """Time-major float32 samples (n, channels) at `target`, through the bundled ffmpeg's windowed-sinc
    resampler (`SWR`: 256 taps, cutoff 0.985 of the lower Nyquist). Both runtimes use it: a 48 kHz round trip
    through 44.1 kHz stays flat to 21 kHz. swr keeps time zero where it was, so a round trip does not move the
    signal; the length is set to round(n · target / sr)."""
    x = np.asarray(audio, dtype=np.float32)
    if x.ndim == 1:
        x = x[:, None]
    n_out = int(round(len(x) * target / sr))
    if sr == target or not len(x):
        return np.array(x, dtype=np.float32)
    ch = x.shape[1]
    raw = _os.run(
        [ffmpeg(), "-v", "error", "-f", "f32le", "-ac", str(ch), "-ar", str(sr), "-i", "-",
         "-af", f"aresample={target}:{SWR}",
         "-f", "f32le", "-ac", str(ch), "-ar", str(target), "-"],
        input=np.ascontiguousarray(x).tobytes(), capture_output=True, check=True,
    ).stdout
    y = np.frombuffer(raw, np.float32).reshape(-1, ch)
    if len(y) >= n_out:
        return y[:n_out].copy()
    return np.concatenate([y, np.zeros((n_out - len(y), ch), np.float32)])


# -- ONNX Runtime ------------------------------------------------------------------------------------------
def _stft(x: np.ndarray, n_fft: int, hop: int, window: np.ndarray) -> np.ndarray:
    """torch.stft(center=True, pad_mode="reflect", normalized=False, onesided) of (channels, n): (channels,
    n_fft // 2 + 1, 1 + n // hop) complex."""
    pad = n_fft // 2
    xp = np.pad(x, ((0, 0), (pad, pad)), mode="reflect")
    frames = 1 + (xp.shape[1] - n_fft) // hop
    idx = np.arange(n_fft)[None, :] + hop * np.arange(frames)[:, None]
    return np.fft.rfft(xp[:, idx] * window, axis=-1).transpose(0, 2, 1)


def _istft(spec: np.ndarray, n_fft: int, hop: int, window: np.ndarray, length: int) -> np.ndarray:
    """torch.istft(center=True, length=length) of (channels, bins, frames): (channels, length)."""
    frames = np.fft.irfft(spec.transpose(0, 2, 1), n=n_fft, axis=-1) * window
    count = frames.shape[1]
    total = n_fft + hop * (count - 1)
    y = np.zeros((frames.shape[0], total))
    env = np.zeros(total)
    square = window.astype(np.float64) ** 2
    for t in range(count):
        y[:, t * hop:t * hop + n_fft] += frames[:, t]
        env[t * hop:t * hop + n_fft] += square
    start = n_fft // 2
    y, env = y[:, start:start + length], env[start:start + length]
    if y.shape[1] < length:
        y = np.pad(y, ((0, 0), (0, length - y.shape[1])))
        env = np.pad(env, (0, length - len(env)))
    return y / np.where(env > 1e-11, env, 1.0)


def _chunks(n0: int, chunk: int, num_overlap: int) -> int:
    """How many chunks `_demix` runs over n0 samples (at the model's rate)."""
    step = max(1, chunk // num_overlap)
    border = chunk - step
    n = n0 + 2 * border if border > 0 and n0 > 2 * border else n0
    return len(range(0, n, step))


def _demix(audio: np.ndarray, cfg: dict, model, *, num_overlap: int | None = None, log=None,
           progress: _Progress | None = None, cancel_check: Callable[[], bool] | None = None) -> np.ndarray:
    """Overlap-add the model over (channels, n) at the model's rate, as Music-Source-Separation-Training's
    demix() runs this checkpoint: chunks of `chunk_size` every chunk_size / num_overlap (the registry's, or the
    quality's `num_overlap`), the song reflected out by the overlap so its ends get a full context. Each chunk
    rises and falls over min(step, chunk / 2) with a raised cosine (none at the song's two ends), so
    neighbouring chunks hand over without the corner a linear fade leaves; the sum is divided by the weights,
    so a model that changes nothing gives the input back. `model` maps one (channels, chunk_size) chunk to the
    same shape, or to rows of its own (a multi-stem graph: each stem's channels, stem by stem), which come back
    as rows. `cancel_check` is asked before every chunk; progress goes to `progress` (or a new one on `log`)."""
    chunk = int(cfg["chunk_size"])
    overlap = int(num_overlap or cfg["num_overlap"])
    step = max(1, chunk // overlap)
    fade = max(1, min(step, chunk // 2))
    border = chunk - step
    n0 = audio.shape[1]
    padded = border > 0 and n0 > 2 * border
    x = np.pad(audio, ((0, 0), (border, border)), mode="reflect") if padded else audio
    n = x.shape[1]
    # half a sample in, so no weight is exactly zero and every sample has a chunk that counts
    ramp = 0.5 * (1.0 - np.cos(np.pi * (np.arange(fade) + 0.5) / fade))
    window = np.ones(chunk)
    window[:fade] = ramp
    window[-fade:] = np.minimum(window[-fade:], ramp[::-1])
    result: np.ndarray | None = None
    counter = np.zeros(n)
    starts = range(0, n, step)
    if progress is None and log is not None:
        progress = _Progress(log, len(starts))
    for start in starts:
        _check(cancel_check)
        part = x[:, start:start + chunk]
        seg = part.shape[1]
        if seg < chunk:
            part = np.pad(part, ((0, 0), (0, chunk - seg)), mode="reflect" if seg > chunk // 2 else "constant")
        y = np.asarray(model(np.ascontiguousarray(part, dtype=np.float32)), dtype=np.float64)
        if result is None:
            result = np.zeros((y.shape[0], n))
        w = window.copy()
        if start == 0:
            w[:fade] = 1.0
        if start + step >= n:
            w[-fade:] = 1.0
        result[:, start:start + seg] += y[:, :seg] * w[:seg]
        counter[start:start + seg] += w[:seg]
        if progress is not None:
            progress.step()
    _check(cancel_check)
    if result is None:           # no samples: no chunk ran
        result = np.zeros(x.shape)
    out = np.nan_to_num(result / np.where(counter > 0, counter, np.nan), nan=0.0)
    return out[:, border:border + n0] if padded else out


def _open_session(path: Path, cfg: dict, *, cpu: bool = False):
    """The shared onnxruntime session (melody.open_ort_session: DirectML, then Core ML, then the CPU), less the
    accelerators the registry's config says this graph fails on; `cpu` for the CPU alone. Lean: no memory arena
    or memory-pattern plan, so a long split's memory stays at one chunk's."""
    from .melody import ORT_PROVIDERS, open_ort_session

    exclude = ORT_PROVIDERS[:-1] if cpu else tuple(cfg.get("ort_exclude", ()))
    return open_ort_session(path, exclude=exclude, lean=True)


def _on_cpu(session) -> bool:
    from .melody import CPU_PROVIDER, session_provider

    return session_provider(session) == CPU_PROVIDER


class _Execution:
    """What one ONNX graph really ran on, for stems.json: `provider` as of its last run, and `cpu_fallback` once
    the CPU did work an accelerator was asked for (it did not start, refused the graph, failed or gave NaN on a
    chunk). It keeps no session, so a stage's memory can go while its record stays."""

    def __init__(self, cfg: dict) -> None:
        from .melody import CPU_PROVIDER, ort_providers

        self.accelerated = ort_providers(tuple(cfg.get("ort_exclude", ())))[0] != CPU_PROVIDER
        self.provider: str | None = None
        self.cpu_fallback = False

    def saw(self, session) -> None:
        from .melody import CPU_PROVIDER, session_provider

        self.provider = session_provider(session)
        if self.provider != CPU_PROVIDER:
            self.accelerated = True
        elif self.accelerated:
            self.cpu_fallback = True

    def watch(self, session, run):
        """`run`, with the session looked at when it opens and after every chunk."""
        self.saw(session)

        def watched(part):
            out = run(part)
            self.saw(session)
            return out

        return watched


def _executed(ran) -> dict:
    """stems.json's `execution_provider` and `cpu_fallback` for these _Executions: the CPU as soon as one graph
    ended there, so an accelerator is named only when it ran everything. None: no ONNX graph ran (MLX)."""
    from .melody import CPU_PROVIDER

    providers = [graph.provider for graph in ran]
    return {"execution_provider": CPU_PROVIDER if CPU_PROVIDER in providers else next(iter(providers), None),
            "cpu_fallback": any(graph.cpu_fallback for graph in ran)}


def _stem_names(cfg: dict) -> list[str]:
    """The stems a graph gives, in its order (a vocal model: one, `vocals`)."""
    return [str(name) for name in cfg.get("stems") or ("vocals",)]


def _frames(cfg: dict) -> int:
    """STFT frames per chunk: the config's `frames` (a chunk zero-padded at its end to them, as SCNet.forward
    pads it), else what a centred STFT of one chunk gives."""
    return int(cfg.get("frames") or int(cfg["chunk_size"]) // int(cfg["hop_length"]) + 1)


def _check_graph(session, cfg: dict) -> None:
    """The graph must take and give what the registry's config says, or its output is no stem: one chunk in
    (its spectrogram, channels as re and im, or its waveform) and every stem of `stems` out."""
    chunk, hop, n_fft = int(cfg["chunk_size"]), int(cfg["hop_length"]), int(cfg["n_fft"])
    ch, count = int(cfg["channels"]), len(_stem_names(cfg))
    problems = []
    if cfg.get("stft") == "outside":
        frames = _frames(cfg)
        want = [1, 2 * ch, n_fft // 2 + 1, frames]
        want_out = [1, count * 2 * ch, n_fft // 2 + 1, frames]
        if hop * (frames - 1) < chunk:
            problems.append(f"frames {frames} < a chunk of {chunk}")
    else:
        want = [1, ch, chunk]
        want_out = [1, count, ch, chunk]
    ins, outs = session.get_inputs(), session.get_outputs()
    if [i.name for i in ins] != [cfg["input"]]:
        problems.append(f"inputs {[i.name for i in ins]}")
    if not outs or outs[0].name != cfg["output"]:
        problems.append(f"outputs {[o.name for o in outs]}")
    if ins:
        shape = list(getattr(ins[0], "shape", None) or [])
        if len(shape) != len(want) or any(isinstance(d, int) and d != w for d, w in zip(shape, want)):
            problems.append(f"{ins[0].name} {shape} != {want}")
    if outs:
        # A stem may carry a stems axis of 1 ([1, 1, 2, n]); a known shape must still hold every stem's chunk.
        shape = list(getattr(outs[0], "shape", None) or [])
        if shape and all(isinstance(d, int) for d in shape) and int(np.prod(shape)) != int(np.prod(want_out)):
            problems.append(f"{outs[0].name} {shape} != {want_out}")
    if problems:
        raise ProjectError(tr("ONNX 스템 분리 모델의 입출력이 설정과 맞지 않아요: {detail}", detail="; ".join(problems)))


def _stft_window(cfg: dict) -> np.ndarray:
    """The model's analysis window in an n_fft frame: torch.hann_window(win_length), periodic and centred as
    torch pads a shorter one (the default), or `window: ones` (torch.stft's window=None: rectangular)."""
    n_fft = int(cfg["n_fft"])
    win = int(cfg.get("win_length", n_fft))
    window = np.zeros(n_fft)
    left = (n_fft - win) // 2
    if cfg.get("window") == "ones":
        window[left:left + win] = 1.0
    else:
        window[left:left + win] = 0.5 - 0.5 * np.cos(2 * np.pi * np.arange(win) / win)
    return window


def _chunk_model(session, cfg: dict):
    """One chunk (channels, chunk_size) through the graph: every stem's channels, stem by stem, as rows
    (stems × channels, chunk_size). With `stft: outside` the graph maps a complex spectrogram (channels as re
    and im: L re, L im, R re, R im) to each stem's (stem, channel, re/im) and the STFT pair runs here: the chunk
    zero-padded at its end to `frames`, the config's window, scaled by 1/sqrt(n_fft) when `normalized` (and the
    stems scaled back). Otherwise it maps the waveform to each stem's waveform."""
    chunk, ch, count = int(cfg["chunk_size"]), int(cfg["channels"]), len(_stem_names(cfg))
    if cfg.get("stft") != "outside":
        def run_wave(part):
            out = session.run([cfg["output"]], {cfg["input"]: part[None].astype(np.float32)})[0]
            return np.asarray(out, dtype=np.float32).reshape(count * ch, chunk)
        return run_wave
    n_fft, hop = int(cfg["n_fft"]), int(cfg["hop_length"])
    window = _stft_window(cfg)
    pad = hop * (_frames(cfg) - 1) - chunk
    scale = 1.0 / np.sqrt(n_fft) if cfg.get("normalized") else 1.0

    def run_spec(part):
        x = part.astype(np.float64)
        if pad > 0:
            x = np.pad(x, ((0, 0), (0, pad)))
        spec = _stft(x, n_fft, hop, window) * scale
        bins, frames = spec.shape[1:]
        feed = np.stack([spec.real, spec.imag], axis=1).reshape(1, 2 * ch, bins, frames).astype(np.float32)
        out = np.asarray(session.run([cfg["output"]], {cfg["input"]: feed})[0], dtype=np.float64)
        out = out.reshape(count * ch, 2, bins, frames)
        return _istft((out[:, 0] + 1j * out[:, 1]) / scale, n_fft, hop, window, chunk)
    return run_spec


def _pairs(channels: int, ch: int = 2) -> range:
    return range(0, channels, ch)


class _OnnxNet:
    """A registry ONNX export, run a chunk at a time: the shared session (an accelerator first, less what the
    config excludes), its graph checked against the config, and the CPU going on from the chunk where an
    accelerator failed (an error, or NaN), the chunks already summed kept. `ran` gets the graph's _Execution
    under its model id."""

    def __init__(self, path: Path, model_id: str, *, log=None, ran: dict | None = None) -> None:
        self.path, self.model_id, self.log = path, model_id, log
        self.cfg = models.get_spec(model_id)["onnx"]
        session = _open_session(path, self.cfg)
        _check_graph(session, self.cfg)
        self.ran = _Execution(self.cfg)
        if ran is not None:
            ran[model_id] = self.ran
        self.run, self.cpu = self.ran.watch(session, _chunk_model(session, self.cfg)), _on_cpu(session)
        self.stems = _stem_names(self.cfg)
        self.rate, self.channels = int(self.cfg["sample_rate"]), int(self.cfg["channels"])

    def __call__(self, part: np.ndarray) -> np.ndarray:
        if not self.cpu:
            try:
                out = self.run(part)
                if np.isfinite(out).all():
                    return out
                why = "NaN/Inf"
            except Exception as exc:  # noqa: BLE001 - any runtime failure of the accelerator
                why = exc
            if self.log is not None:
                self.log(f"GPU 실행이 실패해 CPU로 이어서 분리합니다: {why}")
            session = _open_session(self.path, self.cfg, cpu=True)
            self.run, self.cpu = self.ran.watch(session, _chunk_model(session, self.cfg)), True
        return self.run(part)

    def chunks(self, n_rate: int, num_overlap: int | None) -> int:
        return _chunks(n_rate, int(self.cfg["chunk_size"]), int(num_overlap or self.cfg["num_overlap"]))

    def separate(self, audio: np.ndarray, *, num_overlap: int | None = None, progress: _Progress | None = None,
                 cancel_check: Callable[[], bool] | None = None) -> dict[str, np.ndarray]:
        """(channels, n) at the model's rate to {stem: (channels, n)}. With `standardize` the input goes in over
        its mono mean and deviation, as Music-Source-Separation-Training's normalize does, and the stems come
        back scaled by the deviation (the mean to no stem)."""
        x, scale = np.asarray(audio, dtype=np.float64), 1.0
        if self.cfg.get("standardize"):
            mono = x.mean(axis=0)
            mean, std = float(mono.mean()), float(mono.std())
            if std > 1e-8:
                x, scale = (x - mean) / std, std
        out = _demix(x, self.cfg, self, num_overlap=num_overlap, progress=progress, cancel_check=cancel_check)
        out = out.reshape(len(self.stems), x.shape[0], -1) * scale
        return {name: out[i] for i, name in enumerate(self.stems)}


def _back(track: np.ndarray, rate: int, sr: int, n: int, mono: bool) -> np.ndarray:
    """One stem of a pair, (channels, n) at the model's rate, on the mix's clock: (n, 1 or 2)."""
    back = _resample_ffmpeg(np.asarray(track, dtype=np.float32).T, rate, sr)
    if len(back) != n:
        back = stems.shift(back, 0, n)
    return back.mean(axis=1, keepdims=True) if mono else back


def _run_onnx(mix: np.ndarray, sr: int, model_path: Path, model_id: str, *, log=None, num_overlap: int | None = None,
              cancel_check: Callable[[], bool] | None = None, ran: dict | None = None) -> dict[str, np.ndarray]:
    """The registry's ONNX export over the whole mix, every stem it gives, back on the mix's sample clock. Each
    channel pair runs as stereo (a lone channel is duplicated in and averaged out), at the model's rate. `ran`:
    see _OnnxNet."""
    net = _OnnxNet(model_path, model_id, log=log, ran=ran)
    overlap = int(num_overlap or net.cfg["num_overlap"])
    pairs = _pairs(mix.shape[1], net.channels)
    n_rate = int(round(len(mix) * net.rate / sr))
    label = tr("4스템 분리 중…") if len(net.stems) > 1 else None
    progress = _Progress(log, len(pairs) * net.chunks(n_rate, overlap), label=label) if log else None
    tracks: dict[str, list[np.ndarray]] = {}
    for start in pairs:
        pair = mix[:, start:start + net.channels]
        mono = pair.shape[1] == 1
        stereo = np.repeat(pair, net.channels, axis=1) if mono else pair
        audio = _resample_ffmpeg(stereo, sr, net.rate)
        split = net.separate(np.ascontiguousarray(audio.T), num_overlap=overlap, progress=progress,
                             cancel_check=cancel_check)
        for name, track in split.items():
            tracks.setdefault(name, []).append(_back(track, net.rate, sr, len(mix), mono))
    return {name: np.concatenate(parts, axis=1) for name, parts in tracks.items()}


def _run_hybrid(mix: np.ndarray, sr: int, open_vocal, scnet: _OnnxNet, *, log=None, num_overlap: int | None = None,
                cancel_check: Callable[[], bool] | None = None) -> dict[str, np.ndarray]:
    """The hybrid 4-stem split over the whole mix, back on its sample clock: vocals, drums and bass (the caller
    folds the rest into `other`). `open_vocal()` gives Kim at the model's rate, `(cfg, chunk model)` (its ONNX
    export or its MLX weights); it is let go before stage 2, so the two models never hold their memory at once.
    Stage 1 (progress 0-50 %): Kim's vocals from each channel pair at 44.1 kHz. Stage 2 (50-100 %): SCNet-large
    on what Kim left, mix - vocals at the same rate (no round trip between the stages); of its four stems only
    drums and bass are kept: its vocal guess would bring back the bleed Kim took out."""
    vocal_cfg, vocal_model = open_vocal()
    if int(scnet.rate) != MODEL_RATE:
        raise ProjectError(tr("ONNX 스템 분리 모델의 입출력이 설정과 맞지 않아요: {detail}",
                              detail=f"sample_rate {scnet.rate} != {MODEL_RATE}"))
    overlap = int(num_overlap or vocal_cfg["num_overlap"])
    pairs = _pairs(mix.shape[1])
    n_rate = int(round(len(mix) * MODEL_RATE / sr))
    first = _Progress(log, len(pairs) * _chunks(n_rate, int(vocal_cfg["chunk_size"]), overlap), span=50) \
        if log else None
    staged = []
    for start in pairs:
        pair = mix[:, start:start + 2]
        mono = pair.shape[1] == 1
        stereo = np.repeat(pair, 2, axis=1) if mono else pair
        audio = np.ascontiguousarray(_resample_ffmpeg(stereo, sr, MODEL_RATE).T, dtype=np.float64)
        vocals = _demix(audio, vocal_cfg, vocal_model, num_overlap=overlap, progress=first,
                        cancel_check=cancel_check)
        staged.append((audio, vocals, mono))
    del vocal_model
    _check(cancel_check)
    second = _Progress(log, len(pairs) * scnet.chunks(n_rate, overlap), start=50, span=50, drums=True) \
        if log else None
    tracks: dict[str, list[np.ndarray]] = {}
    for audio, vocals, mono in staged:
        split = scnet.separate(audio - vocals, num_overlap=overlap, progress=second, cancel_check=cancel_check)
        for name, track in (("vocals", vocals), *((part, split[part]) for part in HYBRID_STAGE2)):
            tracks.setdefault(name, []).append(_back(track, MODEL_RATE, sr, len(mix), mono))
    _check(cancel_check)
    return {name: np.concatenate(parts, axis=1) for name, parts in tracks.items()}


# -- MLX ---------------------------------------------------------------------------------------------------
def _resample(audio, sr: int, target: int) -> np.ndarray:
    """Channels-first (channels, n) through `_resample_ffmpeg`: the MLX path resamples as the ONNX one does
    (mlx_audio_io's resampler rolled off from 18.5 kHz)."""
    x = np.asarray(audio, dtype=np.float32)
    return np.ascontiguousarray(_resample_ffmpeg(x.T, sr, target).T)


def _load_kim(path: Path, num_overlap: int | None = None):
    import mlx.core as mx
    from mlx.nn import Identity
    from mlx.utils import tree_flatten
    from mlx_audio_separator.separator.models.roformer.loader import convert_torch_to_mlx_weights
    from mlx_audio_separator.separator.models.roformer.mel_band_roformer import MelBandRoformerMLX

    config = read_json(path.with_name("config.json"))
    if not config or config.get("checkpoint_family") != "kim_vocal_2":
        raise ProjectError(tr("Kim MelBand RoFormer 모델 설정 파일(config.json)이 필요해요."))
    rate = config["sample_rate"]
    chunk = config["chunk_size"] / rate
    overlap = int(num_overlap or config["num_overlap"])
    model = MelBandRoformerMLX(
        config["dim"], depth=config["depth"], stereo=True, num_stems=1,
        time_transformer_depth=1, freq_transformer_depth=1,
        num_bands=config["num_bands"], heads=config["heads"], dim_head=config["dim_head"],
        mlp_expansion_factor=config["mlp_expansion_factor"], mask_estimator_depth=config["mask_estimator_depth"] + 1,
        sample_rate=rate, stft_n_fft=config["n_fft"], stft_hop_length=config["hop_length"],
        stft_win_length=config["win_length"], chunk_seconds=chunk,
        overlap_seconds=chunk * (1 - 1 / overlap), match_input_audio_length=True,
    )
    model.final_norm = Identity()
    weights = mx.load(str(path))
    # The published MLX weights store separate Q, K and V; mlx-audio-separator packs them in one projection.
    for name in list(weights):
        if name.endswith(".to_q.weight"):
            prefix = name.removesuffix("to_q.weight")
            weights[prefix + "to_qkv.weight"] = mx.concatenate(
                [weights.pop(prefix + f"to_{axis}.weight") for axis in "qkv"], axis=0,
            )
    # This name mapper also accepts MLX arrays. Cast BF16 before its NumPy conversion.
    mapped = convert_torch_to_mlx_weights({k: v.astype(mx.float32) for k, v in weights.items()})
    params = dict(tree_flatten(model.parameters()))
    buffers = {"freq_indices", "num_freqs_per_band", "num_bands_per_freq"}
    if mapped.keys() != params.keys() - buffers or any(v.shape != params[k].shape for k, v in mapped.items()):
        raise ProjectError(tr("Kim MelBand RoFormer의 가중치가 모델 설정과 맞지 않아요."))
    model.load_weights(list(mapped.items()), strict=False)
    model.eval()
    return model


def _kim_mlx(path: Path, num_overlap: int):
    """Kim on MLX as `_demix` runs it: (its config: chunk at its rate and the overlap, a chunk model)."""
    import mlx.core as mx

    model = _load_kim(path, num_overlap)
    rate = int(model.sample_rate)
    if rate != MODEL_RATE:
        raise ProjectError(tr("Kim MelBand RoFormer의 가중치가 모델 설정과 맞지 않아요."))
    cfg = {"chunk_size": int(round(model.chunk_seconds * rate)), "num_overlap": int(num_overlap)}

    def chunk_model(part):
        return np.asarray(model(mx.array(part)[None])[0].astype(mx.float32))

    return cfg, chunk_model


def _load_demucs(path: Path, model_id: str):
    from demucs_mlx.mlx_convert import load_mlx_model_from_safetensors

    # Load only the registry artifact, even when Demucs has a separate global cache.
    if path.name != f"{model_id}.safetensors":
        raise ProjectError(tr("Demucs 모델 파일 이름이 맞지 않아요: {name}", name=path.name))
    model = load_mlx_model_from_safetensors(model_id, cache_dir=str(path.parent))
    model.eval()
    return model


def _demucs_leaf_batches(sub_model, length: int) -> int:
    """Count batches `demucs_mlx.apply_mlx.apply_model` executes for one leaf model call with shifts=0."""
    try:
        from demucs_mlx.defaults import DEFAULT_BATCH_SIZE
        from demucs_mlx.mlx_htdemucs import HTDemucsMLX

        is_htdemucs = isinstance(sub_model, HTDemucsMLX)
    except Exception:
        DEFAULT_BATCH_SIZE = "auto"
        is_htdemucs = True

    sr = float(getattr(sub_model, "samplerate", MODEL_RATE))
    segment = float(getattr(sub_model, "segment", 7.8))
    segment_length = max(1, int(sr * segment))
    stride = max(1, int((1 - 0.25) * segment_length))
    offsets = list(range(0, max(1, int(length)), stride))

    if DEFAULT_BATCH_SIZE is None or str(DEFAULT_BATCH_SIZE).lower() == "auto":
        try:
            from demucs_mlx.hardware import fit_batch_size, optimal_batch_size

            effective_batch_size = max(1, int(fit_batch_size(len(offsets), optimal_batch_size())))
        except Exception:
            effective_batch_size = max(1, min(len(offsets), 8))
    else:
        effective_batch_size = max(1, int(DEFAULT_BATCH_SIZE))

    def padded_length(chunk_len: int) -> int:
        if is_htdemucs:
            return segment_length
        valid_length = getattr(sub_model, "valid_length", None)
        if callable(valid_length):
            try:
                return int(valid_length(chunk_len))
            except Exception:
                return chunk_len
        return chunk_len

    batch_count = 0
    current_count = 0
    current_len: int | None = None
    for offset in offsets:
        this_chunk_len = min(segment_length, max(1, int(length)) - offset)
        this_padded = padded_length(this_chunk_len)
        if current_count and (this_padded != current_len or current_count >= effective_batch_size):
            batch_count += 1
            current_count = 0
        current_count += 1
        current_len = this_padded
    if current_count:
        batch_count += 1
    return max(1, batch_count)


def _demucs_tick_schedule(model, pair_lengths: list[int], shifts: int) -> tuple[int, list[list[bool]], list[int]]:
    """Simulate `demucs_mlx.apply_mlx.apply_model`'s `_check_cancel` ticks for each channel pair.

    Returns `(total_batches, ticks_by_pair, pair_end_batches)` where each `True` entry in `ticks_by_pair[p]`
    means the previous GPU batch completed right before that tick fires.
    """
    sub_models = list(getattr(model, "models", None) or [model])
    is_bag = hasattr(model, "models") and bool(getattr(model, "models", None))
    n_shifts = max(0, int(shifts))

    total_batches = 0
    ticks_by_pair: list[list[bool]] = []
    pair_end_batches: list[int] = []

    for length in pair_lengths:
        # Each top-level apply_model(..., seed=0) call starts from a fresh Random(0).
        rng = random.Random(0) if n_shifts else None
        ticks: list[bool] = [False]  # top-level apply_model header tick
        prev_completed = False

        def visit(sub, seg_len: int, rem_shifts: int) -> None:
            nonlocal prev_completed, total_batches
            ticks.append(prev_completed)
            prev_completed = False
            if rem_shifts > 0:
                max_shift = int(0.5 * float(getattr(sub, "samplerate", MODEL_RATE)))
                for _ in range(rem_shifts):
                    offset = rng.randint(0, max_shift) if rng is not None else 0
                    shifted_len = max(1, seg_len + max_shift - offset)
                    visit(sub, shifted_len, 0)
                return
            batches = _demucs_leaf_batches(sub, seg_len)
            for _ in range(batches):
                ticks.append(prev_completed)
                prev_completed = True
            total_batches += batches

        if is_bag:
            for sub in sub_models:
                visit(sub, int(length), n_shifts)
        else:
            visit(model, int(length), n_shifts)
            # Without BagOfModelsMLX, `visit(model, ...)` emitted the top-level header tick again; drop one leading False.
            if ticks:
                ticks.pop(0)

        ticks_by_pair.append(ticks)
        pair_end_batches.append(total_batches)

    return max(1, total_batches), ticks_by_pair, pair_end_batches


class _DemucsProgress:
    """Throttled batch-level progress reporter driven by `demucs_mlx.apply_mlx.apply_model`'s cancel hook."""

    def __init__(self, log, label: str, total: int, ticks_by_pair: list[list[bool]], pair_end_batches: list[int],
                 *, clock=time.monotonic) -> None:
        self.log = log
        self.label = label
        self.total = max(1, int(total))
        self.ticks_by_pair = ticks_by_pair
        self.pair_end_batches = pair_end_batches
        self.clock = clock
        self.done = 0
        self.last: float | None = None
        self.pair_idx = 0
        self.cursor = 0

    def _emit(self, *, force: bool = False) -> None:
        if self.log is None:
            return
        now = self.clock()
        if force or self.done >= self.total or self.last is None or now - self.last >= PROGRESS_SECONDS:
            self.last = now
            done = min(self.done, self.total)
            pct = 100 * done // self.total
            self.log(f"{self.label} {pct}% ({done}/{self.total})")

    def start_pair(self, pair_idx: int) -> None:
        self.pair_idx = pair_idx
        self.cursor = 0
        if pair_idx == 0:
            self._emit(force=True)

    def tick(self) -> None:
        if self.pair_idx >= len(self.ticks_by_pair):
            return
        sched = self.ticks_by_pair[self.pair_idx]
        if self.cursor >= len(sched):
            return
        completed = sched[self.cursor]
        self.cursor += 1
        if completed and self.done < self.pair_end_batches[self.pair_idx]:
            self.done = min(self.done + 1, self.total - 1)
            self._emit()

    def finish_pair(self, pair_idx: int) -> None:
        if pair_idx < len(self.pair_end_batches):
            self.done = max(self.done, self.pair_end_batches[pair_idx])
        self._emit(force=(self.done >= self.total))


def _demucs_options(apply_model, shifts: int, cancel_check: Callable[[], bool] | None,
                    on_tick: Callable[[], None] | None = None) -> dict:
    """Keyword arguments for demucs_mlx's apply_model: the quality's shifts (from a fixed seed, so a song
    splits the same way twice) and the cancel/progress check between its batches, where this build takes them."""
    params = inspect.signature(apply_model).parameters
    options: dict = {"shifts": int(shifts)}
    if shifts and "seed" in params:
        options["seed"] = 0
    if (cancel_check is not None or on_tick is not None) and "_check_cancel" in params:
        def _hook() -> None:
            _check(cancel_check)
            if on_tick is not None:
                on_tick()
        options["_check_cancel"] = _hook
    return options


def _run_mlx(mix: np.ndarray, sr: int, model_path: Path, model_id: str, *, log=None, quality: str = "fast",
             cancel_check: Callable[[], bool] | None = None) -> dict[str, np.ndarray]:
    """The MLX models over the whole mix, back on its sample clock. Kim runs one chunk at a time through
    `_demix` (as the ONNX export does); Demucs splits the song itself (its own overlap and shifts)."""
    import mlx.core as mx

    options = QUALITIES[quality]
    pairs = _pairs(mix.shape[1])
    if model_id == KIM:
        overlap = int(options["num_overlap"])
        cfg, chunk_model = _kim_mlx(model_path, overlap)
        rate = MODEL_RATE
        n_rate = int(round(len(mix) * rate / sr))
        progress = _Progress(log, len(pairs) * _chunks(n_rate, cfg["chunk_size"], overlap)) if log else None

        def separate(audio):
            return {"vocals": _demix(audio, cfg, chunk_model, num_overlap=overlap, progress=progress,
                                     cancel_check=cancel_check)}
    else:
        from demucs_mlx.apply_mlx import apply_model

        model = _load_demucs(model_path, model_id)
        rate = int(model.samplerate)
        n_rate = max(1, int(round(len(mix) * rate / sr)))
        label = tr("6스템 분리 중…") if len(getattr(model, "sources", ())) >= 6 else tr("4스템 분리 중…")
        demucs_progress: _DemucsProgress | None = None
        if log is not None:
            total_batches, ticks_by_pair, pair_end_batches = _demucs_tick_schedule(
                model, [n_rate] * len(pairs), options["shifts"],
            )
            demucs_progress = _DemucsProgress(log, label, total_batches, ticks_by_pair, pair_end_batches)
        kwargs = _demucs_options(
            apply_model, options["shifts"], cancel_check,
            on_tick=(demucs_progress.tick if demucs_progress is not None else None),
        )
        done = {"pairs": 0}

        def separate(audio):
            _check(cancel_check)
            idx = done["pairs"]
            if demucs_progress is not None:
                demucs_progress.start_pair(idx)
            separated = apply_model(model, mx.array(audio)[None], **kwargs)[0]
            done["pairs"] += 1
            if demucs_progress is not None:
                demucs_progress.finish_pair(idx)
            return {name: np.asarray(track.astype(mx.float32))
                    for name, track in zip(model.sources, separated, strict=True)}

    # The models take stereo. Process each channel pair, duplicating a lone channel at the input.
    parts: dict[str, list[np.ndarray]] = {}
    for start in pairs:
        pair = mix[:, start:start + 2].T
        mono = len(pair) == 1
        stereo = np.repeat(pair, 2, axis=0) if mono else pair
        audio = _resample(stereo, sr, rate)
        for part, track in separate(audio).items():
            samples = _resample(track, rate, sr).T
            if len(samples) != len(mix):
                samples = stems.shift(samples, 0, len(mix))
            parts.setdefault(part, []).append(samples.mean(axis=1, keepdims=True) if mono else samples)
    _check(cancel_check)
    return {part: np.concatenate(tracks, axis=1) for part, tracks in parts.items()}


def _fit(samples, mix: np.ndarray) -> np.ndarray:
    x = np.asarray(samples, dtype=np.float32)
    if not np.isfinite(x).all():
        raise ProjectError(tr("로컬 스템에 NaN 또는 Inf 샘플이 있어요."))
    ch = mix.shape[1]
    if x.ndim == 1:
        x = x[:, None]
    if x.ndim != 2:
        raise ProjectError(tr("로컬 스템의 채널 형식이 올바르지 않아요."))
    if x.shape[1] == 1 and ch > 1:
        x = np.repeat(x, ch, axis=1)
    elif ch == 1 and x.shape[1] == 2:
        x = x.mean(axis=1, keepdims=True)
    if x.shape[1] != ch:
        raise ProjectError(tr("로컬 스템의 채널 수가 원곡과 달라요."))
    return x if len(x) == len(mix) else stems.shift(x, 0, len(mix))


def _measure_part_lag(mix: np.ndarray, track: np.ndarray, sr: int, band) -> dict:
    """Measure lag on band-limited mid, verifying per-channel alignment when Mid cancels out."""
    m_lag = stems.global_lag(mix, track, sr, band=band, max_lag=0.02)
    if m_lag["locked"] or mix.shape[1] != 2:
        return m_lag
    db_l = stems.db(track[:, 0:1])
    db_r = stems.db(track[:, 1:2])
    if db_l <= -100 and db_r <= -100:
        return m_lag
    m_l = stems.global_lag(mix[:, 0:1], track[:, 0:1], sr, band=band, max_lag=0.02)
    m_r = stems.global_lag(mix[:, 1:2], track[:, 1:2], sr, band=band, max_lag=0.02)
    if abs(db_l - db_r) <= 20.0 and db_l > -100 and db_r > -100:
        if (m_l["locked"] and m_r["locked"] and not m_l["flip"] and not m_r["flip"]
                and abs(int(m_l["lag"]) - int(m_r["lag"])) <= 1):
            lag = int(round(0.5 * (int(m_l["lag"]) + int(m_r["lag"]))))
            return {**m_lag, "lag": lag, "locked": True, "flip": False}
        return m_lag
    dominant = m_l if db_l > db_r else m_r
    if dominant["locked"] and not dominant["flip"]:
        return {**m_lag, "lag": int(dominant["lag"]), "locked": True, "flip": False}
    return m_lag


# -- the top band above the model's ------------------------------------------------------------------------
def _air_mask(size: int, sr: int) -> np.ndarray:
    """Gain per rfft bin: 0 below AIR_HZ[0], 1 above AIR_HZ[1], a raised cosine between."""
    f = np.fft.rfftfreq(size, 1 / sr)
    lo, hi = AIR_HZ
    return 0.5 - 0.5 * np.cos(np.pi * np.clip((f - lo) / (hi - lo), 0.0, 1.0))


def _air(x: np.ndarray, sr: int) -> np.ndarray:
    """The band above AIR_HZ of time-major `x`, zero-phase, in float64 (padded like stems._bandpass)."""
    x = np.asarray(x, dtype=np.float64)
    n = len(x)
    size = 1 << max(1, (2 * n - 1).bit_length() - 1)
    if size < n + sr // 10:
        size *= 2
    mask = _air_mask(size, sr)
    out = np.empty_like(x)
    for c in range(x.shape[1]):
        out[:, c] = np.fft.irfft(np.fft.rfft(x[:, c], size) * mask, size)[:n]
    return out


def _band_energy(x: np.ndarray, sr: int, win: int, hop: int, band) -> np.ndarray:
    """Energy in `band` per Hann frame of `win` samples (frame i centred on sample i·hop), channels summed."""
    x = np.asarray(x, dtype=np.float64)
    frames = len(x) // hop + 1
    f = np.fft.rfftfreq(win, 1 / sr)
    pick = (f >= band[0]) & (f <= band[1])
    hann = np.hanning(win)
    padded = np.pad(x, ((win // 2, win), (0, 0)))
    energy = np.zeros(frames)
    for c in range(x.shape[1]):
        view = np.lib.stride_tricks.sliding_window_view(padded[:, c], win)[::hop][:frames]
        for b in range(0, frames, 4096):
            spec = np.fft.rfft(view[b:b + 4096] * hann, axis=1)[:, pick]
            energy[b:b + 4096] += np.sum(spec.real ** 2 + spec.imag ** 2, axis=1)
    return energy


def _air_weights(mix: np.ndarray, audio: dict[str, np.ndarray], others: list[str], sr: int) -> dict[str, np.ndarray]:
    """Each part's share of the top band, per sample: its share of the AIR_REF_HZ energy in ~20 ms Hann frames
    among the parts and what they leave of the mix (the remainder before its fold), linear between frame
    centres. A frame where all of them are silent gives every part 0 (the top band stays in the remainder)."""
    win = 1 << int(round(np.log2(0.02 * sr)))
    hop = win // 2
    left = mix.astype(np.float64)
    energy = {}
    for part in others:
        left = left - audio[part]
        energy[part] = _band_energy(audio[part], sr, win, hop, AIR_REF_HZ)
    total = sum(energy.values()) + _band_energy(left, sr, win, hop, AIR_REF_HZ)
    eps = max(float(total.max()) * 1e-12, 1e-30)
    live = total > eps
    t, centres = np.arange(len(mix)), np.arange(len(total)) * hop
    return {part: np.interp(t, centres, np.where(live, e / np.where(live, total, 1.0), 0.0))
            for part, e in energy.items()}


def _share_air(mix: np.ndarray, audio: dict[str, np.ndarray], remainder: str, sr: int) -> bool:
    """On a project above the model's rate, give each part (but the remainder) its share of the mix above
    AIR_HZ, where the model gave nothing true: the part's own top band (what the resampler let through) is
    replaced by W(t) · the mix's. The remainder's fold afterwards takes the rest, so the sum still nulls.
    Returns whether it ran (the Nyquist must be above the crossover)."""
    others = [part for part in audio if part != remainder]
    if sr / 2 <= AIR_HZ[1] or not others:
        return False
    weights = _air_weights(mix, audio, others, sr)
    top = _air(mix, sr)
    for part in others:
        track = audio[part].astype(np.float64)
        audio[part] = (track - _air(track, sr) + weights[part][:, None] * top).astype(np.float32)
    return True


def separate_local_stems(project: Project, mode: str = "vocals", *, quality: str = "fast",
                         model: str | None = None,
                         accept_research_weights: bool = False, replace_midi: bool = False,
                         allow_download: bool = True, require_stored_consent: bool = False,
                         cancel_check: Callable[[], bool] | None = None, _runner=None,
                         _runner_rate: int | None = None, log=print) -> dict:
    """Publish float WAVs whose sum reconstructs the decoded mix on its original sample clock.

    The runtime is `_backend()`'s: MLX (`source.provider` "local-mlx") or ONNX Runtime ("local-onnx").
    For `mode="4stems"`, `model` (or `AFTERTAKE_4STEM_BACKEND`) selects among `"subroformer"` (48 kHz native
    MLX/ONNX), `"scnet"` (`scnet-onnx` 12.9 MB single-stage ONNX), `"hybrid"` (Kim vocals + SCNet-large drums
    and bass), or `"htdemucs"` (MLX only). Default without override matches prior behavior (`htdemucs` on MLX,
    `hybrid` on ONNX Runtime).
    """
    if mode not in MODES:
        raise ProjectError(tr("로컬 스템 모드는 vocals, 4stems, 6stems 중 하나여야 해요."))
    if quality not in QUALITIES:
        raise ProjectError(tr("스템 분리 품질은 fast(빠르게) 또는 precise(정밀하게) 중 하나여야 해요."))
    explicit_model = (model or "").strip().lower()
    if explicit_model and explicit_model != "auto" and mode != "4stems":
        raise ProjectError(tr("--model 옵션은 4stems 모드에서만 지정할 수 있어요: {value}", value=explicit_model))
    backend = _backend()
    if backend == "onnx" and mode == "6stems":
        # Before the #327 notice: no consent is asked for weights this runtime cannot run.
        raise ProjectError(tr(
            "이 컴퓨터의 로컬 스템 분리(ONNX)는 6stems를 지원하지 않아요. 6stems는 Apple Silicon Mac의 MLX에서만 쓸 수 있어요."
        ))
    four_backend = _four_stem_backend(backend, model) if mode == "4stems" else None
    if mode == "4stems" and four_backend == "htdemucs" and backend == "onnx":
        raise ProjectError(tr(
            "HTDemucs 모델은 Apple Silicon Mac의 MLX에서만 쓸 수 있어요. ONNX에서는 subroformer, scnet 또는 hybrid를 사용해 주세요."
        ))
    hybrid = mode == "4stems" and four_backend == "hybrid"
    effective_backend = backend
    model_rate = MODEL_RATE
    if mode == "4stems":
        expected = stems.FOUR_STEM_SPLIT
        if four_backend == "hybrid":
            model_id, weights_id = HYBRID, SCNET_ONNX
            vocal_id = ONNX_MODELS[KIM] if backend == "onnx" else KIM
        elif four_backend == "scnet":
            model_id, weights_id, vocal_id = SCNET_BASE, SCNET_BASE_ONNX, None
            effective_backend = "onnx"
        elif four_backend == "subroformer":
            model_id, weights_id, vocal_id = SUBROFORMER, SUBROFORMER, None
            model_rate = SUBROFORMER_RATE
        else:
            model_id, weights_id, vocal_id = "htdemucs", "htdemucs", None
            effective_backend = "mlx"
    else:
        model_id, expected = MODES[mode]
        weights_id = ONNX_MODELS[model_id] if backend == "onnx" else model_id
        vocal_id = None
    # Gate every stage model (both Kim and SCNet in hybrid, or the single model otherwise) before resolving/downloading.
    stage_ids = (vocal_id, weights_id) if vocal_id is not None else (weights_id,)
    for mid in stage_ids:
        models.check_commercial_gate(
            mid,
            accept_non_commercial_notice=accept_research_weights,
            require_stored_consent=require_stored_consent,
        )
    if _runner is None:
        if effective_backend == "onnx" or hybrid:
            _require("onnxruntime", ONNX_EXTRA)
        if effective_backend == "mlx":
            if model_id == SUBROFORMER:
                _require("mlx.core", EXTRA)
            elif mode == "vocals" or hybrid:
                _require("mlx_audio_separator", EXTRA)
            else:
                _require("demucs_mlx", EXTRA)
    spec = models.get_spec(weights_id)
    pipeline: list[dict] = []
    vocal_path = None
    if vocal_id is not None:
        vocal_spec = models.get_spec(vocal_id)
        log(tr("모델 확인 중: {name} (최초 실행 시 약 {size} MB)", name=vocal_spec["name"], size=vocal_spec["size_mb"]))
        vocal_path = models.resolve_model(
            vocal_id,
            allow_download=allow_download,
            accept_non_commercial_notice=accept_research_weights,
            log=log,
        )
        pipeline.append({
            "stage": 1,
            "model": KIM,
            "model_id": vocal_id,
            "model_sha": models.sha256_file(vocal_path),
            "weights_license": vocal_spec["weights_license"],
            "license_tier": models.classify_license(vocal_spec),
            "commercial_safe": bool(vocal_spec["commercial_safe"]),
            "runtime": backend,
            "parts": ["vocals"],
            "input": "mix",
        })
    log(tr("모델 확인 중: {name} (최초 실행 시 약 {size} MB)", name=spec["name"], size=spec["size_mb"]))
    path = models.resolve_model(
        weights_id,
        allow_download=allow_download,
        accept_non_commercial_notice=accept_research_weights,
        log=log,
    )
    if hybrid:
        pipeline.append({
            "stage": 2,
            "model": SCNET,
            "model_id": SCNET_ONNX,
            "model_sha": models.sha256_file(path),
            "weights_license": spec["weights_license"],
            "license_tier": models.classify_license(spec),
            "commercial_safe": bool(spec["commercial_safe"]),
            "runtime": "onnx",
            "parts": list(HYBRID_STAGE2),
            "input": "mix - vocals",
        })
    # the vocal stem's file (the hybrid's stage 1); `pipeline` names every file that ran
    model_sha = pipeline[0]["model_sha"] if pipeline else models.sha256_file(path)
    meta = project.meta
    sr, ch = int(meta["sample_rate"]), int(meta["channels"])
    source_version = stems._source_version(project)
    mix = decode(source_version[0], sr, ch)
    if not len(mix) or not np.isfinite(mix).all():
        raise ProjectError(tr("분리할 수 있는 원곡 샘플이 없어요."))
    options = QUALITIES[quality]
    ran: dict[str, _Execution] = {}           # by model id: what each ONNX graph ran on
    _check(cancel_check)
    if _runner is None:
        log(tr("이 컴퓨터에서 오디오 분리 중…"))
        # onnxruntime's own errors (Fail, InvalidArgument, ...) and ffmpeg's CalledProcessError derive from
        # Exception only, so the ONNX side catches that. ffmpeg's resampler runs on both sides.
        failures = Exception if effective_backend == "onnx" or hybrid else (
            OSError, RuntimeError, ValueError, KeyError, ImportError, TypeError, AttributeError,
            subprocess.CalledProcessError)
        try:
            if hybrid:
                overlap = int(options["num_overlap"])

                def open_vocal():
                    if effective_backend == "mlx":
                        return _kim_mlx(vocal_path, overlap)
                    kim = _OnnxNet(vocal_path, vocal_id, log=log, ran=ran)
                    return {**kim.cfg, "num_overlap": overlap}, kim
                # SCNet's graph is checked before Kim's minutes; its memory comes when it runs
                raw = _run_hybrid(mix, sr, open_vocal, _OnnxNet(path, SCNET_ONNX, log=log, ran=ran), log=log,
                                  num_overlap=overlap, cancel_check=cancel_check)
            elif model_id == SUBROFORMER:
                from .subroformer import run_subroformer

                raw = run_subroformer(mix, sr, path, backend=effective_backend,
                                      num_overlap=int(options["num_overlap"]), log=log,
                                      cancel_check=cancel_check, sha_hint=model_sha, ran=ran)
            elif effective_backend == "onnx":
                raw = _run_onnx(mix, sr, path, weights_id, log=log, num_overlap=options["num_overlap"],
                                cancel_check=cancel_check, ran=ran)
            else:
                raw = _run_mlx(mix, sr, path, model_id, log=log, quality=quality, cancel_check=cancel_check)
        except failures as exc:
            if isinstance(exc, ProjectError):
                raise
            raise ProjectError(tr("로컬 스템 분리에 실패했어요: {error}", error=exc)) from exc
        rate = model_rate
    else:
        raw = _runner(mix, sr, path)
        rate = int(_runner_rate or sr)
    _check(cancel_check)
    audio = {stems._canonical_part(part.lower()): _fit(track, mix) for part, track in raw.items()}
    if mode == "vocals" and "vocals" in audio:
        audio = {"vocals": audio["vocals"]}
    required = expected - {"instrumental"} if mode == "vocals" else expected - {"other"}
    if not required <= audio.keys() <= expected:
        raise ProjectError(tr("로컬 모델이 이 모드에 필요한 스템을 반환하지 않았어요."))

    mix_db = stems.db(mix)
    remainder = "instrumental" if mode == "vocals" else "other"
    raw_residual_sq = float(np.sum((mix.astype(np.float64) - sum(
        (t.astype(np.float64) for t in audio.values()), np.zeros_like(mix, dtype=np.float64)
    )) ** 2))
    drift_ms_by_part: dict[str, float | None] = {}
    pitch_ok_by_part: dict[str, bool] = {}
    alignment_by_part: dict[str, str] = {}
    all_aligned = True
    any_aligned = False
    max_unaligned_ms = 0.0
    for part, track in list(audio.items()):
        if part == remainder:
            continue
        track_db = stems.db(track)
        if track_db <= -100 or (track_db - mix_db) < stems.SILENT_DB:
            drift_ms_by_part[part] = 0.0
            pitch_ok_by_part[part] = False
            alignment_by_part[part] = "silent"
            continue
        band = stems.BANDS.get(part, stems.DEFAULT_BAND)
        m_lag = _measure_part_lag(mix, track, sr, band)
        if not m_lag["locked"]:
            drift_ms_by_part[part] = None
            pitch_ok_by_part[part] = False
            alignment_by_part[part] = "unknown"
            all_aligned = False
            continue
        lag = int(m_lag["lag"])
        if m_lag["flip"]:
            ms = round(abs(lag) * 1000 / sr, 2)
            drift_ms_by_part[part] = ms
            pitch_ok_by_part[part] = False
            alignment_by_part[part] = "unaligned"
            all_aligned = False
            max_unaligned_ms = max(max_unaligned_ms, ms)
            continue
        if lag != 0:
            aligned = False
            if abs(lag) <= int(0.01 * sr):
                shifted = stems.shift(track, lag, len(mix))
                cand_audio = {**audio, part: shifted}
                cand_sq = float(np.sum((mix.astype(np.float64) - sum(
                    (t.astype(np.float64) for t in cand_audio.values()), np.zeros_like(mix, dtype=np.float64)
                )) ** 2))
                recheck = _measure_part_lag(mix, shifted, sr, band)
                if cand_sq < raw_residual_sq and recheck["locked"] and not recheck["flip"] and abs(int(recheck["lag"])) <= 1:
                    audio[part] = shifted
                    raw_residual_sq = cand_sq
                    drift_ms_by_part[part] = 0.0
                    pitch_ok_by_part[part] = True
                    alignment_by_part[part] = "aligned"
                    aligned = True
                    any_aligned = True
            if not aligned:
                ms = round(abs(lag) * 1000 / sr, 2)
                drift_ms_by_part[part] = ms
                pitch_ok_by_part[part] = False
                alignment_by_part[part] = "unaligned"
                all_aligned = False
                max_unaligned_ms = max(max_unaligned_ms, ms)
        else:
            drift_ms_by_part[part] = 0.0
            pitch_ok_by_part[part] = True
            alignment_by_part[part] = "aligned"
            any_aligned = True

    # Above the model's rate the parts hold only what the resampler let through: share the mix's top band out.
    if sr > rate:
        _share_air(mix, audio, remainder, sr)
    # Accumulate in float64 so the measured null reflects the float files and not summation roundoff.
    residual = mix.astype(np.float64)
    for track in audio.values():
        residual -= track
    raw_db = round(stems.db(residual) - mix_db, 2)
    if remainder in audio:
        residual += audio[remainder]
    audio[remainder] = residual.astype(np.float32)
    residual -= audio[remainder]
    rms = np.sqrt(np.einsum("ij,ij->", mix, mix, dtype=np.float64) / mix.size)
    if rms:
        residual /= rms
    residual_db = round(stems.db(residual), 2)
    if not np.isfinite(residual_db) or residual_db >= -100:
        raise ProjectError(tr("로컬 스템을 합한 결과가 원곡과 일치하지 않아요."))

    sample_locked = all_aligned and any_aligned
    parts = []
    for part in sorted(audio, key=stems.ORDER.index):
        track = audio[part]
        track_db = stems.db(track)
        level = track_db - mix_db
        silent = track_db <= -100 or level < stems.SILENT_DB
        shape = None if silent else stems.mag_r(mix, track, sr, stems.BANDS.get(part, stems.DEFAULT_BAND))
        if part == remainder:
            if silent:
                p_drift: float | None = 0.0
                p_ok = False
                p_align = "silent"
            elif sample_locked:
                p_drift = 0.0
                p_ok = True
                p_align = "aligned"
            else:
                p_drift = round(max_unaligned_ms, 2) if max_unaligned_ms > 0 else None
                p_ok = False
                p_align = "unaligned" if max_unaligned_ms > 0 else "unknown"
        else:
            p_drift = drift_ms_by_part.get(part, 0.0)
            p_ok = (not silent) and pitch_ok_by_part.get(part, False)
            p_align = "silent" if silent else alignment_by_part.get(part, "unknown")
        parts.append({"part": part, "name": stems.PARTS[part], "fix": not silent, "pitch_ok": p_ok,
                      "alignment": p_align, "mag_r": None if shape is None else round(shape, 3),
                      "drift_ms": p_drift, "level_db": round(level, 1), "silent": silent})
    stage_tiers = [stage["license_tier"] for stage in pipeline] if pipeline else [models.classify_license(spec)]
    license_tier = models.most_restrictive_tier(stage_tiers)
    commercial_safe = all(stage["commercial_safe"] for stage in pipeline) if pipeline else bool(spec["commercial_safe"])
    source = {
        "provider": PROVIDERS[effective_backend], **_executed(ran.values()),
        "mode": mode, "model": model_id, "model_sha": model_sha,
        "weights_license": HYBRID_LICENSE if hybrid else spec["weights_license"],
        "license_tier": license_tier, "commercial_safe": commercial_safe,
        "sample_locked": sample_locked, "remainder_folded": True,
        "raw_residual_rms_db": raw_db, "residual_rms_db": residual_db, "quality": quality,
    }
    if model_id in (KIM, HYBRID, SCNET_BASE, SUBROFORMER):
        source["num_overlap"] = int(options["num_overlap"])
    else:
        source["shifts"] = int(options["shifts"])
    source["resampler"] = RESAMPLER
    if pipeline:
        source["pipeline"] = [{**stage, **_executed([ran[stage["model_id"]]] if stage["model_id"] in ran else [])}
                              for stage in pipeline]
    data = {"schema_version": 1, "parts": parts, "leftover_db": residual_db, "source": source}
    _check(cancel_check)
    log(tr("스템 저장 및 음표 분석 중…"))
    stems._publish(project, sr, data, audio, source_version, replace_midi=replace_midi, log=log)
    log(tr("로컬 스템 {count}개, 합친 것과 원본의 차이 {db}dB", count=len(audio), db=residual_db))
    return data
