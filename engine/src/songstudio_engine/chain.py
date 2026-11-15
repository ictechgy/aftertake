"""처리 카드: a fixed chain of simple fixes the user turns on and off and sets with one 세기 slider each.

Order (each card sees what the cards before it left):
    declick  클릭       what jumps above the sound on both sides, pulled down bin by bin, at the marked spot
    tonal    고정음     narrow notches at steady tones that stand above their neighbours (hum, whine)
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

from .bands import check_band, mark_band, split_band
from .candidates import add_candidate, measure_lag, remove_candidate
from .messages import t as tr
from .project import Project, ProjectError, decode, encode, ffmpeg

CARDS = ("declick", "tonal", "denoise", "deess", "deshimmer", "eq")
NAMES = {"declick": "클릭", "tonal": "고정음", "denoise": "광대역 잡음", "deess": "치찰음", "deshimmer": "쉬머/공진",
         "eq": "EQ"}
PAD = 0.75        # seconds of the result on each side of the mark
CONTEXT = 2.0     # seconds processed on each side, then trimmed to PAD (afftdn and others settle in)
AMOUNT = {"soft": 0.3, "normal": 0.5, "hard": 0.8}
# Where each card starts relative to the mark's 고칠 세기: the broad ones start gentler (they touch more).
START = {"declick": 1.0, "tonal": 0.5, "denoise": 0.6, "deess": 1.0, "deshimmer": 0.6, "eq": 0.6}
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
            raise ProjectError(f"모르는 카드입니다: {k} ({', '.join(CARDS)} 중 하나)")
        if k in seen:
            raise ProjectError(f"같은 카드가 두 번 있습니다: {k}")
        seen.add(k)
        a = float(c.get("amount", 0.5))
        if not 0.0 <= a <= 1.0:
            raise ProjectError(f"{NAMES[k]} 세기는 0~1입니다: {a}")
        out.append({"kind": k, "on": bool(c.get("on", True)), "amount": round(a, 3)})
    return sorted(out, key=lambda c: CARDS.index(c["kind"]))


def describe(chain: list[dict]) -> str:
    """"클릭 50 · 광대역 잡음 30": the cards that are on, for a label or note."""
    on = [c for c in chain if c["on"]]
    return " · ".join(f"{NAMES[c['kind']]} {round(c['amount'] * 100)}" for c in on) or "모두 끔"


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


def tonal(x, sr, a, band=None):
    """Notch steady tones: frequencies whose level stays above their neighbours in nearly every frame and
    whose long-term level stands 10 dB above them (a hum or whine does; a sung note moves or stops). At most
    3 notches, at most 12 dB deep, and never 80-1000 Hz (where the voice sings) unless the mark's band says so."""
    n, hop = 8192, 2048
    spec, win, n_out, n_pad = _stft(x, n, hop)
    mag = np.abs(spec).sum(axis=2)
    db = 20 * np.log10(mag + 1e-9)
    f = np.fft.rfftfreq(n, 1 / sr)
    width = max(5, int(round(f[1] and 60 / f[1])) | 1)               # ~60 Hz neighbourhood
    excess = db - _smooth_freq(db, width)
    steady = (excess > 6).mean(axis=0) >= 0.9
    strong = excess.mean(axis=0) > 10
    allowed = (f > 40) & ((f < 80) | (f > 1000))
    if band:
        allowed = (f >= band[0]) & (f <= band[1])
    peaks = steady & strong & allowed
    if not peaks.any() or len(spec) < 4:
        return x.copy()
    best = np.flatnonzero(peaks)[np.argsort(-excess.mean(axis=0)[peaks])][:3]
    depth = 12 * a                                                   # dB
    g = np.ones(len(f))
    for i in best:
        g[max(0, i - 1):i + 2] = np.minimum(g[max(0, i - 1):i + 2], 10 ** (-depth / 20))
    return _istft(spec * g[None, :, None], win, n_out, n_pad, n, hop)


def eq(x, sr, a, band=None):
    cut = 12.0 * a                                                    # dB
    g = 10 ** (-cut / 20)
    lo, hi = band if band else (6000.0, sr / 2)
    part, _ = split_band(x, sr, lo, hi)
    return (x + (g - 1) * part).astype(np.float32)


STEPS = {"tonal": tonal, "denoise": denoise, "deshimmer": deshimmer}


def process(x: np.ndarray, sr: int, chain: list[dict], band: tuple[float, float] | None = None,
            focus: tuple[float, float] | None = None) -> np.ndarray:
    """Run the cards that are on, in order. With a band, keep only the change inside it. `focus` is the
    marked span in seconds within x (클릭 works only there)."""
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
            y = tonal(y, sr, a, band)
        else:
            y = STEPS[k](y, sr, a)
    if band:
        delta, _ = split_band(y - x, sr, *band)
        y = (x + delta).astype(np.float32)
    return y


def _fit_len(x: np.ndarray, n: int) -> np.ndarray:
    if len(x) >= n:
        return x[:n]
    return np.concatenate([x, np.zeros((n - len(x), x.shape[1]), np.float32)])


def render(project: Project, mark_id: str, chain: list[dict] | None = None, label: str | None = None,
           draft: bool = False) -> dict:
    """Render a chain on a mark into a candidate. Without `chain`, the mark's own cards (or its defaults).

    The user's own card render replaces that mark's previous one (same slot); an AI draft (`draft`) is a
    candidate of its own. The candidate carries `chain` so the app can open it as cards."""
    mark = next((m for m in project.marks if m.get("id") == mark_id), None)
    if mark is None:
        raise ProjectError(tr("마커가 없어요: {id}", id=mark_id))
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
        if not any(c["on"] and c["amount"] > 0 for c in on_stem):
            raise ProjectError(tr("스템에서는 클릭 제거, 디에서, 쇳소리 제거만 쓸 수 있어요. 그중 하나를 켜 주세요."))
        xs = stem[ca:cb]
        focus = (s - ca / sr, e - ca / sr)
        ys = process(xs, sr, on_stem, band, focus)
        spot = check_spot(audio[ca:cb], xs, ys, sr, card_band(on_stem, band, sr), focus)
        if not spot["ok"]:
            raise ProjectError(tr(spot["why"]))
        clicks = any(c["kind"] == "declick" and c["on"] for c in on_stem)
        y = guided(audio[ca:cb], xs, ys, sr, None if rest is None else rest[ca:cb], n=512 if clicks else 1024)
        y = y[a - ca:b - ca]
        fit = {"part": part, "name": entry["name"], **spot}
        chain = on_stem
    else:
        y = process(audio[ca:cb], sr, chain, band, (s - ca / sr, e - ca / sr))[a - ca:b - ca]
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
                             extra={"chain": chain, "cards": not draft, **({"stem": fit} if fit else {})},
                             replace=old["id"] if old else None, candidate_id=cid)
    finally:
        f.unlink(missing_ok=True)
    return item
