"""AI-made markers (add_marks): the AI proposes, the app commits.

marks.json has one writer, the app, so the engine never writes a mark. add_marks checks the AI's spots the way
the app would, mints their ids and appends them to ai_marks.json (engine-owned):
    {schema_version: 1, marks: [{id, start, end, kind, note, amount, keep, fmin?, fmax?, stem?, created}]}
The app takes new entries on its 0.5 s check (and when a project opens) and records a receipt for each in
marks.json `taken_ai_marks` ({ai id: mark id}), in the same write as the marks: the same id when the entry
became a mark, the id of the mark it duplicates, "" when the app refused it. Receipts are never removed, so a
mark the user deleted does not come back from this file; entries with a receipt are dropped here on the next
add_marks.

Until the app takes it, an entry is a pending mark: the tools that take a mark_id accept its id (find_mark),
and a fix made on it joins the mark when the app takes it, as the mark keeps the entry's id. A fix saved after
the app took the entry as another mark's duplicate goes to that mark (taken_as).
"""
from __future__ import annotations

import math
import time
import uuid

from .bands import MIN_HZ
from .messages import t as tr
from .project import MARK_KINDS, Project, ProjectError, SCHEMA_VERSION, now_iso, read_json, write_json

MAX_PER_CALL = 20
SAME = 0.01        # s: start and end each closer than this (same band and stem) is the same spot (app's addMark)
POINT = 0.0005     # s: a mark shorter than this is a point (the app's Mark.isPoint)
WAIT = 1.5         # s a call waits for the app to take its marks
POLL = 0.1         # s between looks at marks.json meanwhile


def _path(project: Project):
    return project.root / "ai_marks.json"


def entries(project: Project) -> list[dict]:
    """ai_marks.json's entries, taken ones included until the next add_marks drops them. An entry the app cannot
    read (no id, or a start or end that is no number: only a hand edit makes one) is left out: the app skips it
    without a receipt, so it would stay pending for good and fail every listing. A missing end is the start, as
    the app reads it."""
    data = read_json(_path(project), {}) or {}
    raw = data.get("marks") if isinstance(data, dict) else None
    out = []
    for e in raw if isinstance(raw, list) else []:
        if not isinstance(e, dict) or not isinstance(e.get("id"), str) or not e["id"]:
            continue
        s = _number(e.get("start"))
        t = s if e.get("end") is None else _number(e.get("end"))
        if s is not None and t is not None:
            out.append({**e, "start": s, "end": t})
    return out


def receipts(marks_file: dict) -> dict:
    """marks.json `taken_ai_marks`: {ai id: the mark id it became or duplicates, "" when the app refused it}."""
    r = marks_file.get("taken_ai_marks")
    return r if isinstance(r, dict) else {}


def _marks_file(project: Project) -> dict:
    return read_json(project.root / "marks.json", {}) or {}


def pending_from(es: list[dict], data: dict) -> list[dict]:
    """The entries `es` (ai_marks.json) the app has not taken, by `data`: marks.json read after them."""
    done = set(receipts(data)) | {m.get("id") for m in data.get("marks", []) if isinstance(m, dict)}
    return [e for e in es if e.get("id") not in done]


def marks_and_pending(project: Project) -> tuple[list, list[dict]]:
    """marks.json's marks and the AI marks the app has not taken yet, from one read of each file. ai_marks.json
    is read first: an entry the app takes in between is then a mark in the marks.json read, with its receipt,
    so it is in one of the two lists (the app writes a mark and its receipt together and never drops a receipt).
    Numbering marks from another, earlier marks.json read would lose it: not there yet, and taken by then."""
    es = entries(project)
    data = _marks_file(project)
    return data.get("marks", []), pending_from(es, data)


def pending(project: Project) -> list[dict]:
    """The AI marks the app has not taken yet."""
    return marks_and_pending(project)[1]


def find_mark(project: Project, mark_id: str) -> dict:
    """The mark a tool was given: one in marks.json; for an AI mark the app took as a duplicate, the mark it
    duplicates; for one the app has not taken yet, its entry (start, end, kind, band, stem; no cards or anchor)."""
    es = entries(project)                    # read first: one taken in between then has its receipt below
    data = _marks_file(project)
    marks = [m for m in data.get("marks", []) if isinstance(m, dict)]
    mark = next((m for m in marks if m.get("id") == mark_id), None)
    if mark is not None:
        return mark
    taken = receipts(data)
    if mark_id in taken:
        got = taken[mark_id]
        mark = next((m for m in marks if got and m.get("id") == got), None)
        if mark is not None:
            return mark
        raise ProjectError(f"앱이 받지 않은 마커예요: {mark_id}" if got == "" else f"사용자가 지운 마커예요: {mark_id}")
    entry = next((e for e in es if e.get("id") == mark_id), None)
    if entry is None:
        raise ProjectError(tr("마커가 없어요: {id}", id=mark_id))
    return entry


def taken_as(project: Project, mark_id: str) -> str:
    """The mark a fix on `mark_id` goes to now: when `mark_id` is no mark and its receipt names another mark in
    marks.json (the app took a pending AI mark as that mark's duplicate), that mark; else `mark_id`. add_candidate
    asks again when it saves, as the app may take the entry while the fix renders. Never raises: the fix's audio is
    written by then, so a marks.json that does not read keeps the id."""
    try:
        data = _marks_file(project)
        ids = {m.get("id") for m in data.get("marks", []) if isinstance(m, dict)}
        got = receipts(data).get(mark_id)
    except Exception:  # noqa: BLE001 - whatever marks.json holds, the fix is saved under the id it has
        return mark_id
    if mark_id in ids or not isinstance(got, str) or got not in ids:
        return mark_id
    return got


# -- checks (the app takes an entry only when it passes the same ones) ----------------------------------------
def _round(x: float, places: int = 0) -> float:
    """Rounded as the app does (Swift's rounded() takes halves away from zero; Python's round() to even). A
    value too large to scale (above about 1e304 for 4 places) is far outside any song: it is returned as it is,
    for the range checks to refuse."""
    k = 10.0 ** places
    y = x * k
    if not math.isfinite(y):
        return x
    f = math.floor(y)
    return (f + 1 if y - f > 0.5 or (y - f == 0.5 and y > 0) else f) / k


def _number(v) -> float | None:
    """A finite JSON number; a bool, "1.5" or an integer too large for a float (10**400) is not one."""
    if type(v) not in (int, float):
        return None
    try:
        f = float(v)
    except OverflowError:
        return None
    return f if math.isfinite(f) else None


def fixable_stems(project: Project) -> list[str]:
    """Parts a mark can be fixed on: stems with audio whose loudness follows the song (the app's fixableStems)."""
    data = read_json(project.root / "stems.json", {}) or {}
    return [p["part"] for p in data.get("parts", []) if p.get("file") and p.get("fix")]


def _check(e, duration: float, nyquist: float, stems: list[str]) -> tuple[dict | None, str | None]:
    """The entry as it will be stored, or why it is refused (short Korean, for the AI)."""
    if not isinstance(e, dict):
        return None, "마커마다 {start, end, kind, note} 꼴로 주세요"
    if e.get("pitch") is not None or e.get("pitch_part") is not None:
        return None, "음 하나에 다는 마커는 앱의 음표에서 만들어요"
    s = _number(e.get("start"))
    t = s if e.get("end") is None else _number(e.get("end"))
    if s is None or t is None:
        return None, "start와 end는 초(숫자)로 주세요"
    s, t = _round(s, 4), _round(t, 4)
    if t < s:
        return None, "end가 start보다 앞이에요"
    if s < 0 or t > duration:
        return None, f"곡 길이(0–{duration:g}초) 밖이에요"
    kind = "other" if e.get("kind") is None else e["kind"]
    if kind not in MARK_KINDS:
        return None, f"kind는 {', '.join(MARK_KINDS)} 중 하나예요: {kind}"
    note = "" if e.get("note") is None else e["note"]
    if not isinstance(note, str):
        return None, "note는 글로 써 주세요"
    out = {"start": s, "end": t, "kind": kind, "note": note, "amount": "normal", "keep": ["melody", "timing"]}
    lo, hi = e.get("fmin"), e.get("fmax")
    if lo is not None or hi is not None:
        if lo is None or hi is None:
            return None, "대역은 fmin과 fmax를 함께 주세요"
        lo, hi = _number(lo), _number(hi)
        if lo is None or hi is None:
            return None, "fmin과 fmax는 Hz(숫자)로 주세요"
        if t - s < POINT:
            return None, "대역은 구간 마커에만 줄 수 있어요"
        lo, hi = _round(lo), _round(hi)                 # whole Hz, as the app draws bands
        if not MIN_HZ <= lo < hi <= nyquist:
            return None, f"대역은 {MIN_HZ:g}Hz ≤ fmin < fmax ≤ {nyquist:g}Hz여야 해요"
        out.update(fmin=lo, fmax=hi)
    stem = e.get("stem")
    if stem is not None:
        if stem not in stems:
            return None, f"{stem} 스템에서는 고칠 수 없어요 (고칠 수 있는 스템: {', '.join(stems) or '없음'})"
        out["stem"] = stem
    return out, None


def _band(m: dict) -> tuple[float, float] | None:
    lo, hi = _number(m.get("fmin")), _number(m.get("fmax"))
    return None if lo is None or hi is None else (_round(lo), _round(hi))


def _same_spot(a: dict, b: dict) -> bool:
    """The app's addMark rule: start and end each closer than 10 ms, the same band (whole Hz) and stem, and no
    picked note on `b` (an AI mark never has one)."""
    s, e = _number(b.get("start")), _number(b.get("end"))
    return (s is not None and e is not None and abs(a["start"] - s) < SAME and abs(a["end"] - e) < SAME
            and b.get("pitch") is None and b.get("pitch_part") is None
            and _band(a) == _band(b) and a.get("stem") == b.get("stem"))


def _overlaps(a: dict, b: dict) -> bool:
    """The two share time; a point counts when it sits inside the other or on its edge."""
    s, e = _number(b.get("start")), _number(b.get("end"))
    if s is None or e is None:
        return False
    lo, hi = max(a["start"], s), min(a["end"], e)
    return lo < hi or (lo == hi and (a["end"] - a["start"] < POINT or e - s < POINT))


# -- ids -------------------------------------------------------------------------------------------------------
def _new_id() -> str:
    return "m" + uuid.uuid4().hex[:8]


def _ids_in_use(project: Project, data: dict, kept: list[dict]) -> set:
    """Ids a new mark must not take: marks; receipts, both sides (a deleted mark comes back with ⌘Z under its
    id); the marks named in candidates, suggestions and donors (their fixes and searches would attach to the
    new one); pending entries."""
    used = {m.get("id") for m in data.get("marks", []) if isinstance(m, dict)}
    taken = receipts(data)
    used |= set(taken) | {v for v in taken.values() if isinstance(v, str)}
    used |= {c.get("mark_id") for c in project.candidates}
    for name in ("suggestions.json", "donors.json"):
        used |= {x.get("mark_id") for x in (read_json(project.root / name, {}) or {}).get("searches", [])}
    return used | {e.get("id") for e in kept}


def _mint(used: set) -> str:
    while (i := _new_id()) in used:
        pass
    used.add(i)
    return i


# -- add_marks ---------------------------------------------------------------------------------------------------
def add_marks(project: Project, marks: list) -> list[dict]:
    """Put the AI's markers where the app takes them, and wait briefly for the app when it has this song open.
    Returns per entry, in order: {id, status, start, end, number?, overlaps?, reason?}, status added, exists,
    pending or rejected; `number` is the mark's 마커 N (its 1-based place in marks.json) when it is a mark."""
    if len(marks) > MAX_PER_CALL:
        raise ProjectError(f"마커는 한 번에 {MAX_PER_CALL}개까지 만들 수 있어요 ({len(marks)}개를 받았어요). 나눠서 보내 주세요.")
    meta = project.meta
    stems = fixable_stems(project)
    checked = [_check(e, float(meta["duration"]), meta["sample_rate"] / 2, stems) for e in marks]
    out: list[dict] = []
    new: set[str] = set()
    with project.lock():                     # the read-modify-write only: never held while waiting for the app
        data = _marks_file(project)
        have = [m for m in data.get("marks", []) if isinstance(m, dict)]
        old, taken = entries(project), receipts(data)
        kept = [e for e in old if e.get("id") not in taken]              # the app has taken these: drop them
        used = _ids_in_use(project, data, kept)
        for raw, (entry, why) in zip(marks, checked):
            if entry is None:
                given = raw if isinstance(raw, dict) else {}
                out.append({"id": None, "status": "rejected", "start": given.get("start"), "end": given.get("end"),
                            "reason": why})
                continue
            # marks first, then pending entries (this call's earlier ones too)
            same = next((m for m in have + kept if _same_spot(entry, m)), None)
            if same is not None:
                out.append({"id": same.get("id"), "status": "exists", "start": entry["start"], "end": entry["end"]})
                continue
            entry = {"id": _mint(used), **entry, "created": now_iso()}
            near = [m.get("id") for m in have + kept if _overlaps(entry, m)]
            kept.append(entry)
            new.add(entry["id"])
            out.append({"id": entry["id"], "status": "pending", "start": entry["start"], "end": entry["end"],
                        **({"overlaps": near} if near else {})})
        if new or len(kept) != len(old):
            write_json(_path(project), {"schema_version": SCHEMA_VERSION, "marks": kept})
    why = None
    if new:
        s = project.session or {}
        caps = s.get("caps") if isinstance(s.get("caps"), list) else []
        if not s.get("app_running"):
            why = "앱에서 이 곡을 열면 마커가 생겨요"
        elif "ai_marks" not in caps:
            # an app build from before AI marks: it writes no `open` either, so this comes before that test
            why = "앱을 새로 빌드해야 AI 마커를 받아요"
        elif s.get("open") is not True:
            why = "앱에서 이 곡을 열면 마커가 생겨요"
        else:
            data = _wait(project, new)
    return _settle(out, data, why)


def _wait(project: Project, ids: set[str]) -> dict:
    """marks.json once the app has written a receipt for every id, or as it is after WAIT seconds."""
    end = time.monotonic() + WAIT
    while True:
        data = _marks_file(project)
        if ids <= set(receipts(data)) or time.monotonic() >= end:
            return data
        time.sleep(POLL)


def _settle(out: list[dict], data: dict, why: str | None) -> list[dict]:
    """Each result as marks.json has it now. A receipt turns a pending entry into added, exists (the mark it
    duplicates) or rejected; a result on the same spot as an entry the app has taken follows that entry."""
    taken = receipts(data)
    number: dict = {}
    for n, m in enumerate(data.get("marks", []), 1):
        if isinstance(m, dict):
            number.setdefault(m.get("id"), n)
    for r in out:
        got = taken.get(r["id"]) if r["id"] else None
        if r["status"] == "pending":
            if got is None:
                r["reason"] = why or "앱이 아직 받지 않았어요"
            elif got == "":
                r.update(status="rejected", reason="앱이 받지 않았어요")
            else:
                r.update(status="added" if got == r["id"] else "exists", id=got)
        elif r["status"] == "exists" and got is not None:
            if got == "":
                r.update(status="rejected", reason="앱이 받지 않았어요")
            else:
                r["id"] = got
        if r["status"] in ("added", "exists") and r["id"] in number:
            r["number"] = number[r["id"]]
    return out
