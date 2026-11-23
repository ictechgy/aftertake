"""처리 카드: a fixed chain of simple fixes the user turns on and off and sets with one 세기 slider each.

Order (each card sees what the cards before it left):
    declick  클릭       what jumps above the sound on both sides, pulled down bin by bin, at the marked spot
    tonal    고정음     moving notches at tones that stay at one frequency (hum, whine, Suno's whistle)
    attenuate 기준만큼 inside the marked span, what stands above the clean stretches around it (or the same
                        moment in another repetition, a "donor") turned down to that level
    denoise  광대역 잡음 ffmpeg afftdn
    deess    치찰음     5-10 kHz turned down where it jumps above the voice's own 1-3 kHz body (ㅅ·ㅈ·ㅊ)
    deshimmer 쉬머/공진  per-frame cut of narrow peaks above ~1.5 kHz that stick out of the smoothed spectrum
    eq       EQ         the mark's band turned down, or a gentle high shelf when it has none

The chain lives in the mark (marks.json, written by the app); the engine renders it into a candidate. An AI
may draft a chain (render_chain), which the user opens as cards and adjusts. Everything works on the mark's
range plus PAD seconds, and with a band only the change inside the band is kept (see bands.py).
"""
from __future__ import annotations

import subprocess
import uuid

import numpy as np

from .ai_marks import find_mark
from .bands import check_band, mark_band, split_band
from .candidates import add_candidate, measure_lag, remove_candidate
from .messages import lang, t as tr
from .project import Project, ProjectError, decode, encode, ffmpeg

CARDS = ("declick", "tonal", "attenuate", "denoise", "deess", "deshimmer", "eq")
NAMES = {"declick": "클릭", "tonal": "고정음", "attenuate": "기준만큼", "denoise": "광대역 잡음", "deess": "치찰음",
         "deshimmer": "쉬머/공진", "eq": "EQ"}
REFS = ("near", "repeat")   # attenuate's reference: the stretches around the mark, or another repetition
SPOT_CARDS = ("declick", "tonal")   # held to their spot and tones already; a mark's harmonics leave them alone
PAD = 0.75        # seconds of the result on each side of the mark
CONTEXT = 2.0     # seconds processed on each side, then trimmed to PAD (afftdn and others settle in)
AMOUNT = {"soft": 0.3, "normal": 0.5, "hard": 0.8}
# Where each card starts relative to the mark's 고칠 세기: the broad ones start gentler (they touch more).
START = {"declick": 1.0, "tonal": 0.5, "attenuate": 1.0, "denoise": 0.6, "deess": 1.0, "deshimmer": 0.6, "eq": 0.6}
EDGE_FADE = 0.05  # seconds over which the change fades in and out at the ends of the rendered stretch


def default_chain(mark: dict) -> list[dict]:
    """Cards a mark starts with, from its kind, length and band; amount from the mark's 고칠 세기."""
    amt = AMOUNT.get(mark.get("amount", "normal"), 0.5)
    point = float(mark["end"]) - float(mark["start"]) < 0.0005
    on: set[str] = set()
    if mark.get("kind", "noise") == "noise":
        if point or float(mark["end"]) - float(mark["start"]) < 0.3:
            on.add("declick")                  # a short sound: 클릭·칙 (inside the band, if it has one)
        elif mark_band(mark):
            on |= {"deshimmer", "eq"}
        else:
            on.add("denoise")
    return [{"kind": k, "on": k in on, "amount": round(amt * START[k], 2)} for k in CARDS]


def check_chain(chain: list[dict]) -> list[dict]:
    out = []
    seen = set()
    for c in chain:
        k = c.get("kind")
        if k not in CARDS:
            raise ProjectError(tr("모르는 카드입니다: {kind} ({cards} 중 하나)", kind=k, cards=", ".join(CARDS)))
        if k in seen:
            raise ProjectError(tr("같은 카드가 두 번 있습니다: {kind}", kind=k))
        seen.add(k)
        a = float(c.get("amount", 0.5))
        if not 0.0 <= a <= 1.0:
            name = NAMES[k] if lang() == "ko" else k          # the card's Korean name only in Korean (Codex)
            raise ProjectError(tr("{name} 세기는 0~1입니다: {amount}", name=name, amount=a))
        card = {"kind": k, "on": bool(c.get("on", True)), "amount": round(a, 3)}
        if k == "attenuate":
            ref = c.get("ref") or "near"
            if ref not in REFS:
                raise ProjectError(tr("기준만큼 줄이기의 기준은 near(앞뒤) 또는 repeat(다른 반복)입니다: {ref}", ref=ref))
            card["ref"] = ref
            if ref == "repeat" and c.get("offset") is not None:
                off = float(c["offset"])
                if not np.isfinite(off) or abs(off) < 0.5:
                    raise ProjectError(tr("다른 반복까지의 거리(offset)는 0.5초 이상이어야 합니다: {offset}",
                                          offset=c["offset"]))
                card["offset"] = round(off, 3)
        out.append(card)
    return sorted(out, key=lambda c: CARDS.index(c["kind"]))


def describe(chain: list[dict]) -> str:
    """"클릭 50 · 광대역 잡음 30": the cards that are on, for a label or note."""
    on = [c for c in chain if c["on"]]
    def name(c):
        return NAMES[c["kind"]] + ("(다른 반복)" if c.get("ref") == "repeat" else "")
    return " · ".join(f"{name(c)} {round(c['amount'] * 100)}" for c in on) or "모두 끔"


# -- steps --------------------------------------------------------------------------------------------
def _ffmpeg(x: np.ndarray, sr: int, af: str) -> np.ndarray:
    ch = x.shape[1]
    r = subprocess.run(
        [ffmpeg(), "-v", "error", "-f", "f32le", "-ac", str(ch), "-ar", str(sr), "-i", "-", "-af", af,
         "-f", "f32le", "-ac", str(ch), "-ar", str(sr), "-"],
        input=np.ascontiguousarray(x, dtype=np.float32).tobytes(), capture_output=True, check=True)
    y = np.frombuffer(r.stdout, dtype=np.float32).reshape(-1, ch)
    return _aligned(x, y, sr)


def _aligned(x: np.ndarray, y: np.ndarray, sr: int) -> np.ndarray:
    """y moved so it lines up with x (filters such as afftdn delay their output), same length as x.
    Measured on the louder channel: a mono mix of a part in opposite phase left/right is silence."""
    c = int(np.argmax((x.astype(np.float64) ** 2).sum(axis=0)))
    lag = measure_lag(x[:, c:c + 1], y[:, c:c + 1], 0, sr)
    if lag > 0:
        y = y[lag:]
    elif lag < 0:
        y = np.concatenate([x[:-lag], y])
    if len(y) < len(x):
        y = np.concatenate([y, x[len(y):]])
    return y[:len(x)].astype(np.float32)


def _side_mean(d, a, b):
    pad = max(abs(a), abs(b)) + 1
    p = np.pad(d, ((pad, pad), (0, 0)), mode="edge")
    cs = np.concatenate([np.zeros((1, d.shape[1])), np.cumsum(p, axis=0)])
    t = np.arange(len(d)) + pad
    return (cs[t + b] - cs[t + a]) / (b - a)


def declick(x, sr, a, focus=None):
    """클릭·칙: pull down what jumps above the sound just before and just after it, bin by bin (a click or a
    「칙」 rises above both sides; a drum hit does not rise above its own tail). Only inside `focus`
    ((start, end) seconds in x, the marked spot ± 60 ms) when given, so the beat around it is left alone.
    a: 0..1, lower threshold and deeper cut as it grows."""
    n, hop = 512, 128
    spec, win, n_out, n_pad = _stft(x, n, hop)
    db = 20 * np.log10(np.abs(spec).sum(axis=2) + 1e-9)
    fps = sr / hop
    gap, width = int(0.06 * fps), int(0.04 * fps)                     # sides 60-100 ms away: a burst up to ~100 ms
    ref = np.maximum(_side_mean(db, -gap - width, -gap), _side_mean(db, gap + 1, gap + 1 + width))
    excess = db - ref
    thr = 10 - 6 * a                                                  # dB above both sides: 10 .. 4
    cut = np.where(excess > thr, excess - 1.5, 0.0) * (0.6 + 0.4 * a)
    cut = np.clip(cut, 0, 40)
    # frame centres in seconds (the STFT was padded by n at the start)
    centre = (np.arange(len(db)) * hop - n + n / 2) / sr
    if focus is not None:
        lo, hi = focus[0] - 0.06, focus[1] + 0.06
        cut[(centre < lo) | (centre > hi)] = 0
    k = np.array([0.25, 0.5, 0.25])                                   # soften edges in time
    cut = np.apply_along_axis(lambda c: np.convolve(c, k, "same"), 0, cut)
    gain = 10 ** (-cut / 20)
    return _istft(spec * gain[:, :, None], win, n_out, n_pad, n, hop)


def deess(x, sr, a, focus=None):
    """치찰음: where 5-10 kHz jumps above the voice's own 1-3 kHz body more than it usually does around there
    (the ±0.4 s median of that ratio), turn 5-10 kHz down by the jump, at most 10 dB * a. Only inside `focus`
    (the marked syllable ± 30 ms) when given; cymbals that keep ringing don't jump, so they are left alone."""
    from .similar import _running_median

    n, hop = 1024, 256
    spec, win, n_out, n_pad = _stft(x, n, hop)
    p = (np.abs(spec) ** 2).sum(axis=2)
    f = np.fft.rfftfreq(n, 1 / sr)
    fps = sr / hop
    hi = 10 * np.log10(p[:, (f >= 5000) & (f < 10000)].sum(axis=1) + 1e-12)
    body = 10 * np.log10(p[:, (f >= 1000) & (f < 3000)].sum(axis=1) + 1e-12)
    ratio = (hi - body)[:, None]
    excess = (ratio - _running_median(ratio, fps, half=0.4, step=4))[:, 0]
    thr = 6.0 - 3.0 * a                                               # dB above the usual: 6 .. 3
    cut = np.clip(excess - thr, 0, None) * (0.5 + 0.5 * a)
    cut = np.minimum(cut, 10.0 * a)
    centre = (np.arange(len(cut)) * hop - n + n / 2) / sr
    if focus is not None:
        cut[(centre < focus[0] - 0.03) | (centre > focus[1] + 0.03)] = 0
    cut = np.convolve(cut, np.ones(5) / 5, "same")                     # no lisp: ease in and out
    shape = np.clip((f - 4000) / 1000, 0, 1) * np.clip((11000 - f) / 1000, 0, 1)   # 5-10 kHz, soft edges
    gain = 10 ** (-(cut[:, None] * shape[None, :]) / 20)
    return _istft(spec * gain[:, :, None], win, n_out, n_pad, n, hop)


def denoise(x, sr, a):
    nr = 2 + 14 * a ** 1.5            # dB of reduction: 2 .. 16 (on a short sung stretch it starts to eat the voice)
    return _ffmpeg(x, sr, f"afftdn=nr={nr:.1f}:nf=-50:tn=1")


def _stft(x, n=2048, hop=512):
    win = np.hanning(n + 1)[:-1]
    pad = np.pad(x, ((n, n), (0, 0)))
    frames = 1 + (len(pad) - n) // hop
    idx = np.arange(n)[None, :] + hop * np.arange(frames)[:, None]
    spec = np.fft.rfft(pad[idx] * win[None, :, None], axis=1)        # (frames, bins, ch)
    return spec, win, len(x), len(pad)


def _istft(spec, win, n_out, n_pad, n=2048, hop=512):
    frames = spec.shape[0]
    y = np.zeros((n_pad, spec.shape[2]))
    norm = np.zeros(n_pad)
    seg = np.fft.irfft(spec, n, axis=1) * win[None, :, None]
    for i in range(frames):
        y[i * hop:i * hop + n] += seg[i]
        norm[i * hop:i * hop + n] += win ** 2
    y /= np.maximum(norm, 1e-8)[:, None]
    return y[n:n + n_out].astype(np.float32)


def _smooth_freq(db, width):
    """Moving average over frequency bins, per frame."""
    k = np.ones(width) / width
    pad = width // 2
    p = np.pad(db, ((0, 0), (pad, pad)), mode="edge")
    return np.apply_along_axis(lambda r: np.convolve(r, k, "valid"), 1, p)[:, :db.shape[1]]


def deshimmer(x, sr, a, lo=4000.0):
    """Turn down narrow peaks that stick out of the spectrum around them (harsh ringing, metallic shimmer).
    Only above `lo` (4 kHz, or the mark's band); only what rises more than 6 dB above a ~300 Hz-wide average,
    never below that average; at most 8 dB * a. Gains are smoothed over 5 frames against warbling."""
    n, hop = 2048, 512
    spec, win, n_out, n_pad = _stft(x, n, hop)
    mag = np.abs(spec).sum(axis=2)                                   # channels together
    db = 20 * np.log10(mag + 1e-9)
    f = np.fft.rfftfreq(n, 1 / sr)
    width = max(3, int(round(300 / (sr / n))) | 1)
    excess = db - _smooth_freq(db, width)
    cut = np.clip(excess - 6.0, 0, None) * (0.5 + 0.5 * a)            # dB to remove, < excess
    cut = np.minimum(cut, 8.0 * a)
    cut[:, f < lo] = 0
    k = np.ones(5) / 5                                                # smooth over time: less "musical noise"
    cut = np.apply_along_axis(lambda c: np.convolve(c, k, "same"), 0, cut)
    gain = 10 ** (-cut / 20)
    return _istft(spec * gain[:, :, None], win, n_out, n_pad, n, hop)


TONE_N, TONE_HOP = 8192, 1024   # 5.9 Hz bins at 48 kHz, 21 ms hop
TONE_DB = 12.0                  # dB a tone stands above the ring around it (spectral.ring_excess)
TONE_SHARE = 0.3                # of the marked span's frames it must stand out in
TONE_OFF = 0.30                 # tone/f0 at least this far from a whole number: not a partial of the sung note
TONE_ON = 0.18                  # closer than this to a whole number: a partial (2026-11-21: 0.08-0.17 measured)


def _tone_spectrum(x, sr):
    spec, win, n_out, n_pad = _stft(x, TONE_N, TONE_HOP)
    p = (np.abs(spec) ** 2).sum(axis=2)
    f = np.fft.rfftfreq(TONE_N, 1 / sr)
    centre = (np.arange(len(p)) * TONE_HOP - TONE_N + TONE_N / 2) / sr
    return spec, win, n_out, n_pad, p, f, centre


def _median_distance(tone: float, f0: np.ndarray) -> float | None:
    """Median over frames of how far tone/f0 sits from a whole number; a tone under half the pitch counts as
    no partial (0.5). None without a known pitch."""
    from .spectral import partial_distance

    f0 = f0[f0 > 0]
    if len(f0) == 0:
        return None
    d = np.where(tone < 0.5 * f0, 0.5, partial_distance(tone, f0))
    d = d[np.isfinite(d)]
    return float(np.median(d)) if len(d) else None


def _covered(hz: float, f0: np.ndarray, df: float) -> float:
    """How much the lobes of the sung note's partials cover `hz` (0..1, median over the frames; a frame with no
    pitch covers nothing): near 1, tonal's partial protection would undo a notch there."""
    from .spectral import partial_lobe

    vals = []
    for p0 in f0:
        if p0 <= 0:
            vals.append(0.0)
            continue
        k = max(1, int(round(hz / p0)))
        vals.append(max(partial_lobe(np.array([hz]), kk * p0, p0, df)[0] for kk in (k - 1, k, k + 1) if kk >= 1))
    return float(np.median(vals)) if vals else 0.0


def find_tones(p, f, centre, band=None, focus=None, f0=None, limit=3) -> dict:
    """Tones that sit at one frequency in a power spectrogram `p` (frames, bins) at frame times `centre`.

    A tone is a local peak standing TONE_DB above the ring around it in TONE_SHARE of the frames of `focus`
    (the marked span, at least 0.3 s), or a steady one (above the ring in 90% of all frames, 10 dB on average:
    a hum or whine, as the card always took; at its own peak, and with the sung pitch known not on a partial the
    protection would give back). With a band, any tone in the band counts: the band is the user's
    say. Without one a steady tone is looked for above 1 kHz and below 80 Hz (a hum), one that comes and goes
    above 1 kHz only (below, it is a bass note: under half the sung pitch it would pass for no partial and be
    cut), and that one is taken only when the sung pitch `f0` (from melody.json; Hz per frame, 0 unknown) shows
    it is no partial of the note
    (median distance of tone/f0 from a whole number at least TONE_OFF) and the mix's own leading pitch does not
    call it one (under TONE_ON). Anything that can't be told is left alone and listed in `skipped`: drawing a
    band around it lets the card take it. Returns {"tones": [{bin, hz, share, excess, steady}],
    "skipped": [{hz, why}]} ("partial": looks like a partial, "unknown": no sung pitch to tell)."""
    from .spectral import hsum_f0, local_peaks, ring_excess

    out: dict = {"tones": [], "skipped": []}
    if len(p) < 4:
        return out
    db = 10 * np.log10(p + 1e-20)
    ex = ring_excess(db, f)
    allowed = (f > 40) & ((f < 80) | (f > 1000))                 # steady tones (a hum below 80 Hz too)
    moving = f > 1000                                             # tones that come and go: whistles, not bass notes
    if band:
        allowed = moving = (f >= band[0]) & (f <= band[1])
    hit = local_peaks(db) & (ex > TONE_DB) & moving[None, :]
    # steady (a hum, a whine) on the card's old measure: over a ~60 Hz average that includes the bin, so a held
    # note's vibrato or chorus partials and a pad are not taken (the hollow ring above would take them)
    flat = db - _smooth_freq(db, max(5, int(round(60 / float(f[1] - f[0]))) | 1))
    # ...at its own peak, on average (a bin on the skirt of an 82 Hz bass note passed the under-80 Hz gate and its
    # notch reached the note, Grok) and frame by frame within a bin (a bass line's notes keep the bins between them
    # above a 60 Hz average, but no one bin is the peak through 90% of the frames, as a hum is)
    avg = db.mean(axis=0)
    peak = np.r_[False, (avg[1:-1] >= avg[:-2]) & (avg[1:-1] >= avg[2:]), False]
    lp = local_peaks(db)
    near_peak = lp | np.roll(lp, 1, axis=1) | np.roll(lp, -1, axis=1)
    peak &= near_peak.mean(axis=0) >= 0.9
    lo, hi = (focus if focus else (centre[0], centre[-1]))
    if hi - lo < 0.3:
        mid = (lo + hi) / 2
        lo, hi = mid - 0.15, mid + 0.15
    inside = (centre >= lo) & (centre <= hi)
    if not inside.any():
        inside[int(np.argmin(np.abs(centre - (lo + hi) / 2)))] = True
    share = hit[inside].mean(axis=0)
    steady = ((flat > 6).mean(axis=0) >= 0.9) & (flat.mean(axis=0) > 10) & allowed & peak
    score = np.where((share >= TONE_SHARE) | steady, share * np.clip(ex[inside].mean(axis=0), 0, None) + steady, 0)
    mix = None
    for b in np.argsort(-score):
        if score[b] <= 0 or len(out["tones"]) >= limit:
            break
        if any(abs(int(b) - o["bin"]) <= 4 for o in out["tones"]) or \
                any(abs(float(f[b]) - o["hz"]) <= 2.5 * (f[1] - f[0]) for o in out["skipped"]):
            continue                                     # the same peak again (not a tone just beside it)
        hz = float(f[b])
        if not band and steady[b] and f0 is not None and _covered(hz, f0, float(f[1] - f[0])) > 0.9:
            # a straight held note's partial (steady by the old rule): tonal's protection would undo its notch,
            # so it takes no slot from a whistle and is not reported as cut (Grok)
            out["skipped"].append({"hz": round(hz, 1), "why": "partial", "dist": _median_distance(hz, f0)})
            continue
        if not band and not steady[b]:
            on = inside & hit[:, max(0, b - 2):b + 3].any(axis=1)
            sung = _median_distance(hz, f0[on]) if f0 is not None else None
            if mix is None:
                mix = hsum_f0(p, f)
            mixed = _median_distance(hz, mix[on])
            # the distance that decided (for the app's hint: only a likely whistle is worth naming)
            dist = sung if sung is not None else mixed
            if sung is None:
                out["skipped"].append({"hz": round(hz, 1), "why": "unknown", "dist": dist})
                continue
            if sung < TONE_OFF or (mixed is not None and mixed < TONE_ON):
                out["skipped"].append({"hz": round(hz, 1), "why": "partial", "dist": dist})
                continue
        out["tones"].append({"bin": int(b), "hz": hz, "share": round(float(share[b]), 3),
                             "excess": round(float(ex[inside, b].mean()), 1), "steady": bool(steady[b])})
    return out


def _line_half(db: np.ndarray, ex: np.ndarray, b: int, df: float) -> tuple[float, float]:
    """Half-widths (Hz) of the tone at bin b below and above it, where it stands out: on each side the bins
    within 6 dB of its peak, median over frames, times 1.5; 3 bins to 45 Hz. Each side on its own, so a second
    peak or a shoulder on one side does not widen the notch on the other (Grok)."""
    rows = np.flatnonzero(ex[:, b] > TONE_DB)
    if len(rows) == 0:
        return 3 * df, 3 * df
    sides = []
    for step in (-1, 1):
        widths = []
        for i in rows:
            top = db[i, b]
            k = 0
            while 0 <= b + step * (k + 1) < db.shape[1] and db[i, b + step * (k + 1)] > top - 6 and k < 12:
                k += 1
            widths.append(k + 0.5)
        sides.append(float(np.clip(1.5 * np.median(widths) * df, 3 * df, 45.0)))
    return sides[0], sides[1]


def tonal(x, sr, a, band=None, focus=None, f0=None, report=None):
    """고정음: notch tones that stay at one frequency while the music moves (a hum, a whine, Suno's whistle;
    see find_tones). Each frame of a tone that comes and goes is cut by how far it stands above the ring around
    it, minus 3 dB, at most 12 dB * a, so it is only cut where it sticks out; a steady one (hum, whine) by
    12 dB * a throughout. At most 3 tones. The notch is as wide as the tone's
    line on each side (1.5x, 3 bins to 45 Hz) with raised-cosine skirts as wide again. Where the sung pitch is
    known (melody.json or the marker's note) it is kept off the lobes of the note's partials in that frame;
    with a band the tone's own line is always cut in full and only the skirts are kept off.
    `f0(times)`: the sung pitch (Hz, 0 unknown) at times in seconds into x, or None. `report`: a dict that
    gets what find_tones found ("tones"), measured on what this card was given (after 클릭 제거)."""
    from .spectral import partial_lobe, ring_excess

    spec, win, n_out, n_pad, p, f, centre = _tone_spectrum(x, sr)
    sung = None if f0 is None else np.asarray(f0(centre), dtype=float)
    found = find_tones(p, f, centre, band, focus, sung)
    if report is not None:
        report["tones"] = found
    if not found["tones"]:
        return x.copy()
    db = 10 * np.log10(p + 1e-20)
    ex = ring_excess(db, f)
    df = float(f[1] - f[0])
    # the sung pitch (melody.json only: the mix's own estimate wanders on noise and would undo the notch)
    pitch = sung if sung is not None else np.zeros(len(p))
    g = np.ones(p.shape)
    for t in found["tones"]:
        b, hz = t["bin"], t["hz"]
        if t["steady"]:
            cut = np.full(len(p), 12.0 * a)              # a hum or whine is all defect: the old full notch
        else:
            stick = ex[:, max(0, b - 2):b + 3].max(axis=1)
            cut = np.convolve(np.clip(stick - 3.0, 0, 12.0 * a), np.ones(3) / 3, "same")
        below, above = _line_half(db, ex, b, df)
        d = np.where(f < hz, (hz - f) / below, (f - hz) / above)
        shape = np.where(d <= 1, 1.0, np.where(d < 2, 0.5 + 0.5 * np.cos(np.pi * (d - 1)), 0.0))
        near = np.flatnonzero(shape > 0)
        core = d[near] <= 1
        for i in np.flatnonzero(cut > 0):
            row = shape[near].copy()
            if pitch[i] > 0:
                for k in range(max(1, int(hz / pitch[i]) - 1), int(hz / pitch[i]) + 3):
                    lobe = partial_lobe(f[near], k * pitch[i], pitch[i], df)
                    if band:
                        lobe[core] = 0.0                 # the user's band: the tone's own line is always cut
                    # otherwise a partial is spared in that frame, also one the note moves onto after the tone
                    row *= 1 - lobe
            g[i, near] = np.minimum(g[i, near], 10 ** (-(cut[i] * row) / 20))
    return _istft(spec * g[:, :, None], win, n_out, n_pad, TONE_N, TONE_HOP)


ATT_N, ATT_HOP = 2048, 512
NEAR_GAP, NEAR_WIDTH = 0.10, 0.30   # s: the reference stretches start this far from the mark and are this long
ATT_LOW = 150.0                     # Hz: the lowest frequency touched when the mark has no band (ref "repeat")
DONOR_HOLD = 2                      # frames (+-21 ms) a donor bin is held: one take's consonant may come early
REF_SPREAD = 2                      # bins (+-47 Hz) a reference bin is held...
REF_CENTS = 40.0                    # ...and a donor's at least this far in pitch: another take sung a little off counts
REF_LEVEL = 90                      # percentile of a side's frames: how loud a bin gets there, not its typical level
POINT = 0.005                       # s: a mark shorter than this is a point (the app's own threshold)
REF_QUIET = 25.0                    # dB: a side this far under the stretch's usual level is a rest, not a reference
CUT_KNEE = 6.0                      # dB above the margin from which a bin is taken all the way down to the reference


def _hold(m: np.ndarray, frames: int = 0, bins: int = 0, f: np.ndarray | None = None,
          cents: float = 0.0) -> np.ndarray:
    """Running maximum over +-frames, then over +-max(bins, `cents` at each bin's frequency) bins: the reference
    only explains less of the mark, never more."""
    out = m.copy()
    for sh in range(1, frames + 1):
        out[sh:] = np.maximum(out[sh:], m[:-sh])
        out[:-sh] = np.maximum(out[:-sh], m[sh:])
    width = np.full(m.shape[1], bins)
    if f is not None and cents > 0:
        df = float(f[1] - f[0])
        width = np.maximum(width, np.ceil(f * (2 ** (cents / 1200) - 1) / df).astype(int))
    base, held, res = out.copy(), out.copy(), out.copy()
    for sh in range(1, int(width.max()) + 1):
        held[:, sh:] = np.maximum(held[:, sh:], base[:, :-sh])
        held[:, :-sh] = np.maximum(held[:, :-sh], base[:, sh:])
        res[:, width == sh] = held[:, width == sh]
    return res


def _low_ramp(f: np.ndarray, low: float) -> np.ndarray:
    """0 below low/2^(1/6), 1 from `low` up, raised cosine between (no step in the spectrum at `low`)."""
    with np.errstate(divide="ignore"):
        o = np.log2(np.maximum(f, 1e-9) / low)
    return np.where(o >= 0, 1.0, np.where(o > -1 / 6, 0.5 + 0.5 * np.cos(np.pi * o * 6), 0.0))


def attenuate(x, sr, a, focus, band=None, donor=None):
    """기준만큼 줄이기: inside the marked span, turn each bin down by how far it stands above a reference, minus a
    margin; never up (gains stay in 0..1).

    The reference is held over neighbouring bins (+-REF_SPREAD) before it is compared with the mark's own bins
    (bin for bin, then the cut is eased over 3 bins x 3 frames), so it can only explain less: a reference
    identical to the mark changes nothing. Reference:
    - `donor` None ("앞뒤"): the clean stretches NEAR_GAP before and after the span (NEAR_WIDTH long), how loud
      each bin gets there (REF_LEVEL percentile: a continuing note's vibrato partial sweeps across bins, so its
      median is low and the median cut it), the louder of the two sides (a note that starts or keeps going there
      is not taken for the defect). Needs a band: a sung syllable's own consonants and air stand far above its
      neighbours (2026-11-21: 2-8 kHz lost 1-4 dB even at a 15 dB margin), so render refuses "near" without one.
    - `donor`: the same moment in another repetition, already on x's clock and level (same shape as x), also
      held over +-DONOR_HOLD frames and +-REF_CENTS in pitch (another take is sung a little off and with its
      own vibrato: without that hold, 40 cents off lost up to 6.6 dB of music; near takes no such hold, it
      would hide a whistle among the partials).
    A side far under the loud level (the stretch's, or the mark's own when it is the only loud sound there: an
    isolated syllable or hit) is a rest, no reference; with neither side usable it is refused.
    A bin within 6 dB of the reference is left alone; from 6 + CUT_KNEE dB up it is taken down to the reference,
    by at most 15a dB, inside a band. Without one (donor only) the margin is 8 dB and the most 9a dB, from
    ATT_LOW up. A point mark acts over +-50 ms; any other mark over its own span (with 20 ms ramps)."""
    spec, win, n_out, n_pad = _stft(x, ATT_N, ATT_HOP)
    mag = np.sqrt((np.abs(spec) ** 2).sum(axis=2))            # root of the channel powers: opposite sides count
    f = np.fft.rfftfreq(ATT_N, 1 / sr)
    centre = (np.arange(len(mag)) * ATT_HOP - ATT_N + ATT_N / 2) / sr
    s0, e0 = float(focus[0]), float(focus[1])
    s, e = s0, e0
    if e - s < POINT:
        mid = (s + e) / 2
        s, e = mid - 0.05, mid + 0.05
    ramp = 0.02
    w = np.clip(np.minimum((centre - (s - ramp)) / ramp, ((e + ramp) - centre) / ramp), 0, 1)
    if donor is None:
        before = (centre >= s - NEAR_GAP - NEAR_WIDTH) & (centre <= s - NEAR_GAP)
        after = (centre >= e + NEAR_GAP) & (centre <= e + NEAR_GAP + NEAR_WIDTH)
        total = 10 * np.log10((mag ** 2).sum(axis=1) + 1e-20)   # each frame's energy (a sum of magnitudes made
                                                                  # spread noise as loud as a sung vowel, Grok)
        # the loud level: the stretch's (90th percentile), or the mark's own when the mark is the only loud
        # sound in it (an isolated syllable: the stretch's percentile would then be the quiet, Grok). The mark's
        # own on its span as marked (+-20 ms): a point is the sound it was put on, not the +-50 ms it acts over,
        # which around an isolated sound is mostly quiet (Codex)
        at = (centre > s0 - ramp) & (centre < e0 + ramp)
        if not at.any():
            at[int(np.argmin(np.abs(centre - (s0 + e0) / 2)))] = True
        # its loud frames: a short sound inside a longer mark in the quiet still sets the bar (Grok)
        usual = max(float(np.percentile(total, 90)), float(np.percentile(total[at], 90)))
        sides = [np.percentile(mag[m], REF_LEVEL, axis=0) for m in (before, after)
                 if m.sum() >= 3 and np.median(total[m]) >= usual - REF_QUIET]   # a rest is no reference
        if not sides:
            raise ProjectError(tr("마커 앞뒤가 비어 있거나 너무 조용해 견줄 수 없어요. 기준을 다른 반복으로 바꾸거나 마커를 옮겨 주세요."))
        ref = _hold(np.max(sides, axis=0)[None, :], 0, REF_SPREAD)
    else:
        dspec, *_ = _stft(np.asarray(donor, dtype=np.float32), ATT_N, ATT_HOP)
        ref = _hold(np.sqrt((np.abs(dspec) ** 2).sum(axis=2)), DONOR_HOLD, REF_SPREAD, f, REF_CENTS)
    over = 20 * np.log10((mag + 1e-12) / (ref + 1e-12))
    # a bin within the margin of the reference is the music; one CUT_KNEE beyond it is the defect and goes all
    # the way down to the reference (as RX's Attenuate); in between, part of the way
    def down(margin, most):
        return np.clip(over * np.clip((over - margin) / CUT_KNEE, 0, 1), 0, most)
    if band:
        from .bands import band_mask
        cut = down(6.0, 15.0 * a) * band_mask(ATT_N, sr, *band)[None, :]
    else:
        cut = down(8.0, 9.0 * a) * _low_ramp(f, ATT_LOW)[None, :]
    cut *= w[:, None]
    k3 = np.ones(3) / 3
    cut = np.apply_along_axis(lambda c: np.convolve(c, k3, "same"), 1, cut)
    cut = np.apply_along_axis(lambda c: np.convolve(c, k3, "same"), 0, cut)
    return _istft(spec * (10 ** (-cut / 20))[:, :, None], win, n_out, n_pad, ATT_N, ATT_HOP)


def eq(x, sr, a, band=None):
    cut = 12.0 * a                                                    # dB
    g = 10 ** (-cut / 20)
    lo, hi = band if band else (6000.0, sr / 2)
    part, _ = split_band(x, sr, lo, hi)
    return (x + (g - 1) * part).astype(np.float32)


STEPS = {"tonal": tonal, "denoise": denoise, "deshimmer": deshimmer}


def process(x: np.ndarray, sr: int, chain: list[dict], band: tuple[float, float] | None = None,
            focus: tuple[float, float] | None = None, f0=None, donor=None, report=None) -> np.ndarray:
    """Run the cards that are on, in order. With a band, keep only the change inside it. `focus` is the
    marked span in seconds within x (클릭 works only there). `f0(times)`: the sung pitch (Hz, 0 unknown) at
    times in seconds within x, from melody.json, or None. `donor`: another repetition of x's moment, on x's
    clock and level (same shape), for attenuate with ref "repeat"; without it attenuate uses the stretches
    around the mark. `report`: a dict tonal fills with what it found (see tonal)."""
    y = x.astype(np.float32)
    for c in check_chain(chain):
        if not c["on"] or c["amount"] <= 0:
            continue
        k, a = c["kind"], c["amount"]
        if k == "eq":
            y = eq(y, sr, a, band)
        elif k == "declick":
            y = declick(y, sr, a, focus)
        elif k == "deess":
            y = deess(y, sr, a, focus)
        elif k == "deshimmer" and band:
            y = deshimmer(y, sr, a, lo=max(150.0, band[0] / 2))
        elif k == "tonal":
            y = tonal(y, sr, a, band, focus, f0, report)
        elif k == "attenuate":
            if focus is None:
                continue
            y = attenuate(y, sr, a, focus, band, donor if c.get("ref") == "repeat" else None)
        else:
            y = STEPS[k](y, sr, a)
    if band:
        delta, _ = split_band(y - x, sr, *band)
        y = (x + delta).astype(np.float32)
    return y


def _donor_for(project, mark, chain, audio, sr, ca, cb, band):
    """The donor window for attenuate "repeat" on x's clock and level, what was used, and the chain with the
    offset that was used (so opening the candidate as cards keeps it)."""
    from . import donors

    s, e = float(mark["start"]), float(mark["end"])
    att = next(c for c in chain if c["kind"] == "attenuate")
    if att.get("offset") is None:
        d = donors.pick(project, mark, audio, sr)
        offset, score, auto = d["offset"], d["score"], True
    else:
        # the card keeps the offset the user chose: the +-40 ms re-alignment is done again at every render (a
        # 0.50 s pick aligned to 0.48 s, written back, would fail the card check next time, Codex)
        offset, score = donors.refine(audio, sr, s, e, float(att["offset"]))
        auto = False
    shift = int(round(offset * sr))
    # (the distance was checked on the offset asked for, check_chain / donors.search; the +-40 ms re-alignment
    # may bring a 0.50 s pick a little closer, which is still that repetition, Grok)
    if s + offset < 0 or e + offset > len(audio) / sr:
        raise ProjectError(tr("기준으로 고른 다른 반복이 곡 밖으로 나가요. 다른 반복을 골라 주세요."))
    # the donor on x's clock; where its surroundings run past the song, silence (only the mark itself is
    # compared, and that part is inside the song)
    window = np.zeros((cb - ca, audio.shape[1]), np.float32)
    lo, hi = max(0, ca + shift), min(len(audio), cb + shift)
    if hi > lo:
        window[lo - (ca + shift):hi - (ca + shift)] = audio[lo:hi]
    gain, judged = donors.level_gain(audio, sr, s, e, offset, band)
    lines = project.lyrics.get("lines", [])
    li = donors.marked_line(lines, s + offset, e + offset, project.lyrics_offset)
    info = {"offset": round(offset, 3), "start": round(s + offset, 3), "end": round(e + offset, 3),
            "score": round(float(score), 3), "auto": auto, "line": None if li is None else li + 1,
            "section": None if li is None else lines[li].get("section"), **judged}
    if auto:                                             # the engine's pick goes into the chain, so opening the
        chain = [{**c, "offset": round(offset, 3)} if c["kind"] == "attenuate" else c for c in chain]   # draft keeps it
    return (window * gain).astype(np.float32), info, chain


def _keep_harmonics(x, y, sr, mode, melody, mark, t0, band, orig=None):
    """Only the part of the change y - x on the mark's note's partials ("partials") or between them ("gaps").
    The mask is built from `orig` (the original audio there; x when None), and with a band the masked change is
    held to the band again (the mask's own spectral spread stays inside it)."""
    from .spectral import f0_from_melody, harmonic_mask, keep_masked, note_span

    s0, e0 = note_span(mark)

    def weights(times, f, db):
        song = times + t0
        f0 = f0_from_melody(melody, song, mark)
        # judged on the mask's own frames (21 ms apart): a check on a finer grid passed marks the mask then
        # treated as unpitched, and every masked card did nothing (Grok)
        if mode == "partials" and not (f0[(song >= s0) & (song <= e0)] > 0).any():
            raise ProjectError(tr("이 마커는 음높이를 몰라 배음만 고칠 수 없어요. 음표에서 음을 골라 마커를 만들거나 배음 사이로 바꿔 주세요."))
        return harmonic_mask(mode, song, f0, f, db, band)

    out = keep_masked(x, y, sr, weights, ref=orig)
    if band:
        delta, _ = split_band(out - x, sr, *band)
        out = (x + delta).astype(np.float32)
    return out


def _fit_len(x: np.ndarray, n: int) -> np.ndarray:
    if len(x) >= n:
        return x[:n]
    return np.concatenate([x, np.zeros((n - len(x), x.shape[1]), np.float32)])


def render(project: Project, mark_id: str, chain: list[dict] | None = None, label: str | None = None,
           draft: bool = False) -> dict:
    """Render a chain on a mark into a candidate. Without `chain`, the mark's own cards (or its defaults).

    The user's own card render replaces that mark's previous one (same fix number); an AI draft (`draft`) is a
    candidate of its own. The candidate carries `chain` so the app can open it as cards.

    기준만큼 줄이기 with ref "repeat" compares the mark with another repetition (donors.py): the card's `offset`
    (re-aligned within +-40 ms), or the best donor when it has none. The candidate records it as `donor` and
    in its chain. A mark's `harmonics` ("partials" / "gaps") keeps only the change on the note's partials or
    between them (spectral.harmonic_mask), after every card but declick and tonal and the band, also on a stem
    fix (there, with declick on, nothing is masked: one STFT carries every stem card's gain). The candidate
    records the mark's setting either way: opening it as cards brings the same recipe back.
    On a stem only STEM_CARDS run; an AI draft with another card on is refused (the user's own cards for a
    stem mark show the others greyed out)."""
    mark = find_mark(project, mark_id)
    mark_id = mark["id"]                     # an AI mark the app took as a duplicate: render on that mark
    chain = check_chain(chain if chain is not None else (mark.get("chain") or default_chain(mark)))
    if not any(c["on"] and c["amount"] > 0 for c in chain):
        if draft:
            raise ProjectError(tr("켜진 이펙트가 없어요."))
        # the user turned every card off: their card sound goes away
        remove_candidate(project, f"cards-{mark_id}")
        return {"id": f"cards-{mark_id}", "removed": True}
    meta = project.meta
    sr, ch = int(meta["sample_rate"]), int(meta["channels"])
    band = mark_band(mark)
    if band:
        band = check_band(*band, sr)
    audio = decode(project.audio_path, sr, ch)
    s, e = float(mark["start"]), float(mark["end"])
    ca, cb = max(0, int(round((s - CONTEXT) * sr))), min(len(audio), int(round((e + CONTEXT) * sr)))
    a, b = max(ca, int(round((s - PAD) * sr))), min(cb, int(round((e + PAD) * sr)))
    x = audio[a:b]
    part = mark.get("stem")
    fit = None
    mode = mark.get("harmonics")
    from .project import read_json
    from .spectral import sung_pitch

    melody = read_json(project.root / "melody.json", None)
    f0 = (lambda t: sung_pitch(melody, t + ca / sr, mark)) if (melody or mark.get("pitch") is not None) else None
    donor, donor_info = None, None
    report: dict = {}                                    # what the tonal card found, filled by process
    att = next((c for c in chain if c["kind"] == "attenuate" and c["on"] and c["amount"] > 0), None)
    if att and not part:
        if att.get("ref") == "repeat":
            donor, donor_info, chain = _donor_for(project, mark, chain, audio, sr, ca, cb, band)
        elif not band:
            raise ProjectError(tr("앞뒤와 견주려면 대역이 있어야 해요. 스펙트로그램에 네모를 그려 대역 마커를 새로 만들거나 기준을 다른 반복으로 바꿔 주세요."))
    if part:
        # fix one instrument: process its stem, then turn the mix down bin by bin by what the fix took from
        # the stem, weighted by that stem's share of the mix (see stems.guided)
        from .stems import STEM_CARDS, card_band, check_spot, guided, others_of, stem_entry
        entry = stem_entry(project, part)
        if not entry.get("fix"):
            raise ProjectError(tr("{name} 스템은 원곡과 잘 맞지 않아 듣기 전용이에요. 곡 전체에서 수정해 주세요.", name=entry["name"]))
        stem = _fit_len(decode(project.root / entry["file"], sr, ch), len(audio))
        rest = others_of(project, part, sr, ch, len(audio))
        on_stem = [c for c in chain if c["kind"] in STEM_CARDS]
        off_stem = [NAMES[c["kind"]] for c in chain if c["kind"] not in STEM_CARDS and c["on"] and c["amount"] > 0]
        if draft and off_stem:
            raise ProjectError(tr("스템에서는 클릭 제거, 디에서, 쇳소리 제거만 쓸 수 있어요. 다른 이펙트({names})는 끄거나 곡 전체에서 고쳐 주세요.",
                                  names=", ".join(off_stem)))
        if not any(c["on"] and c["amount"] > 0 for c in on_stem):
            raise ProjectError(tr("스템에서는 클릭 제거, 디에서, 쇳소리 제거만 쓸 수 있어요. 그중 하나를 켜 주세요."))
        xs = stem[ca:cb]
        focus = (s - ca / sr, e - ca / sr)
        ys = process(xs, sr, on_stem, band, focus)
        spot = check_spot(audio[ca:cb], xs, ys, sr, card_band(on_stem, band, sr), focus)
        if not spot["ok"]:
            raise ProjectError(tr(spot["why"]))
        clicks = any(c["kind"] == "declick" and c["on"] and c["amount"] > 0 for c in on_stem)
        y = guided(audio[ca:cb], xs, ys, sr, None if rest is None else rest[ca:cb], n=512 if clicks else 1024)
        y = y[a - ca:b - ca]
        if mode in ("partials", "gaps") and not clicks:
            y = _keep_harmonics(x, y, sr, mode, melody, mark, a / sr, band)
        fit = {"part": part, "name": entry["name"], **spot}
        chain = on_stem
    else:
        focus = (s - ca / sr, e - ca / sr)
        if mode in ("partials", "gaps"):
            # declick and tonal are already held to their spot and their tones: the mask would undo a notch
            # that sits between the partials, so only the other cards' change goes through it
            spot = [c for c in chain if c["kind"] in SPOT_CARDS]
            rest = [c for c in chain if c["kind"] not in SPOT_CARDS]
            ys = process(audio[ca:cb], sr, spot, band, focus, f0, donor, report) if spot else audio[ca:cb]
            yr = process(ys, sr, rest, band, focus, f0, donor) if rest else ys
            y = _keep_harmonics(ys[a - ca:b - ca], yr[a - ca:b - ca], sr, mode, melody, mark, a / sr, band, x)
        else:
            y = process(audio[ca:cb], sr, chain, band, focus, f0, donor, report)[a - ca:b - ca]
    tones = None
    if "tones" in report:
        # what the tonal card took and what it left (could not tell from a sung partial), for the app to say;
        # one that looks like a partial of the note (closer than TONE_ON) is not worth naming
        found = report["tones"]
        likely = [{"hz": t["hz"], "why": t["why"]} for t in found["skipped"]
                  if t.get("dist") is None or t["dist"] >= TONE_ON]    # None: past the 40th partial, can't tell
        tones = {"cut": [round(t["hz"], 1) for t in found["tones"]], "left": likely[:3]}
    # the change fades in and out over EDGE_FADE at both ends, so the splice never steps
    k = min(int(EDGE_FADE * sr), len(y) // 2)
    w = np.ones(len(y), np.float32)
    if k > 0:
        ramp = (np.sin(np.linspace(0, np.pi / 2, k)) ** 2).astype(np.float32)
        w[:k], w[-k:] = ramp, ramp[::-1]
    y = x + (y - x) * w[:, None]
    f = project.root / "work" / f"cards-{mark_id}-{uuid.uuid4().hex[:8]}.wav"   # parallel renders never share it
    encode(y, f, sr, float32=True)
    cid = None if draft else f"cards-{mark_id}"
    old = None if draft else next((c for c in project.candidates if c["id"] == cid), None)
    try:
        item = add_candidate(project, f, label or ("AI 초안" if draft else "카드로 고친 소리"), mark_id,
                             note=(f"{fit['name']}에만: " if fit else "") + describe(chain), offset=a / sr,
                             align=False,
                             extra={"chain": chain, "cards": not draft, **({"stem": fit} if fit else {}),
                                    **({"donor": donor_info} if donor_info else {}),
                                    **({"tones": tones} if tones else {}),
                                    **({"harmonics": mode} if mode in ("partials", "gaps") else {})},
                             replace=old["id"] if old else None, candidate_id=cid)
    finally:
        f.unlink(missing_ok=True)
    return item
