"""Stereo-linked 4x oversampled true-peak lookahead limiter and mastering safety clipper (Pure NumPy, MIT).

Zero pyTorch / GPL dependencies. Implements:
- 4x Kaiser-windowed sinc polyphase FIR true-peak envelope (ITU-R BS.1770 style per-phase peak),
- Vectorized log-dB smooth pre-attack lookahead + dual-stage (fast transient / sustained body) release,
- Airwindows ClipOnly2 (MIT) slew-limited inter-sample safety catch on over-ceiling excursions only.
"""
from __future__ import annotations

import math

import numpy as np

TAPS_PER_PHASE = 12
LOOKAHEAD_MS = 5.0
PRE_ATTACK_TAU_MS = 1.2
FAST_RELEASE_MS = 25.0
SLOW_RELEASE_MS = 140.0
BODY_RMS_WINDOW_MS = 20.0
# Scale factor relating Airwindows ClipOnly2's hard-coded -0.4 dB (0.9549925859) refclip
_CLIPONLY2_REF = 0.9549925859


def _polyphase_4x_filters() -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """Kaiser (beta=6.5) windowed sinc sub-filters for fractional offsets 0.25, 0.50, 0.75."""
    k = np.arange(-5, 7, dtype=np.float64)  # 12 taps: 5 future, 0 current, 6 past
    filters = []
    for p in (1, 2, 3):
        delta = k - p / 4.0
        # Window over support [-6, +6]
        ratio = np.clip(delta / 6.0, -1.0, 1.0)
        win = np.i0(6.5 * np.sqrt(np.maximum(0.0, 1.0 - ratio * ratio))) / np.i0(6.5)
        h = np.sinc(delta) * win
        h /= np.sum(h)
        # np.convolve reverses the kernel, so pass h[::-1] to align arr[n + k] cleanly around n + p/4
        filters.append(h[::-1].astype(np.float64))
    return tuple(filters)  # type: ignore[return-value]


_SUBFILTERS_4X = _polyphase_4x_filters()


def oversample_4x_peak(y: np.ndarray) -> np.ndarray:
    """Per-frame max(|L_4x|, |R_4x|) across 4x oversampled polyphase sub-phases, same length as `y`."""
    arr = np.asarray(y, dtype=np.float64)
    if arr.ndim == 1:
        arr = arr[:, None]
    n, ch = arr.shape
    if n == 0:
        return np.zeros(0, dtype=np.float64)
    # Phase 0 is the exact base-rate sample magnitude linked across channels
    peak = np.abs(arr).max(axis=1)
    # Pad edges (5 left, 6 right) so output index i aligns with sample n=i + p/4
    for h in _SUBFILTERS_4X:
        phase_max = np.zeros(n, dtype=np.float64)
        for c in range(ch):
            padded = np.pad(arr[:, c], (5, 6), mode="edge")
            interp = np.convolve(padded, h, mode="valid")
            np.maximum(phase_max, np.abs(interp[:n]), out=phase_max)
        np.maximum(peak, phase_max, out=peak)
    return peak


def _top_peak_moments(
    values: np.ndarray,
    sr: int,
    threshold: float,
    *,
    max_count: int = 3,
    min_gap_s: float = 0.5,
    window_s: float = 0.1,
) -> list[tuple[float, float]]:
    """Top separated moments strictly above `threshold`, sorted chronologically as `(time_s, peak_value)`."""
    arr = np.asarray(values, dtype=np.float64)
    n = len(arr)
    if n == 0 or sr <= 0 or max_count <= 0:
        return []
    win = max(1, int(round(window_s * sr)))
    candidates: list[tuple[float, int]] = []
    for i0 in range(0, n, win):
        blk = arr[i0:min(n, i0 + win)]
        rel = int(np.argmax(blk))
        val = float(blk[rel])
        if math.isfinite(val) and val > threshold:
            candidates.append((val, i0 + rel))
    if not candidates:
        return []
    candidates.sort(key=lambda item: (-item[0], item[1]))
    min_gap = max(0, int(round(min_gap_s * sr)))
    picked: list[tuple[float, int]] = []
    for val, idx in candidates:
        if all(abs(idx - kept_idx) >= min_gap for _, kept_idx in picked):
            picked.append((val, idx))
            if len(picked) >= max_count:
                break
    picked.sort(key=lambda item: item[1])
    return [(round(idx / sr, 3), val) for val, idx in picked]


def true_peak_4x_moments(
    y: np.ndarray,
    sr: int,
    threshold_dbtp: float,
    *,
    max_count: int = 3,
    min_gap_s: float = 0.5,
) -> tuple[float | None, float | None, list[dict]]:
    """Return `(max_tp_4x_db, peak_time_s, top_exceedances)` in one 4x oversampling pass."""
    if len(y) == 0 or sr <= 0:
        return None, None, []
    env = oversample_4x_peak(y)
    if len(env) == 0:
        return None, None, []
    peak_idx = int(np.argmax(env))
    pk = float(env[peak_idx])
    if not math.isfinite(pk) or pk <= 1e-12:
        return None, None, []
    tp_db = round(float(20.0 * math.log10(pk)), 2)
    peak_time_s = round(peak_idx / sr, 3)
    threshold_lin = 10.0 ** (float(threshold_dbtp) / 20.0)
    moments = [
        {"at": t, "tp": round(float(20.0 * math.log10(v)), 2)}
        for t, v in _top_peak_moments(env, sr, threshold_lin, max_count=max_count, min_gap_s=min_gap_s)
    ]
    return tp_db, peak_time_s, moments


def true_peak_4x_db(y: np.ndarray) -> float | None:
    """4x oversampled stereo-linked true peak in dBTP, or None if silent/empty."""
    pk = float(oversample_4x_peak(y).max()) if len(y) else 0.0
    if pk <= 1e-12:
        return None
    return round(float(20.0 * math.log10(pk)), 2)


def _kogge_stone_decay(x: np.ndarray, decay_per_sample: float, max_steps: int, *, forward: bool) -> np.ndarray:
    """Exact max exponential decay scan over `max_steps` using O(log2(max_steps)) vectorized slices."""
    n = len(x)
    if n <= 1 or decay_per_sample <= 0.0:
        return x.copy()
    out = x.copy()
    step = 1
    d = float(decay_per_sample)
    while step < min(max_steps, n):
        if forward:
            np.maximum(out[step:], d * out[:n - step], out=out[step:])
        else:
            np.maximum(out[:n - step], d * out[step:], out=out[:n - step])
        d *= d
        step <<= 1
    return out


def clip_only2_safety(y: np.ndarray, sr: int, ceiling_lin: float) -> np.ndarray:
    """MIT port of Airwindows ClipOnly2 slew-limited inter-sample safety clipper, scaled to `ceiling_lin`.

    Only processes short windows around samples exceeding `ceiling_lin` so clean below-ceiling audio
    passes bit-for-bit untouched with zero latency shift.
    """
    out = np.asarray(y, dtype=np.float32).copy()
    if len(out) == 0 or ceiling_lin <= 0.0:
        return out
    arr = out.reshape(len(out), -1)
    n, ch = arr.shape
    scale = ceiling_lin / _CLIPONLY2_REF
    spacing = max(1, min(16, int(math.floor(sr / 44100.0))))
    inv_scale = 1.0 / scale
    pad_after = spacing + 8

    # Process hot spans independently per channel so clean channels remain bit-exact
    for c in range(ch):
        col = arr[:, c]
        hot = np.flatnonzero(np.abs(col) * inv_scale > _CLIPONLY2_REF)
        if len(hot) == 0:
            continue
        spans: list[list[int]] = []
        for idx in hot:
            a = max(0, int(idx) - spacing - 2)
            b = min(n, int(idx) + pad_after)
            if spans and a <= spans[-1][1]:
                spans[-1][1] = max(spans[-1][1], b)
            else:
                spans.append([a, b])

        for a, b in spans:
            was_pos = False
            was_neg = False
            last = float(col[a]) * inv_scale
            buf = [last] * (spacing + 1)
            for k in range(a, b + spacing):
                s = (float(col[k]) * inv_scale) if k < n else 0.0
                if s > 4.0:
                    s = 4.0
                elif s < -4.0:
                    s = -4.0
                if was_pos:
                    if s < last:
                        last = 0.7058208 + s * 0.2609148
                    else:
                        last = 0.2491717 + last * 0.7390851
                was_pos = False
                if s > _CLIPONLY2_REF:
                    was_pos = True
                    s = 0.7058208 + last * 0.2609148
                if was_neg:
                    if s > last:
                        last = -0.7058208 + s * 0.2609148
                    else:
                        last = -0.2491717 + last * 0.7390851
                was_neg = False
                if s < -_CLIPONLY2_REF:
                    was_neg = True
                    s = -0.7058208 + last * 0.2609148
                out_s = last
                buf[spacing] = s
                for j in range(spacing):
                    buf[j] = buf[j + 1]
                last = buf[0]
                target_idx = k - spacing
                if a <= target_idx < b:
                    col[target_idx] = np.float32(max(-ceiling_lin, min(ceiling_lin, out_s * scale)))
    return out


def _apply_limiter_pass(y: np.ndarray, sr: int, ceiling_dbtp: float, gain_db: float) -> tuple[np.ndarray, float, float | None, list[dict]]:
    """Apply `gain_db` + zero-latency 4x lookahead true-peak limiting + safety catch."""
    lin_gain = 10.0 ** (gain_db / 20.0)
    x = np.asarray(y, dtype=np.float64) * lin_gain
    n = len(x)
    if n == 0:
        return x.astype(np.float32), 0.0, None, []

    # Target limiter ceiling sits 0.08 dB inside target dBTP so quantized/resampling edge ripples stay safely under
    lim_ceil_db = ceiling_dbtp - 0.08
    ceil_lin = 10.0 ** (lim_ceil_db / 20.0)
    safety_lin = 10.0 ** ((ceiling_dbtp - 0.03) / 20.0)

    env_tp = oversample_4x_peak(x)
    db_need = np.maximum(0.0, 20.0 * np.log10(np.maximum(env_tp, 1e-12) / ceil_lin))
    if float(db_need.max()) <= 1e-6:
        out = clip_only2_safety(x.astype(np.float32), sr, safety_lin)
        return out, 0.0, None, []

    # Smooth log-dB pre-attack lookahead (exponential backward curve into every peak)
    tau_att = max(1.0, (PRE_ATTACK_TAU_MS / 1000.0) * sr)
    d_att = math.exp(-1.0 / tau_att)
    lookahead_steps = 1 << max(1, int(math.ceil(math.log2(max(2, int(round(LOOKAHEAD_MS / 1000.0 * sr)) + 1)))))
    db_pre = _kogge_stone_decay(db_need, d_att, lookahead_steps, forward=False)

    # Dual-release anti-pumping envelope: fast peak recovery + sustained-body slower hold
    tau_fast = max(1.0, (FAST_RELEASE_MS / 1000.0) * sr)
    tau_slow = max(1.0, (SLOW_RELEASE_MS / 1000.0) * sr)
    fast_steps = 1 << max(8, int(math.ceil(math.log2(5.0 * tau_fast))))
    slow_steps = 1 << max(10, int(math.ceil(math.log2(5.0 * tau_slow))))

    db_fast = _kogge_stone_decay(db_pre, math.exp(-1.0 / tau_fast), fast_steps, forward=True)
    # Only sustained crests (~20 ms box average) engage the slower release floor
    w = max(3, int(round((BODY_RMS_WINDOW_MS / 1000.0) * sr)))
    pad_cs = np.pad(db_need, (w // 2, w - 1 - w // 2), mode="constant")
    pcs = np.concatenate([[0.0], np.cumsum(pad_cs)])
    db_body = (pcs[w:] - pcs[:-w]) / float(w)
    db_slow = _kogge_stone_decay(db_body[:n], math.exp(-1.0 / tau_slow), slow_steps, forward=True)

    db_env = np.maximum(db_pre, np.maximum(db_fast, db_slow))
    gain_curve = (10.0 ** (-db_env / 20.0))[:, None]
    out = (x * gain_curve).astype(np.float32)
    out = clip_only2_safety(out, sr, safety_lin)
    max_gr = float(db_env.max())
    if max_gr > 0.01:
        max_gr_time_s = round(int(np.argmax(db_env)) / sr, 3)
        gr_peaks = [{"at": t, "db": round(v, 2)} for t, v in _top_peak_moments(db_env, sr, 0.5, max_count=3)]
        if not gr_peaks:
            gr_peaks = [{"at": max_gr_time_s, "db": round(max_gr, 2)}]
    else:
        max_gr_time_s = None
        gr_peaks = []
    return out, max_gr, max_gr_time_s, gr_peaks


def _k_weighted_rms_db(y: np.ndarray, sr: int) -> float | None:
    """Fast BS.1770 K-weighted active RMS approximation used only for 2nd-pass makeup delta estimation."""
    arr = np.asarray(y, dtype=np.float64)
    if arr.ndim == 1:
        arr = arr[:, None]
    n = len(arr)
    if n == 0:
        return None
    n_fft = 1 << max(1, (n - 1).bit_length())
    spec = np.fft.rfft(arr, n=n_fft, axis=0)
    f = np.fft.rfftfreq(n_fft, 1.0 / sr)
    # Approximate BS.1770 weighting: HPF ~38 Hz + +4 dB high-shelf above 1.5 kHz
    hp = 1.0 / np.sqrt(1.0 + (38.0 / np.maximum(f, 1.0)) ** 4)
    hs = 1.0 + 0.585 / (1.0 + (1500.0 / np.maximum(f, 1.0)) ** 2)
    w_arr = np.fft.irfft(spec * (hp * hs)[:, None], n=n_fft, axis=0)[:n]
    blk = max(1, int(0.4 * sr))
    m = n // blk
    if m < 1:
        p = float(np.mean(np.sum(w_arr ** 2, axis=1)))
    else:
        bp = (w_arr[:m * blk] ** 2).reshape(m, blk, -1).sum(axis=2).mean(axis=1)
        abs_ok = bp[bp > 10 ** (-7.0)]  # -70 LKFS gate
        if len(abs_ok) == 0:
            return None
        rel_thr = float(np.mean(abs_ok)) * 0.1  # -10 LU relative gate
        rel_ok = abs_ok[abs_ok >= rel_thr]
        p = float(np.mean(rel_ok if len(rel_ok) else abs_ok))
    if p <= 1e-12:
        return None
    return -0.691 + 10.0 * math.log10(p)


def true_peak_limit(
    y: np.ndarray,
    sr: int,
    target_lufs: float,
    ceiling_dbtp: float,
    before_lufs: float | None = None,
    max_gain_db: float = 12.0,
) -> tuple[np.ndarray, dict]:
    """Master stereo audio cleanly toward `target_lufs` with a 4x true-peak lookahead limiter at `ceiling_dbtp`.

    Zero PyTorch dependencies; returns `(limited_float32, {"max_gr_db", "max_gr_time_s", "gr_peaks", "makeup_db", "true_peak_4x_db"})`.
    """
    arr = np.asarray(y, dtype=np.float32)
    if arr.ndim == 1:
        arr = arr[:, None]
    if len(arr) == 0 or before_lufs is None or not math.isfinite(before_lufs):
        return arr.copy(), {
            "max_gr_db": 0.0,
            "max_gr_time_s": None,
            "gr_peaks": [],
            "makeup_db": 0.0,
            "true_peak_4x_db": true_peak_4x_db(arr),
        }

    want_db = min(max_gain_db, float(target_lufs) - float(before_lufs))
    out, max_gr, max_gr_time_s, gr_peaks = _apply_limiter_pass(arr, sr, ceiling_dbtp, want_db)

    # One fast refinement pass if limiting pushed achieved loudness > 0.35 LU under target
    if want_db > -max_gain_db:
        k_in = _k_weighted_rms_db(arr, sr)
        k_out = _k_weighted_rms_db(out, sr)
        if k_in is not None and k_out is not None:
            achieved_est = float(before_lufs) + (k_out - k_in)
            deficit = float(target_lufs) - achieved_est
            if deficit > 0.35 and max_gr < 8.0:
                extra = min(deficit, 4.0, max_gain_db - want_db)
                if extra > 0.15:
                    want_db += extra
                    out, max_gr, max_gr_time_s, gr_peaks = _apply_limiter_pass(arr, sr, ceiling_dbtp, want_db)

    tp4x = true_peak_4x_db(out)
    return out, {
        "max_gr_db": round(float(max_gr), 2),
        "max_gr_time_s": max_gr_time_s,
        "gr_peaks": gr_peaks,
        "makeup_db": round(float(want_db), 2),
        "true_peak_4x_db": tp4x,
    }
