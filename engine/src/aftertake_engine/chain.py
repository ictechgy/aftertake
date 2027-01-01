"""처리 카드: a fixed chain of simple fixes the user turns on and off and sets with one 세기 slider each.

Order (each card sees what the cards before it left):
    declick  클릭       what jumps above the sound on both sides, pulled down bin by bin, at the marked spot
    tonal    고정음     moving notches at tones that stay at one frequency (hum, whine, Suno's whistle)
    attenuate 기준만큼 inside the marked span, what stands above the clean stretches around it (or the same
                        moment in another repetition, a "donor") turned down to that level
    denoise  광대역 잡음 ffmpeg afftdn
    deess    치찰음     adaptive 3-band (3.4-5.2/5.2-8.2/8.2-12kHz) sibilance cut with lisp guard & Mid gate
    deshimmer 쉬머/공진  per-frame cut of narrow peaks above ~2.0 kHz (or mark band) + TCS + hash + Side ICC
    eq       EQ         the mark's band turned down, or a gentle high shelf when it has none
    dyneq    동적 정리   dynamic EQ for mud & harsh glare
    warmth   목소리 온기  inter-harmonic buzz tame, clean even-harmonic warmth, HF slew control (& booth air)
    pitch    음정/박자   one note moved by `cents` (and its start by `shift_ms`) on a stem that is sample-locked to
                        the mix (a local split): the moved stem goes back in by waveform, rest + stem (render)

The chain lives in the mark (marks.json, written by the app); the engine renders it into a candidate. An AI
may draft a chain (render_chain), which the user opens as cards and adjusts. Everything works on the mark's
range plus PAD seconds, and with a band only the change inside the band is kept (see bands.py).
pitch is last so the cards before it hear the note where it was sung (tonal's partial protection and
attenuate's repeat both read melody.json's pitch), and a card left off is no error on any mark (the app writes
every card).
"""
from __future__ import annotations

import json
import math
import uuid

import numpy as np

from . import _os, stems
from .ai_marks import find_mark
from .bands import check_band, mark_band, split_band
from .candidates import add_candidate, measure_lag, remove_candidate
from .messages import lang, t as tr
from .project import INT_MAX, MARK_KINDS, Project, ProjectError, decode, encode, file_lock, ffmpeg, json_int, read_json

INT_MIN = -(2 ** 63)

CARDS = ("declick", "tonal", "attenuate", "denoise", "deess", "deshimmer", "eq", "dyneq", "warmth", "pitch")
NAMES = {"declick": "클릭", "tonal": "고정음", "attenuate": "기준만큼", "denoise": "광대역 잡음", "deess": "치찰음",
         "deshimmer": "쉬머/공진", "eq": "EQ", "dyneq": "동적 정리", "warmth": "목소리 온기", "pitch": "음정/박자"}
REFS = ("near", "repeat")   # attenuate's reference: the stretches around the mark, or another repetition
SPOT_CARDS = ("declick", "tonal")   # held to their spot and tones already; a mark's harmonics leave them alone
PAD = 0.75        # seconds of the result on each side of the mark
CONTEXT = 2.0     # seconds processed on each side, then trimmed to PAD (afftdn and others settle in)
AMOUNT = {"soft": 0.3, "normal": 0.5, "hard": 0.8}
# Where each card starts relative to the mark's 고칠 세기: the broad ones start gentler (they touch more).
START = {"declick": 1.0, "tonal": 0.5, "attenuate": 1.0, "denoise": 0.6, "deess": 1.0, "deshimmer": 0.6, "eq": 0.6,
         "dyneq": 0.6, "warmth": 0.5, "pitch": 0.75}
EDGE_FADE = 0.05  # seconds over which the change fades in and out at the ends of the rendered stretch
PITCH_CENTS = 200.0     # the pitch card moves a note at most this far (cents, either way)
PITCH_SHIFT_MS = 120.0  # ...and its start at most this far (ms, either way)
PITCH_XFADE = 0.018     # s: the moved note is crossfaded with the stem this far inside its edges
PITCH_CONTEXT = 0.12    # s: the stretcher runs on this much more on each side, then is trimmed (no edge attack)
PITCH_SILENT_DB = -40.0  # a stem this far under the mix over the note has no note there to move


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
    out = [{"kind": k, "on": k in on, "amount": round(amt * START[k], 2)} for k in CARDS]
    for c in out:
        if c["kind"] == "pitch":
            c.update(cents=0.0, shift_ms=0.0)    # off, and moving nothing until the user sets it
    return out


def _bounded(value, limit: float, message: str) -> float:
    """A finite number within +-limit (None is 0), or a ProjectError with `message` ({value})."""
    if value is None:
        return 0.0
    try:
        v = float(value)
    except (TypeError, ValueError):
        raise ProjectError(tr(message, value=value)) from None
    if not np.isfinite(v) or abs(v) > limit:
        raise ProjectError(tr(message, value=value))
    return v


def pitch_active(card: dict | None) -> bool:
    """A pitch card that moves something: on, a strength above 0, and cents or shift_ms not 0."""
    return bool(card and card.get("on") and float(card.get("amount", 0)) > 0
                and (abs(float(card.get("cents") or 0.0)) > 1e-6 or abs(float(card.get("shift_ms") or 0.0)) > 1e-6))


def _active(c: dict) -> bool:
    """A card that does something when rendered (a pitch card also needs cents or shift_ms)."""
    return pitch_active(c) if c["kind"] == "pitch" else bool(c["on"] and c["amount"] > 0)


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
        if k == "pitch":
            # kept on the card (a candidate's chain opened as cards brings the same move back)
            card["cents"] = round(_bounded(c.get("cents"), PITCH_CENTS,
                                           "음정 이동(cents)은 -200~200 사이의 숫자여야 합니다: {value}"), 2)
            card["shift_ms"] = round(_bounded(c.get("shift_ms"), PITCH_SHIFT_MS,
                                              "박자 이동(shift_ms)은 -120~120 사이의 숫자여야 합니다: {value}"), 2)
            if c.get("formant") is not None:
                card["formant"] = bool(c["formant"])
        out.append(card)
    return sorted(out, key=lambda c: CARDS.index(c["kind"]))


def describe(chain: list[dict]) -> str:
    """"클릭 50 · 광대역 잡음 30 · 음정/박자 -38¢ · 75": the cards that do something, for a label or note (a pitch
    card with its cents and ms, then its strength)."""
    on = [c for c in chain if (pitch_active(c) if c["kind"] == "pitch" else c["on"])]

    def text(c):
        if c["kind"] == "pitch":
            moves = [f"{float(c[key]):+g}{unit}" for key, unit in (("cents", "¢"), ("shift_ms", "ms"))
                     if abs(float(c.get(key) or 0.0)) > 1e-6]
            return f"{NAMES['pitch']} {' '.join(moves)} · {round(c['amount'] * 100)}"
        return NAMES[c["kind"]] + ("(다른 반복)" if c.get("ref") == "repeat" else "") + f" {round(c['amount'] * 100)}"
    return " · ".join(text(c) for c in on) or "모두 끔"


# -- steps --------------------------------------------------------------------------------------------
def _ffmpeg(x: np.ndarray, sr: int, af: str) -> np.ndarray:
    ch = x.shape[1]
    r = _os.run(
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


def deess(x, sr, a, focus=None, f0=None, is_stem=False):
    """치찰음 v2: Korean/English adaptive 3-band sibilance suppressor (3.4-5.0, 5.0-7.5, 7.5-12 kHz) vs
    active 150-3000 Hz vocal body reference, protecting normal Korean ㅅ/ㅆ 4-7 kHz while catching
    palatal affricates, harsh piercing bursts, and narrow sibilant whistles (patent-clean: zero ZCR
    and zero previous-buffer division)."""
    from .spectral import spectral_moments, voiced_running_median

    if a <= 0 or len(x) < 128:
        return x.astype(np.float32)
    n, hop = 1024, 256
    spec, win, n_out, n_pad = _stft(x, n, hop)
    p = (np.abs(spec) ** 2).sum(axis=2)
    f = np.fft.rfftfreq(n, 1 / sr)
    fps = sr / hop
    centre = (np.arange(len(p)) * hop - n + n / 2) / sr

    # Active vocal body reference (150-3000 Hz) avoids collapsing to -120 dB during unvoiced consonants
    body = 10.0 * np.log10(p[:, (f >= 150.0) & (f < 3000.0)].sum(axis=1) + 1e-12)
    voiced = None
    if f0 is not None:
        pitch = f0(centre) if callable(f0) else np.full(len(centre), float(f0))
        voiced = np.asarray(pitch, dtype=float) > 0
    body_active = body > (float(np.percentile(body, 95)) - 24.0)
    if voiced is not None and np.any(voiced & body_active):
        body_mask = voiced & body_active
    elif np.any(body_active):
        body_mask = body_active
    else:
        body_mask = None
    body_ref = voiced_running_median(body, body_mask, fps, half=1.2, step=4)
    eff_body = np.maximum(body, body_ref)

    hi_top = min(12000.0, sr * 0.45)
    m1_in, _ = spectral_moments(p, f, 3400.0, hi_top)

    # Korean alveolar fricatives (ㅅ/ㅆ) carry >= 7.2 kHz broadband energy; palatals (ㅊ/ㅈ) sit in 3.4-5.2 kHz
    e_pal = p[:, (f >= 3400.0) & (f < 5200.0)].sum(axis=1)
    e_47 = p[:, (f >= 4000.0) & (f < 7200.0)].sum(axis=1)
    e_hi = p[:, (f >= 7200.0) & (f < hi_top)].sum(axis=1)
    hi_share = e_hi / np.maximum(e_pal + e_hi, 1e-18)

    db = 10.0 * np.log10(p + 1e-18)
    erb = _erb_smooth_freq(db, f, scale=2.0)
    spike = np.clip((db - erb - 2.0) / 8.0, 0.0, 1.0)
    b47_mask = (f >= 4000.0) & (f < 7200.0)
    whistle_47 = (
        np.clip((np.max(db[:, b47_mask] - erb[:, b47_mask], axis=1) - 7.0) / 5.0, 0.0, 1.0)
        if np.any(b47_mask) else np.zeros(len(p))
    )
    alveolar_w = np.clip((hi_share - 0.22) / 0.20, 0.0, 1.0) * (1.0 - whistle_47)

    thr = 5.5 - 2.5 * a
    bands = [
        (3400.0, 5000.0, 6.5 * a, -15.0, "pal"),
        (5000.0, 7500.0, 9.0 * a, -14.0, "mid"),
        (7500.0, hi_top, 10.0 * a, -14.0, "hi"),
    ]
    cut = np.zeros((len(p), len(f)), dtype=np.float64)
    in_focus = None if focus is None else (centre >= focus[0] - 0.03) & (centre <= focus[1] + 0.03)
    for lo_b, hi_b, max_b, floor_rel, tag in bands:
        if hi_b <= lo_b + 200.0:
            continue
        bmask = (f >= lo_b) & (f < hi_b)
        if not np.any(bmask):
            continue
        _, flat_b = spectral_moments(p, f, lo_b, hi_b)
        noise_gate_b = np.clip((flat_b - 0.06) / 0.14, 0.25, 1.0)
        if focus is None and not is_stem and spec.shape[2] == 2:
            mid_e = (np.abs(spec[:, bmask, 0] + spec[:, bmask, 1]) ** 2 * 0.5).sum(axis=1)
            side_e = (np.abs(spec[:, bmask, 0] - spec[:, bmask, 1]) ** 2 * 0.5).sum(axis=1)
            if len(mid_e) >= 5:
                k5 = np.ones(5, dtype=np.float64) / 5.0
                mid_e = np.convolve(mid_e, k5, mode="same")
                side_e = np.convolve(side_e, k5, mode="same")
            mid_share = mid_e / (mid_e + side_e + 1e-18)
            mix_gate_b = np.clip((mid_share - 0.62) / 0.22, 0.0, 1.0)
        else:
            mix_gate_b = 1.0
        hb = 10.0 * np.log10(p[:, bmask].sum(axis=1) + 1e-12)
        ratio = hb - eff_body
        base = np.maximum(voiced_running_median(ratio, body_mask, fps, half=1.2, step=4), floor_rel)
        if focus is None:
            sib_frames = (ratio > -24.0) & (flat_b > 0.12)
            if int(sib_frames.sum()) >= 6:
                base = np.maximum(base, min(float(np.median(ratio[sib_frames])), -10.0))
        excess = ratio - base
        cb = np.clip(excess - thr, 0.0, None) * (0.5 + 0.5 * a) * noise_gate_b * mix_gate_b
        if tag == "pal":
            cb = np.minimum(cb * (1.0 - 0.9 * alveolar_w), max_b)
        elif tag == "mid":
            pierce_mid = np.clip((ratio - (-8.0)) / 5.0, 0.0, 1.0)
            cb = np.minimum(cb * (1.0 - alveolar_w * (1.0 - pierce_mid)), max_b)
        else:
            pierce_hi = np.clip((ratio - (-5.0)) / 5.0, 0.0, 1.0)
            whistle_hi = np.clip((np.max(db[:, bmask] - erb[:, bmask], axis=1) - 6.0) / 5.0, 0.0, 1.0)
            cap_hi = np.where(alveolar_w > 0.5, 2.8 * a + (max_b - 2.8 * a) * np.maximum(pierce_hi, whistle_hi), max_b)
            cb = np.minimum(cb, cap_hi)
        if in_focus is not None:
            cb = np.where(in_focus, cb, 0.0)
        cb = _asym_smooth_time(cb[:, None], sr, hop, att_ms=3.5, rel_ms=24.0)[:, 0]
        if in_focus is not None:
            cb = np.where((centre >= focus[0] - 0.06) & (centre <= focus[1] + 0.08), cb, 0.0)
        shape_b = np.clip((f - (lo_b - 400.0)) / 600.0, 0.0, 1.0) * np.clip(((hi_b + 400.0) - f) / 600.0, 0.0, 1.0)
        cut = np.maximum(cut, cb[:, None] * shape_b[None, :])

    cut = np.minimum(cut * (0.80 + 0.35 * spike), 10.0 * a)
    # Hard 4-7 kHz Korean ㅅ/ㅆ phonetic shield (exempt only when 4-7 kHz itself is extreme piercing or whistling)
    shield_f = np.clip((f - 3800.0) / 300.0, 0.0, 1.0) * np.clip((7300.0 - f) / 300.0, 0.0, 1.0)
    r47 = 10.0 * np.log10(e_47 + 1e-12) - eff_body
    extreme_47 = np.clip((r47 - (-7.0)) / 5.0, 0.0, 1.0)
    shield = alveolar_w * (1.0 - extreme_47)
    cap47 = 10.0 * a * (1.0 - shield[:, None] * shield_f[None, :]) + 0.35 * (shield[:, None] * shield_f[None, :])
    cut = np.minimum(cut, cap47)

    # Jongman M1 centroid guard: avoid dulling /s/ into a lisp
    hot_f = np.flatnonzero((cut.max(axis=1) > 0.4) & (m1_in > 0.0))
    if len(hot_f):
        lo_s = np.zeros(len(hot_f), dtype=np.float64)
        hi_s = np.ones(len(hot_f), dtype=np.float64)
        p_hot, c_hot, tgt_m1 = p[hot_f], cut[hot_f], 0.88 * m1_in[hot_f]
        m1_full, _ = spectral_moments(p_hot * 10.0 ** (-c_hot / 10.0), f, 3400.0, hi_top)
        need = m1_full < tgt_m1
        if np.any(need):
            for _ in range(5):
                mid_s = 0.5 * (lo_s + hi_s)
                m1_try, _ = spectral_moments(p_hot * 10.0 ** (-(c_hot * mid_s[:, None]) / 10.0), f, 3400.0, hi_top)
                too_low = need & (m1_try < tgt_m1)
                hi_s = np.where(too_low, mid_s, hi_s)
                lo_s = np.where(need & ~too_low, mid_s, lo_s)
            cut[hot_f] *= np.where(need, lo_s, 1.0)[:, None]

    gain = 10 ** (-cut / 20)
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


SHIMMER_DB = 6.0   # dB a peak must stand above the ~300 Hz-wide average before the 쉬머 card touches it


def _erb_smooth_freq(db: np.ndarray, f: np.ndarray, scale: float = 2.5) -> np.ndarray:
    """Psychoacoustic ERB-scaled moving average over frequency bins per frame."""
    df = float(f[1] - f[0])
    erb = 24.7 * (4.37 * (f / 1000.0) + 1.0)
    half = np.maximum(1, np.round(0.5 * scale * erb / df).astype(int))
    bins = np.arange(db.shape[1])
    lo = np.maximum(0, bins - half)
    hi = np.minimum(db.shape[1], bins + half + 1)
    cs = np.concatenate([np.zeros((db.shape[0], 1), dtype=db.dtype), np.cumsum(db, axis=1)], axis=1)
    return (cs[:, hi] - cs[:, lo]) / np.maximum(1, hi - lo)[None, :]


def _asym_smooth_time(cut: np.ndarray, sr: int, hop: int, att_ms: float = 8.0, rel_ms: float = 65.0) -> np.ndarray:
    """Stereo/frame asymmetric attack/release smoother along axis 0 (prevents pre-ringing and warbling)."""
    if len(cut) <= 1:
        return cut
    dt = hop / float(sr)
    a_att = float(np.exp(-dt / max(1e-4, att_ms / 1000.0)))
    a_rel = float(np.exp(-dt / max(1e-4, rel_ms / 1000.0)))
    out = cut.copy()
    prev = out[0]
    for i in range(1, len(out)):
        cur = out[i]
        alpha = np.where(cur > prev, a_att, a_rel)
        prev = alpha * prev + (1.0 - alpha) * cur
        out[i] = prev
    return out


def deshimmer(x, sr, a, lo=4000.0, f0=None):
    """Turn down narrow peaks that stick out of the ERB-smoothed spectrum around them (harsh ringing, metallic
    shimmer), with cepstral-temporal gain smoothing (reduces musical noise), f0 inter-harmonic hash suppression,
    and Side-only HF coherence smoothing (keeps Mid identical)."""
    from .spectral import (
        cepstral_smooth_gain,
        icc_side_glitter_cut,
        interharmonic_hash_cut,
        partial_weight,
        persistence_mask,
        transient_weight,
    )

    n, hop = 2048, 512
    spec, win, n_out, n_pad = _stft(x, n, hop)
    mag = np.abs(spec).sum(axis=2)                                   # channels together
    db = 20 * np.log10(mag + 1e-9)
    f = np.fft.rfftfreq(n, 1 / sr)
    excess = db - _erb_smooth_freq(db, f, scale=2.2)
    above = (f >= lo)[None, :]
    held = persistence_mask((excess > SHIMMER_DB) & above)
    cut = np.clip(excess - SHIMMER_DB, 0, None) * (0.5 + 0.5 * a)     # dB to remove, < excess
    cut = np.minimum(cut, 8.0 * a)
    protect = 1.0 - transient_weight(mag)
    pitch_arr = None
    if f0 is not None:
        centre = (np.arange(len(mag)) * hop - n + n / 2) / sr
        pitch_arr = np.asarray(f0(centre) if callable(f0) else np.full(len(centre), float(f0)), dtype=float)
        protect *= 1.0 - partial_weight(f, pitch_arr)
    cut = np.where(held, cut, 0.0) * protect
    cut[:, f < lo] = 0
    cut = _asym_smooth_time(cut, sr, hop, att_ms=6.0, rel_ms=60.0)
    if np.any(cut > 0.02):
        cut = cepstral_smooth_gain(cut, sr, n, f0=pitch_arr, alpha_env=0.15, alpha_rest=0.45)
    if pitch_arr is not None:
        hash_cut = interharmonic_hash_cut(db, f, pitch_arr, sr, hop, a, lo=max(float(lo), 1500.0),
                                          hi=min(8000.0, sr * 0.45), max_db=3.0)
        cut = np.maximum(cut, hash_cut)
    cut = np.minimum(cut, (8.0 * a) * protect)
    cut[:, f < lo] = 0
    gain = 10 ** (-cut / 20)
    y = _istft(spec * gain[:, :, None], win, n_out, n_pad, n, hop)
    if spec.shape[2] == 2 and a > 0:
        cut_s = icc_side_glitter_cut(spec[:, :, 0], spec[:, :, 1], f, sr, hop, a, lo=max(float(lo), 6500.0), max_db=4.2)
        if pitch_arr is not None:
            cut_s *= 1.0 - partial_weight(f, pitch_arr)
        if np.any(cut_s > 0.05):
            side = (spec[:, :, 0] - spec[:, :, 1]) / np.sqrt(2.0)
            delta_s = _istft(side[:, :, None] * (10.0 ** (-cut_s[:, :, None] / 20.0) - 1.0),
                             win, n_out, n_pad, n, hop)[:, 0]
            inv_sq2 = 1.0 / np.sqrt(2.0)
            y64 = y.astype(np.float64)
            y64[:, 0] += delta_s * inv_sq2
            y64[:, 1] -= delta_s * inv_sq2
            y = y64.astype(np.float32)
    return y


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


def dyneq(x, sr, a, band=None, f0=None):
    """Cut-only stereo-linked dynamic EQ for Suno mud (200-400 Hz) & glare (2-6 kHz), or `band` if given.

    Attenuates only frames rising past the local running median + spectral ERB peak excess, with soft-knee
    shaping, asymmetric attack/release, and transient/sung-partial protection so steady brilliance stays.
    """
    from .similar import _running_median
    from .spectral import partial_weight, transient_weight

    n, hop = 2048, 512
    spec, win, n_out, n_pad = _stft(x, n, hop)
    mag = np.abs(spec).sum(axis=2)
    if len(mag) < 3:
        return x.astype(np.float32)
    db = 20 * np.log10(mag + 1e-9)
    f = np.fft.rfftfreq(n, 1 / sr)
    fps = sr / hop
    # Time excess above local ±0.6 s median + gentle ERB spectral prominence
    base_time = _running_median(db, fps, half=0.6, step=4)
    excess_t = np.maximum(0.0, db - base_time)
    excess_f = np.maximum(0.0, db - _erb_smooth_freq(db, f, scale=2.5))
    score = excess_t * (1.0 + 0.35 * np.clip((excess_f - 4.0) / 10.0, 0.0, 1.0))

    # Absolute noise-floor gate: do not pump quiet tails (keep bins within 55 dB of track loud level)
    loud = float(np.percentile(db, 95))
    score = np.where(db > loud - 55.0, score, 0.0)

    protect = 1.0 - 0.85 * transient_weight(mag)
    if f0 is not None:
        centre = (np.arange(len(mag)) * hop - n + n / 2) / sr
        pitch = f0(centre) if callable(f0) else np.full(len(centre), float(f0))
        pw = partial_weight(f, np.asarray(pitch, dtype=float))
        # Preserve sung fundamental / warm chest harmonics especially tightly
        pw *= np.where(f < 1500.0, 1.0, 0.7)[None, :]
        protect *= 1.0 - pw

    if band:
        lo, hi = band
        span = max(80.0, (hi - lo) * 0.15)
        shape = np.clip((f - (lo - span)) / span, 0.0, 1.0) * np.clip(((hi + span) - f) / span, 0.0, 1.0)
        thr = 3.2 - 1.8 * a
        cap = 4.5 * a
    else:
        mud = np.clip((f - 160.0) / 40.0, 0.0, 1.0) * np.clip((450.0 - f) / 50.0, 0.0, 1.0)
        glare = np.clip((f - 1700.0) / 300.0, 0.0, 1.0) * np.clip((6800.0 - f) / 800.0, 0.0, 1.0)
        shape = mud * (3.0 / 4.5) + glare
        thr = 3.2 - 1.8 * a
        cap = 4.5 * a

    knee = np.clip((score - thr) / 3.0, 0.0, 1.0)
    raw_cut = np.minimum(cap, np.maximum(0.0, score - thr) * knee * (0.55 + 0.45 * a))
    cut = raw_cut * shape[None, :] * protect
    cut = _asym_smooth_time(cut, sr, hop, att_ms=12.0, rel_ms=120.0)
    cut = np.minimum(cut, cap * shape[None, :] * protect)
    gain = 10.0 ** (-cut / 20.0)
    return _istft(spec * gain[:, :, None], win, n_out, n_pad, n, hop)


_BOOTH_IR_CACHE: dict[int, np.ndarray] = {}


def _micro_booth_ir(sr: int) -> np.ndarray:
    """Seeded MIT deterministic velvet-noise booth early-reflection IR (~0.12 s, 180-7500 Hz)."""
    if sr in _BOOTH_IR_CACHE:
        return _BOOTH_IR_CACHE[sr]
    frames = max(64, int(round(0.12 * sr)))
    ir = np.zeros((frames, 2), dtype=np.float32)
    rng = np.random.default_rng(0x57A4_B007)
    er0, er1 = int(0.014 * sr), min(frames - 1, int(0.036 * sr))
    for idx in range(10):
        frac = idx / 10.0
        amp = float(0.28 * np.exp(-frac * 1.6))
        for ch_idx in range(2):
            pos = min(frames - 1, er0 + int((frac + 0.04 * rng.random()) * max(1, er1 - er0)))
            sign = 1.0 if ((idx + ch_idx) % 2 == 0) else -1.0
            ir[pos, ch_idx] += np.float32(sign * amp)
    pos = max(er1, int(0.024 * sr))
    while pos < frames:
        step = max(12, int(round((0.000375 + rng.random() * 0.0005) * sr)))
        env = float(np.exp(-max(0, pos - er0) / (0.045 * sr)))
        for ch_idx in range(2):
            p_ch = min(frames - 1, max(0, pos + int((rng.random() - 0.5) * (8.0 * sr / 48000.0))))
            sign = 1.0 if rng.random() < 0.5 else -1.0
            ir[p_ch, ch_idx] += np.float32(sign * (0.12 + 0.06 * rng.random()) * env)
        pos += step
    hi_cut = min(7500.0, sr * 0.45)
    shaped, _ = split_band(ir, sr, 180.0, hi_cut)
    # Suppress linear-phase filter pre-ringing before early reflections while keeping a smooth 2 ms ramp-in
    pre_ramp = min(er0, max(1, int(round(0.002 * sr))))
    if er0 > pre_ramp:
        shaped[:er0 - pre_ramp] = 0.0
        shaped[er0 - pre_ramp:er0] *= np.linspace(0.0, 1.0, pre_ramp, dtype=np.float32)[:, None]
    # Taper tail to exact zero over last 15 ms
    taper = min(frames // 2, int(round(0.015 * sr)))
    if taper > 0:
        shaped[-taper:] *= np.linspace(1.0, 0.0, taper, dtype=np.float32)[:, None]
    # Normalize by passband transfer RMS so wet/dry level is invariant to sample rate & IR duration
    n_fft = 1 << int(np.ceil(np.log2(max(256, frames * 2))))
    H = np.fft.rfft(shaped.astype(np.float64), n=n_fft, axis=0)
    freqs = np.fft.rfftfreq(n_fft, 1.0 / sr)
    in_band = (freqs >= 220.0) & (freqs <= min(6800.0, hi_cut * 0.9))
    pass_rms = np.sqrt(np.mean(np.abs(H[in_band]) ** 2, axis=0, keepdims=True) + 1e-18)
    norm_ir = (shaped / np.maximum(pass_rms, 1e-6)).astype(np.float32)
    _BOOTH_IR_CACHE[sr] = norm_ir
    return norm_ir


def warmth(x, sr, a, f0=None, allow_additive=True, micro_space=False):
    """목소리 온기: (1) cut inter-harmonic breath/vocoder buzz between partials, (2) zero-aliasing 2nd-harmonic
    warmth (140-2400 Hz -> 280-4800 Hz, gated cleanly on active passages), (3) local sample-locked vocal stem
    micro-booth air (14-36 ms velvet reflections), and (4) gentle HF acceleration spike control (>8 kHz)."""
    from .spectral import hf_slew_soften, interharmonic_hash_cut, transient_weight

    y = np.asarray(x, dtype=np.float32)
    if a <= 0 or len(y) < 32:
        return y
    if f0 is not None:
        n, hop = 2048, 512
        spec, win, n_out, n_pad = _stft(y, n, hop)
        mag = np.abs(spec).sum(axis=2)
        db = 20.0 * np.log10(mag + 1e-9)
        f = np.fft.rfftfreq(n, 1.0 / sr)
        centre = (np.arange(len(mag)) * hop - n + n / 2) / sr
        pitch_arr = np.asarray(f0(centre) if callable(f0) else np.full(len(centre), float(f0)), dtype=float)
        cut = interharmonic_hash_cut(db, f, pitch_arr, sr, hop, a, lo=1500.0, hi=min(7500.0, sr * 0.45), max_db=2.5)
        cut *= 1.0 - 0.85 * transient_weight(mag)
        if np.any(cut > 0.02):
            y = _istft(spec * (10.0 ** (-cut[:, :, None] / 20.0)), win, n_out, n_pad, n, hop)

    if allow_additive and sr >= 12000:
        body, _ = split_band(y, sr, 140.0, min(2400.0, sr * 0.22))
        u = body.astype(np.float64)
        sq = (u ** 2).mean(axis=1)
        rms_win = max(1, min(len(sq), int(round(0.02 * sr))))
        kernel = np.ones(rms_win, dtype=np.float64) / float(rms_win)
        env = np.sqrt(np.maximum(0.0, np.convolve(sq, kernel, mode="same")))
        ref_env = float(np.percentile(env, 95)) + 1e-9
        env_gate = np.clip((env - ref_env * 0.01) / max(ref_env * 0.08, 1e-9), 0.0, 1.0)
        peak_u = float(np.percentile(np.abs(u), 99)) + 1e-9
        coeff = (0.14 if micro_space else 0.06) * float(a) * min(2.0, 0.28 / max(peak_u, 0.05))
        q_raw = (u * u * coeff).astype(np.float32)
        q_band, _ = split_band(q_raw, sr, 140.0, min(4800.0, sr * 0.45))
        y64 = y.astype(np.float64) + q_band.astype(np.float64) * env_gate[:, None]
        if micro_space:
            ir = _micro_booth_ir(sr)
            dry_gated = (y * env_gate[:, None].astype(np.float32))
            if dry_gated.shape[1] == 1:
                dry_gated = np.repeat(dry_gated, 2, axis=1)
            fft_n = 1 << int(np.ceil(np.log2(len(dry_gated) + len(ir))))
            wet = np.fft.irfft(
                np.fft.rfft(dry_gated.astype(np.float64), n=fft_n, axis=0)
                * np.fft.rfft(ir.astype(np.float64), n=fft_n, axis=0),
                n=fft_n,
                axis=0,
            )[:len(y)]
            wet_gain = 0.045 + 0.045 * float(a)
            # Attenuate wet tail steeply past active vocal gate so silent ends remain clean
            tail_gate = np.clip(env_gate * 1.4, 0.0, 1.0)[:, None]
            if y64.shape[1] == 1:
                wet = wet.mean(axis=1, keepdims=True)
            y64 += wet * (wet_gain * tail_gate)
        y = y64.astype(np.float32)

    y = hf_slew_soften(y, sr, float(a) * 0.45, cutoff_hz=8000.0)
    return y


STEPS = {"tonal": tonal, "denoise": denoise, "deshimmer": deshimmer}


def process(x: np.ndarray, sr: int, chain: list[dict], band: tuple[float, float] | None = None,
            focus: tuple[float, float] | None = None, f0=None, donor=None, report=None,
            is_stem: bool = False, allow_additive: bool = True, micro_space: bool = False) -> np.ndarray:
    """Run the cards that are on, in order. With a band, keep only the change inside it. `focus` is the
    marked span in seconds within x (클릭 works only there). `f0(times)`: the sung pitch (Hz, 0 unknown) at
    times in seconds within x, from melody.json, or None. `donor`: another repetition of x's moment, on x's
    clock and level (same shape), for attenuate with ref "repeat"; without it attenuate uses the stretches
    around the mark. `report`: a dict tonal fills with what it found (see tonal).
    The pitch card is not run here: it moves a note on a sample-locked stem, which render does (stretch_note)."""
    y = x.astype(np.float32)
    for c in check_chain(chain):
        if not c["on"] or c["amount"] <= 0:
            continue
        k, a = c["kind"], c["amount"]
        if k == "pitch":
            continue
        if k == "eq":
            y = eq(y, sr, a, band)
        elif k == "declick":
            y = declick(y, sr, a, focus)
        elif k == "deess":
            y = deess(y, sr, a, focus, f0=f0, is_stem=is_stem)
        elif k == "deshimmer":
            y = deshimmer(y, sr, a, lo=max(150.0, band[0] / 2) if band else 2000.0, f0=f0)
        elif k == "dyneq":
            y = dyneq(y, sr, a, band=band, f0=f0)
        elif k == "warmth":
            y = warmth(y, sr, a, f0=f0, allow_additive=allow_additive, micro_space=micro_space)
        elif k == "tonal":
            y = tonal(y, sr, a, band, focus, f0, report)
        elif k == "attenuate":
            if focus is None:
                continue
            y = attenuate(y, sr, a, focus, band, donor if c.get("ref") == "repeat" else None)
        elif (step := STEPS.get(k)) is not None:
            y = step(y, sr, a)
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


# -- 음정/박자 (pitch) ------------------------------------------------------------------------------------
def _stretch(x: np.ndarray, sr: int, semis: float, factor: float, keep_formant: bool = True,
             formant_base_hz: float = 0.0, info: dict | None = None) -> np.ndarray:
    """x (samples, channels) through Signalsmith Stretch C++ shim (with formant preservation) or python-stretch.
    Flush is sample-aligned so zero latency shifts occur."""
    from ._stretch_native import stretch

    return stretch(x, int(sr), float(semis), float(factor), keep_formant=keep_formant,
                   formant_base_hz=float(formant_base_hz), info=info)


def _render_span(x: np.ndarray, sr: int, p0: int, p1: int, anchor_out: int, anchor_in: int, factor: float,
                 semis: float, keep_formant: bool = True, formant_base_hz: float = 0.0,
                 info: dict | None = None) -> np.ndarray:
    """Output samples p0..p1 of x played at `factor` and transposed by `semis`, where output sample anchor_out
    plays input sample anchor_in. Rendered from the input it needs plus PITCH_CONTEXT on each side, then trimmed,
    so neither end is the stretcher's own start or end."""
    ctx = int(PITCH_CONTEXT * sr)
    i0 = anchor_in + (p0 - anchor_out) * factor
    i1 = anchor_in + (p1 - anchor_out) * factor
    a, b = max(0, int(np.floor(i0)) - ctx), min(len(x), int(np.ceil(i1)) + ctx)
    y = _stretch(x[a:b], sr, semis, factor, keep_formant=keep_formant, formant_base_hz=formant_base_hz, info=info)
    o = max(0, int(round((i0 - a) / factor)))
    seg = y[o:o + (p1 - p0)]
    if len(seg) < p1 - p0:                               # the song's end: what the stretcher had left
        seg = np.concatenate([seg, np.zeros((p1 - p0 - len(seg), x.shape[1]), np.float32)])
    return seg


def stretch_note(x: np.ndarray, sr: int, span: tuple[float, float], cents: float, shift_ms: float = 0.0,
                 keep_formant: bool = True, formant_base_hz: float = 0.0, info: dict | None = None) -> np.ndarray:
    """x (a stem, samples x channels) with the note at `span` (seconds into x) moved by `cents` and its start by
    `shift_ms` (later when positive); the note's end and everything outside stay where they were.

    The note is played at a rate that takes its start from span[0] + shift to span[1] (time factor 1 without a
    shift) and transposed; the stretch before it, checks.shift_guard long, is played faster or slower to make
    room, untransposed. The note crosses over from the stem PITCH_XFADE inside each of its edges (the stretch
    before it crosses over at its own start), so nothing outside [span[0] - guard, span[1]] changes."""
    from .checks import shift_guard

    x = np.asarray(x, dtype=np.float32)
    i_s, i_e = int(round(span[0] * sr)), int(round(span[1] * sr))
    i_s, i_e = max(0, i_s), min(len(x), i_e)
    n = i_e - i_s
    d = int(round(shift_ms / 1000 * sr))
    if n <= 0 or (abs(cents) < 1e-6 and d == 0):
        return x.copy()
    if abs(d) > n // 2:
        raise ProjectError(tr("음이 짧아 박자를 그만큼 옮길 수 없어요. 박자 이동을 줄여 주세요."))
    xf = max(1, int(min(PITCH_XFADE, n / sr / 4) * sr))
    ramp = (np.sin(np.linspace(0, np.pi / 2, xf)) ** 2).astype(np.float32)[:, None]
    y = x.copy()
    k0 = i_s + d                                          # where the note starts now
    if d:
        guard = int(round(shift_guard(shift_ms) * sr))
        if i_s - guard < 0 or guard + d < 2 * xf:
            raise ProjectError(tr("곡 처음에 너무 가까워 음의 시작을 옮길 수 없어요."))
        g = i_s - guard
        # g..i_s plays g..k0, and runs on xf into the note for the crossover there
        pre = _render_span(x, sr, g, k0 + xf, g, g, guard / (guard + d), 0.0, keep_formant=False)
        pre[:xf] = x[g:g + xf] * (1 - ramp) + pre[:xf] * ramp
        y[g:k0 + xf] = pre
    note = _render_span(x, sr, k0, i_e, k0, i_s, n / (n - d), cents / 100,
                        keep_formant=keep_formant and abs(cents) > 1e-6,
                        formant_base_hz=formant_base_hz, info=info)
    w = np.ones((len(note), 1), np.float32)
    w[:xf], w[-xf:] = ramp, ramp[::-1]
    y[k0:i_e] = y[k0:i_e] * (1 - w) + note * w
    return y


def _pitchable(data: dict, entry: dict) -> bool:
    """A stem that is sample-locked to the mix (mix = this stem + the others, to the sample), so a note moved on
    it can go back in by waveform: the part's own `pitch_ok` when stems.json says it, else a `fix_mode` of
    "sample_locked", else a local split (source provider "local-mlx" or "local-onnx", or `sample_locked`). Suno's
    stems are generative and out of phase with the mix: taking one out leaves the voice in, and the moved one
    doubles it."""
    from .stems import local_split

    if entry.get("pitch_ok") is not None:
        return bool(entry["pitch_ok"])
    if entry.get("fix_mode") == "sample_locked":
        return True
    src = data.get("source") or {}
    return local_split(src) or src.get("sample_locked") is True


def stem_pitchable(project: Project, part: str) -> bool:
    """Whether the project has `part` as a sample-locked stem a note may be moved on (see _pitchable)."""
    from .stems import read, stems_match_audio

    data = read(project) or {}
    if not data or not stems_match_audio(project, data):
        return False
    entry = next((p for p in data.get("parts", []) if p.get("part") == part and p.get("file")), None)
    return entry is not None and _pitchable(data, entry)


def _pitch_span(mark: dict, melody: dict | None) -> tuple[float, float]:
    """(start, end) in song seconds of the note the pitch card moves: the picked note itself (melody.json's note
    of `pitch_part` at `pitch` that overlaps the mark most), not the mark's 40 ms past it, which on a legato line
    is the next note's start; without melody.json a picked note's mark less its 10 ms before and 40 ms after;
    any other mark its own span (at least spectral.NOTE_SPAN)."""
    from .spectral import NOTE_SPAN, note_span

    s, e = max(0.0, float(mark["start"])), max(0.0, float(mark["end"]))
    pitch, part = mark.get("pitch"), mark.get("pitch_part")
    if pitch is not None and melody:
        best, most = None, 0.0
        for t in melody.get("tracks", []):
            if part and t.get("part") != part:
                continue
            for nt in t.get("notes", []):
                if int(nt.get("pitch", -1)) != int(pitch):
                    continue
                o = min(e, float(nt["e"])) - max(s, float(nt["s"]))
                if o > most:
                    best, most = (max(0.0, max(s, float(nt["s"]))), min(e, float(nt["e"]))), o
        if best is not None and best[1] > best[0]:
            return best
    if pitch is not None and e - s - 0.05 >= NOTE_SPAN:
        return max(0.0, s + 0.01), e - 0.04
    return (s, e) if e - s >= NOTE_SPAN else note_span(mark)


def rendered_mark_of(mark: dict, chain: list[dict]) -> dict:
    """What a card render was made from: the mark's span (to 0.1 ms), band, stem, 배음 제한 and the cards as
    asked (check_chain's form, before a donor's offset is filled in or a stem drops the cards it cannot run).
    Stored on the user's card fix (`rendered_mark`) so a mark moved or changed later is told apart from it
    (master.stale_chosen_marks), also after the app was closed."""
    return {"start": round(float(mark["start"]), 4), "end": round(float(mark["end"]), 4),
            "fmin": mark.get("fmin"), "fmax": mark.get("fmax"), "stem": mark.get("stem"),
            "harmonics": mark.get("harmonics"), "chain": [dict(c) for c in chain]}


def _opt_float_eq(a, b, tol: float = 1e-6) -> bool:
    if a is None and b is None:
        return True
    if a is None or b is None:
        return False
    return abs(float(a) - float(b)) <= tol


def _is_finite_number(value) -> bool:
    if not isinstance(value, (int, float)) or isinstance(value, bool):
        return False
    try:
        return math.isfinite(float(value))
    except OverflowError:
        return False


def _json_i64(value) -> int | None:
    return json_int(value, INT_MIN, INT_MAX)


def _validate_anchor_shape(anchor: object) -> bool:
    if anchor is None:
        return True
    if not isinstance(anchor, dict):
        return False
    return (
        _json_i64(anchor.get("line")) is not None
        and _json_i64(anchor.get("word")) is not None
        and isinstance(anchor.get("text"), str)
        and _is_finite_number(anchor.get("word_start"))
        and _is_finite_number(anchor.get("offset"))
        and isinstance(anchor.get("est"), bool)
    )


def validate_disk_mark_shape(obj: object) -> bool:
    """Validate a disk mark strictly against Rust's Mark/Anchor/ChainCard Deserialize contract."""
    if not isinstance(obj, dict):
        return False
    if not isinstance(obj.get("id"), str):
        return False
    if not (_is_finite_number(obj.get("start")) and _is_finite_number(obj.get("end"))):
        return False
    if not isinstance(obj.get("kind"), str) or obj["kind"] not in MARK_KINDS:
        return False
    if not isinstance(obj.get("amount"), str) or obj["amount"] not in AMOUNT:
        return False
    keep = obj.get("keep")
    if not isinstance(keep, list) or not all(isinstance(item, str) for item in keep):
        return False
    for req in ("note", "status", "created", "updated"):
        if not isinstance(obj.get(req), str):
            return False
    if not _validate_anchor_shape(obj.get("anchor")):
        return False
    for opt_str in ("requested", "source", "chosen_candidate_id", "harmonics", "stem", "pitch_part"):
        val = obj.get(opt_str)
        if val is not None and not isinstance(val, str):
            return False
    for opt_num in ("fmin", "fmax"):
        val = obj.get(opt_num)
        if val is not None and not _is_finite_number(val):
            return False
    pitch = obj.get("pitch")
    if pitch is not None and _json_i64(pitch) is None:
        return False
    chain = obj.get("chain")
    if chain is not None:
        if not isinstance(chain, list):
            return False
        for card in chain:
            if not isinstance(card, dict):
                return False
            if not isinstance(card.get("kind"), str):
                return False
            if not isinstance(card.get("on"), bool):
                return False
            if not _is_finite_number(card.get("amount")):
                return False
            ref = card.get("ref")
            if ref is not None and not isinstance(ref, str):
                return False
            offset = card.get("offset")
            if offset is not None and not _is_finite_number(offset):
                return False
    return True


def validate_marks_file_shape(data: object) -> bool:
    """Validate the whole marks.json document against Rust's MarksFile schema."""
    if not isinstance(data, dict):
        return False
    sv = _json_i64(data.get("schema_version"))
    if sv is None or sv > 1:
        return False
    marks = data.get("marks")
    if not isinstance(marks, list) or not all(validate_disk_mark_shape(m) for m in marks):
        return False
    taken = data.get("taken_ai_marks")
    if taken is not None and (
        not isinstance(taken, dict)
        or not all(isinstance(k, str) and isinstance(v, str) for k, v in taken.items())
    ):
        return False
    return True


def validate_expected_mark_shape(obj: object, *, require_disk_fields: bool = False) -> bool:
    """Validate mark fields strictly against Rust's Mark schema without default substitution."""
    if not isinstance(obj, dict):
        return False
    if not isinstance(obj.get("id"), str) or not obj["id"]:
        return False
    if not (_is_finite_number(obj.get("start")) and _is_finite_number(obj.get("end"))):
        return False
    if not isinstance(obj.get("kind"), str) or obj["kind"] not in MARK_KINDS:
        return False
    if not isinstance(obj.get("amount"), str) or obj["amount"] not in AMOUNT:
        return False
    keep = obj.get("keep")
    if not isinstance(keep, list) or not all(isinstance(item, str) for item in keep):
        return False
    if not isinstance(obj.get("created"), str):
        return False
    if require_disk_fields:
        for req in ("note", "status", "updated"):
            if not isinstance(obj.get(req), str):
                return False
        if not _validate_anchor_shape(obj.get("anchor")):
            return False
        for opt in ("requested", "source", "chosen_candidate_id"):
            val = obj.get(opt)
            if val is not None and not isinstance(val, str):
                return False
    for opt_num in ("fmin", "fmax"):
        val = obj.get(opt_num)
        if val is not None and not _is_finite_number(val):
            return False
    for opt_str in ("harmonics", "stem", "pitch_part"):
        val = obj.get(opt_str)
        if val is not None and not isinstance(val, str):
            return False
    pitch = obj.get("pitch")
    if pitch is not None and _json_i64(pitch) is None:
        return False
    chain = obj.get("chain")
    if chain is not None:
        if not isinstance(chain, list):
            return False
        seen: set[str] = set()
        for card in chain:
            if not isinstance(card, dict):
                return False
            kind = card.get("kind")
            if not isinstance(kind, str) or kind not in CARDS or kind in seen:
                return False
            seen.add(kind)
            if not isinstance(card.get("on"), bool):
                return False
            amount = card.get("amount")
            if not _is_finite_number(amount) or not (0.0 <= float(amount) <= 1.0):
                return False
            ref = card.get("ref")
            if ref is not None and (not isinstance(ref, str) or ref not in REFS):
                return False
            for opt_card_num in ("offset", "cents", "shift_ms"):
                cval = card.get(opt_card_num)
                if cval is not None and not _is_finite_number(cval):
                    return False
            formant = card.get("formant")
            if formant is not None and not isinstance(formant, bool):
                return False
        try:
            check_chain(chain)
        except ProjectError:
            return False
    return True


def _mark_matches_expected(mark: dict, expected: dict) -> bool:
    if not validate_expected_mark_shape(expected, require_disk_fields=False):
        return False
    if not validate_expected_mark_shape(mark, require_disk_fields=True):
        return False
    try:
        if mark["id"] != expected["id"]:
            return False
        if mark["created"] != expected["created"]:
            return False
        if mark["kind"] != expected["kind"]:
            return False
        if mark["amount"] != expected["amount"]:
            return False
        if sorted(set(mark["keep"])) != sorted(set(expected["keep"])):
            return False
        if abs(float(mark["start"]) - float(expected["start"])) > 1e-6:
            return False
        if abs(float(mark["end"]) - float(expected["end"])) > 1e-6:
            return False
        if not (_opt_float_eq(mark.get("fmin"), expected.get("fmin"))
                and _opt_float_eq(mark.get("fmax"), expected.get("fmax"))):
            return False
        if mark.get("harmonics") != expected.get("harmonics"):
            return False
        if mark.get("stem") != expected.get("stem"):
            return False
        if _json_i64(mark.get("pitch")) != _json_i64(expected.get("pitch")):
            return False
        if mark.get("pitch_part") != expected.get("pitch_part"):
            return False
        m_chain = mark.get("chain")
        e_chain = expected.get("chain")
        if (m_chain is None) != (e_chain is None):
            return False
        if m_chain is None:
            return check_chain(default_chain(mark)) == check_chain(default_chain(expected))
        if isinstance(m_chain, list) and isinstance(e_chain, list):
            return check_chain(m_chain) == check_chain(e_chain)
        return False
    except (TypeError, ValueError, KeyError, ProjectError):
        return False


def _validate_expected_mark(project: Project, mark_id: str, expected_mark: dict) -> dict:
    msg = tr("마커가 바뀌어 이펙트 수정본을 적용하지 않았어요.")
    if expected_mark.get("id") != mark_id:
        raise ProjectError(msg)
    try:
        data = read_json(project.root / "marks.json", None)
    except (json.JSONDecodeError, OSError, ValueError) as exc:
        raise ProjectError(msg) from exc
    if not validate_marks_file_shape(data):
        raise ProjectError(msg)
    matches = [m for m in data["marks"] if isinstance(m, dict) and m.get("id") == mark_id]
    if len(matches) != 1 or not _mark_matches_expected(matches[0], expected_mark):
        raise ProjectError(msg)
    return matches[0]


def render(project: Project, mark_id: str, chain: list[dict] | None = None, label: str | None = None,
           draft: bool = False, expected_mark: dict | None = None) -> dict:
    """Render a chain on a mark into a candidate. Without `chain`, the mark's own cards (or its defaults).

    The user's own card render replaces that mark's previous one (same fix number); an AI draft (`draft`) is a
    candidate of its own. The candidate carries `chain` so the app can open it as cards; the user's own also
    carries `rendered_mark` (rendered_mark_of), the mark it was made from.

    기준만큼 줄이기 with ref "repeat" compares the mark with another repetition (donors.py): the card's `offset`
    (re-aligned within +-40 ms), or the best donor when it has none. The candidate records it as `donor` and
    in its chain. A mark's `harmonics` ("partials" / "gaps") keeps only the change on the note's partials or
    between them (spectral.harmonic_mask), after every card but declick and tonal and the band, also on a stem
    fix (there, with declick on, nothing is masked: one STFT carries every stem card's gain). The candidate
    records the mark's setting either way: opening it as cards brings the same recipe back.
    On a stem only STEM_CARDS run; an AI draft with another card on is refused (the user's own cards for a
    stem mark show the others greyed out).

    음정/박자 (pitch), when it moves something, needs a stem mark on a sample-locked stem (a local split; Suno's
    stems are refused: the moved voice would sound over the one left in the mix) and no `harmonics` (the mask is
    the note's old partials and would take the move back); `shift_ms` is refused when the mark keeps its timing.
    The stem's cards run, the note is moved (stretch_note), and the stem goes back in by waveform: the mix plus
    (moved stem - stem), which is the rest of the song plus the moved stem (no guided gains, which only cut and
    would carve the old note out instead of moving it). The candidate carries `intended` [{start, end, cents,
    shift_ms}] (the move made, strength applied), so the melody check, now and on every recheck, measures the
    note there instead of calling it moved. A pitch card that is off or moves nothing is no error anywhere."""
    if expected_mark is not None:
        with file_lock(project.root / ".app-write.lock"):
            mark = _validate_expected_mark(project, mark_id, expected_mark)
        guard = lambda: _validate_expected_mark(project, mark_id, expected_mark)
        lock_app_write = True
    else:
        mark = find_mark(project, mark_id)
        mark_id = mark["id"]                     # an AI mark the app took as a duplicate: render on that mark
        guard = None
        lock_app_write = False
    chain = check_chain(chain if chain is not None else (default_chain(mark) if mark.get("chain") is None else mark["chain"]))
    # the mark as it was rendered (the 완성본 refuses a chosen card fix whose mark moved or changed since)
    rendered_mark = rendered_mark_of(mark, chain)
    pitch = next((c for c in chain if c["kind"] == "pitch"), None)
    shifting = pitch_active(pitch)
    if not any(_active(c) for c in chain):
        if draft:
            raise ProjectError(tr("켜진 이펙트가 없어요."))
        # the user turned every card off: their card sound goes away
        remove_candidate(project, f"cards-{mark_id}", guard=guard, lock_app_write=lock_app_write)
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
    intended = None
    if shifting:
        if mode in ("partials", "gaps"):
            raise ProjectError(tr("음정/박자 교정은 배음만/배음 사이 고치기와 함께 쓸 수 없어요. 마커의 배음 설정을 끄거나 음정/박자 카드를 꺼 주세요."))
        if not part:
            raise ProjectError(tr("음정/박자 교정은 로컬로 나눈 스템(예: 보컬)에서만 쓸 수 있어요."))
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
        from .stems import STEM_CARDS, card_band, check_spot, guided, others_of, read as read_stems, stems_match_audio
        stems_data = read_stems(project)
        if not stems_data:
            raise ProjectError(tr("이 프로젝트에는 스템이 없어요."))
        if not stems_match_audio(project, stems_data):
            raise ProjectError(tr("원곡 오디오가 바뀌어 이전 스템으로 수정할 수 없어요. 스템을 다시 나누거나 가져와 주세요."))
        entry = next((p for p in stems_data.get("parts", []) if p.get("part") == part and p.get("file")), None)
        if entry is None:
            have = ", ".join(p["part"] for p in stems_data.get("parts", []) if p.get("file"))
            raise ProjectError(tr("스템이 없어요: {part} (있는 것: {have})", part=part, have=have))
        locked = _pitchable(stems_data, entry)
        if shifting and not locked:
            raise ProjectError(tr("Suno 스템은 원곡과 위상이 달라 음정을 옮기면 목소리가 겹쳐 들려요. 로컬 스템 분리 후 사용해 주세요."))
        if shifting and abs(pitch["shift_ms"]) > 0.01 and "timing" in (mark.get("keep") or []):
            raise ProjectError(tr("이 마커는 박자 지키기 설정이 켜져 있어요. 박자 이동(shift_ms)을 0으로 두거나 박자 지키기를 꺼 주세요."))
        if not entry.get("fix") and not (shifting and locked):
            raise ProjectError(tr("{name} 스템은 원곡과 잘 맞지 않아 듣기 전용이에요. 곡 전체에서 수정해 주세요.", name=stems.PARTS.get(part, entry.get("name", part))))
        stem = _fit_len(decode(project.root / entry["file"], sr, ch), len(audio))
        # the pitch card is handled here, not by process (stems.STEM_CARDS may or may not list it)
        on_stem = [c for c in chain if c["kind"] in STEM_CARDS and c["kind"] != "pitch"]
        off_stem = [NAMES[c["kind"]] for c in chain
                    if c["kind"] not in STEM_CARDS and c["kind"] != "pitch" and c["on"] and c["amount"] > 0]
        if draft and off_stem:
            raise ProjectError(tr("스템에서는 클릭 제거, 디에서, 쇳소리 제거, 동적 정리, 목소리 온기만 쓸 수 있어요. 다른 이펙트({names})는 끄거나 곡 전체에서 고쳐 주세요.",
                                  names=", ".join(off_stem)))
        cards_on = any(c["on"] and c["amount"] > 0 for c in on_stem)
        if not cards_on and not shifting:
            raise ProjectError(tr("스템에서는 클릭 제거, 디에서, 쇳소리 제거, 동적 정리, 목소리 온기만 쓸 수 있어요. 그중 하나를 켜 주세요."))
        xs = stem[ca:cb]
        focus = (s - ca / sr, e - ca / sr)
        additive_stem = locked and any(c["kind"] == "warmth" and c["on"] and c["amount"] > 0 for c in on_stem)
        # the sung pitch protects the vocal's partials from the 쉬머 card (another part's partials are not its)
        ys = process(xs, sr, on_stem, band, focus, f0 if part == "vocals" else None,
                     is_stem=True, allow_additive=locked, micro_space=(locked and part == "vocals")) if cards_on else xs
        if shifting:
            n_s, n_e = _pitch_span(mark, melody)
            s0 = max(ca, int(round(n_s * sr)))
            s1 = min(cb, int(round(n_e * sr)))
            if s1 <= s0:
                raise ProjectError(tr("선택한 음이 곡 범위를 벗어나 음정을 옮길 수 없어요."))
            i0, i1 = s0 - ca, s1 - ca
            lead = float(np.sum(xs[i0:i1].astype(np.float64) ** 2))
            whole = float(np.sum(audio[s0:s1].astype(np.float64) ** 2))
            if lead <= whole * 10 ** (PITCH_SILENT_DB / 10):
                raise ProjectError(tr("이 음 자리에는 {name} 스템 소리가 거의 없어 음정을 옮길 수 없어요.", name=stems.PARTS.get(part, entry.get("name", part))))
            cents, shift_ms = pitch["cents"] * pitch["amount"], pitch["shift_ms"] * pitch["amount"]
            keep_fmt = bool(pitch.get("formant", True))
            base_hz = 0.0
            if keep_fmt and f0 is not None and part == "vocals":
                vals = np.asarray(f0(np.linspace(i0 / sr, i1 / sr, 17)), dtype=float)
                voiced = vals[vals > 40.0]
                if len(voiced):
                    base_hz = float(np.median(voiced))
            stretch_info: dict = {}
            ys = stretch_note(ys, sr, (i0 / sr, i1 / sr), cents, shift_ms, keep_formant=keep_fmt,
                              formant_base_hz=base_hz, info=stretch_info)
            # sample-locked: the mix is this stem plus the rest, so the rest plus the moved stem is the mix plus
            # (moved - stem); the split's residual stays in
            y = (audio[ca:cb] + (ys - xs))[a - ca:b - ca]
            spot = {"mag_r": None, "overlap": None, "ok": True, "warn": False, "why": None, "why_key": None,
                    "pitch_ok": True,
                    **({"formant": "unavailable"} if keep_fmt and stretch_info.get("formant") == "unavailable" else {})}
            intended = [{"start": round(s0 / sr, 3), "end": round(s1 / sr, 3), "cents": round(cents, 2),
                         "shift_ms": round(shift_ms, 2)}]
        elif additive_stem:
            clicks = any(c["kind"] == "declick" and c["on"] and c["amount"] > 0 for c in on_stem)
            y = (audio[ca:cb] + (ys - xs))[a - ca:b - ca]
            if mode in ("partials", "gaps") and not clicks:
                y = _keep_harmonics(x, y, sr, mode, melody, mark, a / sr, band)
            spot = {"mag_r": None, "overlap": None, "ok": True, "warn": False, "why": None, "why_key": None,
                    "pitch_ok": True}
        else:
            rest = others_of(project, part, sr, ch, len(audio))
            spot = check_spot(audio[ca:cb], xs, ys, sr, card_band(on_stem, band, sr), focus)
            if not spot["ok"]:
                raise ProjectError(tr(spot["why"]))
            clicks = any(c["kind"] == "declick" and c["on"] and c["amount"] > 0 for c in on_stem)
            y = guided(audio[ca:cb], xs, ys, sr, None if rest is None else rest[ca:cb], n=512 if clicks else 1024)
            y = y[a - ca:b - ca]
            if mode in ("partials", "gaps") and not clicks:
                y = _keep_harmonics(x, y, sr, mode, melody, mark, a / sr, band)
        fit = {"part": part, "name": stems.PARTS.get(part, entry.get("name", part)), **spot}
        chain = on_stem + ([pitch] if pitch is not None else [])   # the pitch card kept as set (opening keeps it)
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
    stem_prov = None
    if fit is not None:
        stem_prov = stems.provenance_snapshot(project, part=fit["part"])
        if gen := stem_prov.get("generation"):
            fit["generation"] = gen
    f = project.root / "work" / f"cards-{mark_id}-{uuid.uuid4().hex[:8]}.wav"   # parallel renders never share it
    encode(y, f, sr, float32=True)
    cid = None if draft else f"cards-{mark_id}"
    old = None if draft else next((c for c in project.candidates if c["id"] == cid), None)
    try:
        item = add_candidate(project, f, label or ("AI 초안" if draft else "카드로 고친 소리"), mark_id,
                             note=(f"{fit['name']}에만: " if fit else "") + describe(chain), offset=a / sr,
                             align=False,
                             extra={"chain": chain, "cards": not draft, **({"stem": fit} if fit else {}),
                                    **({} if draft else {"rendered_mark": rendered_mark}),
                                    **({"stem_provenance": stem_prov} if stem_prov else {}),
                                    **({"donor": donor_info} if donor_info else {}),
                                    **({"tones": tones} if tones else {}),
                                    **({"harmonics": mode} if mode in ("partials", "gaps") else {})},
                             replace=old["id"] if old else None, candidate_id=cid, intended=intended,
                             guard=guard, lock_app_write=lock_app_write)
    finally:
        f.unlink(missing_ok=True)
    return item
