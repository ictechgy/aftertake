"""비슷한 곳 찾기: from one marked defect, find places in the song that sound like it.

A defect is a sound that stands out from the music right around it, so the search does not compare raw
spectra (that would find every hi-hat). Each frame's band levels (dB) are compared with the music just
before and just after it, and only what rises above both counts. A drum hit rises above what came before
but not above its own tail; a click or a 「칙」 rises above both sides. The marked spot's pattern of
"what stands out" is then slid over the whole song (cosine similarity), and the best non-overlapping
matches become suggestions.

Calibrated on 「네가 불행했음 좋겠어」 with 12 synthetic defects injected at random spots, each 10 dB below the
music around it, the source point placed up to 30 ms off: in the 12 suggestions, about 2/3 of the other 11 were
found for 「칙」-like noise bursts (40 ms, 3-10 kHz) and metallic shimmer (120 ms); 3 ms clicks only when the
marked one stood out (a weak click next to a drum hit picks the drum). What it misses is mostly under loud
drums or within ~100 ms after a loud hit, whose tail is louder than the defect. The rest of the list is other sounds that stand out the same way (sibilants, cymbals), which the user
dismisses. Scores rank (true matches ~0.65-0.95, others ~0.45-0.8); they are not a probability.
The app shows which sound was used (`template`) so a wrong pick is easy to see.
"""
from __future__ import annotations

import numpy as np

from .messages import t as tr
from .project import Project, ProjectError, decode, now_iso, read_json, write_json, SCHEMA_VERSION

ALGORITHM = "stand-out-v1"
BANDS = 40
LO_HZ, HI_HZ = 150.0, 20000.0
MARGIN = 3.0          # dB a band must rise above both sides before it counts
NEAR = 0.05           # seconds around a point mark searched for the sound the user meant
MAX_LEN = 1.0         # seconds; longer marks (a stretch of hiss) are not searched yet
MIN_LEVEL = 0.33      # a match must stand out at least this much (relative to the source)
FLOOR = 0.55          # cosine similarity below this is not suggested (keeps ~90% of true matches)
LIMIT = 12
MAX_STORED = 40       # suggestions kept per search, counting places already marked
EXCLUDE_PAD = 0.05    # seconds: a match this close to an existing mark is that mark
SAME_PLACE = 0.03     # seconds: a match this close to one from the last search is the same suggestion


def _grid(sr: int) -> tuple[int, int]:
    hop = max(1, sr // 200)                        # 5 ms
    nfft = 1 << int(round(np.log2(sr * 0.0107)))  # ~10 ms window (512 at 48 kHz)
    return nfft, hop


def band_edges(sr: int) -> np.ndarray:
    return np.geomspace(LO_HZ, min(HI_HZ, sr / 2 * 0.98), BANDS + 1)


def band_db(audio: np.ndarray, sr: int) -> np.ndarray:
    """(frames, BANDS) band power in dB, channel powers added (a sound only in one side still counts)."""
    nfft, hop = _grid(sr)
    x = audio.reshape(len(audio), -1).astype(np.float32)
    if len(x) < nfft:
        x = np.pad(x, ((0, nfft - len(x)), (0, 0)))
    n = 1 + (len(x) - nfft) // hop
    f = np.fft.rfftfreq(nfft, 1 / sr)
    edges = band_edges(sr)
    bi = np.digitize(f, edges) - 1
    onehot = np.zeros((len(f), BANDS), np.float32)
    ok = (bi >= 0) & (bi < BANDS)
    onehot[np.flatnonzero(ok), bi[ok]] = 1
    win = np.hanning(nfft).astype(np.float32)
    out = np.empty((n, BANDS), np.float32)
    for a in range(0, n, 4096):
        b = min(n, a + 4096)
        idx = np.arange(nfft)[None, :] + hop * np.arange(a, b)[:, None]
        pw = sum(np.abs(np.fft.rfft(x[idx, c] * win, axis=1)) ** 2 for c in range(x.shape[1]))
        out[a:b] = pw @ onehot
    return 10 * np.log10(out + 1e-10)


def _side_mean(d: np.ndarray, a: int, b: int) -> np.ndarray:
    """Mean of d over frames [t+a, t+b) for every t, edges padded."""
    pad = max(abs(a), abs(b)) + 1
    p = np.pad(d, ((pad, pad), (0, 0)), mode="edge").astype(np.float64)
    cs = np.concatenate([np.zeros((1, d.shape[1])), np.cumsum(p, axis=0)])
    t = np.arange(len(d)) + pad
    return (cs[t + b] - cs[t + a]) / (b - a)


def _running_median(d: np.ndarray, fps: float, half: float = 0.5, step: int = 8) -> np.ndarray:
    from numpy.lib.stride_tricks import sliding_window_view

    dec = d[::step]
    h = max(1, int(round(half * fps / step)))
    w = sliding_window_view(np.pad(dec, ((h, h), (0, 0)), mode="edge"), 2 * h + 1, axis=0)
    med = np.median(w, axis=2)
    t = np.arange(len(d)) / step
    return np.stack([np.interp(t, np.arange(len(med)), med[:, k]) for k in range(d.shape[1])], axis=1)


def stand_out(d: np.ndarray, length: int, fps: float) -> np.ndarray:
    """How much each band rises above the music on both sides, for a sound `length` frames long."""
    gap = max(4, round(0.75 * length))
    width = max(12, length)
    r = d - np.maximum(_side_mean(d, -gap - width, -gap), _side_mean(d, gap + 1, gap + 1 + width))
    if length >= 16:                    # 80 ms or more: also above the ±0.5 s median (helps shimmer)
        r = np.minimum(r, d - _running_median(d, fps))
    return np.maximum(r - MARGIN, 0).astype(np.float32)


def _cosine(c: np.ndarray, t: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """Cosine similarity of t against every window of c, and each window's level relative to t."""
    L, n = len(t), len(c)
    m = n - L + 1
    nfft = 1 << int(np.ceil(np.log2(n + L)))
    num = np.zeros(m)
    for k in np.flatnonzero(t.any(axis=0)):
        num += np.fft.irfft(np.fft.rfft(c[:, k], nfft) * np.conj(np.fft.rfft(t[:, k], nfft)), nfft)[:m]
    cs = np.concatenate([[0.0], np.cumsum((c.astype(np.float64) ** 2).sum(axis=1))])
    w = np.sqrt(np.maximum(cs[L:L + m] - cs[:m], 0))
    tn = float(np.linalg.norm(t))
    return num / (w * tn + 1e-9), w / (tn + 1e-12)


def search(audio: np.ndarray, sr: int, start: float, end: float, exclude: list[tuple[float, float]] = (),
           limit: int = LIMIT, floor: float = FLOOR, band: tuple[float, float] | None = None) -> dict:
    """Find places like [start, end] (start == end: a point at a short sound).

    Returns {"template": [s, e], "suggestions": [{"start", "end", "score"}]} with times on the same footing
    as the mark: a point mark gives points, shifted by the same amount the match is shifted."""
    nfft, hop = _grid(sr)
    fps = sr / hop
    dur = len(audio) / sr
    if end - start > MAX_LEN:
        raise ProjectError(tr("{max}초보다 긴 마커는 비슷한 곳 찾기를 할 수 없어요. 더 짧게 지정해 주세요", max=f"{MAX_LEN:g}"))
    d = band_db(audio, sr)
    keep = np.ones(BANDS, bool)
    if band is not None:
        # a mark with a frequency band: look only at what stands out inside it (at least the two nearest bands)
        edges = band_edges(sr)
        centres = np.sqrt(edges[:-1] * edges[1:])
        keep = (centres >= band[0]) & (centres <= band[1])
        if keep.sum() < 2:
            keep[np.argsort(np.abs(np.log(centres / np.sqrt(band[0] * band[1]))))[:2]] = True
    frame = lambda t: int(round((t - nfft / 2 / sr) * fps))    # frame whose centre is at t
    if end - start < 1e-6:
        c0 = stand_out(d, 1, fps)
        c0[:, ~keep] = 0
        e = np.convolve(c0.sum(axis=1), np.ones(3), "same")
        lo, hi = max(0, frame(start - NEAR)), min(len(d), frame(start + NEAR) + 1)
        if hi <= lo or e[lo:hi].max() <= 0:
            raise ProjectError(tr("마커 구간에서 두드러진 소리를 찾지 못했어요. 소리가 나는 위치로 마커를 옮겨 주세요"))
        # The user's point is near the sound, not exactly on it, and the music has its own sounds that stand
        # out nearby: weigh by distance (25 ms) so the closest strong one wins over a louder one further off.
        near = np.exp(-0.5 * ((np.arange(lo, hi) - frame(start)) / (0.025 * fps)) ** 2)
        pk = lo + int(np.argmax(e[lo:hi] * near))
        a = b = pk
        thr = 0.5 * e[pk]
        # Grow back at most 30 ms (further back merged a click with the note before it), forward up to 200 ms.
        a = pk
        while a > max(0, pk - 6) and e[a - 1] >= thr:
            a -= 1
        while b < min(len(d) - 1, pk + 40) and e[b + 1] >= thr:
            b += 1
        b += 1
    else:
        a, b = max(0, frame(start)), min(len(d), frame(end) + 1)
    length = b - a
    c = stand_out(d, length, fps)
    c[:, ~keep] = 0
    a0, b0 = max(0, a - 2), min(len(d), b + 2)
    t = c[a0:b0]
    if not t.any():
        raise ProjectError(tr("마커 구간에서 두드러진 소리를 찾지 못했어요. 소리가 나는 위치로 마커를 옮겨 주세요"))
    score, level = _cosine(c, t)
    score[level < MIN_LEVEL] = 0
    L = len(t)
    order = np.argsort(-score)
    taken = np.zeros(len(score), bool)
    taken[max(0, a0 - L):a0 + L] = True               # the source itself
    out = []
    for i in order:
        s = float(score[i])
        if s < floor or len(out) >= limit:
            break
        if taken[i]:
            continue
        taken[max(0, i - L):i + L] = True
        shift = (i - a0) / fps
        ms, me = start + shift, end + shift
        if ms < 0 or me > dur:
            continue
        if any(ms < xe + EXCLUDE_PAD and me > xs - EXCLUDE_PAD for xs, xe in exclude):
            continue
        out.append({"start": round(float(ms), 3), "end": round(float(me), 3), "score": round(s, 3)})
    centre = lambda f: f / fps + nfft / 2 / sr
    return {"template": [round(float(centre(a)), 3), round(float(centre(b - 1)), 3)], "suggestions": out}


def assign_ids(mark_id: str, before: list[dict], found: list[dict]) -> list[dict]:
    """Give each found place an id. The same place found again keeps its id, so what the user dismissed stays
    dismissed: each old id goes once, to the nearest new place within SAME_PLACE. A new id never repeats one."""
    used: set[str] = set()
    old_ids = {o["id"] for o in before}
    out = []
    for s in found:
        near = [o for o in before if o["id"] not in used and abs(o["start"] - s["start"]) <= SAME_PLACE]
        if near:
            sid = min(near, key=lambda o: abs(o["start"] - s["start"]))["id"]
        else:
            base = f"{mark_id}@{round(s['start'] * 1000)}"
            sid, k = base, 1
            while sid in used or sid in old_ids:
                sid, k = f"{base}-{k}", k + 1
        used.add(sid)
        out.append({"id": sid, **s})
    return out


def find_similar(project: Project, mark_id: str, limit: int = LIMIT) -> dict:
    """Search for places like the mark and store them in suggestions.json (replacing that mark's last search)."""
    mark = next((m for m in project.marks if m.get("id") == mark_id), None)
    if mark is None:
        raise ProjectError(tr("마커가 없어요: {id}", id=mark_id))
    meta = project.meta
    sr = int(meta["sample_rate"])
    audio = decode(project.audio_path, sr, int(meta.get("channels", 2)))
    others = [(float(m["start"]), float(m["end"])) for m in project.marks if m.get("id") != mark_id]
    # Places already marked are kept in the file (the app hides them while the mark is there, and shows them
    # again if it is deleted), so search past them: the user still gets `limit` new places.
    from .bands import mark_band

    res = search(audio, sr, float(mark["start"]), float(mark["end"]), (), min(MAX_STORED, limit + len(others)),
                 band=mark_band(mark))
    entry = {
        "mark_id": mark_id,
        "mark": [mark["start"], mark["end"]],
        "algorithm": ALGORITHM,
        "band": mark_band(mark) and list(mark_band(mark)),
        "at": now_iso(),
        "template": res["template"],
        "suggestions": [],
    }
    with project.lock():
        path = project.root / "suggestions.json"
        data = read_json(path, {}) or {}
        old = next((x for x in data.get("searches", []) if x.get("mark_id") == mark_id), None)
        before = old.get("suggestions", []) if old else []
        entry["suggestions"] = assign_ids(mark_id, before, res["suggestions"])
        searches = [x for x in data.get("searches", []) if x.get("mark_id") != mark_id]
        searches.append(entry)
        write_json(path, {"schema_version": SCHEMA_VERSION, "searches": searches})
    # What the user will see: not on a mark already, best first.
    shown = [s for s in entry["suggestions"]
             if not any(s["start"] < e + EXCLUDE_PAD and s["end"] > b - EXCLUDE_PAD for b, e in others)][:limit]
    return {**entry, "suggestions": shown}
