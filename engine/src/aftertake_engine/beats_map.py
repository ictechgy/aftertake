"""Find beats and key on the original song clock and persist them in tempo.json."""
from __future__ import annotations

from pathlib import Path

import numpy as np

from . import models
from .messages import t as tr
from .project import Project, ProjectError, decode, now_iso, read_json, write_json

BEAT_MODEL = "beat-this-onnx"
FALLBACK = "numpy-onset-v1"
SILENCE = 1e-5
PITCH_CLASSES = ("C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B")
KEY_PROFILES = {
    "major": np.array([6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88]),
    "minor": np.array([6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17]),
}


def krumhansl_key(audio: np.ndarray, sr: int) -> dict | None:
    """Correlate the song's STFT chroma with all 24 Krumhansl–Schmuckler profiles."""
    if len(audio) < sr or np.max(np.abs(audio)) < SILENCE:
        return None
    n_fft = 1 << min(len(audio).bit_length() - 1, (sr // 2).bit_length())
    frames = np.lib.stride_tricks.sliding_window_view(audio, n_fft, axis=0)[::n_fft // 2]
    window = np.hanning(n_fft + 1)[:-1]
    profile = np.zeros(n_fft // 2 + 1)
    for start in range(0, len(frames), 32):
        magnitude = np.abs(np.fft.rfft(frames[start:start + 32] * window, axis=-1))
        profile += magnitude.reshape(-1, magnitude.shape[-1]).sum(axis=0)
    freq = np.fft.rfftfreq(n_fft, 1 / sr)
    peaks = np.flatnonzero((profile[1:-1] > profile[:-2]) & (profile[1:-1] >= profile[2:])) + 1
    peaks = peaks[(freq[peaks] >= 45) & (freq[peaks] <= 2800) & (profile[peaks] > 0.015 * profile.max())]
    if not len(peaks):
        return None
    # Interpolate each spectral peak before assigning pitch classes, especially in the low register.
    left, mid, right = [np.log(profile[peaks + k] + 1e-12) for k in (-1, 0, 1)]
    offset = (left - right) / (2 * (left - 2 * mid + right))
    chroma_freq = (peaks + offset) * sr / n_fft
    pitch = np.rint(69 + 12 * np.log2(chroma_freq / 440)).astype(int) % 12
    chroma = np.bincount(pitch, weights=profile[peaks], minlength=12)
    chroma -= chroma.mean()
    norm = np.linalg.norm(chroma)
    if norm == 0:
        return None
    best = (-np.inf, 0, "major")
    for mode, weights in KEY_PROFILES.items():
        profile = weights - weights.mean()
        profile /= np.linalg.norm(profile)
        scores = np.array([chroma @ np.roll(profile, root) / norm for root in range(12)])
        root = int(np.argmax(scores))
        score = float(scores[root])
        if score > best[0]:
            best = score, root, mode
    score, root, mode = best
    return {"root": root, "mode": mode, "name": f"{PITCH_CLASSES[root]} {mode}", "confidence": round(score, 4)}


def _onsets(audio: np.ndarray, sr: int, hop: int) -> tuple[np.ndarray, np.ndarray]:
    """Positive spectral flux plus a bass-band envelope for downbeat accents."""
    n_fft = 1 << max(1, round(np.log2(sr * 0.04)))
    padded = np.pad(audio, ((n_fft // 2, n_fft // 2), (0, 0)))
    frames = np.lib.stride_tricks.sliding_window_view(padded, n_fft, axis=0)[::hop]
    window = np.hanning(n_fft + 1)[:-1]
    scale = 50 / (float(np.max(np.abs(audio))) * np.sqrt(n_fft))
    freq = np.fft.rfftfreq(n_fft, 1 / sr)
    bass_bins = (freq >= 30) & (freq <= 180)
    onset, bass = np.zeros(len(frames)), np.zeros(len(frames))
    before = np.zeros(n_fft // 2 + 1)
    for start in range(0, len(frames), 256):
        magnitude = np.abs(np.fft.rfft(frames[start:start + 256] * window, axis=-1))
        bands = np.log1p(scale * magnitude.mean(axis=1))
        change = np.maximum(0, np.diff(bands, axis=0, prepend=before[None]))
        onset[start:start + len(bands)] = change.mean(axis=1)
        bass[start:start + len(bands)] = change[:, bass_bins].sum(axis=1)
        before = bands[-1]
    return np.maximum(0, onset - np.median(onset)), bass


def _beat_track(audio: np.ndarray, sr: int) -> tuple[np.ndarray, np.ndarray]:
    hop = max(1, round(sr * 0.01))
    fps = sr / hop
    onset, bass = _onsets(audio, sr, hop)
    if onset.max() < 1e-4:
        return np.array([]), np.array([])
    centered = onset - onset.mean()
    size = 1 << ((2 * len(onset) - 1).bit_length())
    corr = np.fft.irfft(np.abs(np.fft.rfft(centered, n=size)) ** 2, n=size) / np.dot(centered, centered)
    lags = np.arange(round(fps * 60 / 220), min(len(onset) // 2, round(fps * 60 / 50)) + 1)
    preference = np.exp(-0.5 * (np.log2((fps * 60 / lags) / 120) / 0.75) ** 2)
    period = int(lags[np.argmax(corr[lags] * preference)])
    if corr[period] < 0.12:
        return np.array([]), np.array([])

    # Each beat's score includes its most plausible predecessor. Small tempo changes can follow the audio.
    offsets = np.arange(round(period * 0.55), round(period * 1.55) + 1)
    transition = 4 * np.log(offsets / period) ** 2
    strength = np.minimum(onset / np.quantile(onset[onset > 0], 0.95), 3)
    scores, predecessor = strength.copy(), np.full(len(onset), -1, dtype=int)
    for i in range(offsets[0], len(onset)):
        prior = i - offsets
        count = np.searchsorted(offsets, i, side="right")
        values = scores[prior[:count]] - transition[:count]
        ix = np.argmax(values)
        if values[ix] > 0:
            scores[i] += values[ix]
            predecessor[i] = prior[ix]
    positions = []
    i = int(np.argmax(scores))
    while i >= 0:
        positions.append(i)
        i = predecessor[i]
    positions = np.asarray(positions[::-1], dtype=int)
    strong = np.flatnonzero(strength[positions] >= 0.12)
    if len(strong) < 3:
        return np.array([]), np.array([])
    positions = positions[strong[0]:strong[-1] + 1]
    phase = 0
    if len(positions) >= 8:
        accents = np.array([np.mean(bass[positions[k::4]]) for k in range(4)])
        if accents.max() > 1.15 * np.median(accents):
            phase = int(np.argmax(accents))
    times = positions / fps
    return times, times[phase::4]


def _beat_this(audio: np.ndarray, model_path: Path, ort) -> tuple[np.ndarray, np.ndarray]:
    """Run the Beat This! export with its 22.05 kHz log-mel frontend and peak postprocessing."""
    n_fft, hop, fps = 1024, 441, 50
    filters = model_path.with_name("mel-filterbank.bin")
    if filters.is_file():
        mel = np.fromfile(filters, dtype="<f4").reshape(n_fft // 2 + 1, 128)
    else:
        mel = np.load(model_path.with_name("mel_filter.npy"), allow_pickle=False)
        if mel.shape == (128, n_fft // 2 + 1):
            mel = mel.T
    session = ort.InferenceSession(str(model_path), providers=["CPUExecutionProvider"])
    spec_input = session.get_inputs()[0]
    frames_per_window = spec_input.shape[-2]
    if not isinstance(frames_per_window, int):
        frames_per_window = 1500
    border = 6
    step = frames_per_window - 2 * border
    mono = audio.mean(axis=1)
    padded = np.pad(mono, n_fft // 2, mode="reflect")
    frames = np.lib.stride_tricks.sliding_window_view(padded, n_fft)[::hop]
    window = np.hanning(n_fft + 1)[:-1].astype(np.float32)
    beat_logits, downbeat_logits = np.zeros(len(frames)), np.zeros(len(frames))
    for start in range(0, len(frames), step):
        first = max(0, start - border)
        end = min(len(frames), start + step + border)
        mag = np.abs(np.fft.rfft(frames[first:end] * window, axis=1)) / np.float32(np.sqrt(n_fft))
        spec = np.log1p(1000 * (mag @ mel)).astype(np.float32)
        before = first - start + border
        batch = np.zeros((1, frames_per_window, 128), dtype=np.float32)
        batch[0, before:before + len(spec)] = spec
        beat, downbeat = session.run(["beat", "downbeat"], {spec_input.name: batch})
        count = min(step, len(frames) - start)
        beat_logits[start:start + count] = np.asarray(beat).reshape(-1)[border:border + count]
        downbeat_logits[start:start + count] = np.asarray(downbeat).reshape(-1)[border:border + count]

    def peaks(logits):
        windows = np.lib.stride_tricks.sliding_window_view(np.pad(logits, 3, constant_values=-np.inf), 7)
        found = np.flatnonzero((logits > 0) & (logits == windows.max(axis=1)))
        return found[np.r_[True, np.diff(found) > 1]] if len(found) else found

    beats = peaks(beat_logits)
    if not len(beats):
        return np.array([]), np.array([])
    downbeats = peaks(downbeat_logits)
    right = np.minimum(np.searchsorted(beats, downbeats), len(beats) - 1)
    left = np.maximum(0, right - 1)
    nearest = np.where(abs(beats[left] - downbeats) <= abs(beats[right] - downbeats), left, right)
    return beats / fps, np.unique(beats[nearest]) / fps


def _times(values, duration: float) -> list[float]:
    return sorted({round(float(t), 4) for t in values if np.isfinite(t) and 0 <= t < duration})


def _bpm(beats: list[float]) -> float | None:
    return round(float(60 / np.median(np.diff(beats))), 2) if len(beats) >= 2 else None


def _bars(beats: list[float], downbeats: list[float], duration: float, bpm: float | None) -> list[dict]:
    if bpm is None:
        return []
    bars = []
    for index, start in enumerate(downbeats):
        end = downbeats[index + 1] if index + 1 < len(downbeats) else min(duration, start + 240 / bpm)
        local = _bpm([t for t in beats if start <= t <= end])
        bars.append({"bar": index + 1, "start": start, "end": round(end, 4), "bpm": local or bpm})
    return bars


def analyze_beats(project: Project, *, force: bool = False, allow_download: bool = False, _onnx_runner=None) -> dict:
    """Analyze the original PCM; a supplied ONNX runner receives (audio, sr) and returns beat/downbeat times."""
    path = project.root / "tempo.json"
    source = project.audio_path
    audio_sha = models.sha256_file(source)
    model_path, model_sha, ort = None, None, None
    if _onnx_runner is not None:
        model_sha = getattr(_onnx_runner, "model_sha", None)
    else:
        try:
            import onnxruntime as ort
        except ImportError:
            pass
        if ort is not None and (allow_download or models.model_status(BEAT_MODEL)["cached"]):
            model_path = models.resolve_model(BEAT_MODEL, allow_download=allow_download)
            model_sha = models.sha256_file(model_path)
    algorithm = BEAT_MODEL if _onnx_runner is not None or model_path is not None else FALLBACK
    if not force:
        try:
            cached = read_json(path)
        except ValueError:
            cached = None
        if (isinstance(cached, dict) and cached.get("schema_version") == 1
                and cached.get("audio_sha256") == audio_sha and cached.get("algorithm") == algorithm
                and cached.get("model_sha") == model_sha):
            return cached

    meta = project.meta
    sr, ch = int(meta["sample_rate"]), int(meta["channels"])
    audio = decode(source, sr, ch)
    duration = len(audio) / sr
    beat_times, downbeat_times, key = [], [], None
    if duration >= 1.5 and np.isfinite(audio).all() and np.max(np.abs(audio)) >= SILENCE:
        key = krumhansl_key(audio, sr)
        if _onnx_runner is not None:
            beats, downbeats = _onnx_runner(audio, sr)
        elif model_path is not None:
            try:
                analysis_audio = audio if sr == 22050 else decode(source, 22050, ch)
                beats, downbeats = _beat_this(analysis_audio, model_path, ort)
            except Exception as exc:
                raise ProjectError(tr("Beat This! 모델로 박자를 분석하지 못했어요: {error}", error=exc)) from exc
        else:
            beats, downbeats = _beat_track(audio, sr)
        beat_times, downbeat_times = _times(beats, duration), _times(downbeats, duration)
    bpm = _bpm(beat_times)
    result = {"schema_version": 1, "at": now_iso(), "audio_sha256": audio_sha, "algorithm": algorithm,
              "model_sha": model_sha, "bpm": bpm, "time_signature": "4/4", "key": key,
              "beats": beat_times, "downbeats": downbeat_times,
              "bars": _bars(beat_times, downbeat_times, duration, bpm)}
    with project.lock():
        if models.sha256_file(project.audio_path) != audio_sha:
            raise ProjectError(tr("박자 분석 중 원곡 파일이 바뀌었어요. 다시 분석해 주세요."))
        write_json(path, result)
    return result


def verify_beat_alignment(song_project: Project, beat_project: Project) -> dict:
    """Compare the song to the beat document's tempo and four-beat bar clock."""
    from .beat import _frame, _read_doc

    beat = _read_doc(beat_project.root / "beat.json", beat_project.root.name)
    if beat is None:
        raise ProjectError(tr("beat.json이 아직 없어요: {slug}", slug=beat_project.root.name))
    beat_bpm, expected_bars, _ = _frame(beat)
    tempo = read_json(song_project.root / "tempo.json")
    if not tempo or (tempo.get("audio_sha256")
                     and tempo["audio_sha256"] != models.sha256_file(song_project.audio_path)):
        tempo = analyze_beats(song_project)
    song_bpm = tempo.get("bpm")
    duration = float(song_project.meta["duration"])
    bar_s = 240 / beat_bpm
    song_bars = duration / bar_s
    group_bars = max(8, round(song_bars / 8) * 8)

    vocal_starts = [w["s"] for w in song_project.words()]
    vocal_starts.extend(line["start"] + song_project.lyrics_offset for line in song_project.lyrics.get("lines", [])
                        if not line.get("words") and isinstance(line.get("start"), (int, float)))
    melody = read_json(song_project.root / "melody.json", {}) or {}
    vocal_starts.extend(n["s"] for track in melody.get("tracks", []) if track.get("part") == "vocals"
                        for n in track.get("notes", []))
    first = min((max(0.0, float(t)) for t in vocal_starts if np.isfinite(t)), default=None)
    early = first is not None and first <= 0.2
    return {"song_bpm": song_bpm, "beat_bpm": beat_bpm,
            "bpm_diff": None if song_bpm is None else round(abs(song_bpm - beat_bpm), 2),
            "duration_s": round(duration, 4), "expected_duration_s": round(expected_bars * bar_s, 4),
            "song_bars": round(song_bars, 3), "expected_bars": expected_bars,
            "bar_ratio": round(song_bars / expected_bars, 4) if expected_bars else None,
            "eight_bar_aligned": bool(abs(song_bars - group_bars) <= 0.25),
            "first_vocal_s": None if first is None else round(first, 3), "early_vocal": early,
            "warnings": [tr("보컬이 시작 후 0.2초 이내에 들어와요.")] if early else []}
