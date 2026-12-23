"""멜로디 보기: the notes of a part that sings or plays one note at a time (the vocal, the bass), measured from
its stem, for a piano-roll view. View only: nothing here changes the sound.

Pitch is found with YIN (de Cheveigné & Kawahara 2002) on each 10 ms frame of the aligned stem. A frame is
voiced when the stem is loud enough there and the pitch is clear. Voiced frames are cut into notes where the
pitch moves to another semitone and stays, or where the sound dips between syllables. Chords (piano, guitar)
are not notes one at a time and are not transcribed.

melody.json (engine-owned) holds, per part, the notes {s, e, pitch (MIDI number), cents (how far the sung
pitch sat from it)} and the contour: the measured pitch every `hop` seconds (MIDI, fractional; null where
there is no clear pitch), so the view can draw the slides and vibrato between and inside notes.

Pitch trackers (`backend`): "yin" (the default, above, numbers unchanged), "swift-f0" (SwiftF0, an optional ONNX
model from the [ml-onnx] extra: 16 kHz, 16 ms frames, put onto the same 10 ms grid and the same quiet gate) and
"auto" (SwiftF0 when installed, else YIN). Each measured track records the tracker it used in `algorithm`.

`rmvpe_vocal_contour` measures the sung line from the *mix* with RMVPE (ONNX, [ml-onnx]) when there is no vocal
stem. Only the song checkup uses it, marked `from_mix`: it never becomes melody.json's "vocals" track, so the
note-moving card and the candidate checks never take a guess from the mix for a measured stem.
"""
from __future__ import annotations

import math
from functools import lru_cache

import numpy as np

from . import _os
from .messages import t as tr
from .project import Project, ProjectError, decode, now_iso, read_json, safe_project_path, write_json

HOP = 0.01                 # seconds between pitch frames
# per part: lowest and highest pitch searched (Hz), and the analysis window (s; at least two low periods)
RANGES = {"vocals": (70.0, 1100.0, 0.03), "bass": (30.0, 400.0, 0.06)}
TRACKED = ("vocals", "bass")
CLEAR = 0.2                # YIN aperiodicity: a frame clearer than this has a pitch
QUIET_DB = 35.0            # a frame this far under the part's loud level is silence
ABS_FLOOR_DB = -80.0       # frames below this absolute level are unvoiced even in silent stems
SMOOTH = 5                 # frames in the median filter over the contour
MOVE = 0.6                 # semitones from the current note before the pitch counts as moved
HOLD = 4                   # frames the moved pitch must stay before a new note starts
DIP_DB = 6.0               # a loudness dip this deep inside a run splits it (one syllable to the next)
MIN_NOTE = 0.08            # seconds: shorter notes are slides, not notes

BACKENDS = ("yin", "swift-f0", "auto")
ML_ONNX = "uv sync --extra ml-onnx"
SWIFT_SR = 16000           # SwiftF0 listens at 16 kHz ...
SWIFT_FRAME = 0.016        # ... in 256-sample (16 ms) frames
SWIFT_RANGE = (46.875, 2093.75)   # Hz the model can report
SWIFT_LEGACY_CONFIDENCE = 0.9  # detect_from_array, before 0.3 calibrated confidence
SWIFT_MIN_RUN = 0.01       # seconds: SwiftF0 runs this short or shorter are specks, not pitch
RMVPE_SR = 16000           # RMVPE: 16 kHz, one frame every 160 samples (10 ms, frame i at i * 10 ms)
RMVPE_HOP = 160
RMVPE_BINS = 360           # salience bins of 20 cents from 32.70 Hz
RMVPE_CENTS = 1997.3794084376191 + 20.0 * np.arange(RMVPE_BINS)
RMVPE_THRESHOLD = 0.35     # peak salience below this is unvoiced (Scicom-intl/rmvpe-onnx model card; RVC: 0.03)
RMVPE_CHUNK = 30.0         # seconds per model call (a whole song at once is gigabytes of activations) ...
RMVPE_CONTEXT = 1.0        # ... each with this much audio either side, whose frames are thrown away
RESAMPLE_ZEROS = 16        # sinc zero crossings each side of the resampling filter


def yin(x: np.ndarray, sr: int, fmin: float, fmax: float, window: float, hop: float = HOP):
    """Pitch (Hz, 0 where unclear), aperiodicity (0 = clean tone) and level (dB) per frame. Frame k is centred
    at k*hop seconds."""
    w = int(window * sr)
    tmin, tmax = max(2, int(sr / fmax)), int(sr / fmin) + 1
    h = int(round(hop * sr))
    size = w + tmax
    # frame k analyses x[k*h - w/2 : k*h + w/2] (and looks up to tmax beyond it for the lag)
    pad = np.pad(x.astype(np.float64), (w // 2, size))
    n = int(len(x) / h) + 1
    nfft = 1 << int(np.ceil(np.log2(2 * size)))
    f0 = np.zeros(n)
    ap = np.ones(n)
    lvl = np.full(n, -120.0)
    taus = np.arange(tmax + 1)
    for a in range(0, n, 256):
        b = min(n, a + 256)
        idx = np.arange(size)[None, :] + h * np.arange(a, b)[:, None]
        fr = pad[idx]
        fr = fr - fr.mean(axis=1, keepdims=True)
        # d(tau) = sum_j (x_j - x_{j+tau})^2 over j < w, via one FFT cross-correlation per frame
        head = np.zeros_like(fr)
        head[:, :w] = fr[:, :w]
        F = np.fft.rfft(fr, nfft)
        Fh = np.fft.rfft(head, nfft)
        r = np.fft.irfft(np.conj(Fh) * F, nfft)[:, :tmax + 1]
        sq = np.concatenate([np.zeros((len(fr), 1)), np.cumsum(fr * fr, axis=1)], axis=1)
        e0 = sq[:, w][:, None]
        et = sq[:, taus + w] - sq[:, taus]
        d = e0 + et - 2 * r
        d[:, 0] = 0
        cum = np.cumsum(d[:, 1:], axis=1) / np.arange(1, tmax + 1)
        cmnd = np.ones_like(d)
        cmnd[:, 1:] = d[:, 1:] / np.maximum(cum, 1e-12)
        silent = (e0[:, 0] / w) <= 1e-12
        lvl[a:b] = 10 * np.log10(e0[:, 0] / w + 1e-12)
        for i in range(len(fr)):
            if silent[i]:
                ap[a + i] = 1.0
                f0[a + i] = 0.0
                continue
            c = cmnd[i]
            below = np.nonzero(c[tmin:] < CLEAR)[0]
            if len(below):
                t = tmin + below[0]
                while t + 1 <= tmax and c[t + 1] < c[t]:
                    t += 1
            else:
                t = tmin + int(np.argmin(c[tmin:]))
            ap[a + i] = c[t]
            if 0 < t < tmax:                      # parabolic interpolation of the dip
                y0, y1, y2 = c[t - 1], c[t], c[t + 1]
                den = y0 - 2 * y1 + y2
                t = t + (0.5 * (y0 - y2) / den if abs(den) > 1e-12 else 0.0)
            f0[a + i] = sr / t if t > 0 else 0.0
    return f0, ap, lvl


def _median(v: np.ndarray, k: int) -> np.ndarray:
    """Median filter that ignores NaN (unvoiced) frames and keeps them NaN."""
    out = v.copy()
    half = k // 2
    pad = np.pad(v, half, constant_values=np.nan)
    win = np.lib.stride_tricks.sliding_window_view(pad, k)
    ok = ~np.isnan(v)
    with np.errstate(all="ignore"):
        import warnings
        with warnings.catch_warnings():
            warnings.simplefilter("ignore", RuntimeWarning)
            out[ok] = np.nanmedian(win[ok], axis=1)
    return out


def contour(x: np.ndarray, sr: int, part: str, *, backend: str = "yin") -> np.ndarray:
    """MIDI pitch per HOP frame, NaN where there is no clear pitch."""
    if resolve_backend(backend) == "swift-f0":
        return _swift_contour(x, sr, part)
    fmin, fmax, window = RANGES.get(part, RANGES["vocals"])
    f0, ap, lvl = yin(x, sr, fmin, fmax, window)
    loud = np.percentile(lvl, 95)
    voiced = (ap < CLEAR) & (lvl > max(loud - QUIET_DB, ABS_FLOOR_DB)) & (f0 > 0)
    m = np.full(len(f0), np.nan)
    m[voiced] = 69 + 12 * np.log2(f0[voiced] / 440.0)
    # a lone frame an octave off its neighbours is a YIN octave slip, not a leap
    sm = _median(m, SMOOTH)
    slip = np.abs(m - sm) > 9
    m[slip] = m[slip] - 12 * np.round((m[slip] - sm[slip]) / 12)
    m = _median(m, SMOOTH)
    # isolated voiced frames (shorter than MIN_NOTE) are breaths and consonants
    _drop_short(m, int(MIN_NOTE / HOP))
    return m


def _runs(mask: np.ndarray) -> list[tuple[int, int]]:
    d = np.diff(np.concatenate([[0], mask.astype(int), [0]]))
    return list(zip(np.nonzero(d == 1)[0], np.nonzero(d == -1)[0]))


def _drop_short(m: np.ndarray, k: int) -> None:
    for a, b in _runs(~np.isnan(m)):
        if b - a < k:
            m[a:b] = np.nan


def notes(m: np.ndarray, lvl: np.ndarray | None = None) -> list[dict]:
    """Cut a contour into notes: a new note where the pitch settles a semitone away, or where the sound dips
    between syllables (when `lvl`, dB per frame, is given)."""
    out: list[dict] = []
    min_frames = int(round(MIN_NOTE / HOP))
    for a, b in _runs(~np.isnan(m)):
        cuts = [a]
        ref = np.median(m[a:min(b, a + HOLD)])
        k = a + 1
        while k < b:
            if abs(m[k] - ref) > MOVE and k + HOLD <= b and np.all(np.abs(m[k:k + HOLD] - ref) > MOVE) \
                    and np.ptp(m[k:k + HOLD]) < 2 * MOVE:
                cuts.append(k)
                ref = np.median(m[k:k + HOLD])
                k += HOLD
                continue
            if lvl is not None and 2 < k - cuts[-1] and k + 3 < b:
                before, after = lvl[cuts[-1]:k].max(), lvl[k:min(b, k + 30)].max()
                if lvl[k] < min(before, after) - DIP_DB and lvl[k] <= lvl[k - 1] and lvl[k] <= lvl[k + 1]:
                    cuts.append(k)
                    ref = np.median(m[k:min(b, k + HOLD)])
            # follow slow drift inside a held note
            ref = 0.9 * ref + 0.1 * m[k] if abs(m[k] - ref) <= MOVE else ref
            k += 1
        cuts.append(b)
        for s, e in zip(cuts[:-1], cuts[1:]):
            if e - s < min_frames:
                continue
            core = m[s + (e - s) // 5: e - (e - s) // 5] if e - s >= 5 else m[s:e]
            p = float(np.median(core))
            pitch = int(round(p))
            out.append({"s": round(float(s) * HOP, 2), "e": round(float(e) * HOP, 2), "pitch": pitch,
                        "cents": int(round((p - pitch) * 100))})
    return out


def track(x: np.ndarray, sr: int, part: str, *, backend: str = "yin") -> dict:
    used = resolve_backend(backend)
    mono = x.mean(axis=1) if x.ndim == 2 else x
    m = contour(mono, sr, part, backend=used)
    lvl = _level(mono, sr)[:len(m)]
    if len(lvl) < len(m):                     # SwiftF0's grid at a rate whose 10 ms is not a whole sample
        lvl = np.pad(lvl, (0, len(m) - len(lvl)), constant_values=-120.0)
    ns = notes(m, lvl)
    return {"notes": ns,
            "contour": [None if np.isnan(v) else round(float(v), 2) for v in m],
            "algorithm": used}


def _level(x: np.ndarray, sr: int, window: float = 0.03) -> np.ndarray:
    """dB per HOP frame (frame k centred at k*HOP)."""
    h, w = int(round(HOP * sr)), int(window * sr)
    pad = np.pad(x.astype(np.float64), (w // 2, w))
    n = int(len(x) / h) + 1
    sq = np.concatenate([[0.0], np.cumsum(pad * pad)])
    starts = h * np.arange(n)
    return 10 * np.log10((sq[starts + w] - sq[starts]) / w + 1e-12)


# --- optional ML pitch trackers (SwiftF0, RMVPE) ---------------------------------------------------------------

def _swift_module():
    """The installed swift_f0 package, or None."""
    import importlib
    try:
        return importlib.import_module("swift_f0")
    except ImportError:
        return None


def resolve_backend(backend: str) -> str:
    """The tracker that will run for `backend`: "yin" or "swift-f0" ("auto" picks SwiftF0 when installed)."""
    if backend == "yin":
        return "yin"
    if backend == "auto":
        return "swift-f0" if _swift_module() is not None else "yin"
    if backend == "swift-f0":
        if _swift_module() is None:
            raise ProjectError(f"SwiftF0를 쓰려면 [ml-onnx] 선택 패키지가 필요합니다: {ML_ONNX}")
        return "swift-f0"
    raise ProjectError(f"음높이 방식은 {', '.join(BACKENDS)} 중 하나예요: {backend}")


def _frames(x: np.ndarray, sr: int) -> int:
    """HOP frames of a signal: frame k is centred at k*HOP, the last one at or before its end."""
    return int(len(x) / round(HOP * sr, 6)) + 1


def _onto_grid(times: np.ndarray, midi: np.ndarray, n: int, frame: float) -> np.ndarray:
    """Pitch frames at `times` (MIDI, NaN unvoiced) put onto the HOP grid: linear between two voiced frames,
    the nearer frame next to an unvoiced one, NaN more than a frame beyond the measured span."""
    out = np.full(n, np.nan)
    if len(times) == 0:
        return out
    grid = np.arange(n) * HOP
    if len(times) == 1:
        near = np.abs(grid - times[0]) <= frame / 2
        out[near] = midi[0]
        return out
    j = np.clip(np.searchsorted(times, grid), 1, len(times) - 1)
    t0, t1 = times[j - 1], times[j]
    w = np.clip((grid - t0) / np.maximum(t1 - t0, 1e-9), 0.0, 1.0)
    a, b = midi[j - 1], midi[j]
    out = a * (1 - w) + b * w                    # NaN when either side is unvoiced
    gap = np.isnan(out)
    out[gap] = np.where(w[gap] < 0.5, a[gap], b[gap])
    out[(grid < times[0] - frame) | (grid > times[-1] + frame)] = np.nan
    return out


@lru_cache(maxsize=1)
def _swift_session(cls):
    # Since 0.3 the pitch range belongs to each call. Share the ONNX session across parts.
    return cls(spin=False)


def _swift_detector(mod, fmin: float, fmax: float):
    cls = getattr(mod, "SwiftF0", None)
    if cls is None:
        return mod                               # a package exposing detect_from_array itself
    if hasattr(cls, "detect"):
        return _swift_session(cls)
    try:
        return cls(fmin=fmin, fmax=fmax, confidence_threshold=SWIFT_LEGACY_CONFIDENCE)
    except TypeError:                            # an older signature: its own defaults
        return cls()


def _swift_result(res, *, calibrated: bool = True) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """(pitch Hz, voiced, frame centre seconds) from a SwiftF0 result (object, dict or tuple)."""
    if isinstance(res, dict):
        get = res.get
    elif isinstance(res, (tuple, list)):
        vals = dict(zip(("pitch_hz", "confidence", "timestamps", "voicing"), res))
        get = vals.get
    else:
        def get(k):
            return getattr(res, k, None)
    hz = np.asarray(get("pitch_hz"), dtype=np.float64).reshape(-1)
    conf = get("confidence")
    voicing = get("voicing")
    if voicing is not None:
        voiced = np.asarray(voicing, dtype=bool).reshape(-1)
    elif conf is not None:
        scores = np.asarray(conf, dtype=np.float64).reshape(-1)
        voiced = scores >= 0.5 if calibrated else scores > SWIFT_LEGACY_CONFIDENCE
    else:
        voiced = hz > 0
    ts = get("timestamps")
    ts = np.asarray(ts, dtype=np.float64).reshape(-1) if ts is not None else np.arange(len(hz)) * SWIFT_FRAME
    k = min(len(hz), len(voiced), len(ts))
    return hz[:k], voiced[:k], ts[:k]


def _swift_contour(x: np.ndarray, sr: int, part: str) -> np.ndarray:
    """MIDI pitch per HOP frame from SwiftF0, NaN where unvoiced, out of the part's range, or quiet (the YIN
    contour's own gate), without specks of SWIFT_MIN_RUN or less."""
    mod = _swift_module()
    if mod is None:
        raise ProjectError(f"SwiftF0를 쓰려면 [ml-onnx] 선택 패키지가 필요합니다: {ML_ONNX}")
    fmin, fmax, _ = RANGES.get(part, RANGES["vocals"])
    x = np.asarray(x, dtype=np.float64)
    if x.ndim == 2:
        x = x.mean(axis=1)
    n = _frames(x, sr)
    y = resample(x, sr, SWIFT_SR).astype(np.float32)
    lo, hi = max(fmin, SWIFT_RANGE[0]), min(fmax, SWIFT_RANGE[1])
    detector = _swift_detector(mod, lo, hi)
    if hasattr(detector, "detect"):
        hz, voiced, ts = _swift_result(detector.detect(y, SWIFT_SR, fmin=lo, fmax=hi))
    else:
        hz, voiced, ts = _swift_result(detector.detect_from_array(y, SWIFT_SR), calibrated=False)
    ok = voiced & np.isfinite(hz) & (hz >= fmin) & (hz <= fmax)
    midi = np.full(len(hz), np.nan)
    midi[ok] = 69 + 12 * np.log2(hz[ok] / 440.0)
    m = _onto_grid(ts, midi, n, SWIFT_FRAME)
    lvl = _level(x, sr)[:n]
    if len(lvl) < n:
        lvl = np.pad(lvl, (0, n - len(lvl)), constant_values=-120.0)
    loud = np.percentile(lvl, 95)
    m[~(lvl > max(loud - QUIET_DB, ABS_FLOOR_DB))] = np.nan
    _drop_short(m, int(round(SWIFT_MIN_RUN / HOP)) + 1)
    return m


def resample(x: np.ndarray, sr_in: int, sr_out: int) -> np.ndarray:
    """Band-limited resampling in pure NumPy: a polyphase Kaiser-windowed sinc (RESAMPLE_ZEROS crossings a
    side, cut at 95% of the lower Nyquist), one phase table for the rational ratio. Output length
    ceil(len * sr_out / sr_in); sample n sits at input time n / sr_out."""
    x = np.asarray(x, dtype=np.float64)
    sr_in, sr_out = int(sr_in), int(sr_out)
    if sr_in <= 0 or sr_out <= 0:
        raise ValueError("sample rates must be positive")
    if sr_in == sr_out or len(x) == 0:
        return x.copy()
    g = math.gcd(sr_in, sr_out)
    up, down = sr_out // g, sr_in // g
    cutoff = 0.95 * min(1.0, up / down)          # of the input's Nyquist
    half = RESAMPLE_ZEROS / cutoff               # filter half-width, input samples
    width = int(np.ceil(half))
    taps = np.arange(-width + 1, width + 1)
    d = np.arange(up)[:, None] / up - taps[None, :]   # output position minus each tap's input sample
    beta = 8.6
    inside = np.clip(1 - (d / half) ** 2, 0.0, None)
    h = cutoff * np.sinc(cutoff * d) * np.where(np.abs(d) < half, np.i0(beta * np.sqrt(inside)) / np.i0(beta), 0.0)
    n_out = int(math.ceil(len(x) * up / down))
    xp = np.pad(x, (width, width + 1))
    out = np.empty(n_out)
    block = max(1, (1 << 21) // len(taps))
    for a in range(0, n_out, block):
        pos = np.arange(a, min(n_out, a + block), dtype=np.int64) * down
        base, phase = pos // up, pos % up
        out[a:a + len(pos)] = np.einsum("ij,ij->i", xp[base[:, None] + taps[None, :] + width], h[phase])
    return out


def onnxruntime_importable() -> bool:
    import importlib
    try:
        importlib.import_module("onnxruntime")
    except ImportError:
        return False
    return True


def ort_session(model_id: str, *, allow_download: bool = False, what: str = "이 기능"):
    """An onnxruntime session for a registered model (models.resolve_model), on the providers of
    open_ort_session."""
    try:
        import onnxruntime  # noqa: F401 - the runtime probe before any download
    except ImportError as e:
        raise ProjectError(f"{what}에는 [ml-onnx] 선택 패키지가 필요합니다: {ML_ONNX}") from e
    from . import models
    return open_ort_session(models.resolve_model(model_id, allow_download=allow_download))


CPU_PROVIDER = "CPUExecutionProvider"
# The accelerators onnxruntime may offer, best first. One build carries at most one of them: the
# onnxruntime-directml wheel (Windows, `[ml-win]`) has DirectML and the plain wheel on a Mac has Core ML.
ORT_PROVIDERS = ("DmlExecutionProvider", "CoreMLExecutionProvider", CPU_PROVIDER)


def ort_providers(exclude=()) -> list[str]:
    """The providers a session here is asked for, best first: what the installed onnxruntime offers, less
    `exclude`, and the CPU when nothing is left (or no runtime can say)."""
    try:
        import onnxruntime as ort
        avail = set(ort.get_available_providers())
    except Exception:  # noqa: BLE001 - no runtime, or an old or stub one
        avail = {CPU_PROVIDER}
    return [p for p in ORT_PROVIDERS if p in avail and p not in exclude] or [CPU_PROVIDER]


def session_provider(session) -> str:
    """The provider a session runs on now, which is not always the one it was asked for: onnxruntime goes over to
    the CPU by itself, saying so only on the console, when an accelerator does not start (as the session opens)
    or fails (inside a run). So ask after each run, too."""
    providers = getattr(session, "get_providers", None)
    return str((list(providers()) or [CPU_PROVIDER])[0]) if callable(providers) else CPU_PROVIDER


def open_ort_session(path, *, exclude=(), lean=False):
    """An onnxruntime session for a model file: the machine's accelerator first (DirectML on Windows when that
    runtime is the one installed, Core ML on a Mac), then the CPU, which runs every ONNX op. Melody, Basic
    Pitch and the ONNX stem split (stems_local) all open their models here. `exclude` names accelerators a
    model's graph is known to fail on, so no time goes into compiling it for them. `lean` (the stem split's
    long chunks) runs without the CPU memory arena and the memory-pattern plan, so each chunk's tensors are let
    go when it ends: on the CPU the peak stayed at one chunk's (Kim 3.6 GB, SCNet-large 4.7 GB) where with them
    it reached 6.2 and 7.2 GB by the second chunk and kept growing, at the same speed (2026-12-14)."""
    import onnxruntime as ort

    providers = ort_providers(exclude)

    def options(dml: bool) -> dict:
        if not (dml or lean):
            return {}
        try:               # DirectML runs one node at a time and without the memory-pattern plan
            opts = ort.SessionOptions()
            opts.enable_mem_pattern = False
            if dml:
                opts.execution_mode = ort.ExecutionMode.ORT_SEQUENTIAL
            if lean:
                opts.enable_cpu_mem_arena = False
            return {"sess_options": opts}
        except Exception:  # noqa: BLE001 - a runtime without these options: let the session decide
            return {}

    try:
        return ort.InferenceSession(str(path), providers=providers, **options("DmlExecutionProvider" in providers))
    except Exception:  # noqa: BLE001 - the accelerator refused the graph: the CPU runs every ONNX op
        if providers == [CPU_PROVIDER]:
            raise
        return ort.InferenceSession(str(path), providers=[CPU_PROVIDER], **options(False))


def _mel_filters(sr: int, n_fft: int, n_mels: int, fmin: float, fmax: float) -> np.ndarray:
    """Triangular HTK-scale mel filters with Slaney area normalisation (librosa's mel(htk=True), as RVC's
    RMVPE front end uses it), shape (n_mels, n_fft // 2 + 1)."""
    mel_pts = np.linspace(2595.0 * np.log10(1 + fmin / 700.0), 2595.0 * np.log10(1 + fmax / 700.0), n_mels + 2)
    hz = 700.0 * (10 ** (mel_pts / 2595.0) - 1)
    f = np.fft.rfftfreq(n_fft, 1.0 / sr)
    fdiff = np.diff(hz)
    ramps = hz[:, None] - f[None, :]
    lower = -ramps[:-2] / fdiff[:-1, None]
    upper = ramps[2:] / fdiff[1:, None]
    w = np.maximum(0.0, np.minimum(lower, upper))
    return w * (2.0 / (hz[2:n_mels + 2] - hz[:n_mels]))[:, None]


def rmvpe_log_mel(y: np.ndarray, *, n_fft: int = 1024, hop: int = RMVPE_HOP, n_mels: int = 128,
                  fmin: float = 30.0, fmax: float = 8000.0, sr: int = RMVPE_SR) -> np.ndarray:
    """RMVPE's 128-band log-mel of 16 kHz audio in pure NumPy, shape (128, len // 160 + 1): a centred STFT
    (reflect padding, periodic Hann 1024, hop 160), magnitude, HTK mels 30-8000 Hz, log clamped at 1e-5."""
    y = np.asarray(y, dtype=np.float64).reshape(-1)
    pad = n_fft // 2
    yp = np.pad(y, pad, mode="reflect") if len(y) > 1 else np.pad(y, pad)
    t = 1 + len(y) // hop
    win = 0.5 - 0.5 * np.cos(2 * np.pi * np.arange(n_fft) / n_fft)
    fb = _mel_filters(sr, n_fft, n_mels, fmin, fmax)
    out = np.empty((n_mels, t))
    for a in range(0, t, 1024):
        b = min(t, a + 1024)
        idx = hop * np.arange(a, b)[:, None] + np.arange(n_fft)[None, :]
        mag = np.abs(np.fft.rfft(yp[idx] * win, axis=1))
        out[:, a:b] = (mag @ fb.T).T
    return np.log(np.maximum(out, 1e-5))


def _salience(out: np.ndarray, frames: int) -> np.ndarray:
    """A model output holding 360-bin salience per frame, as (frames, 360)."""
    a = np.asarray(out, dtype=np.float64)
    a = a.reshape([d for d in a.shape if d != 1] or [1]) if a.ndim > 2 else a
    if a.ndim != 2 or RMVPE_BINS not in a.shape:
        raise ProjectError(f"RMVPE 출력 모양을 알 수 없어요: {tuple(np.shape(out))}")
    if a.shape[1] != RMVPE_BINS:
        a = a.T
    return a[:frames]


def _rmvpe_call(session, inp, y: np.ndarray) -> np.ndarray:
    """(len // 160 + 1, 360) salience of one stretch of 16 kHz audio, frame i at sample i*160. The registered
    export takes the audio itself (its mel front end inside the graph); RVC's original export takes the
    log-mel [1, 128, T], T padded to a multiple of 32."""
    frames = 1 + len(y) // RMVPE_HOP
    shape = list(getattr(inp, "shape", None) or [])
    if len(shape) == 3:
        mel = rmvpe_log_mel(y)
        feed = np.pad(mel, ((0, 0), (0, (-mel.shape[1]) % 32)))[None].astype(np.float32)
    else:
        feed = np.asarray(y, dtype=np.float32)[None]
    sal = _salience(session.run(None, {inp.name: feed})[0], frames)
    if len(sal) < frames:
        sal = np.pad(sal, ((0, frames - len(sal)), (0, 0)))
    return sal


def _rmvpe_salience(session, y: np.ndarray) -> np.ndarray:
    """(frames, 360) salience of 16 kHz audio, RMVPE_CHUNK seconds a call with RMVPE_CONTEXT either side."""
    frames = 1 + len(y) // RMVPE_HOP
    inp = session.get_inputs()[0]
    step = max(1, int(round(RMVPE_CHUNK * RMVPE_SR / RMVPE_HOP)))
    ctx = int(round(RMVPE_CONTEXT * RMVPE_SR / RMVPE_HOP))
    if frames <= step + 2 * ctx:
        return _rmvpe_call(session, inp, y)
    out = np.zeros((frames, RMVPE_BINS))
    for a in range(0, frames, step):
        b = min(frames, a + step)
        f0 = max(0, a - ctx)
        part = _rmvpe_call(session, inp, y[f0 * RMVPE_HOP:min(len(y), (b + ctx) * RMVPE_HOP)])
        out[a:b] = part[a - f0:b - f0]
    return out


def rmvpe_decode(sal: np.ndarray, threshold: float = RMVPE_THRESHOLD) -> tuple[np.ndarray, np.ndarray]:
    """(Hz, peak salience) per frame: the salience-weighted mean of the 9 bins around the peak, as RVC and the
    model card decode it; 0 Hz where the peak is at or under `threshold`."""
    sal = np.asarray(sal, dtype=np.float64)
    if len(sal) == 0:
        return np.zeros(0), np.zeros(0)
    peak = np.argmax(sal, axis=1)
    idx = peak[:, None] + np.arange(9)[None, :]              # the peak ±4 bins, in the zero-padded bins
    w = np.take_along_axis(np.pad(sal, ((0, 0), (4, 4))), idx, axis=1)
    cents = (w * np.pad(RMVPE_CENTS, 4)[idx]).sum(axis=1) / np.maximum(w.sum(axis=1), 1e-12)
    conf = sal.max(axis=1)
    hz = 10.0 * 2 ** (cents / 1200.0)
    hz[conf <= threshold] = 0.0
    return hz, conf


def rmvpe_vocal_contour(audio: np.ndarray, sr: int, *, allow_download: bool = False,
                        _session=None) -> tuple[np.ndarray, np.ndarray]:
    """The sung line measured from a mix with RMVPE: (MIDI per HOP frame, NaN where unvoiced, out of the vocal
    range or quiet; level dB per HOP frame). For the checkup's mix fallback only (`from_mix`): never written as
    melody.json's "vocals" track."""
    x = np.asarray(audio, dtype=np.float64)
    mono = x.mean(axis=1) if x.ndim == 2 else x.reshape(-1)
    n = _frames(mono, sr)
    lvl = _level(mono, sr)[:n]
    if len(lvl) < n:
        lvl = np.pad(lvl, (0, n - len(lvl)), constant_values=-120.0)
    session = _session if _session is not None else ort_session(
        "rmvpe-onnx", allow_download=allow_download, what="RMVPE 음정 추정")
    y = resample(mono, sr, RMVPE_SR).astype(np.float32)
    hz, _ = rmvpe_decode(_rmvpe_salience(session, y))
    fmin, fmax, _ = RANGES["vocals"]
    midi = np.full(len(hz), np.nan)
    ok = (hz >= fmin) & (hz <= fmax)
    midi[ok] = 69 + 12 * np.log2(hz[ok] / 440.0)
    m = _onto_grid(np.arange(len(hz)) * (RMVPE_HOP / RMVPE_SR), midi, n, RMVPE_HOP / RMVPE_SR)
    loud = np.percentile(lvl, 95)
    m[~(lvl > max(loud - QUIET_DB, ABS_FLOOR_DB))] = np.nan
    _drop_short(m, int(MIN_NOTE / HOP))
    return m, lvl


MIDI_DIR = "midi"
MIDI_MANIFEST = "midi/manifest.json"
NO_NOTES = ("drums", "percussion", "fx")      # parts without pitched notes to show
BASIC_PITCH_PARTS = ("keyboard", "guitar", "strings", "synth", "other")   # chords: build(use_basic_pitch=True)
_PART_NAMES = {
    "vocals": "보컬", "backing_vocals": "코러스", "instrumental": "반주", "drums": "드럼", "bass": "베이스",
    "guitar": "기타", "keyboard": "건반", "percussion": "타악기", "strings": "현악", "synth": "신스",
    "fx": "효과음", "brass": "금관", "woodwinds": "목관", "other": "기타 음원",
}


def _read_midi_manifest(project: Project) -> dict:
    raw = read_json(project.root / MIDI_MANIFEST, None)
    if not isinstance(raw, dict) or not isinstance(raw.get("files"), dict):
        return {"schema_version": 1, "files": {}}
    return raw


def _write_midi_manifest(project: Project, manifest: dict) -> None:
    manifest["schema_version"] = 1
    write_json(project.root / MIDI_MANIFEST, manifest)


def to_song_time(t: float, pieces: list[dict], sr: int) -> float:
    """A time in the stem as Suno made it, moved to the song's time with the stem's alignment pieces (each
    piece was moved earlier by its `lag` samples)."""
    if not pieces:
        return t
    best = None
    for p in pieces:
        u = t - p["lag"] / sr
        if p["start"] <= u < p["end"]:
            return u
        d = min(abs(u - p["start"]), abs(u - p["end"]))
        if best is None or d < best[0]:
            best = (d, u)
    return best[1]


def midi_notes(path, pieces: list[dict], sr: int) -> list[dict]:
    """Notes of every pitched track of a Suno transcription, in song time."""
    from . import midi
    out = []
    for tr in midi.read(path):
        if tr["is_drum"]:
            continue
        for n in tr["notes"]:
            s, e = max(0.0, to_song_time(n["s"], pieces, sr)), to_song_time(n["e"], pieces, sr)
            if e > s:
                out.append({"s": round(s, 3), "e": round(e, 3), "pitch": n["pitch"], "vel": n["vel"]})
    out.sort(key=lambda n: (n["s"], n["pitch"]))
    return out


def build(project: Project, log=print, *, backend: str = "yin", use_basic_pitch: bool = False,
          allow_download: bool = False) -> dict | None:
    """Write melody.json: per stem part (or imported song-clock MIDI when stems.json is absent/partial), its
    notes from MIDI transcription (`midi/<part>.mid`) when present, else measured from vocal/bass stems.
    The vocal also gets its pitch contour. Returns None (and removes melody.json) when no part has notes.

    `backend` is the pitch tracker for what is measured (yin, swift-f0, auto; each measured track records it in
    `algorithm`). With `use_basic_pitch`, chord-instrument stems without a MIDI file (BASIC_PITCH_PARTS) are
    first transcribed with Basic Pitch into song-clock `midi/<part>.mid` (source "basic-pitch"), so they stay
    across rebuilds until new stems make them stale; the vocal is never transcribed this way."""
    stems = read_json(project.root / "stems.json") or {}
    sr = int(project.meta["sample_rate"])
    used = resolve_backend(backend)
    if use_basic_pitch:
        from . import transcribe
        transcribe.write_stem_midi(project, list(BASIC_PITCH_PARTS), allow_download=allow_download, log=log)
    manifest = _read_midi_manifest(project).get("files", {})
    tracks = []
    seen_parts: set[str] = set()
    for p in stems.get("parts", []):
        part = p["part"]
        if not p.get("file") or part in NO_NOTES:
            continue
        seen_parts.add(part)
        mid = project.root / MIDI_DIR / f"{part}.mid"
        t: dict = {"part": part, "name": p["name"]}
        if mid.exists() and not mid.is_symlink():
            raw = manifest.get(mid.name)
            meta_entry = raw if isinstance(raw, dict) else {}
            clock = meta_entry.get("clock", "stem")
            stem_stale = (
                clock == "stem"
                and meta_entry.get("stem_at") is not None
                and stems.get("at") is not None
                and meta_entry.get("stem_at") != stems.get("at")
            )
            if not stem_stale:
                pieces = (meta_entry.get("pieces") or p.get("pieces") or []) if clock == "stem" else []
                t["source"] = meta_entry.get("source", "suno")
                t["notes"] = midi_notes(mid, pieces, sr)
                if part == "vocals":                     # the sung line still shows over MIDI notes
                    m = contour(decode(project.root / p["file"], sr, 1)[:, 0], sr, part, backend=used)
                    t["contour"] = [None if np.isnan(v) else round(float(v), 2) for v in m]
                    t["algorithm"] = used
            elif part in TRACKED:
                t["source"] = "pitch"
                t.update(track(decode(project.root / p["file"], sr, 1)[:, 0], sr, part, backend=used))
            else:
                continue
        elif part in TRACKED:
            t["source"] = "pitch"
            t.update(track(decode(project.root / p["file"], sr, 1)[:, 0], sr, part, backend=used))
        else:
            continue
        if not t["notes"]:
            continue
        tracks.append(t)
        ps = [n["pitch"] for n in t["notes"]]
        how = {"suno": "Suno MIDI", "midi": "MIDI", "basic-pitch": "Basic Pitch"}.get(t["source"], "음높이를 재서")
        log(f"  {p['name']}: 음표 {len(ps)}개 ({how}), {name(min(ps))}~{name(max(ps))}")

    midi_dir = project.root / MIDI_DIR
    if midi_dir.is_dir():
        for mid in sorted(midi_dir.glob("*.mid")):
            if mid.is_symlink():
                continue
            part = mid.stem
            if part in seen_parts or part in NO_NOTES:
                continue
            raw = manifest.get(mid.name)
            meta_entry = raw if isinstance(raw, dict) else {}
            if stems.get("parts") and meta_entry.get("clock") != "song":
                continue   # orphan stem-clock MIDI when stems exist
            notes_list = midi_notes(mid, [], sr)
            if not notes_list:
                continue
            label = _PART_NAMES.get(part, part)
            src_kind = meta_entry.get("source", "midi")
            tracks.append({"part": part, "name": label, "source": src_kind, "notes": notes_list})
            ps = [n["pitch"] for n in notes_list]
            log(f"  {label}: 음표 {len(ps)}개 (MIDI), {name(min(ps))}~{name(max(ps))}")

    path = project.root / "melody.json"
    if not tracks:
        if path.exists():
            path.unlink()
        return None
    data = {"schema_version": 1, "at": now_iso(), "hop": HOP, "tracks": tracks}
    write_json(path, data)
    return data


def import_midi(project: Project, path_or_folder, log=print, *, skipped: list[str] | None = None) -> dict | None:
    """Stage a whole batch before publishing one file per part. A Suno folder is strict about
    matching stems. A bundle can also include independent song-clock SMFs and unmatched MIDI parts."""
    import shutil
    import tempfile
    from pathlib import Path
    from . import midi
    from .stems import _split_stem_part

    src = None if isinstance(path_or_folder, list) else Path(path_or_folder).expanduser()
    strict = src is not None and src.is_dir()
    if src is None:
        files = list(map(Path, path_or_folder))
    elif strict:
        files = sorted(f for f in src.iterdir() if f.suffix.lower() in (".mid", ".midi"))
    else:
        files = [src]
    if not files:
        raise ProjectError(tr("MIDI 파일이 없습니다: {path}", path=src))
    dest = safe_project_path(project.root, MIDI_DIR)
    dest.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".midi-stage-", dir=dest, ignore_cleanup_errors=True) as stage_dir:
        # Separate staging directories even for two exports whose GM split produces the same part.
        candidates: dict[str, list[tuple[int | None, Path, Path]]] = {}
        for index, f in enumerate(files):
            if f.is_symlink() or not f.is_file() or (strict and not f.resolve().is_relative_to(src.resolve())):
                raise ProjectError(tr("폴더 밖이나 심볼릭 링크 MIDI 파일은 가져올 수 없어요: {name}", name=f.name))
            if f.suffix.lower() not in (".mid", ".midi"):
                raise ProjectError(tr("MIDI 파일이 없습니다: {path}", path=f))
            parsed = _split_stem_part(f.name)
            if strict and not parsed:
                raise ProjectError(tr("파일 이름에서 악기를 알 수 없습니다: {name} (vocals.mid, keyboard.mid …)", name=f.name))
            try:
                tracks = midi.read(f) if parsed else []
                if parsed and not tracks:
                    raise midi.MidiError(tr("MIDI에 가져올 음표가 없어요."))
                if parsed and (strict or (len(tracks) == 1 and not tracks[0]["is_drum"])):
                    _, part, take = parsed
                    staged = Path(stage_dir) / f"{index}.mid"
                    shutil.copyfile(f, staged)
                    candidates.setdefault(part, []).append((take, staged, f))
                else:
                    for part, staged in midi.split_multitrack(f, Path(stage_dir) / str(index)).items():
                        candidates.setdefault(part, []).append((None, staged, f))
            except (midi.MidiError, OSError, IndexError, ZeroDivisionError) as e:
                raise ProjectError(tr("{name}: MIDI 파일을 읽지 못했습니다 ({error})", name=f.name, error=e)) from e

        with project.lock():
            safe_project_path(project.root, MIDI_DIR)
            stems = read_json(project.root / "stems.json") or {}
            present = {p["part"]: p for p in stems.get("parts", []) if p.get("file")}
            manifest = _read_midi_manifest(project)
            targets = {}
            for part, options in candidates.items():
                if strict and present and part not in present:
                    raise ProjectError(tr("{name}: 이 프로젝트의 악기별 소리에 {part}가 없습니다", name=options[0][2].name, part=part))
                entry = present.get(part, {})
                wanted = entry.get("take", 1)
                # Prefer the take selected for the audio. Never replace the same temporary file twice.
                chosen = min(options, key=lambda x: (x[0] != wanted, x[0] is None, x[0] or 0))
                for option in options:
                    if option is not chosen:
                        label = f"{option[2].name} ({part})"
                        log(tr("건너뛴 파일: {names}", names=label))
                        if skipped is not None:
                            skipped.append(label)
                take, staged, _ = chosen
                target = safe_project_path(project.root, f"{MIDI_DIR}/{part}.mid", allowed_subdirs=(MIDI_DIR,))
                targets[target] = staged
                stem_clock = bool(entry) and take is not None
                manifest["files"][target.name] = {
                    "clock": "stem" if stem_clock else "song", "source": "suno" if stem_clock else "midi",
                    "stem_at": stems.get("at") if stem_clock else None,
                    "pieces": (entry.get("pieces") or []) if stem_clock else [],
                }
            for target, staged in targets.items():
                _os.replace(staged, target)
            _write_midi_manifest(project, manifest)
            out = build(project, log)
    log(f"MIDI {len(candidates)}개: {', '.join(candidates)}")
    return out


NAMES = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]


def name(pitch: int) -> str:
    return f"{NAMES[pitch % 12]}{pitch // 12 - 1}"
