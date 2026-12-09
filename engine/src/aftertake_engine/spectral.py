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
- persistence_mask / transient_weight / partial_weight: what the 쉬머 card (chain.deshimmer) may cut: a peak that
  holds over frames (a ring), not one that comes with a hit or a consonant's attack (HPSS-like), and, with the
  sung pitch known, not one on the note's own partials.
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
SHIMMER_RUN = 3            # frames a peak must hold to be a ring (2048/512 at 48 kHz: 32 ms; a noise burst's peaks don't)
SHIMMER_DRIFT = 1          # bins a ring may wander from one frame to the next and still be the same ring
HPSS_TIME = 9              # frames before a frame whose median is what held there (~100 ms at 512-sample hops)
HPSS_FREQ = 17             # bins in the median along frequency (what spreads over one frame: ~400 Hz at 23 Hz bins)
HIT_HOLD = 9               # frames a hit's ring-out stays protected after its attack (~100 ms)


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
    s, e = max(0.0, float(mark["start"])), max(0.0, float(mark["end"]))
    if e - s < NOTE_SPAN:
        mid = (s + e) / 2
        s = max(0.0, mid - NOTE_SPAN / 2)
        e = s + NOTE_SPAN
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


def _shift_max(arr: np.ndarray, drift: int) -> np.ndarray:
    out = arr.copy()
    for s in range(1, drift + 1):
        out[s:] = np.maximum(out[s:], arr[:-s])
        out[:-s] = np.maximum(out[:-s], arr[s:])
    return out


def persistence_mask(hot: np.ndarray, run: int = SHIMMER_RUN, drift: int = SHIMMER_DRIFT) -> np.ndarray:
    """(frames, bins) True where `hot` lies on a connected ridge of at least `run` consecutive frames allowing
    at most `drift` bins of movement per frame step. A ring or held shimmer passes (at every frame of its run);
    a single frame and the random peaks of a noise burst (a snare, a 「츠」) do not."""
    hot = np.asarray(hot, bool)
    n = len(hot)
    if n < run:
        return np.zeros_like(hot)
    fwd = np.zeros(hot.shape, dtype=np.int32)
    fwd[0] = hot[0].astype(np.int32)
    for t in range(1, n):
        fwd[t] = np.where(hot[t], _shift_max(fwd[t - 1], drift) + 1, 0)
    bwd = np.zeros(hot.shape, dtype=np.int32)
    bwd[n - 1] = hot[n - 1].astype(np.int32)
    for t in range(n - 2, -1, -1):
        bwd[t] = np.where(hot[t], _shift_max(bwd[t + 1], drift) + 1, 0)
    return hot & ((fwd + bwd - 1) >= run)


def _median_filter(m: np.ndarray, size: int, axis: int) -> np.ndarray:
    """Running median of `size` (odd) values along `axis` of a 2-D array, edges repeated."""
    half = size // 2
    pad = [(0, 0), (0, 0)]
    pad[axis] = (half, half)
    p = np.pad(m, pad, mode="edge")
    win = np.lib.stride_tricks.sliding_window_view(p, size, axis=axis)
    return np.median(win, axis=-1)


def _held_before(mag: np.ndarray, time: int) -> np.ndarray:
    """Per bin, the median of the `time` frames before each frame (what held there before it); the first frame
    has only itself."""
    p = np.concatenate([np.repeat(mag[:1], time, axis=0), mag[:-1]], axis=0)
    win = np.lib.stride_tricks.sliding_window_view(p, time, axis=0)
    return np.median(win, axis=-1)


def transient_weight(mag: np.ndarray, time: int = HPSS_TIME, freq: int = HPSS_FREQ,
                     hold: int = HIT_HOLD) -> np.ndarray:
    """(frames, bins) 0..1: how much of each bin is a hit or an attack rather than a held sound, from a magnitude
    spectrogram (frames, bins).

    HPSS-like: H, the median of the `time` frames before (what held at that bin), against P, the median over
    `freq` neighbouring bins in the frame (what spreads across frequency), as the soft mask P²/(H²+P²): a drum
    hit or a consonant's onset is near 1 in its attack frame, a held ring near 0 (its bin held and its
    neighbours are low). A hit rings on after its attack (a drum's or a cymbal's partials stand out of the
    spectrum as narrowly as a ring for tens of ms), so for `hold` frames the attack's weight stays on the bins
    that stand 6 dB or more above what held there before the attack (fully from 9 dB); a ring that was already
    there before the hit is not lit by it and stays near 0."""
    mag = np.asarray(mag, dtype=np.float64)
    if mag.size == 0:
        return np.zeros(mag.shape)
    H = _held_before(mag, max(1, int(time)))
    P = _median_filter(mag, max(1, freq | 1), axis=1)
    attack = P ** 2 / (H ** 2 + P ** 2 + 1e-30)
    w = attack.copy()
    db = 20 * np.log10(mag + 1e-12)
    hdb = 20 * np.log10(H + 1e-12)
    for k in range(1, min(hold, len(mag) - 1) + 1):
        lit = np.clip((db[k:] - hdb[:-k] - 6.0) / 3.0, 0.0, 1.0)     # above what held before the attack k frames ago
        w[k:] = np.maximum(w[k:], attack[:-k] * lit)
    return w


def partial_weight(f: np.ndarray, f0: np.ndarray, top: float = PARTIALS_TOP) -> np.ndarray:
    """(frames, bins) 0..1: the lobes of the sung note's partials (partial_lobe, up to `top`) in each frame with a
    known pitch `f0` (Hz per frame, 0 unknown); 0 where the pitch is unknown. Frames with the same pitch to a
    tenth of a hertz share one row."""
    f0 = np.asarray(f0, dtype=float)
    out = np.zeros((len(f0), len(f)))
    rows: dict[float, np.ndarray] = {}
    for i in np.flatnonzero(f0 > 0):
        key = round(float(f0[i]), 1)
        if key not in rows:
            rows[key] = _lobes(f, key, top)
        out[i] = rows[key]
    return out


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


def cepstral_smooth_gain(cut_db: np.ndarray, sr: int, n: int, f0: np.ndarray | None = None,
                         alpha_env: float = 0.15, alpha_rest: float = 0.48) -> np.ndarray:
    """Breithaupt-Gerkmann-Martin (IEEE SPL 2007) real-cepstrum temporal smoothing on positive cut_dB maps.

    Smooths isolated per-bin fluctuations (musical noise) along time while preserving broad vocal formants
    (low quefrencies) and, when `f0` is known, pitch quefrencies (`sr / f0`). Always clipped to >= 0 (cut-only).
    """
    cut = np.asarray(cut_db, dtype=np.float64)
    if cut.shape[0] <= 2 or cut.shape[1] <= 4 or not np.any(cut > 0):
        return np.maximum(0.0, cut)
    ceps = np.fft.irfft(cut, n=n, axis=1)
    nq = ceps.shape[1]
    env_end = min(nq // 2, 16)
    base_alpha = np.full(nq, alpha_rest, dtype=np.float64)
    # Mirror low quefrencies around DC/Nyquist for real symmetric FFT
    if env_end > 0:
        base_alpha[:env_end] = alpha_env
        base_alpha[-env_end:] = alpha_env

    out = np.empty_like(ceps)
    out[0] = ceps[0]
    f0_arr = None if f0 is None else np.asarray(f0, dtype=np.float64)
    for t in range(1, len(ceps)):
        if f0_arr is not None and t < len(f0_arr) and f0_arr[t] >= 70.0:
            q0 = int(round(sr / float(f0_arr[t])))
            if env_end <= q0 < nq // 2 - 2:
                a = base_alpha.copy()
                lo_q, hi_q = max(env_end, q0 - 2), min(nq // 2, q0 + 3)
                a[lo_q:hi_q] = alpha_env
                a[nq - hi_q:nq - lo_q] = alpha_env
            else:
                a = base_alpha
        else:
            a = base_alpha
        out[t] = a * out[t - 1] + (1.0 - a) * ceps[t]
    sm = np.fft.rfft(out, n=n, axis=1).real[:, :cut.shape[1]]
    return np.maximum(0.0, sm)


def voiced_running_median(v: np.ndarray, voiced: np.ndarray | None, fps: float,
                          half: float = 1.2, step: int = 4) -> np.ndarray:
    """Running median computed across voiced frames (`voiced`), falling back cleanly when sparse."""
    from .similar import _running_median

    arr = np.asarray(v, dtype=np.float64)
    if arr.ndim == 1:
        arr2 = arr[:, None]
    else:
        arr2 = arr
    if voiced is None:
        res = _running_median(arr2, fps, half=half, step=step)
        return res[:, 0] if arr.ndim == 1 else res
    mask = np.asarray(voiced, bool)
    if int(mask.sum()) < 6:
        res = _running_median(arr2, fps, half=min(half, 0.4), step=step)
        return res[:, 0] if arr.ndim == 1 else res

    n = len(arr2)
    win = max(5, int(half * fps))
    grid = list(range(0, n, step))
    if grid[-1] != n - 1:
        grid.append(n - 1)
    v_idx = np.flatnonzero(mask)
    g_vals = np.empty((len(grid), arr2.shape[1]), dtype=np.float64)
    for gi, t in enumerate(grid):
        lo, hi = max(0, t - win), min(n, t + win + 1)
        sel = v_idx[(v_idx >= lo) & (v_idx < hi)]
        if len(sel) >= 3:
            g_vals[gi] = np.median(arr2[sel], axis=0)
        else:
            g_vals[gi] = np.median(arr2[lo:hi], axis=0)
    t_all = np.arange(n, dtype=np.float64)
    out = np.empty_like(arr2)
    for c in range(arr2.shape[1]):
        out[:, c] = np.interp(t_all, grid, g_vals[:, c])
    return out[:, 0] if arr.ndim == 1 else out


def spectral_moments(p: np.ndarray, f: np.ndarray, lo: float, hi: float) -> tuple[np.ndarray, np.ndarray]:
    """Per-frame (centroid_hz, spectral_flatness) computed inside `[lo, hi)` Hz (zero ZCR)."""
    sel = (f >= lo) & (f < hi)
    if not np.any(sel):
        z = np.zeros(len(p), dtype=np.float64)
        return z, z.copy()
    sub = np.maximum(np.asarray(p[:, sel], dtype=np.float64), 0.0)
    fb = f[sel][None, :]
    tot = sub.sum(axis=1)
    centroid = np.where(tot > 1e-20, (sub * fb).sum(axis=1) / np.maximum(tot, 1e-20), 0.5 * (lo + hi))
    gmean = np.exp(np.mean(np.log(sub + 1e-24), axis=1))
    amean = np.mean(sub, axis=1) + 1e-24
    flatness = np.clip(gmean / amean, 0.0, 1.0)
    return centroid, flatness


def icc_side_glitter_cut(spec_l: np.ndarray, spec_r: np.ndarray, f: np.ndarray, sr: int, hop: int, a: float,
                         lo: float = 6500.0, hi: float = 15000.0, max_db: float = 3.5) -> np.ndarray:
    """Side-only attenuation (dB >= 0) where HF inter-channel coherence breaks or flips anti-phase.

    Leaves Mid `(L+R)/sqrt(2)` bit-identical and preserves mono / equal L==R / positive stereo panning.
    """
    from .chain import _asym_smooth_time

    if a <= 0 or len(spec_l) < 3:
        return np.zeros(spec_l.shape, dtype=np.float64)
    pl = (np.abs(spec_l) ** 2).astype(np.float64)
    pr = (np.abs(spec_r) ** 2).astype(np.float64)
    plr = (spec_l * np.conj(spec_r)).astype(np.complex128)
    win_t = 9
    half = win_t // 2

    def _box(arr):
        pad = np.pad(arr, ((half, half), (0, 0)), mode="edge")
        cs = np.concatenate([np.zeros((1, arr.shape[1]), dtype=arr.dtype), np.cumsum(pad, axis=0)], axis=0)
        return (cs[win_t:] - cs[:-win_t]) / float(win_t)

    apl = _box(pl)
    apr = _box(pr)
    aplr = _box(plr.real) + 1j * _box(plr.imag)
    denom = np.sqrt(np.maximum(apl * apr, 0.0)) + 1e-20
    gamma = aplr / denom
    msc = np.clip((np.abs(gamma) ** 2), 0.0, 1.0)
    re_g = np.clip(gamma.real, -1.0, 1.0)

    # Low coherence OR coherent anti-phase, gated by Side/Mid prominence
    low_coh = np.clip((0.68 - msc) / 0.53, 0.0, 1.0)
    anti = np.clip((-re_g - 0.18) / 0.65, 0.0, 1.0)
    mid_e = np.abs(spec_l + spec_r) ** 2 * 0.5
    side_e = np.abs(spec_l - spec_r) ** 2 * 0.5
    s_ratio = side_e / (mid_e + side_e + 1e-20)
    # Ignore pure anti-phase unless meaningful HF energy exists relative to frame level
    frame_tot = apl + apr
    med_e = float(np.percentile(frame_tot, 95)) * 1e-5 + 1e-18
    gate = np.clip((s_ratio - 0.18) / 0.32, 0.0, 1.0) * (frame_tot > med_e)

    # Gate only sharp transient attacks (>0.65 HPSS score) so steady incoherent HF fizz can still settle cleanly
    tw = transient_weight(np.sqrt(pl + pr))
    protect = 1.0 - 0.85 * np.clip((tw - 0.65) / 0.35, 0.0, 1.0)
    band_hi = min(float(hi), sr * 0.45)
    shape = np.clip((f - lo) / max(300.0, lo * 0.12), 0.0, 1.0) * np.clip((band_hi - f) / 800.0, 0.0, 1.0)
    score = np.maximum(low_coh, anti) * gate * protect * shape[None, :]
    cut = np.clip(score * (max_db * a), 0.0, max_db * a)
    cut = _asym_smooth_time(cut, sr, hop, att_ms=10.0, rel_ms=75.0)
    return np.clip(cut * shape[None, :] * protect, 0.0, max_db * a)


def interharmonic_hash_cut(db: np.ndarray, f: np.ndarray, f0: np.ndarray, sr: int, hop: int, a: float,
                           lo: float = 1500.0, hi: float = 8000.0, max_db: float = 3.0) -> np.ndarray:
    """Cut-only (dB >= 0) suppression of inter-harmonic buzz / half-integer subharmonic hash (`(k+0.5)*f0`).

    Strictly protects integer harmonic partials via `partial_weight(f, f0)` and returns 0 on unvoiced frames.
    """
    from .chain import _asym_smooth_time

    if a <= 0 or f0 is None or len(db) < 3:
        return np.zeros(db.shape, dtype=np.float64)
    pitch = np.asarray(f0, dtype=np.float64)
    voiced = pitch >= 70.0
    if int(voiced.sum()) < 3:
        return np.zeros(db.shape, dtype=np.float64)

    band_hi = min(float(hi), sr * 0.45)
    shape = np.clip((f - lo) / 250.0, 0.0, 1.0) * np.clip((band_hi - f) / 400.0, 0.0, 1.0)
    pw = partial_weight(f, np.where(voiced, pitch, 0.0), top=band_hi)
    gap_w = (1.0 - pw) * voiced[:, None] * shape[None, :]
    if not np.any(gap_w > 0.05):
        return np.zeros(db.shape, dtype=np.float64)

    p_lin = 10.0 ** (np.clip(db, -120.0, 40.0) / 10.0)
    prot = 1.0 - 0.85 * transient_weight(np.sqrt(p_lin))
    ref_voiced_e = float(np.percentile(p_lin[voiced].mean(axis=1), 95)) + 1e-18
    abs_floor = ref_voiced_e * 1e-5
    edges = [(1500.0, 2250.0, -9.5), (2250.0, 3400.0, -8.5), (3400.0, 5000.0, -7.5),
             (5000.0, min(band_hi, 8000.0), -6.5)]
    cut = np.zeros(db.shape, dtype=np.float64)
    for b0, b1, abs_thr in edges:
        if b1 <= b0 + 100.0:
            continue
        bmask = (f >= b0) & (f < b1)
        if not np.any(bmask):
            continue
        gw_b = gap_w[:, bmask]
        pw_b = pw[:, bmask]
        g_e = (p_lin[:, bmask] * gw_b).sum(axis=1)
        p_e = (p_lin[:, bmask] * pw_b).sum(axis=1)
        mean_ge = g_e / np.maximum(gw_b.sum(axis=1), 1.0)
        active_b = voiced & (mean_ge > abs_floor)
        if not np.any(active_b):
            continue
        q_db = 10.0 * np.log10((g_e + 1e-18) / (p_e + 1e-18))
        # Cap reference baseline against clean absolute floor so 100%-hash clips still get cleaned
        base = min(float(np.percentile(q_db[active_b], 20)) + 3.5, abs_thr)
        excess = np.where(active_b, np.maximum(0.0, q_db - base), 0.0)
        if len(excess) >= 5:
            excess = np.convolve(excess, np.ones(5) / 5.0, mode="same")
        band_cut = np.minimum(max_db * a, np.maximum(0.0, excess) * (0.45 + 0.40 * a))
        cut += band_cut[:, None] * (gap_w * bmask[None, :])

    cut = _asym_smooth_time(cut, sr, hop, att_ms=8.0, rel_ms=65.0)
    return np.clip(cut * gap_w * prot, 0.0, max_db * a)


def fixed_tone_fingerprint(x: np.ndarray, sr: int, n: int = 16384, hop: int = 4096,
                           limit: int = 8) -> list[dict]:
    """Afchar et al. (ISMIR 2025) song-level average log-spectrum minus local sliding minimum (~70 Hz)."""
    from .chain import _stft

    arr = np.asarray(x, dtype=np.float32)
    if arr.ndim == 1:
        arr = arr[:, None]
    if len(arr) < n:
        return []
    spec, _, _, _ = _stft(arr, n, hop)
    mean_p = (np.abs(spec) ** 2).mean(axis=(0, 2))
    db = 10.0 * np.log10(mean_p + 1e-20)
    f = np.fft.rfftfreq(n, 1.0 / sr)
    df = float(f[1] - f[0])
    half = max(3, int(round(35.0 / max(df, 1e-6))))
    pad = np.pad(db, (half, half), mode="edge")
    win = np.lib.stride_tricks.sliding_window_view(pad, 2 * half + 1)
    baseline = np.min(win, axis=1)
    fp = db - baseline
    is_peak = np.r_[False, (fp[1:-1] >= fp[:-2]) & (fp[1:-1] >= fp[2:]), False]
    valid = is_peak & (f >= 1200.0) & (f <= min(16000.0, sr * 0.45)) & (fp > 6.0)
    idx = np.flatnonzero(valid)
    idx = idx[np.argsort(fp[idx])[::-1]]
    out: list[dict] = []
    for k in idx:
        hz = float(f[k])
        if any(abs(hz - o["hz"]) < 45.0 for o in out):
            continue
        out.append({"hz": round(hz, 1), "excess_db": round(float(fp[k]), 2)})
        if len(out) >= limit:
            break
    return out


def hf_slew_soften(x: np.ndarray, sr: int, a: float, cutoff_hz: float = 8000.0,
                   global_abs_thr: float | None = None) -> np.ndarray:
    """Zero-lag linear-phase Airwindows-style HF acceleration spike softener (no broadband high cut)."""
    from .bands import split_band

    arr = np.asarray(x, dtype=np.float32)
    if a <= 0 or len(arr) < 16 or sr <= cutoff_hz * 2.2:
        return arr
    pad_n = min(2048, len(arr))
    padded = np.pad(arr, ((pad_n, pad_n), (0, 0)), mode="constant")
    hi_pad, _ = split_band(padded, sr, float(cutoff_hz), float(min(sr * 0.48, 22000.0)))
    hi64 = hi_pad[pad_n:pad_n + len(arr)].astype(np.float64)
    # 2nd difference (sample-rate normalized acceleration spikes above cutoff)
    acc = np.zeros_like(hi64)
    acc[1:-1] = hi64[:-2] - 2.0 * hi64[1:-1] + hi64[2:]
    rms_acc = np.sqrt(np.mean(acc ** 2, axis=0, keepdims=True) + 1e-18)
    abs_thr = np.percentile(np.abs(arr), 99.5, axis=0, keepdims=True) * 0.015 + 1e-5
    if global_abs_thr is not None:
        abs_thr = np.maximum(abs_thr, float(global_abs_thr))
    thr = np.maximum((2.8 - 1.3 * min(1.0, float(a))) * rms_acc, abs_thr)
    excess = np.maximum(0.0, np.abs(acc) - thr)
    over = excess > 0.0
    if not np.any(over):
        return arr
    blend = np.clip(0.38 * float(a), 0.0, 0.55)
    soft_acc = np.where(
        over,
        np.sign(acc) * (thr + np.tanh(excess / np.maximum(thr, 1e-9)) * thr),
        acc,
    )
    # 2nd difference at a positive spike is negative; +k*(acc - soft_acc) pulls spikes inward
    # and is strictly contractive for blend <= 1.0 (discrete Laplacian eigenvalues in [-4, 0]).
    delta_hi = np.where(over, (blend * 0.25) * (acc - soft_acc), 0.0)
    return (arr.astype(np.float64) + delta_hi).astype(np.float32)
