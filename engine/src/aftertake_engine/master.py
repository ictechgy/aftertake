"""완성본 (the finished song): the fixes chosen on the marks put together, an optional song-wide pass, loudness,
and an export folder for release (audio, lyrics, how it was made).

Order (as on 2026-11-15, when it was done by hand): chosen fixes -> song pass -> loudness. Tempo correction,
cover art and the distributor's form are not done here, so the lyric times stay on the original's clock.

Putting fixes together: every chosen candidate adds only its own change, (candidate - its base) inside its
region (a region fix equals its base everywhere else, by how add_candidate splices it). A fix stacked on a
chosen fix of another mark therefore counts once; one stacked on a fix the other mark did not choose brings
only its own layer, and the other mark gets what it chose. Earlier tries of the same mark that the chosen one
was built on come in with it. Fixes in different places add up exactly; changes that overlap without one
being built on the other are both added, and reported (`check`).
"""
from __future__ import annotations

import contextlib
import fcntl
import re
import shutil
import subprocess
import uuid
from datetime import datetime
from functools import lru_cache
from pathlib import Path
from xml.sax.saxutils import escape

import numpy as np

from .candidates import MAX_LAG, measure_lag
from .checks import melody_check, seam_check
from .messages import t as tr
from .project import Project, ProjectError, decode, encode, ffmpeg, now_iso, read_json, write_json

SCHEMA_VERSION = 1
DEFAULTS = {"denoise": False, "soften": False, "loudness": True, "target": -14.0, "ceiling": -1.0}
# the song pass the user picked on 2026-11-10 (YouTube master) and used on 2026-11-15 (release)
DENOISE = "afftdn=nr=18:nf=-40"
SOFTEN = "highshelf=f=7500:g=-4.5"
MAX_GAIN = 12.0        # dB, so a nearly silent file is not blown up
SILENT = 1e-5          # -100 dBFS: a shortened ending leaves silence to the original's length; trimmed past TAIL
TAIL = 0.5
PEAK_MARGIN = 0.05     # dB: ffmpeg's summary gives the true peak to 0.1 dB, so the gain keeps this much more room
EDGE = 0.005           # s: a region's times are rounded to 1 ms; its window reaches this far past them
LRC_GAP = 3.0          # seconds after a line's end with no singing: LRC gets an empty line there


# -- settings and what goes in --------------------------------------------------------------------
class _Frozen:
    """The project's files read once, so a build sees one state while the app keeps writing marks.json and
    app.json (a choice changed halfway would otherwise go into the audio but not into the recorded inputs)."""

    def __init__(self, p: Project):
        self.root = p.root
        self.meta = p.meta
        self.audio_path = p.audio_path
        self.marks = p.marks
        self.candidates = p.candidates
        self.app_settings = p.app_settings
        self.lyrics = p.lyrics
        self.lyrics_offset = p.lyrics_offset



def settings(project: Project) -> dict:
    """The app's 완성본 settings (app.json `master`), filled with defaults and kept in range."""
    raw = project.app_settings.get("master") or {}
    s = dict(DEFAULTS)
    for k in ("denoise", "soften", "loudness"):
        if isinstance(raw.get(k), bool):
            s[k] = raw[k]
    for k, lo, hi in (("target", -30.0, -6.0), ("ceiling", -6.0, 0.0)):
        v = raw.get(k)
        if isinstance(v, (int, float)) and not isinstance(v, bool):
            s[k] = float(min(hi, max(lo, v)))
    return s


def chosen(project: Project) -> list[dict]:
    """Marks in order that chose a fixed version: {mark_id, number, candidate_id, file} (file None: it is gone)."""
    by_id = {c["id"]: c for c in project.candidates}
    out = []
    for n, m in enumerate(project.marks, 1):
        cid = m.get("chosen_candidate_id")
        if not cid or cid == "original":
            continue
        c = by_id.get(cid)
        ok = c is not None and (project.root / c["file"]).exists()
        out.append({"mark_id": m["id"], "number": n, "candidate_id": cid, "file": c["file"] if ok else None})
    return out


def inputs(project: Project) -> dict:
    """What a 완성본 is made of. The app builds the same thing from its own state to tell an out-of-date one
    (a card render gets a new file each time, so the file names also catch a fix made again). `bases`: every
    candidate the chosen ones were built on, in the order met (marks in order, then down each chain), with its
    file, or None where it is gone (the walk stops there): their audio is what each change is measured from."""
    fixes = chosen(project)
    by_id = {c["id"]: c for c in project.candidates}
    bases: list[dict] = []
    seen: set[str] = set()
    for f in fixes:
        c = by_id.get(f["candidate_id"]) if f["file"] else None
        while c is not None and (b := c.get("base")) and b not in seen:
            seen.add(b)
            a = by_id.get(b)
            ok = a is not None and (project.root / a["file"]).exists()
            bases.append({"id": b, "file": a["file"] if ok else None})
            c = a if ok else None
    return {"fixes": [{"mark_id": f["mark_id"], "candidate_id": f["candidate_id"], "file": f["file"]}
                      for f in fixes],
            "bases": bases,
            "settings": settings(project)}


def _members(project: Project, fixes: list[dict]) -> list[dict]:
    """What adds a change: the chosen candidates, and the earlier tries of the same mark each was built on."""
    by_id = {c["id"]: c for c in project.candidates}
    out: list[dict] = []
    seen: set[str] = set()
    for f in fixes:
        if not f["file"]:
            continue
        c = by_id[f["candidate_id"]]
        walked: set[str] = set()
        # down the whole chain: a try of this mark can sit under another mark's fix (A on 1, B on 2, C on 1)
        while c is not None and c["id"] not in walked and (project.root / c["file"]).exists():
            walked.add(c["id"])
            if c["id"] not in seen and (c["id"] == f["candidate_id"] or c.get("mark_id") == f["mark_id"]):
                seen.add(c["id"])
                out.append(c)
            c = by_id.get(c.get("base") or "")
    return out


def own_changed(c: dict) -> list[list[float]]:
    """Where a candidate changed things itself: its changed ranges (measured against the original) inside its
    region; a full-length file has no region, so all of them."""
    ch = c.get("changed") or []
    r = c.get("region")
    if not r:
        return ch
    return [[max(a, r[0]), min(b, r[1])] for a, b in ch if a < r[1] and b > r[0]]


def _ancestors(c: dict, by_id: dict[str, dict]) -> set[str]:
    out: set[str] = set()
    b = c.get("base")
    while b and b in by_id and b not in out:
        out.add(b)
        b = by_id[b].get("base")
    return out


def _overlap(a: list | None, b: list | None) -> list[float] | None:
    """The first stretch where two lists of [start, end] overlap, or None."""
    hits = [[max(s1, s2), min(e1, e2)] for s1, e1 in a or [] for s2, e2 in b or [] if s1 < e2 and s2 < e1]
    return [round(v, 3) for v in min(hits)] if hits else None


def check(project: Project) -> list[dict]:
    """Things to look at before making the 완성본, as {key, marks: [numbers], at?: [s, e]} (the app words them):
    - unchosen: fixed versions there, none chosen (the place stays original)
    - missing: the chosen fixed version is gone (left out)
    - melody: a chosen fix may have moved notes
    - base: the first mark's fix was built on a fix of the second mark that the second mark did not choose:
      only the first mark's own change goes in (what was heard at the second mark differs from the 완성본)
    - loose: the mark's fix was built on a fixed version without a mark: that whole-song change does not go in
    - remade: the fix was built on a fixed version that is gone or was made again, where it overlaps (its own
      change cannot be told apart there; a full-length one is refused by build)
    - overlap: two fixes change the same place and neither was built on the other: both changes go in
    build() may add `combined` (at): the fixes together seem to change notes there though none did alone."""
    marks = project.marks
    number = {m["id"]: n for n, m in enumerate(marks, 1)}
    cands = project.candidates
    by_id = {c["id"]: c for c in cands}
    archived = set(project.app_settings.get("archived_candidates") or [])
    fixes = chosen(project)
    out: list[dict] = []
    unchosen = [number[m["id"]] for m in marks
                if not m.get("chosen_candidate_id")
                and any(c.get("mark_id") == m["id"] and c["id"] not in archived for c in cands)]
    if unchosen:
        out.append({"key": "unchosen", "marks": unchosen})
    if missing := [f["number"] for f in fixes if not f["file"]]:
        out.append({"key": "missing", "marks": missing})
    live = [f for f in fixes if f["file"]]
    if moved := [f["number"] for f in live if (by_id[f["candidate_id"]].get("melody") or {}).get("kept") is False]:
        out.append({"key": "melody", "marks": moved})
    choice = {m["id"]: m.get("chosen_candidate_id") for m in marks}
    members = _members(project, fixes)
    member_ids = {c["id"] for c in members}
    based: set[tuple[int, int]] = set()
    loose: list[int] = []
    remade: list[int] = []
    for f in live:
        number_f = f["number"]
        for c in (c for c in members if c["id"] == f["candidate_id"] or
                  (c.get("mark_id") == f["mark_id"] and c["id"] in _ancestors(by_id[f["candidate_id"]], by_id))):
            b = c.get("base")
            if not b:
                continue
            a = by_id.get(b)
            gone = a is None or not (project.root / a["file"]).exists()
            again = not gone and c.get("base_file") not in (None, a["file"])
            if (gone or again) and (not c.get("region") or a is None
                                     or _overlap(own_changed(a), [c["region"]])):
                if number_f not in remade:
                    remade.append(number_f)
            if a is None or a["id"] in member_ids:
                continue
            mid = a.get("mark_id")
            if mid is None:
                if number_f not in loose:
                    loose.append(number_f)
            elif mid in number and mid != f["mark_id"]:
                x = choice.get(mid)
                if not (x == a["id"] or (x in by_id and a["id"] in _ancestors(by_id[x], by_id))):
                    based.add((number_f, number[mid]))
    for p in sorted(based):
        out.append({"key": "base", "marks": list(p)})
    if loose:
        out.append({"key": "loose", "marks": loose})
    if remade:
        out.append({"key": "remade", "marks": remade})
    # own changes that overlap without one being built on the other (a fix and an earlier try of the same
    # mark stack, so they never count)
    owner = {c["id"]: number.get(c.get("mark_id")) for c in members}
    told: set[tuple[int, int]] = set()
    for i, a in enumerate(members):
        for b in members[i + 1:]:
            if a["id"] in _ancestors(b, by_id) or b["id"] in _ancestors(a, by_id):
                continue
            na, nb = owner.get(a["id"]), owner.get(b["id"])
            if na is None or nb is None or na == nb:
                continue
            pair = (min(na, nb), max(na, nb))
            if pair not in told and (at := _overlap(own_changed(a), own_changed(b))):
                told.add(pair)
                out.append({"key": "overlap", "marks": list(pair), "at": at})
    return out


# -- audio ----------------------------------------------------------------------------------------
def _fit(x: np.ndarray, n: int) -> np.ndarray:
    if len(x) >= n:
        return x[:n]
    return np.concatenate([x, np.zeros((n - len(x), x.shape[1]), x.dtype)])


def composite(project: Project) -> tuple[np.ndarray, list[dict]]:
    """The original with every chosen fix in (see the module note). Returns (audio, members).
    A full-length fix whose base is gone or was made again cannot be told apart from that base: refused."""
    y, members, _ = _composite(project)
    return y, members


def _composite(project: Project) -> tuple[np.ndarray, list[dict], np.ndarray]:
    meta = project.meta
    sr, ch = int(meta["sample_rate"]), int(meta["channels"])
    x = decode(project.audio_path, sr, ch)
    members = _members(project, chosen(project))
    by_id = {c["id"]: c for c in project.candidates}
    number = {m["id"]: n for n, m in enumerate(project.marks, 1)}
    cache: dict[str, np.ndarray] = {}

    def load(c: dict) -> np.ndarray:
        if c["id"] not in cache:
            cache[c["id"]] = decode(project.root / c["file"], sr, ch)
        return cache[c["id"]]

    n = max([len(x)] + [len(load(c)) for c in members])
    y = _fit(x, n).astype(np.float64)
    for c in members:
        b = by_id.get(c.get("base") or "")
        usable = b is not None and (project.root / b["file"]).exists()
        if c.get("base") and not c.get("region") and (not usable or c.get("base_file") not in (None, b["file"])):
            raise ProjectError(tr("마커 {n}의 수정본은 지금 없는(또는 다시 만든) 수정본 위에 곡 전체 길이로 만들어져서 "
                                  "그 수정만 떼어 낼 수 없어요. 다시 만들거나 다른 수정본을 선택해 주세요.",
                                  n=number.get(c.get("mark_id"), "?")))
        base = load(b) if usable else x
        d = _fit(load(c), n).astype(np.float64) - _fit(base, n)
        if c.get("region"):
            # a region fix equals its base outside the region; keeping only the region also keeps out anything
            # its base changed elsewhere since (a card fix made again)
            a = max(0, int(np.floor((c["region"][0] - EDGE) * sr)))
            e = min(n, int(np.ceil((c["region"][1] + EDGE) * sr)))
            d[:a] = 0
            d[e:] = 0
        y += d
    # a fix that ends the song earlier leaves silence to the original's length: keep only a short tail of it
    # (an original's own silence at the end stays)
    def last(a: np.ndarray) -> int:
        loud = np.flatnonzero(np.abs(a).max(axis=1) > SILENT)
        return int(loud[-1]) + 1 if len(loud) else 0

    end = n
    if (ly := last(y)) + int(TAIL * sr) < last(x):
        end = ly + int(TAIL * sr)
    return y[:max(end, 1)].astype(np.float32), members, x


def _delay(x: np.ndarray, y: np.ndarray, sr: int) -> int:
    """Samples by which y runs late against x, measured on the loudest 4 s (a quiet intro tells nothing)."""
    c = int(np.argmax((x.astype(np.float64) ** 2).sum(axis=0)))   # the louder channel, as chain._aligned
    x, y = x[:, c:c + 1], y[:, c:c + 1]
    win, margin = 4 * sr, 2 * int(MAX_LAG * sr)
    if len(x) < win + 2 * margin:
        return measure_lag(x, y, 0, sr)
    starts = range(margin, len(x) - win - margin, sr)
    at = max(starts, key=lambda i: float(np.mean(x[i:i + win:4] ** 2)))
    return measure_lag(x, y[at:], at, sr, span=4.0)


def song_pass(y: np.ndarray, sr: int, s: dict) -> tuple[np.ndarray, int]:
    """The optional song-wide pass. Returns (audio, delay removed in samples)."""
    af = ",".join(f for on, f in ((s["denoise"], DENOISE), (s["soften"], SOFTEN)) if on)
    if not af:
        return y, 0
    ch = y.shape[1]
    pad = np.zeros((int(0.2 * sr), ch), np.float32)   # silence after the end, so the delay keeps the real tail
    r = subprocess.run(
        [ffmpeg(), "-v", "error", "-f", "f32le", "-ac", str(ch), "-ar", str(sr), "-i", "-", "-af", af,
         "-f", "f32le", "-ac", str(ch), "-ar", str(sr), "-"],
        input=np.ascontiguousarray(np.concatenate([y, pad]), dtype=np.float32).tobytes(),
        capture_output=True, check=True)
    z = np.frombuffer(r.stdout, dtype=np.float32).reshape(-1, ch)
    lag = _delay(y, z, sr) if s["denoise"] else 0      # afftdn delays its output (about 1200 samples)
    if lag > 0:
        z = z[lag:]
    return _fit(z, len(y)), lag


def measure(y: np.ndarray | Path, sr: int) -> dict:
    """Integrated loudness (LUFS) and true peak (dBTP) by ffmpeg's EBU R128 meter (BS.1770, 4x true peak), of
    samples or of a file (the WAV as written)."""
    if isinstance(y, Path):
        src, data = ["-i", str(y)], None
    else:
        src = ["-f", "f32le", "-ac", str(y.shape[1]), "-ar", str(sr), "-i", "-"]
        data = np.ascontiguousarray(y, dtype=np.float32).tobytes()
    r = subprocess.run(
        [ffmpeg(), "-hide_banner", "-nostats", *src, "-af", "ebur128=peak=true:framelog=quiet", "-f", "null", "-"],
        input=data, capture_output=True)
    text = r.stderr.decode("utf-8", "replace")
    summary = text[text.rfind("Summary:"):]
    i = re.search(r"I:\s+(-?[\d.]+|-inf)\s+LUFS", summary)
    tp = re.search(r"Peak:\s+(-?[\d.]+|-inf)\s+dB(?:FS|TP)", summary)
    if r.returncode != 0 or not i or not tp:
        raise ProjectError(tr("음량을 재지 못했어요."))

    def num(m):
        return None if "inf" in m.group(1) else round(float(m.group(1)), 2)

    return {"i": num(i), "tp": num(tp)}


def loudness_gain(before: dict, s: dict, peak: float) -> tuple[float, bool]:
    """(gain dB, stopped by the peak ceiling). Plain gain, never a limiter, so the dynamics stay as they are.
    Loudness off: no gain, unless a sample would clip in the 24-bit file (then just under full scale)."""
    if not s["loudness"]:
        return (round(20 * np.log10(0.999 / peak), 2) if peak > 0.999 else 0.0), False
    i, tp = before["i"], before["tp"]
    if i is None:                                   # silence
        return 0.0, False
    want = s["target"] - i
    room = s["ceiling"] - PEAK_MARGIN - tp if tp is not None else MAX_GAIN
    g = min(want, room, MAX_GAIN)
    return round(g, 2), room < want - 0.01


# -- build ----------------------------------------------------------------------------------------
@contextlib.contextmanager
def _building(project: Project):
    """One 완성본 at a time per project (the app and an AI may both ask). Not the engine lock: a build takes
    seconds and must not hold up add_candidate."""
    with open(project.root / ".master.lock", "w") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(f, fcntl.LOCK_UN)


def _ranges(members: list[dict]) -> list[list[float]]:
    spans = sorted([float(a), float(b)] for c in members for a, b in own_changed(c))
    out: list[list[float]] = []
    for a, b in spans:
        if out and a <= out[-1][1]:
            out[-1][1] = max(out[-1][1], b)
        else:
            out.append([a, b])
    return [[round(a, 3), round(b, 3)] for a, b in out]


def status(project: Project) -> dict | None:
    """master.json plus `out_of_date` (the choices or settings changed since), or None if never made."""
    m = read_json(project.root / "master.json")
    if not m or not (project.root / m.get("file", "")).exists():
        return None
    return {**m, "out_of_date": m.get("inputs") != inputs(project)}


def build(project: Project) -> dict:
    """Make the 완성본 from the chosen fixes and the app's settings (read once, at the start): master-<id>.wav
    (24-bit), then master.json. The previous one is removed after."""
    with _building(project):
        return _build(project)


def _build(live: Project) -> dict:
    """build() under the lock."""
    project = _Frozen(live)
    sr = int(project.meta["sample_rate"])
    inp = inputs(project)
    s = inp["settings"]
    warnings = check(project)
    y, members, x = _composite(project)
    own = _ranges(members)
    # the fixes together, before the song pass: each was checked alone, but two side by side can still
    # change notes or leave a step between them
    checks = {"melody": melody_check(x, y, sr, own), "seams": seam_check(x, y, sr, own)} if own else None
    if checks and checks["melody"]["kept"] is False and not any(w["key"] == "melody" for w in warnings):
        warnings.append({"key": "combined", "marks": [], "at": checks["melody"]["differs"][0]})
    del x
    y, lag = song_pass(y, sr, s)
    before = measure(y, sr)
    gain, stopped = loudness_gain(before, s, float(np.abs(y).max()) if len(y) else 0.0)
    if gain:
        y = (y.astype(np.float64) * 10 ** (gain / 20)).astype(np.float32)
    by_id = {c["id"]: c for c in project.candidates}
    marks = {m["id"]: m for m in project.marks}
    fixes = []
    for f in chosen(project):
        c, m = by_id.get(f["candidate_id"]), marks[f["mark_id"]]
        fixes.append({"mark_id": f["mark_id"], "number": f["number"], "kind": m.get("kind"),
                      "start": m.get("start"), "end": m.get("end"), "candidate_id": f["candidate_id"],
                      "label": c.get("label") if c else None, "note": c.get("note") if c else None,
                      "strength": c.get("strength") if c else None, "missing": f["file"] is None})
    old = read_json(project.root / "master.json") or {}
    rel = f"master-{uuid.uuid4().hex[:8]}.wav"
    encode(y, project.root / rel, sr)            # audio first, then the JSON that points at it
    after = measure(project.root / rel, sr)      # what was written (24-bit)
    out = {
        "schema_version": SCHEMA_VERSION, "created": now_iso(), "file": rel,
        "sample_rate": sr, "channels": int(y.shape[1]), "duration": round(len(y) / sr, 3),
        "inputs": inp, "fixes": fixes, "members": [c["id"] for c in members], "changed": own,
        "checks": checks,
        "song_pass": {"filters": [f for on, f in ((s["denoise"], DENOISE), (s["soften"], SOFTEN)) if on],
                      "delay_samples": lag},
        "loudness": {"on": s["loudness"], "target": s["target"], "ceiling": s["ceiling"], "before": before,
                     "gain_db": gain, "after": after, "stopped_by_peak": stopped},
        "warnings": warnings,
    }
    try:
        write_json(project.root / "master.json", out)
    except BaseException:
        # not published (unless the rename happened before the stop): the old 완성본 and its preview stay
        if (read_json(project.root / "master.json") or {}).get("file") != rel:
            (project.root / rel).unlink(missing_ok=True)
        raise
    if old.get("file") and old["file"] != rel:
        try:
            (project.root / old["file"]).unlink(missing_ok=True)
        except OSError:      # published already: an old file that won't go is left, not reported as a failure
            pass
    from .codec import clear

    clear(project)      # a codec preview of the old master would not line up with the new one (until this
    return out          # runs, its master_file already says it is another 완성본's)


# -- export ---------------------------------------------------------------------------------------
def _safe(name: str) -> str:
    s = re.sub(r"[\\/:*?\"<>|\x00-\x1f]+", "", name).strip().strip(".")
    return re.sub(r"\s+", "-", s)[:80] or "song"


def stanzas(project: Project, end: float | None = None) -> list[list[dict]]:
    """Lyric lines {text, s, e} with the app's lyric offset, grouped into the song's stanzas (lyrics.json
    `stanza`, else read from song.md, else a new one where the section changes or after a gap of 4 s).
    A line ends where the next begins at the latest; lines past `end` (a shortened ending) are cut there."""
    from .importer import stanzas_for

    off = project.lyrics_offset
    lines = [ln for ln in project.lyrics.get("lines", []) if (ln.get("text") or "").strip()]
    given = [ln.get("stanza") for ln in lines]
    if any(k is None for k in given):
        given = stanzas_for(project, [ln["text"] for ln in lines]) or []
        given = given if len(given) == len(lines) else [None] * len(lines)
    out: list[list[dict]] = []
    prev: dict | None = None
    for ln, k in zip(lines, given):
        words = ln.get("words") or []
        s = (words[0]["s"] if words else ln["start"]) + off
        e = (max(w["e"] for w in words) if words else ln["end"]) + off
        if end is not None:
            if s >= end:
                break
            e = min(e, end)
        item = {"text": ln["text"].strip(), "s": round(max(0.0, s), 3), "e": round(max(0.0, s, e), 3),
                "section": ln.get("section"), "stanza": k}
        if prev is None:
            new = True
        elif k is not None and prev["stanza"] is not None:
            new = k != prev["stanza"]
        elif item["section"] or prev["section"]:
            new = item["section"] != prev["section"]
        else:
            new = item["s"] - prev["e"] >= 4.0
        (out.append([item]) if new else out[-1].append(item))
        prev = item
    flat = [ln for st in out for ln in st]
    for a, b in zip(flat, flat[1:]):
        a["e"] = max(a["s"], min(a["e"], b["s"]))
    return out


def _clock(t: float) -> str:
    ms = int(round(t * 1000))
    h, ms = divmod(ms, 3_600_000)
    m, ms = divmod(ms, 60_000)
    s, ms = divmod(ms, 1000)
    return f"{h:02d}:{m:02d}:{s:02d}.{ms:03d}"


def _lrc_time(t: float) -> str:
    cs = int(round(t * 100))
    m, cs = divmod(cs, 6000)
    return f"{m:02d}:{cs // 100:02d}.{cs % 100:02d}"


def _lang(text: str) -> str:
    if re.search(r"[\uac00-\ud7a3]", text):
        return "ko"
    if re.search(r"[\u3040-\u30ff]", text):
        return "ja"
    if re.search(r"[\u4e00-\u9fff]", text):
        return "zh"
    return "en"


def lyrics_txt(st: list[list[dict]]) -> str:
    """Stanzas separated by a blank line; no titles, credits or section tags (what the distributor asked for)."""
    return "\n\n".join("\n".join(ln["text"] for ln in s) for s in st) + "\n"


def lyrics_lrc(st: list[list[dict]], title: str) -> str:
    """One timed line per sung line, and an empty one where the singing stops for a while."""
    flat = [ln for s in st for ln in s]
    rows = [f"[ti:{re.sub(r'[\[\]\r\n]+', ' ', title).strip()}]"]
    for i, ln in enumerate(flat):
        rows.append(f"[{_lrc_time(ln['s'])}]{ln['text']}")
        nxt = flat[i + 1]["s"] if i + 1 < len(flat) else None
        if nxt is None or nxt - ln["e"] >= LRC_GAP:
            rows.append(f"[{_lrc_time(ln['e'])}]")
    return "\n".join(rows) + "\n"


def lyrics_ttml(st: list[list[dict]], duration: float) -> str:
    """A div per stanza and a p per line, as sent on 2026-11-15."""
    lang = _lang(" ".join(ln["text"] for s in st for ln in s))
    body = []
    for s in st:
        ps = "".join(f'<p begin="{_clock(ln["s"])}" end="{_clock(ln["e"])}">{escape(ln["text"])}</p>' for ln in s)
        body.append(f'<div begin="{_clock(s[0]["s"])}" end="{_clock(s[-1]["e"])}">{ps}</div>')
    return ('<?xml version="1.0" encoding="UTF-8"?>\n'
            f'<tt xmlns="http://www.w3.org/ns/ttml" xml:lang="{lang}"><head><metadata/></head>'
            f'<body dur="{_clock(duration)}">{"".join(body)}</body></tt>\n')


@lru_cache(maxsize=1)
def versions() -> dict:
    """The engine and ffmpeg that made it (filters can change between ffmpeg versions)."""
    out = {}
    try:
        from importlib.metadata import version

        out["engine"] = version("aftertake-engine")
    except Exception:  # noqa: BLE001 - not installed as a package
        out["engine"] = None
    try:
        r = subprocess.run(["git", "-C", str(Path(__file__).resolve().parent), "rev-parse", "--short", "HEAD"],
                           capture_output=True, text=True, timeout=5)
        out["commit"] = r.stdout.strip() or None
    except Exception:  # noqa: BLE001 - no git
        out["commit"] = None
    try:
        r = subprocess.run([ffmpeg(), "-hide_banner", "-version"], capture_output=True, text=True, timeout=10)
        out["ffmpeg"] = r.stdout.split("\n", 1)[0].removeprefix("ffmpeg version ").split(" ")[0] or None
    except Exception:  # noqa: BLE001
        out["ffmpeg"] = None
    return out


def export(project: Project, dest: str | Path) -> dict:
    """Write `<dest>/<title>-<date>/`: the 완성본 WAV, lyrics (TXT, LRC, TTML; none without lyrics) and how it
    was made (README.md, aftertake.json). Makes the 완성본 first when there is none or it is out of date. The
    folder is written under a temporary name and renamed at the end, so a failed export leaves no half folder."""
    base = Path(dest).expanduser()
    if not base.is_dir():
        raise ProjectError(tr("폴더가 없어요: {path}", path=base))
    with _building(project):
        st = status(project)
        m = _build(project) if st is None or st["out_of_date"] else {k: v for k, v in st.items() if k != "out_of_date"}
        return _export(project, base, m)


def _export(project: Project, base: Path, m: dict) -> dict:
    title = project.meta["title"]
    name = _safe(title)
    day = datetime.now().strftime("%Y-%m-%d")
    tmp = base / f".{name}-{day}.{uuid.uuid4().hex[:6]}.tmp"
    tmp.mkdir()
    try:
        wav = f"{name}.wav"
        shutil.copyfile(project.root / m["file"], tmp / wav)
        written = [wav]
        st_lines = stanzas(project, m["duration"])
        if st_lines:
            for fname, text in (("lyrics.txt", lyrics_txt(st_lines)), ("lyrics.lrc", lyrics_lrc(st_lines, title)),
                                ("lyrics.ttml", lyrics_ttml(st_lines, m["duration"]))):
                (tmp / fname).write_text(text, encoding="utf-8")
                written.append(fname)
        record = {**m, "exported": now_iso(), "title": title, "project": project.meta["slug"],
                  "lyrics_offset": project.lyrics_offset, "versions": versions(), "files": written}
        if cp := _codec_record(project, m["file"]):
            record["codec_preview"] = cp
        write_json(tmp / "aftertake.json", record)
        (tmp / "README.md").write_text(readme(record), encoding="utf-8")
        # the first free <name>-<date>(-k): an export from elsewhere (an AI) can take a name at the same time,
        # and a rename onto a folder that has files fails, so the next number is tried
        k = 1
        while True:
            folder = base / (f"{name}-{day}" if k == 1 else f"{name}-{day}-{k}")
            if not folder.exists():
                try:
                    tmp.rename(folder)
                    break
                except OSError:
                    if not folder.exists():
                        raise
            k += 1
    except BaseException:
        shutil.rmtree(tmp, ignore_errors=True)
        raise
    return {"folder": str(folder), "files": written + ["aftertake.json", "README.md"], "master": m}


def _codec_record(project: Project, master_file: str) -> dict | None:
    """The 코덱 미리듣기 measurements, when one was made from this very 완성본 file (a check the maker ran, not
    part of the file: no encoded audio goes into the export). Its recipe goes with it: an older recipe's
    numbers are still about this file."""
    c = read_json(project.root / "codec.json")
    if not c or c.get("master_file") != master_file:
        return None
    return {"created": c["created"], "recipe": c.get("recipe"),
            "versions": [{"preset": v["preset"], "service": v["service"], "codec": v["codec"], "kbps": v["kbps"],
                          "encoder": v.get("encoder"), "peak_db": v["peak_db"], "tp": v["tp"],
                          "samples_over": v["overs"]["samples"], "places_over": v["overs"]["count"]}
                         for v in c["versions"]]}


def readme(r: dict) -> str:
    """How the export was made, in plain English (for the maker, a distributor, or whoever opens it later)."""
    L = r["loudness"]
    d = r["duration"]
    rows = [f"# {r['title']}", "",
            f"`{r['files'][0]}`: {r['sample_rate'] / 1000:g} kHz, 24-bit, {int(d // 60)}:{d % 60:05.2f}, "
            f"{L['after']['i']} LUFS, true peak {L['after']['tp']} dBTP.", "",
            f"Made with AfterTake on {r['exported'][:10]} from the project `{r['project']}`.", "", "## Fixes", ""]
    for f in r["fixes"] or []:
        t = f"{f['start']:.3f} s" if f["start"] == f["end"] else f"{f['start']:.3f}-{f['end']:.3f} s"
        rows.append(f"- Marker {f['number']} ({f['kind']}, {t}): {f['label'] or f['candidate_id']}"
                    + (f". {f['note']}" if f.get("note") else "") + (" (missing, left out)" if f.get("missing") else ""))
    if not r["fixes"]:
        rows.append("- None: the original as it was.")
    sp = r["song_pass"]["filters"]
    rows += ["", "## Song pass", "", ("- ffmpeg " + ", ".join(f"`{x}`" for x in sp)
                                      + (f" (delay of {r['song_pass']['delay_samples']} samples removed)"
                                         if r["song_pass"]["delay_samples"] else "")) if sp else "- None.",
             "", "## Loudness", ""]
    if L["on"]:
        rows.append(f"- Target {L['target']:g} LUFS, ceiling {L['ceiling']:g} dBTP: gain {L['gain_db']:+.2f} dB from "
                    f"{L['before']['i']} LUFS, {L['before']['tp']} dBTP. No limiter."
                    + (" The ceiling stopped it before the target." if L["stopped_by_peak"] else ""))
    else:
        rows.append("- Off." + (f" Gain {L['gain_db']:+.2f} dB so nothing clips." if L["gain_db"] else ""))
    words = {"unchosen": "Fixed versions there, none chosen (left as the original): markers",
             "missing": "The chosen fixed version was gone (left out): markers",
             "melody": "The chosen fix may have moved notes: markers",
             "base": "Built on a fix the other marker did not choose (only its own change went in): markers",
             "loose": "Built on a whole-song fixed version (that whole-song change did not go in): markers",
             "remade": "Built on a fixed version that is gone or was made again: markers",
             "overlap": "Two fixes change the same place (both went in): markers",
             "combined": "The fixes together may change notes"}
    if r["warnings"]:
        rows += ["", "## Notes", ""]
        for w in r["warnings"]:
            at = f" at {w['at'][0]:.2f}-{w['at'][1]:.2f} s" if w.get("at") else ""
            rows.append(f"- {words.get(w['key'], w['key'])} {', '.join(map(str, w['marks']))}{at}")
    if "lyrics.txt" in r["files"]:
        rows += ["", "## Lyrics", "",
                 f"`lyrics.txt` (stanzas), `lyrics.lrc` and `lyrics.ttml` (line times on this file's clock; "
                 f"lyric offset {r['lyrics_offset']:+.2f} s; no tempo change)."]
    cp = r.get("codec_preview")
    if cp:
        rows += ["", "## Codec preview", "",
                 f"Checked on {cp['created'][:10]}: this file encoded the way streaming services do and decoded back "
                 f"(a listening check; nothing here is encoded)."]
        for c in cp["versions"]:
            over = (f"{c['samples_over']} samples over full scale in {c['places_over']} places"
                    if c["samples_over"] else "no sample over full scale")
            rows.append(f"- {c['service']} · {c['codec']} {c['kbps']} ({c['encoder']}): true peak {c['tp']} dBTP, {over}.")
    v = r.get("versions") or {}
    rows += ["", f"AfterTake engine {v.get('engine')} ({v.get('commit') or 'no commit'}), ffmpeg {v.get('ffmpeg')}."]
    return "\n".join(rows) + "\n"
