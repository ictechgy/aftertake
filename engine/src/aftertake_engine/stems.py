"""Stems (악기별 소리): per-instrument copies of the song, lined up with the original.

Suno's Get Stems makes them (through the official API, by the AI session, after the user agrees to the cost).
They are generative: they need not add up to the mix, their phase need not match the part inside it, and the
mix is limited while they are not. So:

- the original stays the reference. Listening plays `base·original + Σ coef·stem` (만 듣기, 빼기); all parts in
  is the original itself.
- a fix on one stem never adds the stem's waveform. `guided` takes the gain the fix gave the stem in each STFT
  bin and turns the mix down by it, weighted by that stem's share of the bin. An unchanged stem gives back the
  original exactly.
- trust is judged on loudness shape, not phase: how well the stem's band energies follow the mix's over time
  (`mag_r`). Song-wide it decides whether a part can be fixed on at all (`fix`); per mark, whether this spot.
"""
from __future__ import annotations

import hashlib
import os
import re
import shutil
import tempfile
import uuid
from pathlib import Path, PurePosixPath

import numpy as np

from . import _os, models
from .messages import t as tr
from .project import Project, ProjectError, decode, encode, now_iso, read_json, safe_project_path, write_json

class SampleLockRefused(ProjectError):
    """Raised when lossless sample-locked external stem verification refuses the candidate set."""


PARTS = {
    "vocals": "보컬", "backing_vocals": "코러스", "instrumental": "반주", "drums": "드럼", "bass": "베이스",
    "guitar": "기타", "keyboard": "건반", "percussion": "타악기", "strings": "현악", "synth": "신스",
    "fx": "효과음", "brass": "금관", "woodwinds": "목관", "other": "기타 음원",
}
ORDER = list(PARTS)
VOCAL_SPLIT = frozenset({"vocals", "instrumental"})
FOUR_STEM_SPLIT = frozenset({"vocals", "drums", "bass", "other"})
SIX_STEM_SPLIT = frozenset({"vocals", "drums", "bass", "guitar", "keyboard", "other"})
COMPLETE_SETS = (VOCAL_SPLIT, FOUR_STEM_SPLIT, SIX_STEM_SPLIT)
# source.provider of a split made on this computer (stems_local: MLX on Apple silicon, else ONNX Runtime). Its
# remainder is the mix less the other parts, so the parts sum back to the mix.
LOCAL_PROVIDERS = frozenset({"local-mlx", "local-onnx"})


def local_split(source: dict | None) -> bool:
    """Whether stems.json's `source` is a local split (stems_local), whichever runtime made it."""
    return isinstance(source, dict) and source.get("provider") in LOCAL_PROVIDERS


_GENERATION_NAME = re.compile(r"(.+)-([0-9a-f]{6})")
# the band each part is lined up in (broadband correlation locks onto the snare)
BANDS = {"vocals": (300, 4000), "backing_vocals": (300, 4000), "bass": (40, 200)}
DEFAULT_BAND = (100, 8000)
MAX_LAG = 0.1          # seconds searched each way for a stem's delay (more can lock onto the next phrase)
SILENT_DB = -45.0      # a part this far under the mix is a part the song doesn't have
FIX_MAG_R = 0.7        # song-wide loudness-shape match a part needs before a fix may be made on it
DRIFT_MS = 5.0         # median distance of the loud blocks' delays from the global one, in ms
MARK_REFUSE = 0.6      # per mark: under this the stem does not follow the song there; the fix is refused
MARK_WARN = 0.8        # per mark: under this the fix is made with a warning
MIN_PIECE = 3.0        # seconds: shorter pieces are not believed
SAME_LAG = 24          # samples (0.5 ms): delays closer than this are one piece
MOVE_MARGIN = 0.15     # how much better a block must fit away from the stem's usual delay before it moves
GAIN_LIMIT = 2.0       # a stem's level is matched within ±6 dB: Suno makes the parts at their level in the song
MAX_CUT_DB = 12.0      # a stem card never turns a bin of the song down by more than this


def _canonical_part(part: str) -> str:
    return "keyboard" if part == "piano" else part


_ALIASES = {
    "vocal": "vocals", "lead_vocals": "vocals", "lead_vocal": "vocals", "background_vocals": "backing_vocals",
    "backing_vocal": "backing_vocals", "backingvocals": "backing_vocals", "bgv": "backing_vocals",
    "no_vocals": "instrumental", "no_vocal": "instrumental", "accompaniment": "instrumental",
    "music": "instrumental", "inst": "instrumental",
    "drum": "drums", "keys": "keyboard", "keyboards": "keyboard", "guitars": "guitar",
    "electric_guitar": "guitar", "acoustic_guitar": "guitar",
    "e_guitar": "guitar", "ac_guitar": "guitar",
    "string": "strings", "synthesizer": "synth", "synths": "synth",
    "wind": "woodwinds", "winds": "woodwinds", "woodwind": "woodwinds",
    "sound_effects": "fx", "sfx": "fx", "perc": "percussion",
    "pitched_perc": "percussion", "pitched_percussion": "percussion",
    "sitar": "other",
}
_SUBPART_ALIASES = {
    "electric_guitar": "electric_guitar",
    "acoustic_guitar": "acoustic_guitar",
    "e_guitar": "electric_guitar",
    "ac_guitar": "acoustic_guitar",
    "piano": "piano",
    "keys": "keys",
    "keyboards": "keys",
}
STEM_EXTENSIONS = {".wav", ".mp3", ".flac", ".m4a", ".aiff", ".aif"}
LOSSLESS_STEM_EXTENSIONS = {".wav", ".flac", ".aiff", ".aif"}


def _split_stem_part_detail(name: str) -> tuple[str, str, int, str | None] | None:
    """Return title, canonical part, take, and distinguishing subpart when complementary."""
    raw_stem = Path(name).stem.strip()
    for m in re.finditer(r"\(([^()]+)\)", raw_stem):
        raw_key = re.sub(r"[\s_-]+", "_", m.group(1).strip().casefold())
        key = _canonical_part(raw_key)
        canonical = _ALIASES.get(key, key)
        if canonical in PARTS:
            title = raw_stem[:m.start()].rstrip(" -_")
            suffix = raw_stem[m.end():].strip()
            take = 1
            if suffix and (tm := re.fullmatch(
                r"(?:[\s_-]*\(\s*(?:take\s*)?(\d+)\s*\)|[\s_-]*take[\s_-]*(\d+)|[\s_-]+(\d+))",
                suffix,
                re.I,
            )):
                take = int(tm[1] or tm[2] or tm[3])
            return title, canonical, take, _SUBPART_ALIASES.get(raw_key)

    stem = raw_stem
    take = 1
    if match := re.search(r"(?:[\s_-]*\(\s*(?:take\s*)?(\d+)\s*\)|[\s_-]*(?:take[\s_-]*)?(\d+))$", stem, re.I):
        take = int(match[1] or match[2])
        stem = stem[:match.start()].strip()
    labels = [("", stem)]
    labels.extend((stem[:m.start()], stem[m.end():]) for m in re.finditer(r"\s*[_–—-]\s*", stem))
    for title, label in labels:
        raw_key = re.sub(r"[\s_-]+", "_", label.strip().casefold())
        key = _canonical_part(raw_key)
        canonical = _ALIASES.get(key, key)
        if canonical in PARTS:
            return title, canonical, take, _SUBPART_ALIASES.get(raw_key)
    return None


def _split_stem_part(name: str) -> tuple[str, str, int] | None:
    """Return title, canonical part and take. Only a whole label or a delimited suffix is a part."""
    detail = _split_stem_part_detail(name)
    return detail[:3] if detail is not None else None


def _part_of(name: str) -> tuple[str, int]:
    if parsed := _split_stem_part(name):
        return parsed[1:]
    raise ProjectError(tr("이름을 알아볼 수 있는 스템이 없어요: {names}", names=name))


def _mid(x: np.ndarray) -> np.ndarray:
    """(L+R)/2: a side-only or flipped part does not vanish from it the way it can from a plain sum."""
    return x.astype(np.float64).mean(axis=1)


def _bandpass(m: np.ndarray, sr: int, band) -> np.ndarray:
    """The band of a mono signal (the same mask as split_band), on an FFT padded to a power of two: a song
    length is rarely a fast FFT size, and the zero padding keeps the ends from wrapping into each other."""
    from .bands import band_mask
    n = len(m)
    size = 1 << max(1, (2 * n - 1).bit_length() - 1)
    if size < n + sr // 10:
        size *= 2
    spec = np.fft.rfft(m.astype(np.float64), size)
    return np.fft.irfft(spec * band_mask(size, sr, *band), size)[:n]


def db(x: np.ndarray) -> float:
    return float(10 * np.log10(np.mean(np.asarray(x, np.float64) ** 2) + 1e-20))


def global_lag(mix: np.ndarray, stem: np.ndarray, sr: int, band=DEFAULT_BAND,
               max_lag: float = MAX_LAG) -> dict:
    """The stem's delay against the mix, from the band-limited mids. {lag (samples the stem runs late), r (the
    normalised peak), locked (a clear peak: |r| >= 0.35 and 1.5x the best one more than 10 ms away), flip}."""
    a, b = _bandpass(_mid(mix), sr, band), _bandpass(_mid(stem), sr, band)
    n = len(a) + len(b)
    size = 1 << (n - 1).bit_length()
    corr = np.fft.irfft(np.fft.rfft(a, size) * np.conj(np.fft.rfft(b, size)), size)
    k = int(max_lag * sr)
    lags = np.concatenate([np.arange(0, k + 1), np.arange(-k, 0)])
    vals = np.concatenate([corr[:k + 1], corr[-k:]])
    i = int(np.argmax(np.abs(vals)))
    norm = np.sqrt(np.sum(a * a) * np.sum(b * b)) + 1e-12
    r = float(vals[i] / norm)
    far = np.abs(lags - lags[i]) > int(0.01 * sr)
    rival = float(np.max(np.abs(vals[far]))) / norm if far.any() else 0.0
    locked = bool(abs(r) >= 0.35 and abs(r) >= 1.5 * rival)
    return {"lag": -int(lags[i]) if locked else 0, "r": round(r, 3), "rival": round(rival, 3), "locked": locked,
            "flip": bool(locked and r < 0)}


def shift(stem: np.ndarray, lag: int, length: int) -> np.ndarray:
    """The stem moved earlier by `lag` samples (later when negative), cut or padded to `length`."""
    if lag > 0:
        stem = stem[lag:]
    elif lag < 0:
        stem = np.concatenate([np.zeros((-lag, stem.shape[1]), np.float32), stem])
    out = np.zeros((length, stem.shape[1]), np.float32)
    n = min(length, len(stem))
    out[:n] = stem[:n]
    return out


def _block_lag(a: np.ndarray, b: np.ndarray, s0: int, n: int, k: int,
               ref_lag: int | None = None) -> tuple[int, float] | tuple[int, float, float] | None:
    """Delay (samples the stem runs late) and normalised peak of stem block b[s0:s0+n] against a, ±k.
    With `ref_lag`, also the normalised correlation at that delay."""
    if s0 - k < 0 or s0 + n + k > len(a):
        return None
    seg = b[s0:s0 + n]
    es = float(np.dot(seg, seg))
    if es <= 0:
        return None
    ref = a[s0 - k:s0 + n + k]
    size = 1 << (len(ref) + n - 1).bit_length()
    c = np.fft.irfft(np.fft.rfft(ref, size) * np.conj(np.fft.rfft(seg, size)), size)[:2 * k + 1]
    seg_ref = ref
    j = int(np.argmax(np.abs(c)))
    norm = np.sqrt(es * float(np.dot(seg_ref[j:j + n], seg_ref[j:j + n]))) + 1e-12
    if ref_lag is None:
        return k - j, float(c[j] / norm)
    j0 = k - ref_lag
    norm0 = np.sqrt(es * float(np.dot(seg_ref[j0:j0 + n], seg_ref[j0:j0 + n]))) + 1e-12
    return k - j, float(c[j] / norm), float(c[j0] / norm0)


def time_map(mix: np.ndarray, stem: np.ndarray, sr: int, band=DEFAULT_BAND, search: float = 0.1,
             block: float = 2.0, hop: float = 1.0, min_r: float = 0.4) -> list[dict]:
    """Where the stem sits against the mix, piece by piece: [{start, end, lag}] (seconds, samples late).

    Suno's stems can be lined up for most of the song and ~50 ms late in some stretches (seen on 「네가
    불행했음 좋겠어」: 40-60 s and 130-195 s), as if those stretches were made apart. Each 2 s block gets its
    own delay where the match is clear (|r| >= min_r); blocks without one take their neighbours'; runs of the
    same delay become pieces, and each change is placed to the nearest 0.25 s by which delay fits better there."""
    a, b = _bandpass(_mid(mix), sr, band), _bandpass(_mid(stem), sr, band)
    n, h, k = int(block * sr), int(hop * sr), int(search * sr)
    level = np.sqrt(np.mean(b ** 2)) + 1e-12
    starts = list(range(k, max(k + 1, len(b) - n - k), h))
    lags: list[int | None] = []
    blocks = []
    for s0 in starts:
        seg = b[s0:s0 + n]
        blocks.append(_block_lag(a, b, s0, n, k, ref_lag=0) if np.sqrt(np.mean(seg ** 2)) >= level * 0.2 else None)
    clear = [g[0] for g in blocks if g and abs(g[1]) >= min_r]
    home = int(np.median(clear)) if clear else 0
    for s0, got in zip(starts, blocks):
        if not got or abs(got[1]) < min_r:
            lags.append(None)
            continue
        lag, r = got[0], abs(got[1])
        if abs(lag - home) > SAME_LAG:
            # a block away from where most of the stem sits must fit clearly better there; a periodic part
            # (the bass) otherwise locks onto a repeat ~0.1 s away
            r_home = abs(_block_lag(a, b, s0, n, k, ref_lag=home)[2])
            if r - r_home < MOVE_MARGIN:
                lag = home
        lags.append(lag)
    known = [i for i, v in enumerate(lags) if v is not None]
    if len(known) < max(3, len(lags) // 10):
        # too few clear blocks to say where the stem sits: leave it where it is; mag_r judges it
        return [{"start": 0.0, "end": round(len(stem) / sr, 3), "lag": 0}]
    for i in range(len(lags)):                       # fill the gaps from the nearest known block
        if lags[i] is None:
            lags[i] = lags[min(known, key=lambda j: abs(j - i))]
    # one odd block between two that agree is noise, not a piece
    for i in range(1, len(lags) - 1):
        if abs(lags[i - 1] - lags[i + 1]) <= SAME_LAG and abs(lags[i] - lags[i - 1]) > SAME_LAG:
            lags[i] = lags[i - 1]
    pieces = [[0, lags[0]]]                          # [start sample, lag]
    for i in range(1, len(lags)):
        if abs(lags[i] - pieces[-1][1]) > SAME_LAG:
            pieces.append([starts[i], lags[i]])
    # a piece under MIN_PIECE is a block straddling a change (or a repeat fooling the search): fold it into
    # the piece before it; the change itself is placed below
    p = 1
    while p < len(pieces):
        end = pieces[p + 1][0] if p + 1 < len(pieces) else len(b)
        if end - pieces[p][0] < MIN_PIECE * sr:
            del pieces[p]
            if p < len(pieces) and abs(pieces[p][1] - pieces[p - 1][1]) <= SAME_LAG:
                del pieces[p]                        # the neighbours now agree: one piece
        else:
            p += 1
    # place each change: over fine 0.25 s blocks across the overlap, where the blocks after it fit the new
    # delay better than the old by the most (one quiet block cannot move it)
    fine = int(0.25 * sr)
    for p in range(1, len(pieces)):
        old, new = pieces[p - 1][1], pieces[p][1]
        # never before the previous change, never past the next piece's own start
        lo = max(pieces[p - 1][0] + fine, pieces[p][0] - n)
        hi = min(len(b) - fine, pieces[p][0] + n, pieces[p + 1][0] - fine if p + 1 < len(pieces) else len(b))
        spots, gain = [], []
        for s0 in range(lo, hi, fine):
            seg, e = b[s0:s0 + fine], float(np.dot(b[s0:s0 + fine], b[s0:s0 + fine]))
            if e <= 0 or s0 - max(abs(old), abs(new)) < 0 or s0 + fine + max(abs(old), abs(new)) > len(a):
                continue
            fit = lambda lag: abs(float(np.dot(a[s0 - lag:s0 - lag + fine], seg)))   # noqa: E731
            spots.append(s0)
            gain.append(fit(new) - fit(old))
        if spots:
            after = np.cumsum(gain[::-1])[::-1]          # what switching at each spot gains from there on
            pieces[p][0] = spots[int(np.argmax(after))]
    pieces = [q for i, q in enumerate(pieces) if i == 0 or q[0] > pieces[i - 1][0]]
    out = []
    for p, (s0, lag) in enumerate(pieces):
        end = pieces[p + 1][0] if p + 1 < len(pieces) else len(stem)
        out.append({"start": round(s0 / sr, 3), "end": round(end / sr, 3), "lag": int(lag)})
    return out


def apply_map(stem: np.ndarray, pieces: list[dict], length: int, sr: int, xfade: float = 0.01) -> np.ndarray:
    """The stem with each piece moved by its own delay (earlier by `lag`), joined with short crossfades
    centred on each change (the weights of neighbouring pieces always add up to 1)."""
    out = np.zeros((length, stem.shape[1]), np.float32)
    total = np.zeros(length, np.float32)
    k = max(1, int(xfade * sr))
    t = np.arange(length)
    for p in pieces:
        a, b = int(round(p["start"] * sr)), int(round(p["end"] * sr))
        w = np.ones(length, np.float32)
        if a > 0:
            w = np.minimum(w, np.clip((t - (a - k)) / (2 * k), 0, 1))
        if b < length:
            w = np.minimum(w, np.clip(((b + k) - t) / (2 * k), 0, 1))
        lo, hi = max(0, a - k), min(length, b + k)
        if hi > lo:
            out[lo:hi] += shift(stem, p["lag"], length)[lo:hi] * w[lo:hi, None]
            total[lo:hi] += w[lo:hi]
    # the weights already add up to 1 where pieces meet; dividing keeps it so even if two changes crowd
    return out / np.maximum(total, 1e-6)[:, None]


def _band_energies(m: np.ndarray, sr: int, band, n: int = 2048) -> np.ndarray:
    """(frames, sub-bands) energies in dB: third-octave-ish sub-bands across `band`, hop n/2."""
    hop = n // 2
    frames = 1 + max(0, len(m) - n) // hop
    if frames < 2:
        return np.zeros((0, 0))
    idx = np.arange(n)[None, :] + hop * np.arange(frames)[:, None]
    spec = np.abs(np.fft.rfft(m[idx] * np.hanning(n)[None, :], axis=1)) ** 2
    f = np.fft.rfftfreq(n, 1 / sr)
    edges = np.geomspace(band[0], band[1], max(2, int(np.log2(band[1] / band[0]) * 3)) + 1)
    cols = [spec[:, (f >= lo) & (f < hi)].sum(axis=1) for lo, hi in zip(edges, edges[1:]) if ((f >= lo) & (f < hi)).any()]
    return 10 * np.log10(np.stack(cols, axis=1) + 1e-12)


def mag_r(mix: np.ndarray, stem: np.ndarray, sr: int, band=DEFAULT_BAND, n: int = 2048) -> float | None:
    """How well the stem's loudness follows the mix's over time in `band`, phase aside: per sub-band, the
    correlation of the two energy curves (dB) over the frames where the stem sounds, averaged over the
    sub-bands where the stem has something, weighted by its energy there. A sub-band only another part plays
    (a hi-hat above the voice) does not count against the stem. None when the stem is silent."""
    a, b = _band_energies(_mid(mix), sr, band, n), _band_energies(_mid(stem), sr, band, n)
    if a.size == 0 or b.size == 0:
        return None
    live = b.max(axis=1) > b.max() - 50                  # frames where the stem has something
    if live.sum() < 4:
        return None
    a, b = a[live], b[live]
    mean_b = 10 * np.log10((10 ** (b / 10)).mean(axis=0) + 1e-20)
    use = mean_b >= mean_b.max() - 30                    # sub-bands where the stem plays
    rs, ws = [], []
    for j in np.flatnonzero(use):
        x, y = a[:, j], b[:, j]
        if x.std() < 1e-6 or y.std() < 1e-6:
            continue
        rs.append(float(np.corrcoef(x, y)[0, 1]))
        ws.append(float(10 ** (mean_b[j] / 10)))
    if not rs:
        return None
    return float(np.average(rs, weights=ws))


def fit_gain(mix: np.ndarray, stem: np.ndarray) -> float:
    """Least-squares gain of the stem in the mix over both channels: argmin |mix - g·stem|²."""
    s = stem.astype(np.float64)
    den = float(np.sum(s * s))
    return float(np.sum(mix.astype(np.float64) * s) / den) if den > 0 else 0.0


def level_gain(mix: np.ndarray, stem: np.ndarray, sr: int, band, locked: bool) -> float:
    """The scalar that brings the stem to its level in the mix. Phase-locked: the waveform least squares
    (unbiased by the other parts). Otherwise: from band energies on the stem's louder half of the frames,
    taking the lower quartile of mix/stem so the other parts in the band inflate it less."""
    if locked:
        g = fit_gain(_bandpass(_mid(mix), sr, band)[:, None], _bandpass(_mid(stem), sr, band)[:, None])
        if g > 0:
            return g
    a, b = _band_energies(_mid(mix), sr, band), _band_energies(_mid(stem), sr, band)
    if b.size == 0:
        return 1.0
    ea, eb = (10 ** (a / 10)).sum(axis=1), (10 ** (b / 10)).sum(axis=1)
    loud = eb >= np.median(eb)
    if not loud.any() or eb[loud].max() <= 0:
        return 1.0
    return float(np.sqrt(np.percentile(ea[loud] / np.maximum(eb[loud], 1e-20), 25)))


def block_drift_ms(mix: np.ndarray, stem: np.ndarray, sr: int, band, block: float = 10.0,
                   search: float = 0.02) -> float | None:
    """Median distance (ms) of the loud 10 s blocks' own delays from 0, for an already lined-up stem."""
    n, k = int(block * sr), int(search * sr)
    a, b = _bandpass(_mid(mix), sr, band), _bandpass(_mid(stem), sr, band)
    level = np.sqrt(np.mean(b ** 2)) + 1e-12
    lags = []
    for s0 in range(k, len(b) - n - k, n):
        if np.sqrt(np.mean(b[s0:s0 + n] ** 2)) < level * 0.5:
            continue
        got = _block_lag(a, b, s0, n, k)
        if got and abs(got[1]) >= 0.2:
            lags.append(abs(got[0]) / sr * 1000)
    return round(float(np.median(lags)), 2) if lags else None


def measure(mix: np.ndarray, raw: np.ndarray, sr: int, part: str) -> dict:
    """Line one raw stem up with the mix and judge it. Returns the shifted, level-matched stem under "audio"."""
    band = BANDS.get(part, DEFAULT_BAND)
    lagged = global_lag(mix, raw, sr, band)
    pieces = time_map(mix, raw, sr, band)
    s = apply_map(raw, pieces, len(mix), sr)
    locked = lagged["locked"] or len(pieces) > 1
    if lagged["flip"]:
        s = -s
    # an unlocked quiet part shares its band with louder ones: the energy ratio would lift it to their level
    gain = float(np.clip(level_gain(mix, s, sr, band, locked), 1 / GAIN_LIMIT, GAIN_LIMIT))
    s = (s * gain).astype(np.float32)
    shape = mag_r(mix, s, sr, band)
    drift = block_drift_ms(mix, s, sr, band)
    fix = shape is not None and shape >= FIX_MAG_R and (drift is None or drift <= DRIFT_MS)
    return {"audio": s, "lag": lagged["lag"], "r": lagged["r"], "rival": lagged["rival"], "locked": locked,
            "flip": lagged["flip"], "pieces": pieces,
            "gain": round(gain, 3), "mag_r": None if shape is None else round(shape, 3), "drift_ms": drift,
            "fix": bool(fix)}


def _audio_sha256(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while chunk := f.read(1 << 20):
            h.update(chunk)
    return h.hexdigest()


def stems_match_audio(project: Project, data: dict | None = None) -> bool:
    """Whether `stems.json` was derived from the current `project.audio_path`."""
    data = read(project) if data is None else data
    if not isinstance(data, dict):
        return False
    parts = data.get("parts") or []
    if parts and all(isinstance(p, dict) and p.get("stale") for p in parts):
        return False
    recorded = data.get("audio_sha256")
    if recorded is None:
        return True
    audio = project.audio_path
    return audio.is_file() and recorded == _audio_sha256(audio)


def _source_version(project: Project) -> tuple[Path, int, int, int, int]:
    path = project.audio_path
    info = path.stat()
    return path, info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns


# -- the previous stems, kept once ------------------------------------------------------------------------
# A local split that replaces Suno stems (paid for in credits), or a split with fewer parts than the one it
# replaces, first puts the stems it replaces in stems/.backup/ (their stems.json and WAVs): one slot, the
# newest replaced set. restore_stems_backup puts them back.
BACKUP = ".backup"
_STEM_FILE = re.compile(r"stems/([^/]+\.wav)")


def _playable(entry) -> bool:
    return isinstance(entry, dict) and not entry.get("stale") and entry.get("present") is not False


def _present_files(project: Project, data: dict, *, playable_only: bool = True) -> dict[str, Path]:
    """{file name: path} of the parts' WAVs in stems/ that are there: the playable parts', or every part's."""
    out = {}
    for entry in data.get("parts") or []:
        if not isinstance(entry, dict) or (playable_only and not _playable(entry)):
            continue
        rel = entry.get("file")
        if not isinstance(rel, str) or not (match := _STEM_FILE.fullmatch(rel)):
            continue
        try:
            path = safe_project_path(project.root, rel, allowed_subdirs=("stems",))
        except ProjectError:
            continue
        if path.is_file():
            out[match[1]] = path
    return out


def _provider_of(source: dict | None) -> str:
    source = source if isinstance(source, dict) else {}
    return str(source.get("provider") or ("suno" if source.get("clip_id") else "import"))


def stem_generation(data: dict | None) -> str | None:
    """Return the active stem generation tag from `stems.json` or its stored filenames."""
    if not isinstance(data, dict):
        return None
    if isinstance(gen := data.get("generation"), str) and gen:
        return gen
    for entry in data.get("parts") or []:
        rel = entry.get("file") if isinstance(entry, dict) else None
        if isinstance(rel, str) and (match := _GENERATION_NAME.fullmatch(Path(rel).stem)):
            return match[2]
    return None


def provenance_snapshot(
    project: Project,
    *,
    data: dict | None = None,
    expected_generation: str | None = None,
    part: str | None = None,
) -> dict:
    """Build an immutable provenance snapshot from the current stems manifest, validating generation if given."""
    data = read(project) if data is None else data
    if expected_generation is not None:
        if not isinstance(data, dict) or not stems_match_audio(project, data) or stem_generation(data) != expected_generation:
            raise ProjectError(tr("녹음에 쓴 스템 세대가 바뀌었어요. 스템을 다시 확인해 주세요."))
    src = data.get("source") if isinstance(data, dict) and isinstance(data.get("source"), dict) else {}
    tier = models.classify_license(src)
    out: dict = {
        "provider": _provider_of(src),
        "license_tier": tier,
        "commercial_safe": tier == "cleared",
    }
    if gen := stem_generation(data):
        out["generation"] = gen
    if part:
        out["part"] = part
    for key in ("model", "model_sha", "weights_license", "tool", "runner_id", "terms_url", "confirmed_at", "sample_locked", "remainder_folded"):
        if (val := src.get(key)) is not None:
            out[key] = val
    return out


def _backup_summary(data: dict, part_count: int) -> dict:
    """What stems.json says about the backup: enough for the app's 이전 스템 되돌리기 button."""
    source = data.get("source") if isinstance(data.get("source"), dict) else {}
    out = {
        "provider": _provider_of(source),
        "mode": source.get("mode"),
        "part_count": int(part_count),
        "at": data.get("at"),
        "license_tier": models.classify_license(source),
    }
    if source.get("weights_license"):
        out["weights_license"] = source["weights_license"]
    return out


def _needs_backup(old: dict, old_count: int, new_source: dict | None, new_count: int) -> bool:
    if old_count == 0:
        return False
    old_source = old.get("source") if isinstance(old.get("source"), dict) else None
    is_custom_runner = isinstance(new_source, dict) and bool(new_source.get("runner_id"))
    return (not local_split(old_source) and local_split(new_source)) or is_custom_runner or old_count > new_count


def _link_or_copy(src: Path, dst: Path) -> None:
    """A hard link where the volume allows one (no second copy of a large WAV), else a copy."""
    try:
        os.link(src, dst)
    except OSError:
        shutil.copyfile(src, dst)


def _stage_backup(project: Project, stem_dir: Path, old: dict, files: dict[str, Path], audio_sha: str) -> Path:
    """A finished backup folder, still under a temporary name: the old WAVs and the old stems.json (its own
    backup note dropped; its audio hash filled in when an older file had none, as the stems were in use
    with this audio)."""
    staging = stem_dir / f"{BACKUP}-{uuid.uuid4().hex[:8]}"
    staging.mkdir()
    try:
        for name, path in files.items():
            _link_or_copy(path, staging / name)
        manifest = {k: v for k, v in old.items() if k != "backup"}
        manifest.setdefault("audio_sha256", audio_sha)
        write_json(staging / "stems.json", manifest)
    except BaseException:
        shutil.rmtree(staging, ignore_errors=True)
        raise
    return staging


BACKUP_RECOVERY = ".recovery-backup"


def _install_backup(stem_dir: Path, staging: Path) -> Path | None:
    """Put a staged backup in the one slot, returning any retired prior backup under a non-swept recovery name."""
    slot = stem_dir / BACKUP
    retired = None
    if slot.exists() or slot.is_symlink():
        retired = stem_dir / f"{BACKUP_RECOVERY}-{uuid.uuid4().hex[:8]}"
        _os.rename(slot, retired)
    try:
        _os.rename(staging, slot)
    except BaseException as exc:
        if retired is not None:
            try:
                _os.rename(retired, slot)
            except OSError as rb_err:
                exc.add_note(f"Previous stems backup preserved at {retired} (restore failed: {rb_err})")
        raise
    return retired


def _rollback_backup(stem_dir: Path, retired: Path | None, failure: BaseException) -> None:
    """Restore the prior backup slot if publishing stems.json fails without masking the original error."""
    slot = stem_dir / BACKUP
    failed_slot = None
    if slot.exists() or slot.is_symlink():
        failed_slot = stem_dir / f"{BACKUP}-failed-{uuid.uuid4().hex[:8]}"
        try:
            _os.rename(slot, failed_slot)
        except OSError as rb_err:
            kept = retired if retired is not None else slot
            failure.add_note(f"Stems backup rollback incomplete; recovery kept at {kept} (move failed: {rb_err})")
            return
    if retired is not None and (retired.exists() or retired.is_symlink()):
        try:
            _os.rename(retired, slot)
        except OSError as rb_err:
            failure.add_note(f"Previous stems backup preserved at {retired} (restore failed: {rb_err})")
    if failed_slot is not None and (failed_slot.exists() or failed_slot.is_symlink()):
        try:
            _os.remove_tree(failed_slot)
        except OSError as clean_err:
            failure.add_note(f"Could not clean rolled-back backup at {failed_slot}: {clean_err}")


def _read_backup(project: Project) -> dict | None:
    slot = safe_project_path(project.root, "stems") / BACKUP
    if _os.is_link(slot) or not slot.is_dir():
        return None
    try:
        data = read_json(slot / "stems.json")
    except (ValueError, OSError):
        return None
    return data if isinstance(data, dict) and isinstance(data.get("parts"), list) else None


def _replace_midi(project: Project, midi_dir: Path, replace_midi: bool | str) -> None:
    from . import melody

    if replace_midi == "stem":
        manifest = melody._read_midi_manifest(project)
        files_map = manifest.get("files") if isinstance(manifest.get("files"), dict) else {}
        for path in midi_dir.glob("*.mid"):
            meta_entry = files_map.get(path.name)
            if isinstance(meta_entry, dict) and meta_entry.get("clock") == "song":
                continue
            if path.is_file() or path.is_symlink():
                path.unlink(missing_ok=True)
            files_map.pop(path.name, None)
        if files_map:
            melody._write_midi_manifest(project, manifest)
        else:
            (midi_dir / "manifest.json").unlink(missing_ok=True)
    else:
        for path in midi_dir.glob("*.mid"):
            if path.is_file() or path.is_symlink():
                path.unlink(missing_ok=True)
        (midi_dir / "manifest.json").unlink(missing_ok=True)


def _part_wavs(stem_dir: Path) -> list[Path]:
    """stems/*.wav named for a part (a generation's `<part>-<6 hex>.wav` or an older `<part>.wav`)."""
    out = []
    for path in stem_dir.glob("*.wav"):
        generated = _GENERATION_NAME.fullmatch(path.stem)
        if _canonical_part(generated[1] if generated else path.stem) in PARTS:
            out.append(path)
    return out


def _publish(project: Project, sr: int, data: dict, audio: dict[str, np.ndarray], source_version: tuple, *,
             replace_midi: bool | str, log, expected_audio_sha256: str | None = None) -> None:
    """Publish a complete generation before retiring its predecessor. When the predecessor is worth keeping
    (`_needs_backup`), it goes to stems/.backup/ first, and the new stems.json says so in `backup`."""
    from . import melody

    with project.lock():
        stem_dir = safe_project_path(project.root, "stems")
        stem_dir.mkdir(exist_ok=True)
        for left in stem_dir.glob(f"{BACKUP}-*"):        # a backup staged by a run that was stopped
            if left.is_dir() and not _os.is_link(left):
                shutil.rmtree(left, ignore_errors=True)
        midi_dir = safe_project_path(project.root, "midi") if replace_midi else None
        old_wavs = _part_wavs(stem_dir)
        try:
            old = read_json(project.root / "stems.json")
        except (ValueError, OSError):
            old = None
        old = old if isinstance(old, dict) and isinstance(old.get("parts"), list) else None
        audio_sha = _audio_sha256(source_version[0])
        if expected_audio_sha256 is not None and audio_sha != expected_audio_sha256:
            raise ProjectError(tr("스템을 만드는 동안 원곡 파일이 바뀌었어요. 다시 실행해 주세요."))
        staging = None
        data.pop("backup", None)
        if old is not None and stems_match_audio(project, old):
            playable = _present_files(project, old)
            if _needs_backup(old, len(playable), data.get("source"), len(audio)):
                files = _present_files(project, old, playable_only=False)
                staging = _stage_backup(project, stem_dir, old, files, audio_sha)
                data["backup"] = _backup_summary(old, len(playable))
            elif isinstance(old.get("backup"), dict) and (kept := _read_backup(project)) is not None \
                    and kept.get("audio_sha256") == audio_sha:
                data["backup"] = old["backup"]          # the slot still holds stems for this audio
        paths = {}
        generation = ""
        while audio and not paths:
            generation = uuid.uuid4().hex[:6]
            candidate = {part: stem_dir / f"{part}-{generation}.wav" for part in audio}
            if not any(path.exists() or path.is_symlink() for path in candidate.values()):
                paths = candidate
        for part_name, samples in audio.items():
            if not np.isfinite(samples).all():
                raise ProjectError(tr("스템 오디오에 손상된 샘플(NaN/Inf)이 있어요: {name}", name=part_name))
        written = []
        backup_installed = False
        retired_backup: Path | None = None
        try:
            for entry in data["parts"]:
                if (path := paths.get(entry["part"])) is not None:
                    encode(audio[entry["part"]], path, sr, float32=True)
                    written.append(path)
                    entry["file"] = f"stems/{path.name}"
            if _source_version(project) != source_version:
                raise ProjectError(tr("스템을 만드는 동안 원곡 파일이 바뀌었어요. 다시 실행해 주세요."))
            if generation:
                data["generation"] = generation
            data["audio_sha256"] = audio_sha
            data["at"] = now_iso()
            if staging is not None:
                retired_backup = _install_backup(stem_dir, staging)
                backup_installed = True
                staging = None
            write_json(project.root / "stems.json", data)
        except BaseException as failure:
            for path in written:
                try:
                    _os.unlink(path)
                except OSError:
                    pass
            if backup_installed:
                _rollback_backup(stem_dir, retired_backup, failure)
                retired_backup = None
            if staging is not None:
                shutil.rmtree(staging, ignore_errors=True)
            raise
        if retired_backup is not None:
            try:
                _os.remove_tree(retired_backup)
            except OSError:
                pass
        for path in old_wavs:
            if path.is_file() or path.is_symlink():
                path.unlink(missing_ok=True)
        if "backup" in data:
            log(tr("이전 스템 {count}개를 stems/.backup에 보관했어요. 되돌릴 수 있어요.",
                   count=data["backup"]["part_count"]))
        if midi_dir is not None:
            _replace_midi(project, midi_dir, replace_midi)
        melody.build(project, log)


def restore_stems_backup(project: Project, *, replace_midi: bool | str = False, log=print) -> dict:
    """Put the stems kept in stems/.backup/ back: its stems.json becomes the project's, its WAVs go back to
    stems/, and the stems they replace are removed only after that is written. Refused when the backup is
    missing or damaged, names a file outside stems/, or was made from other audio than the project's now."""
    from . import melody

    with project.lock():
        stem_dir = safe_project_path(project.root, "stems")
        slot = stem_dir / BACKUP
        if _os.is_link(slot) or not slot.is_dir():
            raise ProjectError(tr("되돌릴 이전 스템이 없어요."))
        try:
            data = read_json(slot / "stems.json")
        except (ValueError, OSError) as exc:
            raise ProjectError(tr("이전 스템 백업을 읽을 수 없어요: {error}", error=exc)) from exc
        if not isinstance(data, dict) or not isinstance(data.get("parts"), list):
            raise ProjectError(tr("이전 스템 백업을 읽을 수 없어요: {error}", error="stems.json"))
        audio = project.audio_path
        if not audio.is_file() or data.get("audio_sha256") != _audio_sha256(audio):
            raise ProjectError(tr("이전 스템은 지금과 다른 원곡에서 만든 것이라 되돌릴 수 없어요."))
        restore: dict[str, Path] = {}
        for entry in data["parts"]:
            rel = entry.get("file") if isinstance(entry, dict) else None
            if rel is None:
                continue
            match = _STEM_FILE.fullmatch(rel) if isinstance(rel, str) else None
            if match is None or PurePosixPath(rel).name != match[1]:
                raise ProjectError(tr("프로젝트 밖의 파일은 다룰 수 없어요: {path}", path=rel))
            safe_project_path(project.root, rel, allowed_subdirs=("stems",))
            kept = slot / match[1]
            if _os.is_link(kept) or not kept.is_file():
                if not _playable(entry):
                    continue                    # a part that could not be played then: nothing to bring back
                raise ProjectError(tr("이전 스템 백업에 파일이 없어요: {name}", name=match[1]))
            restore[match[1]] = kept
        if not restore:
            raise ProjectError(tr("되돌릴 이전 스템이 없어요."))
        current = _part_wavs(stem_dir)
        placed = []
        try:
            for name, kept in restore.items():
                target = stem_dir / name
                if target.exists() or target.is_symlink():
                    if target.is_file() and not _os.is_link(target) and os.path.samefile(target, kept):
                        continue
                    raise ProjectError(tr("되돌릴 스템과 같은 이름의 파일이 이미 있어요: {name}", name=name))
                _link_or_copy(kept, target)
                placed.append(target)
            write_json(project.root / "stems.json", data)
        except BaseException:
            for path in placed:
                path.unlink(missing_ok=True)
            raise
        for path in current:
            if path.name not in restore and (path.is_file() or path.is_symlink()):
                path.unlink(missing_ok=True)
        shutil.rmtree(slot, ignore_errors=True)
        if replace_midi:
            _replace_midi(project, safe_project_path(project.root, "midi"), replace_midi)
        log(tr("이전 스템 {count}개를 되돌렸어요.", count=len(restore)))
        melody.build(project, log)
    return data


def _normalize_import_source(source: dict | None) -> dict:
    """Normalize import source metadata with honest 4-tier provenance classification."""
    src = dict(source) if isinstance(source, dict) else {}
    out: dict = {"provider": _provider_of(src)}
    for key in ("clip_id", "mode", "tool", "runner_id", "terms_url", "confirmed_at", "weights_license", "model"):
        if (val := src.get(key)) is not None and val != "":
            out[key] = val
    base_tier = models.classify_license({k: v for k, v in src.items() if k != "commercial_safe"})
    tier = "cleared" if (src.get("commercial_safe") is True and base_tier == "unverified") else models.classify_license(src)
    out["license_tier"] = tier
    out["commercial_safe"] = tier == "cleared"
    if tier == "cleared" and "confirmed_at" not in out and src.get("commercial_safe") is True:
        out["confirmed_at"] = now_iso()
    return out


def _group_matched_parts(
    parsed_files: list[tuple[Path, str, int, str | None]],
) -> dict[str, tuple[bool, list[tuple[Path, int, str | None]]]]:
    """Group matched stem files by canonical part, detecting complementary subparts (e.g. dual guitar)."""
    raw_groups: dict[str, list[tuple[Path, int, str | None]]] = {}
    for f, part, take, subpart in parsed_files:
        raw_groups.setdefault(part, []).append((f, take, subpart))

    out: dict[str, tuple[bool, list[tuple[Path, int, str | None]]]] = {}
    for part, items in raw_groups.items():
        distinct_subparts = {sp for _, _, sp in items if sp is not None}
        complementary = len(distinct_subparts) >= 2
        resolved: list[tuple[Path, int, str | None]] = []
        if complementary:
            used_sub: set[tuple[str | None, int]] = set()
            for f, take, subpart in items:
                while (subpart, take) in used_sub:
                    take += 1
                used_sub.add((subpart, take))
                resolved.append((f, take, subpart))
        else:
            used_takes: set[int] = set()
            for f, take, subpart in items:
                while take in used_takes:
                    take += 1
                used_takes.add(take)
                resolved.append((f, take, subpart))
        out[part] = (complementary, resolved)
    return out


def _try_sample_locked_import(
    project: Project,
    mix: np.ndarray,
    mix_db: float,
    sr: int,
    ch: int,
    part_groups: dict[str, tuple[bool, list[tuple[Path, int, str | None]]]],
    normalized_source: dict,
    source_version: tuple[Path, int, int, int, int],
    skipped: list[str],
    log,
    expected_audio_sha256: str | None = None,
) -> dict:
    """Verify and publish lossless sample-locked external WAV stems without altering source audio unless within threshold."""
    from . import stems_local

    refuse = lambda: SampleLockRefused(tr("가져온 스템이 원곡과 샘플 단위로 일치하지 않아 리테이크/음정 수정에 쓸 수 없어요."))
    if normalized_source.get("clip_id"):
        raise refuse()
    if frozenset(part_groups) not in COMPLETE_SETS:
        # not a set whose parts add up to the song (2, 4 or 6 parts): a 12-sound split such as DeFormer's comes in
        # as up to 10 lanes with no remainder part, so there is nothing to verify sample for sample against
        names = ", ".join(sorted(part_groups))
        raise SampleLockRefused(tr(
            "가져온 스템 구성({parts})이 원곡과 합이 맞는 2·4·6스템 세트와 일치하지 않아 샘플 동기화 검증을 할 수 없어요. 일반 외부 스템으로 가져오면 들어 보거나 비교할 수는 있지만 리테이크·음정 수정에는 쓸 수 없어요.",
            parts=names,
        ))

    max_len_delta = int(0.02 * sr)
    part_raws: dict[str, np.ndarray] = {}
    source_files_by_part: dict[str, list[str]] = {}
    source_names: dict[str, str] = {}
    for part, (complementary, items) in part_groups.items():
        if not complementary and len(items) != 1:
            raise refuse()
        by_sub: dict[str | None, list[Path]] = {}
        for f, _, subpart in items:
            if f.suffix.lower() not in LOSSLESS_STEM_EXTENSIONS:
                raise refuse()
            by_sub.setdefault(subpart, []).append(f)
        if any(len(paths) != 1 for paths in by_sub.values()):
            raise refuse()
        raws: list[np.ndarray] = []
        sub_names: list[str] = []
        for f, _, _ in items:
            raw = decode(f, sr, ch)
            if abs(len(raw) - len(mix)) > max_len_delta:
                raise refuse()
            raws.append(raw)
            sub_names.append(f.name)
        if len(raws) > 1 and len({len(r) for r in raws}) != 1:
            raise refuse()
        combined = sum((r.astype(np.float64) for r in raws[1:]), raws[0].astype(np.float64)).astype(np.float32) if len(raws) > 1 else raws[0]
        part_raws[part] = combined
        source_files_by_part[part] = sub_names
        source_names[part] = " + ".join(sub_names)

    lags: list[int] = []
    periodic_parts: list[str] = []
    lag_r_by_part: dict[str, float] = {}
    lag_rival_by_part: dict[str, float] = {}
    for part, raw in part_raws.items():
        track_db = db(raw)
        if track_db <= -100 or (track_db - mix_db) < SILENT_DB:
            continue
        m_lag = stems_local._measure_part_lag(mix, shift(raw, 0, len(mix)), sr, BANDS.get(part, DEFAULT_BAND))
        if m_lag["flip"]:
            raise refuse()
        if m_lag["locked"]:
            if abs(int(m_lag["lag"])) > max_len_delta:
                raise refuse()
            lags.append(int(m_lag["lag"]))
        else:
            # Periodic or quiet-share parts don't meet global_lag's 1.5x rival ratio; verify via fit_gain at common_lag.
            periodic_parts.append(part)
        lag_r_by_part[part] = float(m_lag["r"])
        lag_rival_by_part[part] = float(m_lag["rival"])

    if not lags or (max(lags) - min(lags)) > 1:
        raise refuse()
    common_lag = int(round(float(np.median(lags))))
    aligned = {part: shift(raw, common_lag, len(mix)) for part, raw in part_raws.items()}
    for part in periodic_parts:
        band = BANDS.get(part, DEFAULT_BAND)
        g = fit_gain(_bandpass(_mid(mix), sr, band)[:, None], _bandpass(_mid(aligned[part]), sr, band)[:, None])
        if g < 0.25:
            raise refuse()
    res = mix.astype(np.float64) - sum((t.astype(np.float64) for t in aligned.values()), np.zeros_like(mix, dtype=np.float64))
    raw_db = round(db(res) - mix_db, 2)
    if not np.isfinite(raw_db) or raw_db > -25.0:
        raise refuse()

    remainder = "instrumental" if set(aligned) == VOCAL_SPLIT else "other"
    if raw_db < -100.0:
        remainder_folded = False
        residual_db = raw_db
    else:
        aligned[remainder] = (aligned[remainder].astype(np.float64) + res).astype(np.float32)
        res_after = mix.astype(np.float64) - sum((t.astype(np.float64) for t in aligned.values()), np.zeros_like(mix, dtype=np.float64))
        rms = np.sqrt(np.einsum("ij,ij->", mix, mix, dtype=np.float64) / mix.size)
        if rms:
            res_after /= rms
        residual_db = round(db(res_after), 2)
        remainder_folded = True
    if not np.isfinite(residual_db) or residual_db >= -100.0:
        raise refuse()

    parts = []
    for part in sorted(aligned, key=ORDER.index):
        track = aligned[part]
        track_db = db(track)
        level = round(track_db - mix_db, 1)
        silent = track_db <= -100 or (track_db - mix_db) < SILENT_DB
        shape = None if silent else mag_r(mix, track, sr, BANDS.get(part, DEFAULT_BAND))
        mag_val = None if shape is None else round(shape, 3)
        r_val = round(lag_r_by_part.get(part, 1.0), 4)
        pieces = [{"start": 0.0, "end": round(len(mix) / sr, 3), "lag": common_lag}]
        parts.append({
            "part": part,
            "name": PARTS[part],
            "take": 1,
            "source_file": source_names[part],
            "lag": common_lag,
            "r": r_val,
            "rival": round(lag_rival_by_part.get(part, 0.0), 4),
            "locked": True,
            "flip": False,
            "pieces": pieces,
            "gain": 1.0,
            "mag_r": mag_val,
            "drift_ms": 0.0,
            "fix": not silent,
            "pitch_ok": not silent,
            "alignment": "silent" if silent else "aligned",
            "level_db": level,
            "silent": silent,
            "takes": [
                {"take": 1, "source_file": sf, "gain": 1.0, "mag_r": mag_val, "r": r_val, "fix": not silent}
                for sf in source_files_by_part[part]
            ],
        })

    if "mode" not in normalized_source:
        normalized_source["mode"] = (
            "vocals" if set(aligned) == VOCAL_SPLIT
            else ("4stems" if set(aligned) == FOUR_STEM_SPLIT else "6stems")
        )
    normalized_source.update({
        "sample_locked": True,
        "remainder_folded": remainder_folded,
        "raw_residual_rms_db": raw_db,
        "residual_rms_db": residual_db,
    })
    data = {"schema_version": 1, "source": normalized_source, "parts": parts, "leftover_db": residual_db}
    _publish(project, sr, data, aligned, source_version, replace_midi="stem", log=log, expected_audio_sha256=expected_audio_sha256)
    log(f"외부 무손실 스템 {len(aligned)}개 검증 완료, 합친 것과 원본의 차이 {residual_db}dB")
    return {**data, "skipped": skipped}


def import_stems(
    project: Project,
    folder: str | Path | list[Path],
    source: dict | None = None,
    *,
    sample_locked: bool | None = None,
    expected_audio_sha256: str | None = None,
    log=print,
) -> dict:
    """Read stem files (`<part>[-<take>].wav|mp3`, e.g. vocals-1.wav, instrumental-2.wav) from `folder`, line
    each up with the original, keep the better-matching take of each part, drop parts the song doesn't have,
    and write generation-tagged WAVs (shifted and level-matched, float) and stems.json."""
    if isinstance(folder, list):
        return _import_stem_files(project, folder, source, log, sample_locked=sample_locked, expected_audio_sha256=expected_audio_sha256)
    from . import importer, melody
    with tempfile.TemporaryDirectory(prefix="aftertake-stems-", ignore_cleanup_errors=True) as tmp:
        files = importer._bundle_files([Path(folder).expanduser().absolute()], Path(tmp))
        midis = [p for p in files if p.suffix.casefold() in (".mid", ".midi")]
        result = _import_stem_files(project, [p for p in files if p not in midis], source, log, sample_locked=sample_locked, expected_audio_sha256=expected_audio_sha256)
        if midis:
            melody.import_midi(project, midis, log=log, skipped=result["skipped"])
        return result


def _import_stem_files(
    project: Project,
    files: list[Path],
    source: dict | None,
    log,
    *,
    sample_locked: bool | None = None,
    expected_audio_sha256: str | None = None,
) -> dict:
    parsed_files: list[tuple[Path, str, int, str | None]] = []
    skipped: list[str] = []
    for f in files:
        if f.is_symlink() or not f.is_file() or f.suffix.lower() not in STEM_EXTENSIONS or not (
            parsed := _split_stem_part_detail(f.name)
        ):
            skipped.append(f.name)
            continue
        _, part, take, subpart = parsed
        parsed_files.append((f, part, take, subpart))
    if skipped:
        log(tr("건너뛴 파일: {names}", names=", ".join(skipped)))
    if not parsed_files:
        raise ProjectError(tr("이름을 알아볼 수 있는 스템이 없어요: {names}", names=", ".join(skipped)))

    part_groups = _group_matched_parts(parsed_files)
    normalized_source = _normalize_import_source(source)
    want_sample_locked = sample_locked if sample_locked is not None else (isinstance(source, dict) and source.get("sample_locked") is True)

    meta = project.meta
    sr, ch = int(meta["sample_rate"]), int(meta["channels"])
    source_version = _source_version(project)
    if expected_audio_sha256 is not None and _audio_sha256(source_version[0]) != expected_audio_sha256:
        raise ProjectError(tr("스템을 만드는 동안 원곡 파일이 바뀌었어요. 다시 실행해 주세요."))
    mix = decode(source_version[0], sr, ch)
    mix_db = db(mix)

    if want_sample_locked:
        return _try_sample_locked_import(
            project, mix, mix_db, sr, ch, part_groups, normalized_source, source_version, skipped, log,
            expected_audio_sha256=expected_audio_sha256,
        )

    keys = ("part", "take", "source_file", "lag", "r", "rival", "locked", "flip", "pieces", "gain", "mag_r",
            "drift_ms", "fix", "level_db")
    parts, audio = [], {}
    for part in sorted(part_groups, key=ORDER.index):
        complementary, items = part_groups[part]
        by_sub: dict[str | None, list[dict]] = {}
        all_measured: list[dict] = []
        for f, take, subpart in items:
            raw = decode(f, sr, ch)
            if not np.isfinite(raw).all():
                raise ProjectError(tr("스템 오디오에 손상된 샘플(NaN/Inf)이 있어요: {name}", name=f.name))
            m = measure(mix, raw, sr, part)
            m.update(part=part, take=take, source_file=f.name, level_db=round(db(raw) - mix_db, 1))
            by_sub.setdefault(subpart if complementary else None, []).append(m)
            all_measured.append(m)
            moved = ", ".join(f"{p['start']:.0f}-{p['end']:.0f}초 {p['lag']}샘플" for p in m["pieces"] if p["lag"])
            log(f"  {PARTS[part]} {take}: 지연 {m['lag']}샘플, 따로 맞춘 구간 {moved or '없음'}, "
                f"크기 ×{m['gain']}, 모양 일치 {m['mag_r']}, 흔들림 {m['drift_ms']}ms, 곡 대비 {m['level_db']}dB, "
                f"{'고치기 가능' if m['fix'] else '듣기만'}")

        if complementary:
            best_subs = [
                max(cands, key=lambda m: (m["fix"], m["mag_r"] if m["mag_r"] is not None else -1, abs(m["r"])))
                for cands in by_sub.values()
            ]
            active_subs = [m for m in best_subs if m["level_db"] >= SILENT_DB]
            if len(active_subs) >= 2:
                merged_audio = sum(
                    (m["audio"].astype(np.float64) for m in active_subs),
                    np.zeros_like(mix, dtype=np.float64),
                ).astype(np.float32)
                band = BANDS.get(part, DEFAULT_BAND)
                shape = mag_r(mix, merged_audio, sr, band)
                drift = block_drift_ms(mix, merged_audio, sr, band)
                fix = shape is not None and shape >= FIX_MAG_R and (drift is None or drift <= DRIFT_MS)
                best = {
                    **active_subs[0],
                    "audio": merged_audio,
                    "source_file": " + ".join(m["source_file"] for m in active_subs),
                    "mag_r": None if shape is None else round(shape, 3),
                    "drift_ms": drift,
                    "fix": bool(fix),
                    "level_db": round(db(merged_audio) - mix_db, 1),
                }
            elif len(active_subs) == 1:
                best = active_subs[0]
            else:
                best = max(best_subs, key=lambda m: (m["fix"], m["mag_r"] if m["mag_r"] is not None else -1, abs(m["r"])))
            takes_summary = [
                {k: m[k] for k in ("take", "source_file", "gain", "mag_r", "r", "fix")}
                for m in all_measured
            ]
        else:
            cands = all_measured
            best = max(cands, key=lambda m: (m["fix"], m["mag_r"] if m["mag_r"] is not None else -1, abs(m["r"])))
            takes_summary = [
                {k: m[k] for k in ("take", "source_file", "gain", "mag_r", "r", "fix")}
                for m in sorted(cands, key=lambda m: m["take"])
            ]

        entry = {k: best[k] for k in keys}
        entry["name"] = PARTS[part]
        entry["pitch_ok"] = False
        entry["takes"] = takes_summary
        if best["level_db"] < SILENT_DB:
            entry["silent"] = True
            entry["fix"] = False
            log(f"  {PARTS[part]}: 거의 소리가 없어 뺍니다")
        else:
            audio[part] = best["audio"]
        parts.append(entry)
    total = np.zeros_like(mix)
    for samples in audio.values():
        total += samples
    data = {"schema_version": 1, "source": normalized_source, "parts": parts,
            # how much of the mix the kept stems leave unexplained (dB under the mix; lower is a closer sum)
            "leftover_db": round(db(mix - total) - mix_db, 1)}
    # MIDI transcriptions from stem-clock splits become stale on new stems; song-clock MIDI stays usable
    _publish(project, sr, data, audio, source_version, replace_midi="stem", log=log, expected_audio_sha256=expected_audio_sha256)
    log(f"스템 {len(audio)}개, 합친 것과 원본의 차이 {data['leftover_db']}dB")
    return {**data, "skipped": skipped}


def read(project: Project) -> dict | None:
    return read_json(project.root / "stems.json")


def stem_entry(project: Project, part: str) -> dict:
    data = read(project)
    if not data:
        raise ProjectError(tr("이 프로젝트에는 스템이 없어요."))
    entry = next((p for p in data["parts"] if p["part"] == part and p.get("file")), None)
    if entry is None:
        have = ", ".join(p["part"] for p in data["parts"] if p.get("file"))
        raise ProjectError(tr("스템이 없어요: {part} (있는 것: {have})", part=part, have=have))
    return entry


def others_of(project: Project, part: str, sr: int, ch: int, length: int) -> np.ndarray | None:
    """Sum the other stems from one complete two-, four-, or six-way split."""
    data = read(project) or {}
    part = _canonical_part(part)
    src = data.get("source") or {}
    complete_residual = src.get("sample_locked") is True or (
        local_split(src)
        and isinstance(src.get("residual_rms_db"), (int, float))
        and src["residual_rms_db"] < -100
    )
    have = {_canonical_part(p["part"]): p for p in data.get("parts", [])
            if p.get("file") and (complete_residual or not p.get("silent"))}
    if part not in have or have.keys() not in COMPLETE_SETS:
        return None
    paths = {key: safe_project_path(project.root, entry["file"], allowed_subdirs=("stems",))
             for key, entry in have.items()}
    if any(not path.is_file() for path in paths.values()):
        return None
    generations = {match[2] if (match := _GENERATION_NAME.fullmatch(path.stem)) else None
                   for path in paths.values()}
    if len(generations) > 1:
        return None
    total = np.zeros((length, ch), np.float32)
    for key, path in paths.items():
        if key != part and not have[key].get("silent"):
            audio = decode(path, sr, ch)[:length]
            total[:len(audio)] += audio
    return total


def _spec_power(sig: np.ndarray, n: int, hop: int) -> np.ndarray:
    from .chain import _stft

    S, *_ = _stft(sig, n, hop)
    return (np.abs(S) ** 2).sum(axis=2)


def _gains(x, xs, ys, others, n):
    """Per-bin (frames, bins) gain change W·(G - 1) from channel power sums, and the mix's STFT to apply it to."""
    from .chain import _stft

    hop = n // 4
    X, win, n_out, n_pad = _stft(x, n, hop)
    ps = _spec_power(xs, n, hop)
    pf = _spec_power(ys, n, hop)
    S, F = np.sqrt(ps), np.sqrt(pf)
    eps = 1e-6 * (S.max() + 1e-12)
    G = np.clip((F + eps) / (S + eps), 10 ** (-MAX_CUT_DB / 20), 1.0)
    if others is not None:
        po = _spec_power(others, n, hop)
        W = ps / (ps + po + 1e-20)
    else:
        px = (np.abs(X) ** 2).sum(axis=2)
        W = np.minimum(1.0, ps / (px + 1e-20))
    return W * (G - 1.0), X, (win, n_out, n_pad, hop)


def guided(x: np.ndarray, xs: np.ndarray, ys: np.ndarray, sr: int, others: np.ndarray | None = None,
           n: int = 1024) -> np.ndarray:
    """Apply a fix made on a stem to the mix, through the stem's gains rather than its waveform.

    Per STFT bin: the gain the fix gave the stem, G = |fixed| / |stem| (between -12 dB and 1: cards only cut),
    weighted by how much of the mix in that bin is this stem, W, turns the mix down: Y = X·(1 + W·(G - 1)).
    W = |S|² / (|S|² + |others|²) for a complete split, else min(1, |S|²/|X|²).
    G and W come from summing channel powers so wide or anti-phase stereo parts do not cancel, and the same
    gain goes to both channels so the stereo image stays.
    The change is added to the untouched mix, so a fix that does nothing gives back x exactly."""
    from .chain import _istft

    change, X, (win, n_out, n_pad, hop) = _gains(x, xs, ys, others, n)
    if not np.any(change):
        return x.astype(np.float32)
    return (x + _istft(X * change[:, :, None], win, n_out, n_pad, n, hop)).astype(np.float32)


def card_band(chain: list[dict], band, sr: int) -> tuple[float, float]:
    """The band the on cards actually change (where the per-mark match is judged)."""
    if band:
        return float(band[0]), float(band[1])
    kinds = {c["kind"] for c in chain if c["on"] and c["amount"] > 0}
    if kinds == {"deess"}:
        return 3200.0, min(12000.0, sr / 2 * 0.95)
    if kinds <= {"deess", "deshimmer"}:
        return 2000.0, min(16000.0, sr / 2 * 0.95)
    if "dyneq" in kinds or "warmth" in kinds:
        return 140.0, min(16000.0, sr / 2 * 0.95)
    return 1000.0, min(16000.0, sr / 2 * 0.95)


def check_spot(mix: np.ndarray, xs: np.ndarray, ys: np.ndarray, sr: int, band, focus: tuple[float, float]) -> dict:
    """May a fix on this stem go into the song here? {mag_r, overlap, ok, warn, why}.

    mag_r: the stem's loudness shape against the mix's in the card's band over this stretch. overlap: of the
    frames where the fix cuts the stem, the share where the song is loud in that band too (a cut on a sound
    only the stem has would carve a hole in the song)."""
    r = mag_r(mix, xs, sr, band, n=1024)
    n, hop = 1024, 256
    a, b = int(max(0, (focus[0] - 0.05) * sr)), int(min(len(mix), (focus[1] + 0.05) * sr))
    seg_m, seg_s, seg_f = (_bandpass(_mid(z[a:b]), sr, band) for z in (mix, xs, ys))
    frames = 1 + max(0, len(seg_m) - n) // hop
    overlap = None
    if frames >= 1 and len(seg_m) >= n:
        idx = np.arange(n)[None, :] + hop * np.arange(frames)[:, None]
        e = lambda z: (z[idx] ** 2).sum(axis=1)                          # noqa: E731
        em, es, ef = e(seg_m), e(seg_s), e(seg_f)
        cut = ef < es * 10 ** (-1 / 10)                                    # the fix took at least 1 dB here
        ctx = _bandpass(_mid(mix[max(0, a - sr):min(len(mix), b + sr)]), sr, band)
        cf = 1 + max(0, len(ctx) - n) // hop
        cidx = np.arange(n)[None, :] + hop * np.arange(cf)[:, None]
        loud_ref = float(np.median((ctx[cidx] ** 2).sum(axis=1)))         # a typical frame around the spot
        if cut.any():
            overlap = float(np.mean(em[cut] >= loud_ref))
    if r is None:
        return {"mag_r": None, "overlap": overlap, "ok": False, "warn": False,
                "why": "이 구간에는 이 스템 소리가 거의 없어 여기서 수정할 수 없어요", "why_key": "silent"}
    if r < MARK_REFUSE or (overlap is not None and overlap < 0.5):
        return {"mag_r": round(r, 3), "overlap": overlap, "ok": False, "warn": False,
                "why": "이 구간에서는 이 스템이 원곡과 달라 스템에서만 수정하면 어긋나요. 곡 전체에서 수정해 주세요",
                "why_key": "differs"}
    warn = r < MARK_WARN
    return {"mag_r": round(r, 3), "overlap": overlap, "ok": True, "warn": warn,
            "why": "이 구간에서는 이 스템이 원곡과 조금 달라요. 차이 듣기로 모음이 남는지 확인해 보세요" if warn else None,
            "why_key": "close" if warn else None}


STEM_CARDS = ("declick", "deess", "deshimmer", "dyneq", "warmth", "pitch")
