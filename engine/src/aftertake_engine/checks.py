"""Checks run on every candidate, so the app can warn before the user picks something that broke the song."""
from __future__ import annotations

import numpy as np

# Pitch classes from 200 Hz up: low enough for the voice, high enough that cutting bass or rumble does not
# move the picture. Measured on 「네가 불행했음 좋겠어」: denoise, declick, a 4 kHz low-pass and a 300 Hz
# low cut all stay >= 0.92 per frame; shifting a phrase by half a semitone drops most frames below 0.65.
LO_HZ, HI_HZ = 200.0, 2000.0
N_FFT, HOP = 4096, 1024
DIFF_BELOW = 0.85      # a frame whose pitch picture is less similar than this has changed notes
FLOOR = 0.03           # band level, relative to the song's loud level, below which a frame is hiss or silence
ADDED = 0.1            # a candidate frame this much louder than the original (10x) added a sound
# Taking a sound out (a stray guitar note, a bass coming in) adds nothing: at fine frequency resolution the
# candidate is nowhere clearly louder than the original. Moved notes put partials where the original has none,
# even when turned down. Measured (share of the candidate's 200-2000 Hz spectrum above twice the original):
# notes mixed into 「미완의 궤도」 and taken out again <= 0.007 (90th percentile of frames); synthetic chords with
# notes taken out <= 0.012 (their partials beat, so the original dips where the candidate does not); the same
# notes a semitone off mostly >= 0.023, also with the whole passage 10 dB down; chords moved a semitone at
# 0.1-0.5x gain 0.30-0.49.
NEW_TOL = 2.0          # a bin counts as new where the candidate is more than this times the original (+6 dB)
NEW_SHARE = 0.02       # a frame with at least this share of new spectrum moved notes; below it, a sound went
MOVED_SHARE = 0.2      # a run broken into pieces too short to judge alone counts as moved from this share up
MIN_RUN = 0.06         # seconds of consecutive changed frames before it counts (one odd frame does not)
PAD = 0.10             # seconds compared on each side of a changed range
# An intended move (the 음정/박자 card: a note moved on purpose) is measured instead of compared: frames whose
# window touches the note (plus INTENDED_PAD, the move's shift and the stretch before it that made room) leave
# the comparison, and the move itself is measured on the mixes (the candidate against the original), never on
# the stem the stretcher made (that would only measure the stretcher). Measured on a +50-cent 440 Hz voice over
# a bass: -50 asked, -49 to -51 measured; a doubled voice (the old note left under the moved one) leaves about
# as much energy as it adds (orig_left 0 dB), a clean move under -10 dB.
INTENDED_PAD = 0.02    # s: the crossfades sit inside the note; this covers the window's rounding
PITCH_TOL = 20.0       # cents a measured move may miss the asked one by...
PITCH_TOL_SHARE = 0.35  # ...or this share of the asked move, the larger
PITCH_LEFT_DB = -4.0   # the original note left at or above this (dB of the added energy): doubled, not moved
PITCH_BAND = (100.0, 5000.0)   # Hz: where a voice's partials are looked for
PITCH_STEP = 2.0       # cents between the log-frequency bins the move is measured on
PITCH_SEARCH = 150.0   # cents searched beyond the asked move, each way
PITCH_MOVED = 0.02     # share of the note's energy that must change before a move is measured (else 0 cents)
SHIFT_TOL_MS = 15.0    # ms a measured onset shift may miss the asked one by...
SHIFT_TOL_SHARE = 0.4  # ...or this share of the asked shift, the larger
SHIFT_MIN_CORR = 0.25  # minimum normalized differential-flux correlation to trust a shift measurement


def shift_guard(shift_ms: float | None) -> float:
    """Seconds before a note whose start moves by `shift_ms` that are played faster or slower to make room
    (chain.stretch_note): 2.5 times the move, at least 60 ms, so that stretch runs at most 1.4x off. 0 without
    a move."""
    d = abs(float(shift_ms or 0.0)) / 1000
    return 0.0 if d < 1e-6 else max(0.06, 2.5 * d)


def intended_extent(item: dict) -> tuple[float, float]:
    """The stretch an intended move may change: the note, INTENDED_PAD and the shift on each side, and before it
    the stretch that made room for a moved start."""
    shift = abs(float(item.get("shift_ms") or 0.0)) / 1000
    pad = INTENDED_PAD + shift
    return float(item["start"]) - pad - shift_guard(item.get("shift_ms")), float(item["end"]) + pad


def _note_power(x: np.ndarray, sr: int, a: float, b: float) -> tuple[np.ndarray, np.ndarray]:
    """Power spectrum (channel powers added) of x[a:b] seconds under one Hann window, zero-padded to at least
    16384 points, and its frequencies."""
    seg = x.reshape(len(x), -1)[max(0, int(a * sr)):max(0, int(b * sr))].astype(np.float64)
    n = len(seg)
    size = max(16384, 1 << max(1, (n - 1).bit_length()))
    win = np.hanning(n)
    p = sum(np.abs(np.fft.rfft(seg[:, c] * win, size)) ** 2 for c in range(seg.shape[1]))
    return p, np.fft.rfftfreq(size, 1 / sr)


def _move_fallback(po: np.ndarray, pc: np.ndarray, f: np.ndarray, expected: float) -> float | None:
    """The move as the change in the leading pitch (spectral.hsum_f0) of the two spectra, when it stays within
    the search around the asked move; None otherwise."""
    from .spectral import hsum_f0

    # hsum_f0 wants ~6 Hz bins: fold the fine spectrum down to that
    step = max(1, int(round(5.86 / float(f[1] - f[0]))))
    m = len(f) // step
    fo = (po[:m * step].reshape(m, step).sum(axis=1))[None, :]
    fc = (pc[:m * step].reshape(m, step).sum(axis=1))[None, :]
    ff = f[:m * step:step]
    o, c = float(hsum_f0(fo, ff)[0]), float(hsum_f0(fc, ff)[0])
    if o <= 0 or c <= 0:
        return None
    cents = 1200 * np.log2(c / o)
    return cents if abs(cents - expected) <= PITCH_SEARCH else None


def _measure_shift_ms(orig: np.ndarray, cand: np.ndarray, sr: int, s: float, e: float,
                      expected_shift_ms: float) -> float | None:
    """Measure how far the note onset at `s` moved in ms using differential positive spectral flux between
    `orig` and `cand` (common unmoved accompaniment flux cancels out). Returns 0.0 if audio is unchanged,
    `None` if onset movement is unmeasurable."""
    limit = min(len(orig), len(cand)) / sr
    margin = max(0.06, abs(expected_shift_ms) / 1000.0 + 0.05)
    w0 = max(0.0, s - margin)
    w1 = min(limit, max(w0 + 0.12, min(e, s + max(0.18, abs(expected_shift_ms) / 1000.0 + 0.10))))
    i0, i1 = int(round(w0 * sr)), int(round(w1 * sr))
    if i1 - i0 < max(64, int(0.06 * sr)):
        return None
    oa = orig[i0:i1].reshape(-1, orig.shape[1] if orig.ndim > 1 else 1).astype(np.float64)
    ca = cand[i0:i1].reshape(-1, cand.shape[1] if cand.ndim > 1 else 1).astype(np.float64)
    o_norm = float(np.linalg.norm(oa))
    if o_norm <= 1e-12:
        return None
    if float(np.linalg.norm(ca - oa)) < 1e-4 * o_norm:
        return 0.0
    n_fft = max(512, 1 << int(round(np.log2(max(256, sr * 0.02)))))
    hop = max(32, int(round(sr * 0.002)))
    if len(oa) < n_fft + 2 * hop:
        return None
    frames = 1 + (len(oa) - n_fft) // hop
    idx = np.arange(n_fft)[None, :] + hop * np.arange(frames)[:, None]
    win = np.hanning(n_fft)
    f = np.fft.rfftfreq(n_fft, 1 / sr)
    sel = (f >= 200.0) & (f <= 4000.0)
    mo = sum(np.abs(np.fft.rfft(oa[idx, c] * win, axis=1))[:, sel] for c in range(oa.shape[1]))
    mc = sum(np.abs(np.fft.rfft(ca[idx, c] * win, axis=1))[:, sel] for c in range(ca.shape[1]))
    dmo_raw = np.maximum(np.diff(mo, axis=0), 0.0)
    dmc_raw = np.maximum(np.diff(mc, axis=0), 0.0)
    shared = np.minimum(dmo_raw, dmc_raw)
    flux_o = (dmo_raw - shared).sum(axis=1)
    flux_c = (dmc_raw - shared).sum(axis=1)
    fo_norm, fc_norm = float(np.linalg.norm(flux_o)), float(np.linalg.norm(flux_c))
    if fo_norm <= 1e-9 or fc_norm <= 1e-9:
        return None
    max_k = int(round((abs(expected_shift_ms) + 60.0) / 1000.0 * sr / hop))
    max_k = min(max_k, max(0, len(flux_o) - 3))
    if max_k < 1:
        return None
    lags = np.arange(-max_k, max_k + 1)
    corr = np.array([
        float(np.dot(flux_o[max(0, -k):len(flux_o) - max(0, k)], flux_c[max(0, k):len(flux_c) - max(0, -k)]))
        for k in lags
    ])
    peak_i = int(np.argmax(corr))
    if corr[peak_i] / (fo_norm * fc_norm + 1e-20) < SHIFT_MIN_CORR:
        return None
    frac = 0.0
    if 0 < peak_i < len(corr) - 1:
        den = corr[peak_i - 1] - 2 * corr[peak_i] + corr[peak_i + 1]
        if den < 0:
            frac = float(np.clip(0.5 * (corr[peak_i - 1] - corr[peak_i + 1]) / den, -0.5, 0.5))
    return round(float((lags[peak_i] + frac) * hop * 1000.0 / sr), 1)


def _smooth_bins(x: np.ndarray, width: int = 15) -> np.ndarray:
    k = np.hanning(width + 2)[1:-1]
    k /= k.sum()
    return np.convolve(x, k, mode="same")


def pitch_move(orig: np.ndarray, cand: np.ndarray, sr: int, item: dict) -> dict:
    """How far the note of an intended move {start, end, cents, shift_ms} actually moved, measured on the mixes.

    Over the middle of the note (past the crossfades, the moved start and its first 15%), what the candidate
    took out of the original's spectrum (the note where it was) is lined up on a log-frequency axis with what it
    added (the note where it went): the lag of the best match is the move in cents. Everything that did not
    change (the band, the bass) cancels, so a quiet voice in a loud mix is measured as well as a loud one. When
    the note did not change, the move is 0; when the two do not line up, the leading pitch of each is compared.
    `orig_left_db`: energy remaining at the original note's expected harmonics against moved energy (dB, -30 at
    the least): measured directly in the log-frequency harmonic bins rather than broadband band energy sums,
    so unrelated EQ/filter cuts elsewhere do not mask doubling or trigger false doubling warnings.
    When `shift_ms != 0`, onset displacement is also measured and checked (`expected_shift_ms`, `measured_shift_ms`).
    Returns {start, end, expected_cents, measured_cents, expected_shift_ms, measured_shift_ms, within_tol, orig_left_db}."""
    expected = float(item.get("cents") or 0.0)
    expected_shift = float(item.get("shift_ms") or 0.0)
    s, e = float(item["start"]), float(item["end"])
    d = expected_shift / 1000
    out: dict = {
        "start": round(s, 3),
        "end": round(e, 3),
        "expected_cents": round(expected, 2),
        "measured_cents": None,
        "expected_shift_ms": round(expected_shift, 2),
        "measured_shift_ms": None,
        "within_tol": False,
        "orig_left_db": None,
    }
    xf = min(0.02, max(0.0, e - s) / 4)
    a, b = s + xf + max(d, 0.0), e - xf
    if b - a > 0.08:
        a += 0.15 * (b - a)                      # past the start: the onset's glide is not the note
    limit = min(len(orig), len(cand)) / sr
    a, b = max(0.0, a), min(limit, b)
    if b - a < 0.03:
        return out
    po, f = _note_power(orig, sr, a, b)
    pc, _ = _note_power(cand, sr, a, b)
    sel = (f >= PITCH_BAND[0]) & (f <= PITCH_BAND[1])
    eo, ec = float(po[sel].sum()), float(pc[sel].sum())
    took = np.maximum(po - pc, 0.0)[sel]
    gave = np.maximum(pc - po, 0.0)[sel]
    tol = max(PITCH_TOL, PITCH_TOL_SHARE * abs(expected))
    if eo + ec <= 1e-12 or (took.sum() + gave.sum()) < PITCH_MOVED * (eo + ec):
        measured, left = 0.0, None                # nothing there, or nothing changed: the note did not move
    else:
        g = PITCH_BAND[0] * 2 ** (np.arange(0.0, 1200 * np.log2(PITCH_BAND[1] / PITCH_BAND[0]), PITCH_STEP) / 1200)
        took_g = np.interp(g, f[sel], took)
        gave_g = np.interp(g, f[sel], gave)
        R = np.sqrt(took_g)
        A = np.sqrt(gave_g)
        span = int(np.ceil((abs(expected) + PITCH_SEARCH) / PITCH_STEP))
        lags = np.arange(-span, span + 1)
        corr = np.array([float(np.dot(R[max(0, -k):len(R) - max(0, k)], A[max(0, k):len(A) - max(0, -k)]))
                         for k in lags])
        norm = float(np.linalg.norm(R) * np.linalg.norm(A)) + 1e-20
        i = int(np.argmax(corr))
        measured = None
        if corr[i] / norm >= 0.2:
            frac = 0.0
            if 0 < i < len(corr) - 1:
                den = corr[i - 1] - 2 * corr[i] + corr[i + 1]
                if den < 0:
                    frac = float(np.clip(0.5 * (corr[i - 1] - corr[i + 1]) / den, -0.5, 0.5))
            measured = float((lags[i] + frac) * PITCH_STEP)
        else:
            measured = _move_fallback(po, pc, f, expected)
        left = None
        if measured is not None and abs(expected) >= 15.0:
            shift_bins = measured / PITCH_STEP
            exp_orig = np.interp(
                np.arange(len(g), dtype=np.float64) + shift_bins,
                np.arange(len(g), dtype=np.float64),
                gave_g,
                left=0.0,
                right=0.0,
            )
            exp_s = _smooth_bins(exp_orig)
            took_s = _smooth_bins(took_g)
            total_exp = float(exp_s.sum())
            if total_exp > 1e-20:
                removed = float(np.minimum(took_s, exp_s).sum())
                ratio = (total_exp - removed) / total_exp
                left = round(float(10 * np.log10(np.clip(ratio, 1e-3, 1.0))), 1) + 0.0
    measured_shift = _measure_shift_ms(orig, cand, sr, s, e, expected_shift) if abs(expected_shift) > 0.01 else None
    out["measured_cents"] = None if measured is None else round(measured, 1)
    out["measured_shift_ms"] = measured_shift
    if abs(expected_shift) > 0.01 and measured_shift is None:
        out["shift_unmeasurable"] = True
    out["orig_left_db"] = left
    pitch_ok = bool(measured is not None and abs(measured - expected) <= tol and (left is None or left < PITCH_LEFT_DB))
    if abs(expected_shift) > 0.01:
        shift_tol = max(SHIFT_TOL_MS, SHIFT_TOL_SHARE * abs(expected_shift))
        shift_ok = bool(measured_shift is not None and abs(measured_shift - expected_shift) <= shift_tol)
    else:
        shift_ok = True
    out["within_tol"] = bool(pitch_ok and shift_ok)
    return out


def clean_intended(intended) -> list[dict]:
    """The usable items of an `intended` list ({start, end, cents, shift_ms}, start < end, finite numbers),
    as plain floats; anything else is left out."""
    out = []
    for it in intended or []:
        if not isinstance(it, dict):
            continue
        try:
            s, e = float(it["start"]), float(it["end"])
            c, d = float(it.get("cents") or 0.0), float(it.get("shift_ms") or 0.0)
        except (KeyError, TypeError, ValueError):
            continue
        if all(np.isfinite(v) for v in (s, e, c, d)) and e > s:
            out.append({"start": s, "end": e, "cents": c, "shift_ms": d})
    return out


def _compare(a: np.ndarray, b: np.ndarray, sr: int) -> tuple[np.ndarray, np.ndarray, np.ndarray, np.ndarray]:
    """Per frame of two equally long pieces: pitch-class similarity, each one's band energy, and the share of b's
    200-2000 Hz spectrum that is clearly louder (NEW_TOL) than a's in the same bins.

    Pitch classes are the 12 notes with octaves folded. `a` and `b` are (n,) or (n, channels); channel
    magnitudes are added, not the samples, so a part that sits only in the stereo sides (left and right in
    opposite phase) still counts."""
    xa, xb = a.reshape(len(a), -1), b.reshape(len(b), -1)
    if len(xa) < N_FFT:
        xa = np.pad(xa, ((0, N_FFT - len(xa)), (0, 0)))
        xb = np.pad(xb, ((0, N_FFT - len(xb)), (0, 0)))
    frames = 1 + (len(xa) - N_FFT) // HOP
    f = np.fft.rfftfreq(N_FFT, 1 / sr)
    sel = (f >= LO_HZ) & (f <= HI_HZ)
    pc = (np.round(12 * np.log2(f[sel] / 440.0)) % 12).astype(int)
    fold = np.zeros((len(pc), 12))
    fold[np.arange(len(pc)), pc] = 1
    win = np.hanning(N_FFT).astype(np.float32)
    sim, ea, eb, new = (np.zeros(frames) for _ in range(4))
    step = 512                                    # frames per FFT batch, to bound memory on long songs
    for i in range(0, frames, step):
        j = min(frames, i + step)
        idx = np.arange(N_FFT)[None, :] + HOP * np.arange(i, j)[:, None]
        ma = sum(np.abs(np.fft.rfft(xa[idx, c] * win, axis=1))[:, sel] for c in range(xa.shape[1]))
        mb = sum(np.abs(np.fft.rfft(xb[idx, c] * win, axis=1))[:, sel] for c in range(xb.shape[1]))
        ca, cb = ma @ fold, mb @ fold
        ca /= np.linalg.norm(ca, axis=1, keepdims=True) + 1e-12
        cb /= np.linalg.norm(cb, axis=1, keepdims=True) + 1e-12
        sim[i:j] = (ca * cb).sum(axis=1)
        ea[i:j], eb[i:j] = ma.sum(axis=1), mb.sum(axis=1)
        new[i:j] = np.maximum(mb - NEW_TOL * ma, 0).sum(axis=1) / (eb[i:j] + 1e-12)
    return sim, ea, eb, new


def _runs(mask: np.ndarray) -> list[tuple[int, int]]:
    """[start, end) of each stretch of True."""
    edges = np.flatnonzero(np.diff(np.concatenate([[0], mask.astype(np.int8), [0]])))
    return list(zip(edges[::2].tolist(), edges[1::2].tolist()))


def song_level(mono: np.ndarray, sr: int, frames: int = 1500) -> float:
    """The song's loud level in the band: 90th percentile of up to `frames` evenly spread frames.
    `mono` may also be (n, channels): channel magnitudes are added, as in _compare()."""
    n = max(1, (len(mono) - N_FFT) // HOP)
    picks = np.unique(np.linspace(0, n - 1, min(n, frames)).astype(int))
    f = np.fft.rfftfreq(N_FFT, 1 / sr)
    sel = (f >= LO_HZ) & (f <= HI_HZ)
    x = mono.reshape(len(mono), -1)
    if len(x) < N_FFT:
        x = np.pad(x, ((0, N_FFT - len(x)), (0, 0)))
    idx = np.arange(N_FFT)[None, :] + HOP * picks[:, None]
    win = np.hanning(N_FFT)
    e = sum(np.abs(np.fft.rfft(x[idx, c] * win, axis=1))[:, sel].sum(axis=1) for c in range(x.shape[1]))
    return float(np.percentile(e, 90))


def _spans(changed: list[list[float]], limit: float) -> list[tuple[float, float]]:
    out: list[list[float]] = []
    for s, e in sorted((max(0.0, float(s) - PAD), min(limit, float(e) + PAD)) for s, e in changed):
        if e <= s:
            continue
        if out and s <= out[-1][1]:
            out[-1][1] = max(out[-1][1], e)
        else:
            out.append([s, e])
    return [(s, e) for s, e in out]


def melody_check(orig: np.ndarray, cand: np.ndarray, sr: int, changed: list[list[float]],
                 intended: list[dict] | None = None) -> dict:
    """Did the candidate keep the notes where it changed the sound?

    Compares pitch-class pictures of the original and the candidate inside the changed ranges (only where
    the original exists: a new ending has nothing to compare against), on frames where both clearly sound
    (above FLOOR of the song's loud level, so cleaning hiss in a gap does not count). A candidate that is
    loud where the original was near silent added a sound, which also counts. One that falls below FLOOR,
    and to under a tenth of the original, where the original clearly sounded took the sound out (a solo note
    cut to silence has no pitch picture left to compare; a decay that only dips under FLOOR is not that): that
    goes to `removed` below. A candidate still above FLOOR keeps the note comparison
    (a chord moved a semitone and turned down to 0.05x still counts as moved). Pitch classes fold octaves, so
    a phrase moved by exactly an octave also passes.

    Where the candidate is nowhere clearly louder than the original (fine frequency bins), it took a pitched
    sound out (a stray guitar note, a bass coming in) rather than moving notes. Those stretches go to
    `removed` and do not make kept false: removing that sound may be the whole point of the fix (the user
    listens to what went with 차이 듣기). Within one changed run, a stretch that moved notes still counts.
    Returns {"kept": True/False/None, "similarity": low end of the per-frame similarity (0-1) outside the
    removed runs, "differs": [[s, e]] where notes moved or a sound was added, "removed": [[s, e]]}.
    kept is None when there was nothing loud enough to compare.

    `intended`: notes moved on purpose ([{start, end, cents, shift_ms}], song seconds; the 음정/박자 card). Frames
    whose FFT window touches one (intended_extent) leave the comparison and the similarity; each move is measured
    instead (pitch_move) and reported as `pitch_fix` (the one that missed, else the first; all of them under
    `pitch_fixes` when there are more). A move that missed or doubled the note makes kept false and puts the
    note into `differs`, so the app's and the 완성본's warnings work as for any moved note. With nothing else
    left to compare, kept is whether the moves landed (never None).
    """
    limit = min(len(orig), len(cand)) / sr
    sims: list[np.ndarray] = []
    differs: list[list[float]] = []
    removed: list[list[float]] = []
    run_frames = max(1, int(round(MIN_RUN * sr / HOP)))
    spans = _spans(changed, limit)
    floor = FLOOR * song_level(orig, sr) if spans else 0.0
    compared = False
    moves = clean_intended(intended)
    skip = [intended_extent(it) for it in moves]

    def put(out: list[list[float]], s: float, e: float, k: int, m: int) -> None:
        t0 = s + k * HOP / sr
        t1 = min(e, s + ((m - 1) * HOP + N_FFT) / sr)
        if out and t0 - out[-1][1] <= MIN_RUN:
            out[-1][1] = round(max(out[-1][1], t1), 3)
        else:
            out.append([round(t0, 3), round(t1, 3)])

    for s, e in spans:
        i, j = int(s * sr), int(e * sr)
        sim, ea, eb, new = _compare(orig[i:j], cand[i:j], sr)
        aside = np.zeros(len(sim), bool)                    # frames that touch an intended move
        if skip:
            t0 = s + np.arange(len(sim)) * HOP / sr          # each frame's window [t0, t0 + N_FFT/sr]
            for lo, hi in skip:
                aside |= (t0 < hi) & (t0 + N_FFT / sr > lo)
        both = (ea > floor) & (eb > floor) & ~aside
        added = (eb > floor) & (ea < ADDED * eb) & ~aside
        gone = (ea > floor) & (eb <= floor) & (eb < ADDED * ea) & ~aside   # fell away, not a decay dipping under it
        if not (both | added | gone).any():
            continue
        compared = True
        bad = ((sim < DIFF_BELOW) & both) | added | gone
        # something is there that the original did not have (a near-silent frame's bins say nothing about that)
        moved = bad & ~gone & (added | (new >= NEW_SHARE))
        in_removed = np.zeros(len(bad), bool)
        for k, m in _runs(bad):
            if m - k < run_frames:
                continue
            went = [(k + p, k + q) for p, q in _runs(~moved[k:m]) if q - p >= run_frames]
            came = [(k + p, k + q) for p, q in _runs(moved[k:m]) if q - p >= run_frames]
            if not came and moved[k:m].mean() >= MOVED_SHARE:   # moved in pieces too short to judge alone
                came, went = [(k, m)], []
            elif not came and not went:
                went = [(k, m)]
            for p, q in came:
                put(differs, s, e, p, q)
            for p, q in went:
                put(removed, s, e, p, q)
                in_removed[p:q] = True
        sims.append(np.where(added, 0.0, sim)[(both | added) & ~in_removed & ~gone])
    fixes = [pitch_move(orig, cand, sr, it) for it in moves]
    for it, pf in zip(moves, fixes):
        if not pf["within_tol"]:
            differs.append([round(it["start"], 3), round(it["end"], 3)])
    differs.sort()
    if not compared and not fixes:
        return {"kept": None, "similarity": None, "differs": [], "removed": []}
    allsim = np.concatenate(sims) if sims else np.zeros(0)
    similarity = round(float(np.percentile(allsim, 10)), 3) if len(allsim) else None
    res = {"kept": not differs, "similarity": similarity, "differs": differs, "removed": removed}
    if fixes:
        res["pitch_fix"] = next((pf for pf in fixes if not pf["within_tol"]), fixes[0])
        if len(fixes) > 1:
            res["pitch_fixes"] = fixes
    return res


# Seams: a change that starts or stops abruptly (no crossfade, a splice handing back into a tail that already
# holds another sound) is a sudden jump in level the original does not have there. Per 5 ms frame, the mean
# rise over 40 bands (dB) is compared with the original's own rise within ±10 ms. Calibrated on
# 「미완의 궤도」: the bridged ending whose hand-back was heard as 뚜두둥 rises 1.7 dB past the original at
# 201.46 s; the accepted fixes and the clean endings stay at 1.4 or below; a song-wide denoise peaks at 1.56.
# A 6 dB step with no crossfade is 2.5-8.5 dB (the denser the music, the less it stands out), the same step
# with 50 ms fades 0.4-0.5. Drops are noisier (a removed 「칙」 itself drops 2.1), so they need more.
SEAM_RISE = 1.6        # dB: a jump at least this much past the original's own rise
SEAM_DROP = 3.0        # dB: a sudden drop at least this much past the original's
SEAM_TOL = 2           # frames each way in which the original's own rise or drop counts
SEAM_MERGE = 0.03      # seconds: flagged frames this close are one seam
SEAM_MAX = 5


def seam_check(orig: np.ndarray, cand: np.ndarray, sr: int, changed: list[list[float]]) -> list[dict]:
    """Places in the changed ranges where the candidate jumps or drops suddenly and the original does not:
    [{"at": seconds, "kind": "jump" | "drop", "db": how far past the original}], strongest SEAM_MAX, in time
    order. A hint for listening there (or a longer crossfade), not a verdict."""
    from .similar import _grid, band_db
    nfft, hop = _grid(sr)
    n = max(len(orig), len(cand))
    ch = orig.reshape(len(orig), -1).shape[1]
    o = np.zeros((n, ch), np.float32)
    c = np.zeros((n, ch), np.float32)
    o[:len(orig)] = orig.reshape(len(orig), -1)
    c[:len(cand)] = cand.reshape(len(cand), -1)
    found: list[dict] = []
    for s, e in _spans(changed, n / sr):
        a, b = max(0, int((s - 0.05) * sr)), min(n, int((e + 0.05) * sr))
        lo, lc = band_db(o[a:b], sr), band_db(c[a:b], sr)
        if len(lo) < 3:
            continue
        floor = np.percentile(lo, 95) - 60       # below this a band is silence: its ups and downs do not count
        lo, lc = np.maximum(lo, floor), np.maximum(lc, floor)
        do, dc = np.diff(lo, axis=0), np.diff(lc, axis=0)

        def near(x: np.ndarray) -> np.ndarray:  # the original's largest value within ±SEAM_TOL frames
            p = np.pad(x, SEAM_TOL, mode="edge")
            return np.max([p[k:k + len(x)] for k in range(2 * SEAM_TOL + 1)], axis=0)

        rise = np.maximum(dc, 0).mean(axis=1) - near(np.maximum(do, 0).mean(axis=1))
        drop = np.maximum(-dc, 0).mean(axis=1) - near(np.maximum(-do, 0).mean(axis=1))
        t = (a + (np.arange(len(rise)) + 1) * hop + nfft // 2) / sr
        inside = (t >= s) & (t <= e)
        for kind, x, limit in (("jump", rise, SEAM_RISE), ("drop", drop, SEAM_DROP)):
            for k in np.flatnonzero(inside & (x >= limit)):
                at, db = round(float(t[k]), 3), round(float(x[k]), 2)
                same = next((f for f in found if f["kind"] == kind and abs(f["at"] - at) <= SEAM_MERGE), None)
                if same is None:
                    found.append({"at": at, "kind": kind, "db": db})
                elif db > same["db"]:
                    same.update(at=at, db=db)
    found.sort(key=lambda f: -f["db"])
    return sorted(found[:SEAM_MAX], key=lambda f: f["at"])


def master_diagnostics(y: np.ndarray, sr: int, after: dict | None = None) -> dict:
    """Objective mastering hygiene metrics (4x TP, crest factor, PLR, <120 Hz L/R correlation, clip runs, DC)."""
    from .limiter import _SUBFILTERS_4X

    arr = np.asarray(y)
    if arr.ndim == 1:
        arr = arr[:, None]
    n, ch = arr.shape
    if n == 0:
        return {"true_peak_4x_db": None, "crest_db": None, "plr_db": None,
                "low_corr": None, "clip_runs": 0, "dc_offset_db": None}

    chunk_n = 262_144
    sample_peak = 0.0
    peak_4x = 0.0
    peak_4x_idx = 0
    sum_sq = 0.0
    sum_ch = np.zeros(ch, dtype=np.float64)
    clip_runs = 0
    carry_run = [0] * ch

    for i0 in range(0, n, chunk_n):
        i1 = min(n, i0 + chunk_n)
        blk = np.asarray(arr[i0:i1], dtype=np.float64)
        blk_abs = np.abs(blk)
        blk_frame_max = blk_abs.max(axis=1)
        blk_max_rel = int(np.argmax(blk_frame_max))
        blk_peak = float(blk_frame_max[blk_max_rel])
        sample_peak = max(sample_peak, blk_peak)
        if blk_peak > peak_4x:
            peak_4x = blk_peak
            peak_4x_idx = i0 + blk_max_rel
        sum_sq += float(np.sum(blk * blk))
        sum_ch += np.sum(blk, axis=0)

        pad_l = min(5, i0)
        pad_r = min(6, n - i1)
        win = np.asarray(arr[i0 - pad_l:i1 + pad_r], dtype=np.float64)
        edge_l, edge_r = 5 - pad_l, 6 - pad_r
        if edge_l > 0 or edge_r > 0:
            win = np.pad(win, ((edge_l, edge_r), (0, 0)), mode="edge")
        for h in _SUBFILTERS_4X:
            for c in range(ch):
                interp = np.abs(np.convolve(win[:, c], h, mode="valid"))
                rel_idx = int(np.argmax(interp))
                cand_pk = float(interp[rel_idx])
                if cand_pk > peak_4x:
                    peak_4x = cand_pk
                    peak_4x_idx = i0 + rel_idx

        for c in range(ch):
            hot = np.abs(blk[:, c]) >= 0.999
            if not hot.any():
                if carry_run[c] >= 3:
                    clip_runs += 1
                carry_run[c] = 0
                continue
            if hot.all():
                carry_run[c] += len(hot)
                continue
            padded = np.concatenate(([False], hot, [False]))
            starts = np.flatnonzero(padded[1:-1] & ~padded[:-2])
            ends = np.flatnonzero(padded[1:-1] & ~padded[2:])
            if starts[0] > 0 and carry_run[c] >= 3:
                clip_runs += 1
            lens = (ends - starts + 1).tolist()
            if starts[0] == 0:
                lens[0] += carry_run[c]
            carry_run[c] = lens.pop() if ends[-1] == len(hot) - 1 else 0
            clip_runs += sum(1 for ln in lens if ln >= 3)

    clip_runs += sum(1 for r in carry_run if r >= 3)
    tp4 = round(float(20.0 * np.log10(peak_4x)), 2) if peak_4x > 1e-12 else None
    rms = float(np.sqrt(sum_sq / (n * ch)))
    crest_db = round(float(20.0 * np.log10(sample_peak / rms)), 2) if (sample_peak > 1e-12 and rms > 1e-12) else None

    plr_db = None
    if isinstance(after, dict):
        i_val, tp_val = after.get("i"), after.get("tp")
        if isinstance(i_val, (int, float)) and isinstance(tp_val, (int, float)):
            plr_db = round(float(tp_val - i_val), 2)

    low_corr = None
    if ch >= 2 and sr > 0:
        dc_l, dc_r = float(sum_ch[0] / n), float(sum_ch[1] / n)
        if n <= chunk_n:
            n_fft = 1 << max(1, (n - 1).bit_length())
            spec = np.fft.rfft(np.asarray(arr[:, :2], dtype=np.float64), n=n_fft, axis=0)
            f = np.fft.rfftfreq(n_fft, 1.0 / sr)
            taper = np.clip((140.0 - f) / 40.0, 0.0, 1.0)
            lp = np.fft.irfft(spec * taper[:, None], n=n_fft, axis=0)[:n]
            l, r = lp[:, 0] - float(np.mean(lp[:, 0])), lp[:, 1] - float(np.mean(lp[:, 1]))
            denom = float(np.sqrt(np.sum(l * l) * np.sum(r * r)))
            if denom > 1e-12:
                low_corr = round(float(np.clip(np.sum(l * r) / denom, -1.0, 1.0)), 3)
        else:
            overlap = min(chunk_n // 4, max(4096, int(round(0.25 * sr))))
            n_fft = 1 << max(1, (chunk_n + 2 * overlap - 1).bit_length())
            f = np.fft.rfftfreq(n_fft, 1.0 / sr)
            taper = np.clip((140.0 - f) / 40.0, 0.0, 1.0)[:, None]
            dc_vec = np.array([[dc_l, dc_r]], dtype=np.float64)
            sum_l = sum_r = sum_ll = sum_rr = sum_lr = 0.0
            for i0 in range(0, n, chunk_n):
                i1 = min(n, i0 + chunk_n)
                in_a, in_b = max(0, i0 - overlap), min(n, i1 + overlap)
                seg = np.asarray(arr[in_a:in_b, :2], dtype=np.float64) - dc_vec
                lp_full = np.fft.irfft(np.fft.rfft(seg, n=n_fft, axis=0) * taper, n=n_fft, axis=0)
                lp = lp_full[i0 - in_a:i1 - in_a]
                l_seg, r_seg = lp[:, 0], lp[:, 1]
                sum_l += float(np.sum(l_seg))
                sum_r += float(np.sum(r_seg))
                sum_ll += float(np.dot(l_seg, l_seg))
                sum_rr += float(np.dot(r_seg, r_seg))
                sum_lr += float(np.dot(l_seg, r_seg))
            mean_l, mean_r = sum_l / n, sum_r / n
            var_l = max(0.0, sum_ll - n * mean_l * mean_l)
            var_r = max(0.0, sum_rr - n * mean_r * mean_r)
            cov = sum_lr - n * mean_l * mean_r
            denom = float(np.sqrt(var_l * var_r))
            if denom > 1e-12:
                low_corr = round(float(np.clip(cov / denom, -1.0, 1.0)), 3)

    dc = float(np.max(np.abs(sum_ch / n)))
    dc_offset_db = round(float(20.0 * np.log10(dc)), 1) if dc > 1e-9 else None
    peak_time_s = round(peak_4x_idx / sr, 3) if (peak_4x > 1e-12 and sr > 0) else None
    return {
        "true_peak_4x_db": tp4,
        "peak_time_s": peak_time_s,
        "crest_db": crest_db,
        "plr_db": plr_db,
        "low_corr": low_corr,
        "clip_runs": clip_runs,
        "dc_offset_db": dc_offset_db,
    }
