"""스펙트럼 수리 helpers shared by the cards (chain.py), the similar search (similar.py) and the donors.

- ring_excess: how far each STFT bin stands above the frequencies around it (a ring that leaves out the bin's
  own skirt), in dB. A narrow tone stands out and a broad noise does not; a held note's partial with ordinary
  vibrato also stands out at 8192 points (its smear fits inside the ring's hole), so whether a peak is a tone
  is never decided on this alone (chain.find_tones: a share of the marker's frames, the sung pitch, and its
  steady rule on a plain ~60 Hz average).
- hsum_f0: the leading pitch of each frame from the mix itself (harmonic sum of the log spectrum at k*f0 over
  150-3000 Hz). It follows a sung note well enough to say whether a narrow peak higher up is one of its
  partials (2026-11-21: 311-313 Hz on a held D#4 where YIN on the mix locked onto the bass at 78 Hz).
- f0_from_melody: the pitch of a marker's note, or of the vocal, from melody.json.
- harmonic_mask / gap_weight / keep_masked: limit a fix to a note's partials, or to the gaps between them.
"""
from __future__ import annotations

import numpy as np

RING = (25.0, 200.0)       # Hz: the ring around a bin that it is compared with (inside the inner edge is its skirt)
F0_RANGE = (70.0, 1100.0)  # Hz searched by hsum_f0 (the vocal range of melody.py)
F0_TOP = 3000.0            # Hz: partials summed up to here
F0_STEP = 3.0              # cents between f0 candidates (refined by a parabola)
F0_CLEAR = 1.6             # a frame's best sum must be this many times the median candidate's to count
PARTIAL_MAX = 40           # beyond this partial number a ratio says nothing (f0 error times k)
LOBE_CENTS = 40.0          # half-width of a partial's lobe in a harmonic mask...
LOBE_F0 = 0.2              # ...but never more than this share of f0, so gaps stay between the partials
PARTIALS_TOP = 8000.0      # Hz: above this the partials of a voice smear into each other
NOTE_SPAN = 0.1            # s: a marker's note covers at least this much around its middle (frames are 21 ms apart)


def ring_excess(db: np.ndarray, f: np.ndarray, ring: tuple[float, float] = RING) -> np.ndarray:
    """(frames, bins) dB above the mean dB of the bins between `ring[0]` and `ring[1]` Hz away on both sides."""
    df = float(f[1] - f[0])
    ki, ko = max(1, int(round(ring[0] / df))), max(2, int(round(ring[1] / df)))
    ko = max(ko, ki + 1)
    p = np.pad(db, ((0, 0), (ko + 1, ko)), mode="edge")
    c = np.cumsum(p, axis=1)
    i = np.arange(db.shape[1]) + ko + 1
    outer = c[:, i + ko] - c[:, i - ko - 1]
    inner = c[:, i + ki] - c[:, i - ki - 1]
    return db - (outer - inner) / ((2 * ko + 1) - (2 * ki + 1))


def local_peaks(db: np.ndarray, span: int = 2) -> np.ndarray:
    """(frames, bins) True where a bin is the highest within +-span bins."""
    m = np.ones(db.shape, bool)
    for s in range(1, span + 1):
        m[:, s:] &= db[:, s:] >= db[:, :-s]
        m[:, :-s] &= db[:, :-s] >= db[:, s:]
    return m


def hsum_f0(power: np.ndarray, f: np.ndarray, lo: float = F0_RANGE[0], hi: float = F0_RANGE[1],
            top: float = F0_TOP) -> np.ndarray:
    """Leading pitch per frame (Hz, 0 where no harmonic series stands out) from a power spectrogram (frames,
    bins) with fine bins (8192 points at 48 kHz: 5.9 Hz). Each candidate sums the log spectrum (over the frame's
    median) at its first partials up to `top`, weighted 1/sqrt(k), normalised by the number of partials."""
    if len(power) == 0:
        return np.zeros(0)
    cents = np.arange(0.0, 1200 * np.log2(hi / lo), F0_STEP)
    cand = lo * 2 ** (cents / 1200)
    k = np.arange(1, int(top // lo) + 1)
    fk = np.outer(cand, k)
    valid = fk <= top
    idx = np.minimum(np.round(fk / (f[1] - f[0])).astype(int), len(f) - 1)
    w = np.where(valid, 1 / np.sqrt(k)[None, :], 0.0)
    w /= np.sqrt(valid.sum(axis=1, keepdims=True))
    out = np.zeros(len(power))
    for i0 in range(0, len(power), 128):
        P = power[i0:i0 + 128]
        L = np.log1p(P / (np.median(P, axis=1, keepdims=True) + 1e-20))
        S = (L[:, idx] * w[None]).sum(axis=2)                       # (frames, candidates)
        best = np.argmax(S, axis=1)
        med = np.median(S, axis=1)
        for j, b in enumerate(best):
            if S[j, b] <= F0_CLEAR * max(med[j], 1e-9):
                continue
            # parabola through the neighbours: a fraction of a step
            d = 0.0
            if 0 < b < len(cand) - 1:
                y0, y1, y2 = S[j, b - 1], S[j, b], S[j, b + 1]
                den = y0 - 2 * y1 + y2
                if den < 0:
                    d = float(np.clip(0.5 * (y0 - y2) / den, -0.5, 0.5))
            out[i0 + j] = lo * 2 ** ((cents[b] + d * F0_STEP) / 1200)
    return out


def partial_distance(tone: float, f0: np.ndarray) -> np.ndarray:
    """How far tone/f0 sits from a whole number (0 = on a partial, 0.5 = halfway), per frame; NaN where f0 is
    unknown or the ratio is past PARTIAL_MAX."""
    f0 = np.asarray(f0, dtype=float)
    r = np.where(f0 > 0, tone / np.maximum(f0, 1e-9), np.nan)
    d = np.abs(r - np.round(r))
    return np.where((f0 > 0) & (r <= PARTIAL_MAX) & (r >= 0.5), d, np.nan)


def midi_hz(m):
    return 440.0 * 2 ** ((np.asarray(m, dtype=float) - 69) / 12)


def f0_from_melody(melody: dict | None, times: np.ndarray, mark: dict | None = None) -> np.ndarray:
    """Pitch (Hz, 0 = unknown) at song `times` from melody.json.

    A marker made from a note (`pitch`, `pitch_part`) has that note over its span (note_span): that part's
    contour where it stays within a semitone of the note, the note's own frequency on every other frame (a
    neighbour note or a slide is not this one; the 고정음 card and the harmonic mask then agree, Grok), and
    nothing outside it. Any other marker follows the vocal contour. Nothing known: all zeros."""
    times = np.asarray(times, dtype=float)
    out = np.zeros(len(times))
    pitch, part = (mark or {}).get("pitch"), (mark or {}).get("pitch_part")
    if not melody:
        if pitch is not None:                    # a picked note keeps its own pitch even if melody.json is gone
            s, e = note_span(mark)
            out[(times >= s) & (times <= e)] = midi_hz(pitch)
        return out
    hop = float(melody.get("hop") or 0.01)
    tracks = {t.get("part"): t for t in melody.get("tracks", [])}

    def contour_at(track):
        c = track.get("contour") if track else None
        if not c:
            return None
        v = np.array([np.nan if x is None else float(x) for x in c])
        i = np.round(times / hop).astype(int)
        ok = (i >= 0) & (i < len(v))
        m = np.full(len(times), np.nan)
        m[ok] = v[i[ok]]
        return m

    if pitch is not None and part:
        m = contour_at(tracks.get(part))
        s, e = note_span(mark)
        inside = (times >= s) & (times <= e)
        cents = 0.0
        for n in (tracks.get(part) or {}).get("notes", []):
            if int(n.get("pitch", -1)) == int(pitch) and n["s"] <= e and n["e"] >= s:
                cents = float(n.get("cents") or 0.0)
                break
        out[inside] = midi_hz(pitch + cents / 100)
        if m is not None:
            near = inside & np.isfinite(m) & (np.abs(m - pitch) < 1.0)     # the next note is not this one
            out[near] = midi_hz(m[near])
        return out
    m = contour_at(tracks.get("vocals"))
    if m is not None:
        ok = np.isfinite(m)
        out[ok] = midi_hz(m[ok])
    return out


def note_span(mark: dict) -> tuple[float, float]:
    """(start, end) of a marker's own note: its span, at least NOTE_SPAN around its middle (a point, or a span
    dragged short, still holds frames of the 21 ms grid the 고정음 card and the harmonic mask work on)."""
    s, e = float(mark["start"]), float(mark["end"])
    if e - s < NOTE_SPAN:
        mid = (s + e) / 2
        s, e = mid - NOTE_SPAN / 2, mid + NOTE_SPAN / 2
    return s, e


def partial_lobe(f: np.ndarray, fk: float, f0: float, df: float) -> np.ndarray:
    """0..1 per frequency in `f`: the lobe of the partial at fk of a note at f0, analysed with bins df Hz apart.
    Half-width LOBE_CENTS, but at least 2 bins (a Hann window's main lobe) and at most LOBE_F0*f0 (gaps stay
    between partials; when 2 bins is already wider, 2 bins), with raised-cosine skirts as wide again."""
    half = min(max(fk * (2 ** (LOBE_CENTS / 1200) - 1), 2 * df), max(LOBE_F0 * f0, 2 * df))
    d = np.abs(f - fk) / half
    return np.where(d <= 1, 1.0, np.where(d < 2, 0.5 + 0.5 * np.cos(np.pi * (d - 1)), 0.0))


def sung_pitch(melody: dict | None, times: np.ndarray, mark: dict | None = None) -> np.ndarray:
    """The pitch the 고정음 card keeps away from: the marker's own note where it has one (f0_from_melody with the
    mark), the vocal elsewhere; 0 where neither is known."""
    own = f0_from_melody(melody, times, mark) if mark and mark.get("pitch") is not None else np.zeros(len(times))
    vocal = f0_from_melody(melody, times)
    return np.where(own > 0, own, vocal)


def _lobes(f: np.ndarray, f0: float, top: float) -> np.ndarray:
    """0..1 per bin: the lobes of every partial of f0 up to `top` (partial_lobe), 0 above it."""
    g = np.zeros(len(f))
    if f0 <= 0:
        return g
    df = float(f[1] - f[0])
    for k in range(1, int(top // f0) + 1):
        g = np.maximum(g, partial_lobe(f, k * f0, f0, df))
    g[f > top] = 0.0
    return g


def gap_weight(db: np.ndarray, f: np.ndarray, full: float = 4.0, none: float = 8.0) -> np.ndarray:
    """0..1 per frame and bin: 1 up to `full` dB above the local floor (the 20th percentile over +-1/6 octave),
    0 from `none` dB above it. The floor between peaks is where air and hiss sit; peaks (partials, formants,
    tones) stay out. Used where the pitch is unknown."""
    edges = np.maximum(f, 1.0)
    lo_i = np.searchsorted(f, edges * 2 ** (-1 / 6))
    hi_i = np.searchsorted(f, edges * 2 ** (1 / 6))
    # the percentile over a sliding window in frequency, on a coarse grid of bins (then interpolated)
    grid = np.unique(np.geomspace(1, len(f) - 1, 160).astype(int))
    floor = np.zeros((db.shape[0], len(grid)))
    for j, b in enumerate(grid):
        a, c = lo_i[b], max(hi_i[b], lo_i[b] + 3)
        floor[:, j] = np.percentile(db[:, a:c], 20, axis=1)
    fl = np.empty(db.shape)
    for i in range(db.shape[0]):
        fl[i] = np.interp(np.arange(len(f)), grid, floor[i])
    return np.clip((fl + none - db) / (none - full), 0, 1)


def harmonic_mask(mode: str, times: np.ndarray, f0: np.ndarray, f: np.ndarray, db: np.ndarray,
                  band: tuple[float, float] | None = None) -> np.ndarray:
    """(frames, bins) 0..1 weights for keep_masked, eased over 3 frames.

    "partials": the lobes of f0's partials up to PARTIALS_TOP (or the band's top); 0 where f0 is unknown.
    "gaps": where f0 is known, everything off its lobes (a whistle or buzz between the partials included; above
    PARTIALS_TOP the partials smear, so all of it); where it is not, the floor between peaks (gap_weight)."""
    top = min(PARTIALS_TOP, band[1]) if band else PARTIALS_TOP
    M = np.zeros(db.shape)
    known = np.asarray(f0) > 0
    if mode == "partials":
        for i in np.flatnonzero(known):
            M[i] = _lobes(f, float(f0[i]), top)
    elif mode == "gaps":
        if (~known).any():
            M[~known] = gap_weight(db[~known], f)
        for i in np.flatnonzero(known):
            M[i] = 1 - _lobes(f, float(f0[i]), PARTIALS_TOP)
    else:
        raise ValueError(mode)
    if len(M) >= 3:
        M = np.vstack([M[:1], (M[:-2] + M[1:-1] + M[2:]) / 3, M[-1:]])
    return M


def keep_masked(x: np.ndarray, y: np.ndarray, sr: int, weights, n: int = 8192, hop: int = 1024,
                ref: np.ndarray | None = None) -> np.ndarray:
    """x + M (.) (y - x): only the part of a fix that falls on the mask passes. `weights(times, f, db)` returns
    the (frames, bins) mask for frame centre `times` (seconds into x), bins `f` and the dB spectrum of `ref`
    (the audio the mask is read from; x when None).
    M = 1 everywhere gives y back (to rounding); the result stays between x and y wherever y only cuts.
    8192-point frames (5.9 Hz bins at 48 kHz) so the lobes of a low note's partials stay apart."""
    from .chain import _istft, _stft

    x = np.asarray(x, dtype=np.float32)
    d = np.asarray(y, dtype=np.float64) - x
    spec, win, n_out, n_pad = _stft(d, n, hop)
    sx, *_ = _stft(x if ref is None else np.asarray(ref, dtype=np.float32), n, hop)
    db = 10 * np.log10((np.abs(sx) ** 2).sum(axis=2) + 1e-20)
    f = np.fft.rfftfreq(n, 1 / sr)
    times = (np.arange(len(spec)) * hop - n + n / 2) / sr
    M = np.clip(weights(times, f, db), 0, 1)
    part = _istft(spec * M[:, :, None], win, n_out, n_pad, n, hop)
    return (x + part).astype(np.float32)
