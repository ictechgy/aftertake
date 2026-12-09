"""다른 반복: the same lyric moment in another repetition of the song (the chorus sung again), used as the
reference for "기준만큼 줄이기" (attenuate with ref "repeat"): what the marked spot has and that moment does not is
what gets turned down.

Suno renders each repetition anew, so the two are never the same waveform (2026-11-21: correlation 0.12-0.29
between two choruses' lines in 150-4000 Hz). A donor is therefore found and aligned on band envelopes, and
only compared as a level reference, never copied in.

1. The marked line: the lyric line that overlaps the mark most (a point: the line it falls in, or the nearest
   within 0.3 s). Donor lines: other lines with the same text key (lyrics.match_units; ad-libs in brackets and
   punctuation don't count). Close but different lines are not donors.
2. A first guess from the word timings: the same word, the same relative place in it (when both lines have the
   same words), else the same relative place in the sung span.
3. Alignment: the 40-band envelopes (similar.band_db, 5 ms) of CONTEXT seconds on each side of the mark,
   leaving out the mark itself, are correlated with the donor's within +-LAG (+-LAG_EST when a word time was
   estimated). Bands are centred over time and scaled by one overall RMS, so loud and quiet bands keep their
   weight and an empty band adds nothing. `score` is that correlation (refined between frames); it ranks, it
   is not a probability. The sides before and after the mark are also aligned alone: when they disagree by
   more than TIMING the two renditions are timed differently around the mark, and one offset can't line both
   up (`timing`).
4. Checks: `key` when the donor's pitch classes (200-2000 Hz) look like another key (a last chorus moved up);
   `level` when the context differs by more than LEVEL_DB (another arrangement); `same` when the mark does not
   stand SAME_DB more above the donor at the mark than it does on the rest of the line (90th percentile over
   the mark's frames, less the line's median: with a band, of the band's bands; without one, of each frame's
   most-standing band in 1-16 kHz, as a narrow defect lifts one band of many): the donor may hold the same
   sound. Flagged donors are listed last and never picked
   automatically (only an AI's draft picks one by itself; the app pre-selects the first and the user listens).

donors.json (engine-owned) keeps the last search per mark: {schema_version, searches: [{mark_id, mark: [s, e],
band, lyrics_offset, at, algorithm, donors: [{id, line, section, text, start, end, offset, score, clean_db,
context_db, flags}]}]}. `offset` (donor time minus mark time) already includes the alignment. The user's pick lives in the mark's attenuate card ({"ref": "repeat", "offset": ...}) in
marks.json, which only the app writes.
"""
from __future__ import annotations

import numpy as np

from .lyrics import match_units
from .messages import t as tr
from .project import Project, ProjectError, SCHEMA_VERSION, decode, now_iso, read_json, write_json

ALGORITHM = "lyrics-env-v1"
LIMIT = 3
CONTEXT = 1.5      # s on each side of the mark compared to align a donor
GUARD = 0.05       # s around the mark left out of that comparison (the defect itself)
LAG = 0.12         # s searched around the word-timing guess
LAG_EST = 0.25     # ... when one of the words' times was estimated (est)
REFINE = 0.04      # s searched again at render time (the mark may have been nudged)
KEY_SIM = 0.75     # pitch-class cosine below this: probably another key or arrangement
LEVEL_DB = 6.0     # context louder or quieter than this: another arrangement
SAME_DB = 1.0      # a donor not at least this much quieter at the mark may hold the same sound
MIN_SCORE = 0.5    # an automatic pick needs at least this alignment score (same lines measured 0.71-0.74)
TIMING = 0.03      # s the two sides' own alignments may disagree before the donor is flagged `timing`
NEAR_LINE = 0.3    # s: a point mark between lines belongs to the nearest one within this
MIN_OFFSET = 0.5   # s: a donor this close would sit in the mark's own surroundings (chain.check_chain agrees)


def _key(text: str) -> str:
    return "".join(match_units(text))


def _span(line: dict, off: float) -> tuple[float, float]:
    w = line.get("words") or []
    if w:
        return float(w[0]["s"]) + off, float(w[-1]["e"]) + off
    return float(line.get("start", 0)) + off, float(line.get("end", 0)) + off


def marked_line(lines: list[dict], s: float, e: float, off: float) -> int | None:
    """Index of the line the mark belongs to (most overlap; a point: the line it falls in or the nearest)."""
    best, best_ov = None, 0.0
    for i, ln in enumerate(lines):
        a, b = _span(ln, off)
        ov = min(b, e) - max(a, s)
        if e - s >= 0.0005 and ov > best_ov:
            best, best_ov = i, ov
    if best is not None:
        return best
    near = [(max(a - e, s - b, 0.0), i) for i, ln in enumerate(lines) for a, b in [_span(ln, off)]]
    near = [(d, i) for d, i in near if d <= NEAR_LINE]   # the gap between the mark and the line, not its middle
    return min(near)[1] if near else None


def repeats(lines: list[dict], i: int) -> list[int]:
    """Other lines with the same (or a very close) text."""
    k = _key(lines[i].get("text", ""))
    if not k:
        return []
    return [j for j, ln in enumerate(lines) if j != i and _key(ln.get("text", "")) == k]


def _sung(words: list[dict]) -> list[dict]:
    """The words that are sung lyrics: an ad-lib in brackets, also one split over words ("(oh", "oh)"), is left
    out, as match_units leaves it out of the line's key."""
    out, depth = [], 0
    for w in words:
        kept = []
        for ch in w.get("w", ""):
            if ch in "(（":
                depth += 1
            elif ch in ")）":
                depth = max(0, depth - 1)
            elif depth == 0:
                kept.append(ch)
        if _key("".join(kept)):
            out.append({**w, "w": "".join(kept)})       # "기다려(oh" is the word 기다려 (Codex)
    return out


def _map(t: float, tl: dict, dl: dict, off: float) -> float:
    """Time in the donor line for time t in the marked line, from the sung words."""
    tw, dw = _sung(tl.get("words") or []), _sung(dl.get("words") or [])
    if tw and [_key(w.get("w", "")) for w in tw] == [_key(w.get("w", "")) for w in dw]:
        i = min(range(len(tw)), key=lambda k: max(tw[k]["s"] + off - t, t - tw[k]["e"] - off, 0.0))
        a, b = tw[i]["s"] + off, tw[i]["e"] + off
        da, db = dw[i]["s"] + off, dw[i]["e"] + off
        if b - a > 1e-3 and a <= t <= b:
            return da + (t - a) / (b - a) * (db - da)
        return da + (t - a) if t < a else db + (t - b)
    a, b = _span({"words": tw} if tw else tl, off)
    da, db = _span({"words": dw} if dw else dl, off)
    if b - a < 1e-3:
        return da + (t - a)
    return da + (t - a) / (b - a) * (db - da)


def _env(audio: np.ndarray, sr: int, a: float, b: float) -> np.ndarray:
    """(frames, 40) band levels (dB, 5 ms) of audio between a and b seconds; silence outside the song."""
    from .similar import band_db

    i = int(round(a * sr))
    n = max(0, int(round((b - a) * sr)))                # one length for every call: frame counts never drift
    seg = np.zeros((n, audio.shape[1]), audio.dtype)
    lo, hi = max(0, i), min(len(audio), i + n)
    if hi > lo:
        seg[lo - i:hi - i] = audio[lo:hi]
    return band_db(seg, sr)


def _align(audio: np.ndarray, sr: int, s: float, e: float, guess: float, lag: float,
           side: str | None = None) -> tuple[float, float, bool]:
    """(offset, score, inside): the donor offset near `guess` whose envelopes around the mark match best
    (`side` "before" / "after": that side alone). `inside` is false when the best lag sits on the edge of the
    search: the true one may lie beyond it."""
    from .similar import _grid, populated_bands

    _, hop_samples = _grid(sr)
    hop = hop_samples / sr
    pop = populated_bands(sr)
    T = _env(audio, sr, s - CONTEXT, e + CONTEXT)[:, pop]
    D = _env(audio, sr, s - CONTEXT + guess - lag, e + CONTEXT + guess + lag)[:, pop]
    n = len(T)
    t = np.arange(n) * hop + (s - CONTEXT)
    keep = (t < s - GUARD) | (t > e + GUARD)
    if side == "before":
        keep &= t < s
    elif side == "after":
        keep &= t > e
    if not keep.any():
        return guess, 0.0, False
    floor = np.percentile(T, 95) - 60
    T = np.maximum(T, floor)
    D = np.maximum(D, floor)
    tk = T[keep] - T[keep].mean(axis=0)
    tk_std = float(np.sqrt((tk ** 2).mean()))
    if tk_std < 1e-6:
        return guess, 0.0, False
    tk /= tk_std
    rs = []
    for k in range(0, len(D) - n + 1):
        dk = D[k:k + n][keep]
        dk = dk - dk.mean(axis=0)
        dk /= np.sqrt((dk ** 2).mean()) + 1e-9
        rs.append(float((tk * dk).mean()))
    rs = np.array(rs)
    if len(rs) == 0:
        return guess, -1.0, False
    k = int(np.argmax(rs))
    frac = 0.0
    inside = 0 < k < len(rs) - 1
    if inside:                                               # between frames: the peak of a parabola
        den = rs[k - 1] - 2 * rs[k] + rs[k + 1]
        if den < 0:
            frac = float(np.clip(0.5 * (rs[k - 1] - rs[k + 1]) / den, -0.5, 0.5))
    return guess - lag + (k + frac) * hop, float(rs[k]), inside


def _chroma(audio: np.ndarray, sr: int, a: float, b: float) -> np.ndarray:
    from .checks import HI_HZ, LO_HZ

    i, j = max(0, int(a * sr)), min(len(audio), int(b * sr))
    x = audio[i:j]
    if len(x) < 4096:
        return np.zeros(12)
    w = np.hanning(len(x))
    # channel magnitudes added, not the samples: a part in opposite phase left/right still counts
    spec = sum(np.abs(np.fft.rfft(x[:, c] * w)) for c in range(x.shape[1]))
    f = np.fft.rfftfreq(len(x), 1 / sr)
    sel = (f >= LO_HZ) & (f <= HI_HZ)
    pc = (np.round(12 * np.log2(f[sel] / 440.0)) % 12).astype(int)
    c = np.bincount(pc, weights=spec[sel], minlength=12)
    return c / (np.linalg.norm(c) + 1e-12)


def _band_rows(band: tuple[float, float] | None, sr: int) -> np.ndarray:
    from .similar import band_edges, populated_bands

    edges = band_edges(sr)                                   # the same bands _env measured
    centre = np.sqrt(edges[:-1] * edges[1:])
    pop = populated_bands(sr)
    lo, hi = band if band else (1000.0, 16000.0)
    rows = pop & (centre >= lo) & (centre <= hi)
    if rows.sum() < 2:
        pop_idx = np.flatnonzero(pop)
        m = np.zeros(len(centre), bool)
        if len(pop_idx):
            nearest = pop_idx[np.argsort(np.abs(np.log(centre[pop_idx] / np.sqrt(lo * hi))))[:2]]
            m[nearest] = True
        rows = m
    return rows


def judge(audio: np.ndarray, sr: int, s: float, e: float, offset: float,
          band: tuple[float, float] | None) -> dict:
    """Level and key checks of a donor at `offset` (see the module notes)."""
    from .similar import _grid

    _, hop_samples = _grid(sr)
    hop = hop_samples / sr
    T = _env(audio, sr, s - CONTEXT, e + CONTEXT)
    D = _env(audio, sr, s - CONTEXT + offset, e + CONTEXT + offset)
    t = np.arange(len(T)) * hop + (s - CONTEXT)
    rows = _band_rows(band, sr)
    ctx = (t < s - GUARD) | (t > e + GUARD)
    at = (t >= s - 0.03) & (t <= max(e, s) + 0.03)
    floor = np.percentile(T, 95) - 60
    T, D = np.maximum(T, floor), np.maximum(D, floor)
    context_db = float(np.median((T - D)[ctx][:, rows])) if ctx.any() else 0.0
    # how much more the mark stands above the donor at the mark than on the rest of the line (the takes differ a
    # little everywhere). With a band its few bands are the defect's own; without one a narrow defect lifts one
    # band of many, so each frame's most-standing band counts (Grok: a one-band whistle shared by the donor
    # was not flagged, 2026-11-22). With a band the line's median is 0 by context_db.
    X = (T - (D + context_db))[:, rows]
    top = X if band else X.max(axis=1, keepdims=True)
    clean_db = float(np.percentile(top[at], 90) - np.median(top[ctx])) if at.any() and ctx.any() else 0.0
    ct = _chroma(audio, sr, s - 1.0, e + 1.0)
    cd = _chroma(audio, sr, s - 1.0 + offset, e + 1.0 + offset)
    sims = [float(np.dot(ct, np.roll(cd, k))) for k in range(12)]
    flags = []
    if sims[0] < KEY_SIM or max(sims[1:]) > sims[0] + 0.05:
        flags.append("key")
    if abs(context_db) > LEVEL_DB:
        flags.append("level")
    if clean_db < SAME_DB:
        flags.append("same")
    return {"context_db": round(context_db, 1), "clean_db": round(clean_db, 1), "flags": flags}


def search(project: Project, mark: dict, audio: np.ndarray, sr: int, limit: int = LIMIT) -> list[dict]:
    """Donors for a mark, best first (unflagged by score, then flagged)."""
    from .bands import mark_band

    lines = project.lyrics.get("lines", [])
    off = project.lyrics_offset
    s, e = float(mark["start"]), float(mark["end"])
    i = marked_line(lines, s, e, off)
    if i is None:
        return []
    band = mark_band(mark)
    dur = len(audio) / sr
    found = []
    for j in repeats(lines, i):
        guess = _map(s, lines[i], lines[j], off) - s
        if abs(guess) < MIN_OFFSET or s + guess < 0 or e + guess > dur:
            continue
        est = any(w.get("est") for w in (lines[i].get("words") or []) + (lines[j].get("words") or []))
        offset, score, inside = _align(audio, sr, s, e, guess, LAG_EST if est else LAG)
        if abs(offset) < MIN_OFFSET or s + offset < 0 or e + offset > dur:
            continue
        j_ = judge(audio, sr, s, e, offset, band)
        left, left_score, _ = _align(audio, sr, s, e, offset, REFINE, "before")
        right, right_score, _ = _align(audio, sr, s, e, offset, REFINE, "after")
        if (left_score > 0 and right_score > 0 and abs(left - right) > TIMING) or not inside:
            j_["flags"].append("timing")
        found.append({"id": f"{mark['id']}@L{j + 1}", "line": j + 1, "section": lines[j].get("section"),
                      "text": lines[j].get("text", ""), "start": round(s + offset, 3), "end": round(e + offset, 3),
                      "offset": round(offset, 3), "score": round(score, 3), **j_})
    found.sort(key=lambda d: (bool(d["flags"]), -d["score"]))
    return found[:limit]


def pick(project: Project, mark: dict, audio: np.ndarray, sr: int) -> dict:
    """The best donor to use without asking: unflagged and aligned well enough. Raises when there is none."""
    for d in search(project, mark, audio, sr, limit=8):
        if not d["flags"] and d["score"] >= MIN_SCORE:
            return d
    raise ProjectError(tr("기준으로 쓸 다른 반복을 저절로 고르지 못했어요. 다른 반복 목록에서 하나를 고르거나 기준을 앞뒤로 바꿔 주세요."))


def refine(audio: np.ndarray, sr: int, s: float, e: float, offset: float) -> tuple[float, float]:
    """The offset re-aligned within +-REFINE (the user's pick may predate a nudge of the mark)."""
    off, score, _ = _align(audio, sr, s, e, offset, REFINE)
    return off, score


def level_gain(audio: np.ndarray, sr: int, s: float, e: float, offset: float,
               band: tuple[float, float] | None) -> tuple[float, dict]:
    """Linear gain that brings the donor to the mark's level around it (context difference, at most
    +-LEVEL_DB), and the judge() result."""
    j = judge(audio, sr, s, e, offset, band)
    return 10 ** (float(np.clip(j["context_db"], -LEVEL_DB, LEVEL_DB)) / 20), j


def find_donors(project: Project, mark_id: str, limit: int = LIMIT) -> dict:
    """Search donors for a mark and keep them in donors.json (replacing that mark's last search)."""
    from .ai_marks import find_mark
    from .bands import mark_band

    mark = find_mark(project, mark_id)
    mark_id = mark["id"]
    meta = project.meta
    sr = int(meta["sample_rate"])
    audio = decode(project.audio_path, sr, int(meta.get("channels", 2)))
    entry = {"mark_id": mark_id, "mark": [mark["start"], mark["end"]], "band": mark_band(mark) and list(mark_band(mark)),
             "lyrics_offset": project.lyrics_offset, "at": now_iso(), "algorithm": ALGORITHM,
             "donors": search(project, mark, audio, sr, limit)}
    with project.lock():
        path = project.root / "donors.json"
        data = read_json(path, {}) or {}
        searches = [x for x in data.get("searches", []) if x.get("mark_id") != mark_id]
        searches.append(entry)
        write_json(path, {"schema_version": SCHEMA_VERSION, "searches": searches})
    return entry
