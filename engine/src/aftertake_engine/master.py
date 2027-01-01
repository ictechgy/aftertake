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
import hashlib
import json
import math
import re
import shutil
import subprocess
import threading
import uuid
import wave
from datetime import datetime
from functools import lru_cache
from itertools import groupby
from pathlib import Path
from xml.sax.saxutils import escape

import numpy as np

from . import _os, models, stems
from .candidates import MAX_LAG, measure_lag
from .checks import master_diagnostics, melody_check, seam_check
from .limiter import true_peak_limit
from .messages import t as tr
from .project import (
    INT_MAX, Project, ProjectError, decode, encode, ffmpeg, file_lock, json_int, now_iso, read_json,
    safe_project_path, write_json,
)

INT_MIN = -(2 ** 63)
_MISSING = object()

SCHEMA_VERSION = 1
DEFAULTS = {"denoise": False, "soften": False, "polish": False, "loudness": True, "target": -14.0, "ceiling": -1.0,
            "loudness_mode": "gain", "lra": 11.0}
# the song pass the user picked on 2026-11-10 (YouTube master) and used on 2026-11-15 (release)
DENOISE = "afftdn=nr=18:nf=-40"
SOFTEN = "highshelf=f=7500:g=-4.5"
MAX_GAIN = 12.0        # dB, so a nearly silent file is not blown up
SILENT = 1e-5          # -100 dBFS: a shortened ending leaves silence to the original's length; trimmed past TAIL
TAIL = 0.5
PEAK_MARGIN = 0.05     # dB: ffmpeg's summary gives the true peak to 0.1 dB, so the gain keeps this much more room
EDGE = 0.005           # s: a region's times are rounded to 1 ms; its window reaches this far past them
LRC_GAP = 3.0          # seconds after a line's end with no singing: LRC gets an empty line there

_AUDIO_SHA_LOCK = threading.Lock()
_SOURCE_SHA_CACHE: dict[tuple[str, int, int, int, int], str] = {}


def _source_audio_sha256(project: Project) -> str | None:
    """Stat-cached SHA-256 of `project.audio_path` so source audio replacements invalidate masters."""
    from .stems import _audio_sha256

    try:
        path = project.audio_path
        st = path.stat()
    except OSError:
        return None
    key = (str(path), st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns)
    with _AUDIO_SHA_LOCK:
        cached = _SOURCE_SHA_CACHE.get(key)
    if cached is not None:
        return cached
    try:
        digest = _audio_sha256(path)
    except OSError:
        return None
    with _AUDIO_SHA_LOCK:
        if len(_SOURCE_SHA_CACHE) >= 64:
            _SOURCE_SHA_CACHE.clear()
        _SOURCE_SHA_CACHE[key] = digest
    return digest


# -- settings and what goes in --------------------------------------------------------------------
def _is_finite_number(value: object) -> bool:
    if not isinstance(value, (int, float)) or isinstance(value, bool):
        return False
    try:
        return math.isfinite(float(value))
    except OverflowError:
        return False


def _validate_app_settings_file(raw: object) -> bool:
    """Validate app.json against Rust's AppSettingsFile and MasterSettings Deserialize contracts."""
    if not isinstance(raw, dict):
        return False
    sv = json_int(raw.get("schema_version"), INT_MIN, INT_MAX)
    if sv is None or sv > SCHEMA_VERSION:
        return False
    if not _is_finite_number(raw.get("lyrics_offset")):
        return False
    linked_beat = raw.get("linked_beat")
    if linked_beat is not None and not isinstance(linked_beat, str):
        return False
    for list_key in ("dismissed_suggestions", "dismissed_findings", "archived_candidates"):
        val = raw.get(list_key)
        if val is not None and (not isinstance(val, list) or not all(isinstance(item, str) for item in val)):
            return False
    master = raw.get("master")
    if master is not None:
        if not isinstance(master, dict):
            return False
        for bool_key in ("denoise", "soften", "polish", "loudness"):
            val = master.get(bool_key)
            if val is not None and not isinstance(val, bool):
                return False
        for num_key in ("target", "ceiling"):
            val = master.get(num_key)
            if val is not None and not _is_finite_number(val):
                return False
    return True


class _Frozen:
    """The project's files read once, so a build sees one state while the app keeps writing marks.json and
    app.json (a choice changed halfway would otherwise go into the audio but not into the recorded inputs)."""

    def __init__(self, p: Project, *, capture_app_error: bool = False):
        self.root = p.root
        self.meta = p.meta
        self.audio_path = p.audio_path
        self.marks = p.marks
        self.candidates = p.candidates
        self._app_json_present = False
        self._app_json_raw = _MISSING
        self._app_json_error = False
        try:
            raw_app = read_json(p.root / "app.json", _MISSING)
        except (json.JSONDecodeError, OSError, ValueError):
            if not capture_app_error:
                raise
            self._app_json_present = True
            self._app_json_error = True
            raw_app = {}
        else:
            if raw_app is not _MISSING:
                self._app_json_present = True
                self._app_json_raw = raw_app
            else:
                raw_app = {}
        self.app_settings = raw_app if isinstance(raw_app, dict) else {}
        self.lyrics = p.lyrics
        raw_offset = self.app_settings.get("lyrics_offset", 0.0)
        self.lyrics_offset = float(raw_offset) if _is_finite_number(raw_offset) else 0.0


def _require_expected_settings(frozen: _Frozen, expected_settings: dict | None) -> None:
    if expected_settings is None:
        return
    if not isinstance(expected_settings, dict):
        raise ProjectError("master_settings_changed")
    if frozen._app_json_error or (frozen._app_json_present and not _validate_app_settings_file(frozen._app_json_raw)):
        raise ProjectError("app_json_unreadable")
    if settings(frozen) != _settings(expected_settings):
        raise ProjectError("master_settings_changed")


def _require_expected_choices(frozen: _Frozen, expected_choices: list[dict] | None) -> None:
    if expected_choices is None:
        return
    if not isinstance(expected_choices, list):
        raise ProjectError("master_choices_changed: chosen fixes changed since approval")
    actual = sorted(
        (c["mark_id"], c["candidate_id"], c["file"] or "")
        for c in chosen(frozen)
    )
    want = sorted(
        (c["mark_id"], c["candidate_id"], c.get("candidate_file") or "")
        for c in expected_choices
    )
    if actual != want:
        raise ProjectError("master_choices_changed: chosen fixes changed since approval")



def _settings(raw: dict | None) -> dict:
    raw = raw if isinstance(raw, dict) else {}
    s = dict(DEFAULTS)
    for k in ("denoise", "soften", "polish", "loudness"):
        if isinstance(raw.get(k), bool):
            s[k] = raw[k]
    for k, lo, hi in (("target", -30.0, -6.0), ("ceiling", -6.0, 0.0)):
        v = raw.get(k)
        if isinstance(v, (int, float)) and not isinstance(v, bool):
            s[k] = float(min(hi, max(lo, v)))
    if raw.get("loudness_mode") in ("gain", "true_peak_limit", "loudnorm_dynamic"):
        s["loudness_mode"] = raw["loudness_mode"]
    lra = raw.get("lra", s["lra"])
    if not isinstance(lra, bool):
        try:
            lra = float(lra)
        except (TypeError, ValueError, OverflowError):
            pass
        else:
            if math.isfinite(lra):
                clamped = min(20.0, max(1.0, lra))
                s["lra"] = math.floor(clamped * 10.0 + 0.5) / 10.0
    return s


def settings(project: Project) -> dict:
    """The app's 완성본 settings (app.json `master`), filled with defaults and kept in range."""
    return _settings(project.app_settings.get("master"))


def _candidate_path(project: Project, candidate: dict) -> Path:
    return safe_project_path(project.root, candidate["file"], allowed_subdirs=("candidates",))


def chosen(project: Project) -> list[dict]:
    """Marks in order that chose a fixed version: {mark_id, number, candidate_id, file} (file None: it is gone)."""
    by_id = {c["id"]: c for c in project.candidates}
    out = []
    for n, m in enumerate(project.marks, 1):
        cid = m.get("chosen_candidate_id")
        if not cid or cid == "original":
            continue
        c = by_id.get(cid)
        ok = c is not None and _candidate_path(project, c).is_file()
        out.append({"mark_id": m["id"], "number": n, "candidate_id": cid, "file": c["file"] if ok else None})
    return out


SPAN_TOL = 0.01       # s: a mark start or end moved more than this since its card fix was made is a new place
BAND_TOL = 0.5        # Hz: the app stores a band in whole Hz


def _harmonics(v) -> str | None:
    return v if v in ("partials", "gaps") else None


def _band_differs(a, b) -> bool:
    if a is None or b is None:
        return (a is None) != (b is None)
    try:
        return abs(float(a) - float(b)) > BAND_TOL
    except (TypeError, ValueError):
        return a != b


def chain_signature(chain: list | None) -> list[dict]:
    """What a chain of cards does: its active cards (chain._active) with the settings that change the sound. An
    off card, a strength of 0 or a card the chain lacks all do nothing, so two chains that differ only there
    are the same fix. The Mac app (AppModel.chainSignature) and the Windows core compare the same way."""
    from .chain import pitch_active

    out: list[dict] = []
    for c in chain or []:
        if not isinstance(c, dict):
            continue
        kind = c.get("kind")
        try:
            amount = float(c.get("amount", 0.5) or 0.0)
        except (TypeError, ValueError):
            amount = 0.0
        active = pitch_active(c) if kind == "pitch" else bool(c.get("on", True)) and amount > 0
        if not active:
            continue
        sig: dict = {"kind": kind, "amount": round(amount, 3)}
        if kind == "attenuate":
            sig["ref"] = c.get("ref") or "near"
            if sig["ref"] == "repeat" and c.get("offset") is not None:
                sig["offset"] = round(float(c["offset"]), 3)
        if kind == "pitch":
            sig["cents"] = round(float(c.get("cents") or 0.0), 2)
            sig["shift_ms"] = round(float(c.get("shift_ms") or 0.0), 2)
            sig["formant"] = c.get("formant") is None or bool(c["formant"])
        out.append(sig)
    return sorted(out, key=lambda s: str(s["kind"]))


def stale_reasons(mark: dict, cand: dict) -> list[str]:
    """Why the user's own card fix `cand` no longer matches its mark, as keys ("span", "band", "stem",
    "harmonics", "chain", "outside"); empty when it still does.

    A fix with `rendered_mark` (chain.rendered_mark_of) is compared field by field: start or end moved more
    than SPAN_TOL, another band, stem or 배음 제한, or cards that do something else (chain_signature). An older
    fix without it has only its `region`: a card render always covers its mark plus chain.PAD on each side
    (less only at the song's ends), so the current mark reaching outside that stretch (with SPAN_TOL and the
    region's EDGE rounding) cannot have been rendered at this place. One still inside it is not called stale
    (a normal padded render is never flagged)."""
    out: list[str] = []
    try:
        start, end = float(mark["start"]), float(mark["end"])
    except (KeyError, TypeError, ValueError):
        return out
    rm = cand.get("rendered_mark")
    if isinstance(rm, dict):
        try:
            if abs(float(rm["start"]) - start) > SPAN_TOL or abs(float(rm["end"]) - end) > SPAN_TOL:
                out.append("span")
        except (KeyError, TypeError, ValueError):
            out.append("span")
        if _band_differs(rm.get("fmin"), mark.get("fmin")) or _band_differs(rm.get("fmax"), mark.get("fmax")):
            out.append("band")
        if (rm.get("stem") or None) != (mark.get("stem") or None):
            out.append("stem")
        if _harmonics(rm.get("harmonics")) != _harmonics(mark.get("harmonics")):
            out.append("harmonics")
        if "chain" in rm:
            from .chain import default_chain

            try:
                now = default_chain(mark) if mark.get("chain") is None else mark["chain"]
            except (KeyError, TypeError, ValueError):
                now = [] if mark.get("chain") is None else mark["chain"]
            if chain_signature(rm.get("chain")) != chain_signature(now):
                out.append("chain")
        return out
    r = cand.get("region")
    if isinstance(r, (list, tuple)) and len(r) == 2:
        try:
            a, b = float(r[0]), float(r[1])
        except (TypeError, ValueError):
            return out
        tol = SPAN_TOL + EDGE
        if start < a - tol or end > b + tol:
            out.append("outside")
    return out


def stale_chosen_marks(project: Project) -> list[dict]:
    """Marks whose chosen fix is their own card fix (`cards-<mark>`) made at another place or with other
    settings than the mark has now (stale_reasons), in order: {mark_id, number, candidate_id, why}. The 완성본
    and the export refuse them unless asked to keep the old fix (`allow_stale`)."""
    by_id = {c["id"]: c for c in project.candidates}
    out: list[dict] = []
    for n, m in enumerate(project.marks, 1):
        cid = m.get("chosen_candidate_id")
        if not cid or cid != f"cards-{m.get('id')}":
            continue
        c = by_id.get(cid)
        if c is None:
            continue                       # gone: `missing` tells it
        if why := stale_reasons(m, c):
            out.append({"mark_id": m["id"], "number": n, "candidate_id": cid, "file": c.get("file"), "why": why})
    return out


def require_chosen_files(fixes: list[dict]) -> None:
    if missing := [str(f["number"]) for f in fixes if not f["file"]]:
        raise ProjectError(tr("마커 {marks}의 수정본 파일이 없어요. 다시 만들거나 원본으로 대체해야 저장할 수 있어요.",
                              marks=", ".join(missing)))


def refuse_stale(project: Project, allow_stale: bool,
                 allowed_stale_marks: list[dict] | None = None) -> None:
    """A ProjectError naming the stale marks (stale_chosen_marks), unless approved by `allow_stale`
    (and, when supplied, matching `allowed_stale_marks` by mark_id, candidate_id, and candidate_file)."""
    stale = stale_chosen_marks(project)
    if not stale:
        return
    if not allow_stale:
        raise ProjectError(tr("마커 {marks}의 위치나 설정이 바뀐 뒤 이펙트 수정본을 다시 만들지 않았어요. 그 마커에서 "
                              "다시 만든 뒤 저장하거나, 예전 수정본 그대로 저장하려면 그렇게 고른 뒤 다시 시도해 주세요.",
                              marks=", ".join(str(s["number"]) for s in stale)))
    if allowed_stale_marks is not None:
        allowed = {
            (str(item["mark_id"]), str(item["candidate_id"]), str(item.get("candidate_file") or ""))
            for item in allowed_stale_marks
        }
        unapproved = [
            str(s["number"])
            for s in stale
            if not s.get("file") or (s["mark_id"], s["candidate_id"], str(s["file"])) not in allowed
        ]
        if unapproved:
            raise ProjectError(tr("마커 {marks}의 위치나 설정이 바뀐 뒤 이펙트 수정본을 다시 만들지 않았어요. 그 마커에서 "
                                  "다시 만든 뒤 저장하거나, 예전 수정본 그대로 저장하려면 그렇게 고른 뒤 다시 시도해 주세요.",
                                  marks=", ".join(unapproved)))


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
            ok = a is not None and _candidate_path(project, a).exists()
            bases.append({"id": b, "file": a["file"] if ok else None})
            c = a if ok else None
    out = {"fixes": [{"mark_id": f["mark_id"], "candidate_id": f["candidate_id"], "file": f["file"]}
                     for f in fixes],
           "bases": bases,
           "settings": settings(project)}
    if (sha := _source_audio_sha256(project)) is not None:
        out["audio_sha256"] = sha
    return out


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
        while c is not None and c["id"] not in walked and _candidate_path(project, c).exists():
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
    - stale: the mark's chosen card fix was made at another place or with other settings than the mark has now
      (stale_chosen_marks; build refuses it unless allow_stale)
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
            gone = a is None or not _candidate_path(project, a).exists()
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
    if stale := [s["number"] for s in stale_chosen_marks(project)]:
        out.append({"key": "stale", "marks": stale})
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
    fixes = chosen(project)
    require_chosen_files(fixes)
    members = _members(project, fixes)
    by_id = {c["id"]: c for c in project.candidates}
    number = {m["id"]: n for n, m in enumerate(project.marks, 1)}
    cache: dict[str, np.ndarray] = {}

    def load(c: dict) -> np.ndarray:
        if c["id"] not in cache:
            cache[c["id"]] = decode(_candidate_path(project, c), sr, ch)
        return cache[c["id"]]

    n = max([len(x)] + [len(load(c)) for c in members])
    y = _fit(x, n).astype(np.float64)
    for c in members:
        b = by_id.get(c.get("base") or "")
        usable = b is not None and _candidate_path(project, b).exists()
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


def _polish_tile(tile: np.ndarray, sr: int, global_abs_thr: float | None = None) -> np.ndarray:
    """Apply zero-lag dyneq, Side HF ICC stabilization, and HF slew softening to one bounded tile."""
    from .chain import _istft, _stft, dyneq
    from .spectral import hf_slew_soften, icc_side_glitter_cut

    if len(tile) == 0 or float(np.max(np.abs(tile))) < 1e-5:
        return tile.astype(np.float32, copy=True)
    z = dyneq(tile, sr, 0.45, band=(2000.0, min(11500.0, sr * 0.45)))
    if z.shape[1] == 2:
        n, hop = 2048, 512
        spec, win, n_out, n_pad = _stft(z, n, hop)
        f = np.fft.rfftfreq(n, 1.0 / sr)
        cut_s = icc_side_glitter_cut(spec[:, :, 0], spec[:, :, 1], f, sr, hop, 0.8, lo=6500.0, max_db=2.8)
        if np.any(cut_s > 0.05):
            side = (spec[:, :, 0] - spec[:, :, 1]) / np.sqrt(2.0)
            gain_s = 10.0 ** (-cut_s / 20.0)
            delta_s = _istft(side[:, :, None] * (gain_s[:, :, None] - 1.0), win, n_out, n_pad, n, hop)[:, 0]
            del spec, cut_s, side, gain_s
            s_out = z.astype(np.float64)
            inv_sq2 = 1.0 / np.sqrt(2.0)
            s_out[:, 0] += delta_s * inv_sq2
            s_out[:, 1] -= delta_s * inv_sq2
            z = s_out.astype(np.float32)
            del s_out, delta_s
    return hf_slew_soften(z, sr, 0.35, cutoff_hz=8000.0, global_abs_thr=global_abs_thr)


def _song_polish(y: np.ndarray, sr: int, skip_spans: list[tuple[float, float]] | None = None) -> np.ndarray:
    """Zero-FFmpeg, zero-lag dynamic AI glare/metallic polish for whole songs (overlap-tiled for bounded RAM).

    - Tames dynamic 2-6 kHz glare and 4-12 kHz harshness (skipping spans already fixed by markers).
    - Stabilizes incoherent HF stereo Side fizz (6.5-15 kHz) while keeping Mid bit-identical.
    - Softens extreme HF acceleration spikes (> 8 kHz) without dulling steady highs.
    """
    n = len(y)
    if n == 0:
        return y.astype(np.float32)
    stride = max(1, n // 100_000)
    global_abs_thr = float(np.percentile(np.abs(y[::stride]), 99.5)) * 0.015 + 1e-5
    core_n = min(int(round(4.0 * sr)), 192_000)
    ctx_n = min(int(round(1.0 * sr)), 64_000)
    xf_n = min(core_n // 4, int(round(0.20 * sr)))

    if n <= core_n + 2 * ctx_n:
        z = _polish_tile(y.astype(np.float32), sr, global_abs_thr=global_abs_thr)
    else:
        z = np.empty((n, y.shape[1]), dtype=np.float32)
        step = max(1, core_n - xf_n)
        ramp = (np.sin(np.linspace(0.0, np.pi / 2.0, xf_n)) ** 2).astype(np.float32)[:, None]
        s = 0
        while s < n:
            e = min(n, s + core_n)
            in_a = max(0, s - ctx_n)
            in_b = min(n, e + ctx_n)
            seg = _polish_tile(y[in_a:in_b].astype(np.float32), sr, global_abs_thr=global_abs_thr)[s - in_a:e - in_a]
            if s == 0:
                z[0:e] = seg
            else:
                ov = min(xf_n, e - s)
                if ov > 0:
                    z[s:s + ov] = z[s:s + ov] * (1.0 - ramp[:ov]) + seg[:ov] * ramp[:ov]
                if e - s > ov:
                    z[s + ov:e] = seg[ov:]
            if e >= n:
                break
            s += step

    if skip_spans:
        # Preserve already marker-fixed regions with a 150 ms raised-cosine crossfade
        fade_n = max(1, int(round(0.15 * sr)))
        keep = np.ones(len(z), dtype=np.float32)
        for s0, e0 in skip_spans:
            a = max(0, int(round(float(s0) * sr)))
            b = min(len(z), int(round(float(e0) * sr)))
            if b <= a:
                continue
            keep[a:b] = 0.0
            k0 = min(fade_n, a)
            if k0 > 0:
                ramp = (np.sin(np.linspace(0, np.pi / 2, k0)) ** 2).astype(np.float32)
                keep[a - k0:a] = np.minimum(keep[a - k0:a], ramp[::-1])
            k1 = min(fade_n, len(z) - b)
            if k1 > 0:
                ramp = (np.sin(np.linspace(0, np.pi / 2, k1)) ** 2).astype(np.float32)
                keep[b:b + k1] = np.minimum(keep[b:b + k1], ramp)
        z = (y.astype(np.float32) + (z - y.astype(np.float32)) * keep[:, None]).astype(np.float32)
    return z


def song_pass(y: np.ndarray, sr: int, s: dict, skip_spans: list[tuple[float, float]] | None = None) -> tuple[np.ndarray, int]:
    """The optional song-wide pass. Returns (audio, delay removed in samples)."""
    af = ",".join(f for on, f in ((s["denoise"], DENOISE), (s["soften"], SOFTEN)) if on)
    lag = 0
    z = y.astype(np.float32)
    if af:
        ch = y.shape[1]
        pad = np.zeros((int(0.2 * sr), ch), np.float32)   # silence after the end, so the delay keeps the real tail
        r = _os.run(
            [ffmpeg(), "-v", "error", "-f", "f32le", "-ac", str(ch), "-ar", str(sr), "-i", "-", "-af", af,
             "-f", "f32le", "-ac", str(ch), "-ar", str(sr), "-"],
            input=np.ascontiguousarray(np.concatenate([y, pad]), dtype=np.float32).tobytes(),
            capture_output=True, check=True)
        z = np.frombuffer(r.stdout, dtype=np.float32).reshape(-1, ch)
        lag = _delay(y, z, sr) if s["denoise"] else 0      # afftdn delays its output (about 1200 samples)
        if lag > 0:
            z = z[lag:]
        z = _fit(z, len(y))
    if s.get("polish"):
        z = _song_polish(z, sr, skip_spans=skip_spans)
    return z, lag


def measure(y: np.ndarray | Path, sr: int) -> dict:
    """Integrated loudness, true peak and loudness range by ffmpeg's EBU R128 meter (BS.1770, 4x true peak)."""
    if isinstance(y, Path):
        src, data = ["-i", str(y)], None
    else:
        src = ["-f", "f32le", "-ac", str(y.shape[1]), "-ar", str(sr), "-i", "-"]
        data = np.ascontiguousarray(y, dtype=np.float32).tobytes()
    r = _os.run(
        [ffmpeg(), "-hide_banner", "-nostats", *src, "-af", "ebur128=peak=true:framelog=quiet", "-f", "null", "-"],
        input=data, capture_output=True)
    text = r.stderr.decode("utf-8", "replace")
    summary = text[text.rfind("Summary:"):]
    i = re.search(r"I:\s+(-?[\d.]+|-inf)\s+LUFS", summary)
    tp = re.search(r"Peak:\s+(-?[\d.]+|-inf)\s+dB(?:FS|TP)", summary)
    lra = re.search(r"LRA:\s+([\d.]+)\s+LU", summary)
    if r.returncode != 0 or not i or not tp:
        raise ProjectError(tr("음량을 재지 못했어요."))

    def num(m):
        return None if "inf" in m.group(1) else round(float(m.group(1)), 2)

    peak = num(tp)
    return {"i": num(i) if peak is not None else None, "tp": peak,
            "lra": num(lra) if lra and peak is not None else None}


def _loudnorm_report(result: subprocess.CompletedProcess) -> dict:
    """FFmpeg's final loudnorm report, amid the stream information and progress on stderr."""
    start = result.stderr.rfind(b"{")
    stop = result.stderr.find(b"}", start)
    if result.returncode == 0 and 0 <= start < stop:
        try:
            return json.loads(result.stderr[start:stop + 1])
        except ValueError:
            pass
    raise ProjectError(tr("음량을 재지 못했어요."))


def _loudnorm_dynamic(y: np.ndarray, sr: int, s: dict) -> tuple[np.ndarray, str] | None:
    """Measure and then normalize the same PCM. A non-finite report leaves the gain path in charge."""
    ch = y.shape[1]
    command = [ffmpeg(), "-hide_banner", "-nostats", "-f", "f32le", "-ac", str(ch), "-ar", str(sr), "-i", "-"]
    data = np.ascontiguousarray(y, dtype="<f4").tobytes()
    af = f"loudnorm=I={s['target']}:TP={s['ceiling']}:LRA={s['lra']}"
    first = _loudnorm_report(_os.run(
        [*command, "-af", af + ":print_format=json", "-f", "null", "-"], input=data, capture_output=True))
    if any(str(v).lower().lstrip("+-") in ("inf", "infinity", "nan") for v in first.values()):
        return None
    fields = (("measured_I", "input_i"), ("measured_TP", "input_tp"), ("measured_LRA", "input_lra"),
              ("measured_thresh", "input_thresh"), ("offset", "target_offset"))
    try:
        measured = ":".join(f"{option}={float(first[key]):g}" for option, key in fields)
    except (KeyError, TypeError, ValueError) as e:
        raise ProjectError(tr("음량을 재지 못했어요.")) from e
    second = _os.run(
        [*command, "-af", f"{af}:{measured}:linear=true:print_format=json", "-ar", str(sr), "-ac", str(ch),
         "-f", "f32le", "-"], input=data, capture_output=True)
    mode = _loudnorm_report(second).get("normalization_type")
    if mode not in ("linear", "dynamic"):
        raise ProjectError(tr("음량을 재지 못했어요."))
    # Dynamic processing resamples internally, and its flush can emit a full final block.
    return _fit(np.frombuffer(second.stdout, dtype="<f4").reshape(-1, ch), len(y)), mode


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
    with file_lock(project.root / ".master.lock"):
        yield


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
    recorded = m.get("inputs")
    now = inputs(project)
    if isinstance(recorded, dict) and isinstance(recorded.get("settings"), dict):
        recorded = {**recorded, "bases": recorded.get("bases", []), "settings": _settings(recorded["settings"])}
        if "audio_sha256" not in recorded and "audio_sha256" in now:
            now = {k: v for k, v in now.items() if k != "audio_sha256"}
    return {**m, "out_of_date": recorded != now}


def build(project: Project, allow_stale: bool = False, expected_settings: dict | None = None,
          allowed_stale_marks: list[dict] | None = None,
          expected_choices: list[dict] | None = None) -> dict:
    """Make the 완성본 from the chosen fixes and the app's settings (read once, at the start): master-<id>.wav
    (24-bit), then master.json. The previous one is removed after. A chosen card fix whose mark moved or changed
    since it was made (stale_chosen_marks) is refused unless `allow_stale` (the user chose to keep the old fix
    as made; the 완성본 then notes it as `stale`)."""
    with _building(project):
        frozen = _Frozen(project, capture_app_error=(expected_settings is not None))
        _require_expected_settings(frozen, expected_settings)
        require_chosen_files(chosen(frozen))
        _require_expected_choices(frozen, expected_choices)
        refuse_stale(frozen, allow_stale, allowed_stale_marks=allowed_stale_marks)
        return _build(frozen)


def make_master(project: Project, allow_stale: bool = False, expected_settings: dict | None = None,
                allowed_stale_marks: list[dict] | None = None,
                expected_choices: list[dict] | None = None) -> dict:
    """build() by the name the app and the MCP tool use."""
    return build(project, allow_stale=allow_stale, expected_settings=expected_settings,
                 allowed_stale_marks=allowed_stale_marks,
                 expected_choices=expected_choices)


def _stem_part_of(c: dict) -> str | None:
    stem = c.get("stem")
    if isinstance(stem, dict):
        part = stem.get("part")
        return str(part) if part else None
    if isinstance(stem, str) and stem:
        return stem
    return None


_MAX_I64 = (1 << 63) - 1


def _finite_float(val) -> float | None:
    if type(val) not in (int, float):
        return None
    try:
        out = float(val)
    except (OverflowError, ValueError):
        return None
    return out if math.isfinite(out) else None


def _snapshot_previous_codec_summary(project: Project, old: dict) -> dict | None:
    """Best-effort snapshot of the previous master's matching codec preview; corrupt/incompatible files are skipped."""
    if not isinstance(old, dict) or not old.get("file"):
        return None
    from . import codec as _codec

    try:
        old_codec = read_json(project.root / "codec.json")
    except (OSError, ValueError, ProjectError):
        return None
    if not isinstance(old_codec, dict):
        return None
    schema_v = old_codec.get("schema_version")
    if type(schema_v) is not int or schema_v != _codec.SCHEMA_VERSION:
        return None
    recipe = old_codec.get("recipe")
    if type(recipe) is not int or recipe != _codec.RECIPE:
        return None
    if old_codec.get("master_file") != old.get("file"):
        return None
    old_versions = old_codec.get("versions")
    if not isinstance(old_versions, list):
        return None
    raw_master_tp = old_codec.get("master_tp")
    old_master_tp = _finite_float(raw_master_tp)
    if raw_master_tp is not None and old_master_tp is None:
        return None
    old_inputs = old.get("inputs") if isinstance(old.get("inputs"), dict) else {}
    old_settings = old_inputs.get("settings") if isinstance(old_inputs.get("settings"), dict) else {}
    old_ceiling = _finite_float(old_settings.get("ceiling"))
    old_tps: list[float] = []
    over_count = 0
    overs_samples = 0
    for v in old_versions:
        if not isinstance(v, dict):
            return None
        overs = v.get("overs")
        if overs is None:
            v_samples = 0
        elif isinstance(overs, dict):
            raw_samples = overs.get("samples", 0)
            if type(raw_samples) is not int or raw_samples < 0 or raw_samples > _MAX_I64:
                return None
            v_samples = raw_samples
        else:
            return None
        overs_samples += v_samples
        if overs_samples > _MAX_I64:
            return None
        raw_tp = v.get("tp")
        tp_val = _finite_float(raw_tp)
        if raw_tp is not None and tp_val is None:
            return None
        if tp_val is not None:
            old_tps.append(tp_val)
        if (old_ceiling is not None and tp_val is not None and tp_val > old_ceiling) or v_samples > 0:
            over_count += 1
    worst_tp = max(old_tps) if old_tps else None
    old_loud = old.get("loudness") if isinstance(old.get("loudness"), dict) else {}
    old_after = old_loud.get("after") if isinstance(old_loud.get("after"), dict) else {}
    old_master_i = _finite_float(old_after.get("i"))
    return {
        "master_file": old_codec.get("master_file"),
        "ceiling": old_ceiling,
        "master_i": old_master_i,
        "master_tp": old_master_tp,
        "worst_tp": round(worst_tp, 2) if worst_tp is not None else None,
        "over_ceiling_count": over_count,
        "overs_samples": overs_samples,
    }


def _build(live: Project | _Frozen) -> dict:
    """build() under the lock."""
    project = live if isinstance(live, _Frozen) else _Frozen(live)
    sr = int(project.meta["sample_rate"])
    inp = inputs(project)
    s = inp["settings"]
    warnings = check(project)
    y, members, x = _composite(project)
    own = _ranges(members)
    # the fixes together, before the song pass: each was checked alone, but two side by side can still
    # change notes or leave a step between them
    intended: list[dict] = []
    seen_intended: set[tuple] = set()
    for c in members:
        for it in (c.get("intended") or []):
            if not isinstance(it, dict) or "start" not in it or "end" not in it:
                continue
            key = (round(float(it["start"]), 3), round(float(it["end"]), 3),
                   round(float(it.get("cents") or 0.0), 2), round(float(it.get("shift_ms") or 0.0), 2))
            if key not in seen_intended:
                seen_intended.add(key)
                intended.append(it)
    checks = {"melody": melody_check(x, y, sr, own, intended=intended or None),
              "seams": seam_check(x, y, sr, own)} if own else None
    if checks and checks["melody"]["kept"] is False and not any(w["key"] == "melody" for w in warnings):
        differs = checks["melody"].get("differs") or []
        warnings.append({"key": "combined", "marks": [], **({"at": differs[0]} if differs else {})})
    del x
    y, lag = song_pass(y, sr, s, skip_spans=own)
    before = measure(y, sr)
    mode = s["loudness_mode"]
    dynamic = s["loudness"] and mode == "loudnorm_dynamic"
    limit_mode = s["loudness"] and mode == "true_peak_limit"
    norm = _loudnorm_dynamic(y, sr, s) if dynamic and before["i"] is not None and len(y) >= 0.5 * sr else None
    effective_mode, gain, stopped, max_gr_db, max_gr_time_s, gr_peaks = "gain", 0.0, False, None, None, []
    if limit_mode and before["i"] is not None and len(y) > 0:
        y, lim_info = true_peak_limit(y, sr, s["target"], s["ceiling"], before_lufs=before["i"], max_gain_db=MAX_GAIN)
        effective_mode = "true_peak_limit"
        max_gr_db = lim_info.get("max_gr_db")
        max_gr_time_s = lim_info.get("max_gr_time_s")
        gr_peaks = lim_info.get("gr_peaks") or []
    elif norm is None:
        gain, stopped = loudness_gain(before, s, float(np.abs(y).max()) if len(y) else 0.0)
        if gain:
            y = (y.astype(np.float64) * 10 ** (gain / 20)).astype(np.float32)
    else:
        y, effective_mode = norm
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
    wav_path = project.root / rel
    ch = int(y.shape[1])
    n_samples = len(y)
    try:
        encode(y, wav_path, sr)
        del y
        after = measure(wav_path, sr)          # measure the actual 24-bit release WAV
        tp_after = after.get("tp")
        target_met = not s["loudness"] or (
            after["i"] is not None
            and abs(after["i"] - s["target"]) <= 0.35
            and tp_after is not None
            and tp_after <= s["ceiling"] + 0.15
        )
        if dynamic:
            gain = round(after["i"] - before["i"], 2) if after["i"] is not None and before["i"] is not None else 0.0
            stopped = not target_met
        elif effective_mode == "true_peak_limit":
            gain = round(after["i"] - before["i"], 2) if after["i"] is not None and before["i"] is not None else 0.0
            stopped = False
        y_release = decode(wav_path, sr, ch)
        diagnostics = master_diagnostics(y_release, sr, after=after)
        del y_release
        stems_data = read_json(project.root / "stems.json") or {}
        has_stems = isinstance(stems_data, dict) and bool(stems_data.get("parts"))
        closure_ids: set[str] = set()
        closure: list[dict] = []
        for c in members:
            for cid in [c["id"], *_ancestors(c, by_id)]:
                if cid not in closure_ids and cid in by_id:
                    closure_ids.add(cid)
                    closure.append(by_id[cid])
        used_stems = sorted({p for c in closure if (p := _stem_part_of(c))})
        cand_provs: list[dict] = []
        for c in closure:
            if isinstance(c.get("stem_provenance"), dict):
                cand_provs.append(c["stem_provenance"])
            elif _stem_part_of(c) is not None and has_stems:
                cand_provs.append(stems.provenance_snapshot(project, data=stems_data))

        stem_provenance = None
        if cand_provs:
            tier = models.most_restrictive_tier(models.classify_license(p) for p in cand_provs)
            primary = max(cand_provs, key=lambda p: models._TIER_SEVERITY.get(models.classify_license(p), 1))
            distinct_sources: list[dict] = []
            seen_sources: set[tuple] = set()
            for p in cand_provs:
                p_tier = models.classify_license(p)
                key = (p.get("provider"), p.get("model"), p.get("weights_license"), p_tier, p.get("generation"), p.get("runner_id"))
                if key not in seen_sources:
                    seen_sources.add(key)
                    src_entry = {
                        "provider": p.get("provider") or "import",
                        "license_tier": p_tier,
                        "commercial_safe": p_tier == "cleared",
                    }
                    for fk in ("model", "weights_license", "generation", "part", "tool", "runner_id", "terms_url"):
                        if (val := p.get(fk)) is not None:
                            src_entry[fk] = val
                    distinct_sources.append(src_entry)
            stem_provenance = {
                "provider": primary.get("provider") or "import",
                "model": primary.get("model"),
                "weights_license": primary.get("weights_license"),
                "license_tier": tier,
                "commercial_safe": tier == "cleared",
                "used_stems": used_stems,
                "used_in_master": True,
                **{k: primary[k] for k in ("tool", "runner_id", "terms_url") if primary.get(k) is not None},
                **({"sources": distinct_sources} if len(distinct_sources) > 1 else {}),
            }
        elif has_stems:
            s_src = stems_data.get("source") if isinstance(stems_data.get("source"), dict) else {}
            current_tier = models.classify_license(s_src)
            if current_tier in ("author_restricted", "dataset_notice"):
                stem_provenance = {
                    "provider": stems._provider_of(s_src),
                    "model": s_src.get("model"),
                    "weights_license": s_src.get("weights_license"),
                    "license_tier": current_tier,
                    "commercial_safe": False,
                    "used_stems": [],
                    "used_in_master": False,
                }
        previous_codec_summary = _snapshot_previous_codec_summary(project, old)
        out = {
            "schema_version": SCHEMA_VERSION, "created": now_iso(), "file": rel,
            "sample_rate": sr, "channels": ch, "duration": round(n_samples / sr, 3),
            "inputs": inp, "fixes": fixes, "members": [c["id"] for c in members], "changed": own,
            "checks": checks,
            **({"stem_provenance": stem_provenance} if stem_provenance is not None else {}),
            **({"previous_codec_summary": previous_codec_summary} if previous_codec_summary is not None else {}),
            "song_pass": {"filters": [f for on, f in ((s["denoise"], DENOISE), (s["soften"], SOFTEN),
                                                    (s.get("polish"), "polish")) if on],
                          "delay_samples": lag},
            "loudness": {"on": s["loudness"], "target": s["target"], "ceiling": s["ceiling"], "before": before,
                         "gain_db": gain, "after": after, "stopped_by_peak": stopped, "mode": mode,
                         "effective_mode": effective_mode, "target_met": target_met,
                         "lra_before": before.get("lra"), "lra_after": after.get("lra"),
                         **({"max_gr_db": max_gr_db} if max_gr_db is not None else {}),
                         **({"max_gr_time_s": max_gr_time_s} if max_gr_time_s is not None else {}),
                         **({"gr_peaks": gr_peaks} if gr_peaks else {})},
            "diagnostics": diagnostics,
            "warnings": warnings,
        }
        write_json(project.root / "master.json", out)
    except BaseException:
        # not published (unless the rename happened before the stop): the old 완성본 and its preview stay
        if (read_json(project.root / "master.json") or {}).get("file") != rel:
            wav_path.unlink(missing_ok=True)
        raise
    if old.get("file") and old["file"] != rel:
        try:
            old_path = safe_project_path(project.root, old["file"])
            if old_path.parent == _os.resolve(project.root):
                old_path.unlink(missing_ok=True)
        except (ProjectError, OSError):      # published already: an old file that won't go or points outside is left
            pass
    from .codec import clear

    clear(project)      # a codec preview of the old master would not line up with the new one (until this
    return out          # runs, its master_file already says it is another 완성본's)


# -- export ---------------------------------------------------------------------------------------
def _safe(name: str) -> str:
    """A title as a file and folder name every system takes: composed Unicode, none of the characters
    Windows forbids, no dot or space at either end, and not a Windows device name (CON, NUL, COM1...)."""
    s = re.sub(r"[\\/:*?\"<>|\x00-\x1f]+", "", _os.nfc(name)).strip().strip(".")
    s = re.sub(r"\s+", "-", s)[:80].rstrip(".") or "song"
    return f"{s}-song" if _os.reserved_name(s) else s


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
        r = _os.run(["git", "-C", str(Path(__file__).resolve().parent), "rev-parse", "--short", "HEAD"],
                           capture_output=True, text=True, timeout=5)
        out["commit"] = r.stdout.strip() or None
    except Exception:  # noqa: BLE001 - no git
        out["commit"] = None
    try:
        r = _os.run([ffmpeg(), "-hide_banner", "-version"], capture_output=True, text=True, timeout=10)
        out["ffmpeg"] = r.stdout.split("\n", 1)[0].removeprefix("ffmpeg version ").split(" ")[0] or None
    except Exception:  # noqa: BLE001
        out["ffmpeg"] = None
    return out


def _rpp_string(value: str) -> str:
    """Quote a single REAPER field using one of its three quote delimiters."""
    value = " ".join(value.replace("\x00", " ").splitlines())
    for quote in ('"', "'", "`"):
        if quote not in value:
            return f"{quote}{value}{quote}"
    return "`" + value.replace("`", "'") + "`"


def _reaper_bpm(project: Project) -> float:
    audio = project.audio_path
    if not audio.is_file():
        return 120.0
    actual_sha = None
    for filename in ("tempo.json", "beats.json"):
        path = project.root / filename
        if path.is_symlink():
            continue
        try:
            tempo = read_json(path)
        except (OSError, ValueError):
            continue
        if not isinstance(tempo, dict):
            continue
        bpm = tempo.get("bpm")
        if type(bpm) not in (int, float) or not math.isfinite(bpm) or bpm <= 0:
            continue
        sha = tempo.get("audio_sha256")
        if sha is not None:
            if actual_sha is None:
                with audio.open("rb") as f:
                    actual_sha = hashlib.file_digest(f, "sha256").hexdigest()
            if sha == actual_sha:
                return bpm
        elif filename == "tempo.json" and tempo.get("audio", audio.name) == project.meta["audio"]:
            if path.stat().st_mtime_ns >= audio.stat().st_mtime_ns:
                return bpm
    return 120.0


def _rpp_track(title: str, wav: str, duration: float, *, muted: bool) -> list[str]:
    return [f"  <TRACK {{{uuid.uuid4()}}}", f"    NAME {_rpp_string(title)}", f"    SEL {int(not muted)}",
            "    MAINSEND 1 0", "    <ITEM", "      POSITION 0", f"      LENGTH {duration:.12f}", "      LOOP 0",
            f"      MUTE {int(muted)} 0", "      <SOURCE WAVE", f"        FILE {_rpp_string(wav)}", "      >",
            "    >", "  >"]


def _write_reaper(project: Project, folder: Path, wav: str, duration: float, st_lines: list[list[dict]]) -> list[str]:
    rows = ["<REAPER_PROJECT 0.1", "  TIMELOCKMODE 0", "  TEMPOENVLOCKMODE 0",
            f"  TEMPO {_reaper_bpm(project):.12g} 4 4"]
    marks = project.marks
    for n, mark in enumerate(marks, 1):
        start = mark.get("start")
        if type(start) not in (int, float) or not math.isfinite(start):
            continue
        time = min(duration, max(0.0, start))
        label = mark.get("note") or mark.get("kind") or f"Marker {n}"
        rows.append(f"  MARKER {n} {time:.12f} {_rpp_string(label)} 0")
    lines = (ln for stanza in st_lines for ln in stanza)
    for n, (section, group) in enumerate(groupby(lines, key=lambda ln: ln["section"]), len(marks) + 1):
        section_lines = list(group)
        start = min(duration, section_lines[0]["s"])
        end = min(duration, max(ln["e"] for ln in section_lines))
        if section and end > start:
            rows += [f"  MARKER {n} {start:.12f} {_rpp_string(section)} 1 0 1 R {{{uuid.uuid4()}}} 0",
                     f'  MARKER {n} {end:.12f} "" 1']

    rows += _rpp_track(project.meta["title"], wav, duration, muted=False)
    written = []
    stems_dir = project.root.resolve() / "stems"
    manifest = read_json(project.root / "stems.json") or {}
    for stem in manifest.get("parts", []):
        part, file = stem.get("part"), stem.get("file")
        if not isinstance(part, str) or not re.fullmatch(r"[\w-]+", part) or not file:
            continue
        try:
            source = safe_project_path(project.root, file, allowed_subdirs=("stems",))
        except ProjectError:
            continue
        rel = f"stems/{part}.wav"
        if source.parent != stems_dir or source.suffix.lower() != ".wav" or not source.is_file() or rel in written:
            continue
        (folder / "stems").mkdir(exist_ok=True)
        shutil.copyfile(source, folder / rel)
        rows += _rpp_track(stems.PARTS.get(part, stem.get("name") or part), rel, duration, muted=True)
        written.append(rel)
    rpp = Path(wav).with_suffix(".rpp").name
    (folder / rpp).write_text("\n".join(rows + [">", ""]), encoding="utf-8", newline="\n")
    return [rpp, *written]


EXPORT_FORMATS = (None, "wav", "alac", "aac")


def _encode_export_audio(wav_src: Path, folder: Path, name: str, sr: int, ch: int, export_format: str) -> str:
    """Encode an additional Apple delivery file (24-bit ALAC or ADM AAC-256) alongside the release WAV.
    macOS uses Apple's afconvert. Where there is none (Windows), ffmpeg's own encoders stand in: its ALAC is
    lossless all the same (24-bit from the 24-bit WAV), its AAC is not Apple's encoder and writes no Sound
    Check tag."""
    import os

    afconvert = _os.AFCONVERT
    has_af = bool(afconvert) and os.access(afconvert, os.X_OK)
    if export_format == "alac":
        out_name = f"{name}-alac.m4a"
        out_path = folder / out_name
        cmd = ([afconvert, str(wav_src), "-d", "alac", "-f", "m4af", str(out_path)]
               if has_af else [ffmpeg(), "-v", "error", "-y", "-i", str(wav_src), "-c:a", "alac", str(out_path)])
        _os.run(cmd, check=True, capture_output=True)
        return out_name
    out_name = f"{name}-aac.m4a"
    out_path = folder / out_name
    rate = min(sr, 48000)
    src_arg = wav_src
    mono_tmp: Path | None = None
    if ch == 1:
        # mono goes in as equal-power stereo (-3.01 dB on each side) made here, on either path: the same
        # level from both encoders, not whatever an encoder's own upmix does
        mono_tmp = folder / f".{name}-mono-st.wav"
        encode(np.repeat(decode(wav_src, sr, 1) * np.float32(2 ** -0.5), 2, axis=1), mono_tmp, sr, float32=True)
        src_arg = mono_tmp
    if has_af:
        fmt = "aac" if rate == sr else f"aac@{rate}"
        cmd = [afconvert, str(src_arg), "-d", fmt, "-f", "m4af", "-b", "256000", "-q", "127", "-s", "2"]
        if rate != sr:
            cmd += ["-r", "127", "--src-complexity", "bats"]
        cmd += ["--soundcheck-generate", "--media-kind", "Music", str(out_path)]
    else:
        cmd = [ffmpeg(), "-v", "error", "-y", "-i", str(src_arg), "-ac", "2", "-ar", str(rate),
               "-c:a", "aac", "-b:a", "256k", str(out_path)]
    try:
        _os.run(cmd, check=True, capture_output=True)
    finally:
        if mono_tmp is not None:
            _os.unlink(mono_tmp)
    return out_name


def export(project: Project, dest: str | Path, export_daw: str | None = None,
           export_format: str | None = None, allow_stale: bool = False,
           expected_settings: dict | None = None,
           allowed_stale_marks: list[dict] | None = None,
           expected_choices: list[dict] | None = None) -> dict:
    """Write `<dest>/<title>-<date>/`: the 완성본 WAV (plus optional ALAC/AAC Apple delivery copy), lyrics
    (TXT, LRC, TTML; none without lyrics) and how it was made (README.md, aftertake.json). Makes the 완성본
    first when there is none or it is out of date. `export_daw="reaper"` adds a REAPER project with markers,
    lyric regions and the project's stems. `export_format` may be None/"wav", "alac", or "aac".
    Refused, like build(), while a chosen card fix is stale, unless `allow_stale`; also when the 완성본 is
    current (one made earlier with allow_stale is not exported without it)."""
    if export_daw not in (None, "reaper"):
        raise ProjectError(tr("지원하지 않는 DAW 형식이에요: {format}", format=export_daw))
    if export_format not in EXPORT_FORMATS:
        raise ProjectError(tr("지원하지 않는 오디오 형식이에요: {format}", format=export_format))
    base = Path(dest).expanduser()
    if not base.is_dir():
        raise ProjectError(tr("폴더가 없어요: {path}", path=base))
    with _building(project):
        frozen = _Frozen(project, capture_app_error=(expected_settings is not None))
        _require_expected_settings(frozen, expected_settings)
        require_chosen_files(chosen(frozen))
        _require_expected_choices(frozen, expected_choices)
        refuse_stale(frozen, allow_stale, allowed_stale_marks=allowed_stale_marks)
        st = status(frozen)
        m = _build(frozen) if st is None or st["out_of_date"] else {k: v for k, v in st.items() if k != "out_of_date"}
        return _export(frozen, base, m, export_daw, export_format)


def export_master(project: Project, dest: str | Path, export_daw: str | None = None,
                  export_format: str | None = None, allow_stale: bool = False,
                  expected_settings: dict | None = None,
                  allowed_stale_marks: list[dict] | None = None,
                  expected_choices: list[dict] | None = None) -> dict:
    """export() by the name the app and the MCP tool use."""
    return export(project, dest, export_daw=export_daw, export_format=export_format,
                  allow_stale=allow_stale, expected_settings=expected_settings,
                  allowed_stale_marks=allowed_stale_marks,
                  expected_choices=expected_choices)


def _export(project: Project, base: Path, m: dict, export_daw: str | None,
            export_format: str | None = None) -> dict:
    title = project.meta["title"]
    name = _safe(title)
    day = datetime.now().strftime("%Y-%m-%d")
    tmp = base / f".{name}-{day}.{uuid.uuid4().hex[:6]}.tmp"
    tmp.mkdir()
    try:
        wav = f"{name}.wav"
        shutil.copyfile(safe_project_path(project.root, m["file"]), tmp / wav)
        written = [wav]
        if export_format in ("alac", "aac"):
            written.append(_encode_export_audio(tmp / wav, tmp, name, int(m["sample_rate"]),
                                                int(m["channels"]), export_format))
        duration = m["duration"]
        if export_daw == "reaper":
            with wave.open(str(tmp / wav), "rb") as audio:
                duration = audio.getnframes() / audio.getframerate()
        st_lines = stanzas(project, duration)
        if st_lines:
            for fname, text in (("lyrics.txt", lyrics_txt(st_lines)), ("lyrics.lrc", lyrics_lrc(st_lines, title)),
                                ("lyrics.ttml", lyrics_ttml(st_lines, duration))):
                (tmp / fname).write_text(text, encoding="utf-8", newline="\n")
                written.append(fname)
        if export_daw == "reaper":
            written.extend(_write_reaper(project, tmp, wav, duration, st_lines))
        record = {**m, "exported": now_iso(), "title": title, "project": project.meta["slug"],
                  "lyrics_offset": project.lyrics_offset, "versions": versions(), "files": written}
        if cp := _codec_record(project, m["file"]):
            record["codec_preview"] = cp
        write_json(tmp / "aftertake.json", record)
        (tmp / "README.md").write_text(readme(record), encoding="utf-8", newline="\n")
        # the first free <name>-<date>(-k): an export from elsewhere (an AI) can take a name at the same time,
        # and a rename onto a folder that has files fails, so the next number is tried
        k = 1
        while True:
            folder = base / (f"{name}-{day}" if k == 1 else f"{name}-{day}-{k}")
            if not folder.exists():
                try:
                    _os.rename(tmp, folder)      # waits out a scanner holding a file just written (Windows)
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
    sp_ff = [x for x in sp if x != "polish"]
    sp_lines = []
    if sp_ff:
        sp_lines.append("- ffmpeg " + ", ".join(f"`{x}`" for x in sp_ff)
                        + (f" (delay of {r['song_pass']['delay_samples']} samples removed)"
                           if r["song_pass"]["delay_samples"] else ""))
    if "polish" in sp:
        sp_lines.append("- `polish` (zero-lag NumPy dynamic glare, HF Side coherence, and slew polish)")
    rows += ["", "## Song pass", "", *(sp_lines if sp_lines else ["- None."]),
             "", "## Loudness", ""]
    if L["on"]:
        rows.append(f"- Target {L['target']:g} LUFS, ceiling {L['ceiling']:g} dBTP: gain {L['gain_db']:+.2f} dB from "
                    f"{L['before']['i']} LUFS, {L['before']['tp']} dBTP."
                    + (" The ceiling stopped it before the target."
                       if L["stopped_by_peak"] and L.get("mode", "gain") == "gain" else ""))
    else:
        rows.append("- Off." + (f" Gain {L['gain_db']:+.2f} dB so nothing clips." if L["gain_db"] else ""))
    rows.append(f"- Mode `{L.get('mode', 'gain')}` with `{L.get('effective_mode', 'gain')}` processing."
                + (f" Max gain reduction {L['max_gr_db']:.2f} dB." if L.get("max_gr_db") is not None else "")
                + (f" Target {'met' if L['target_met'] else 'missed'}." if "target_met" in L else ""))
    words = {"unchosen": "Fixed versions there, none chosen (left as the original): markers",
             "missing": "The chosen fixed version was gone (left out): markers",
             "melody": "The chosen fix may have moved notes: markers",
             "base": "Built on a fix the other marker did not choose (only its own change went in): markers",
             "loose": "Built on a whole-song fixed version (that whole-song change did not go in): markers",
             "remade": "Built on a fixed version that is gone or was made again: markers",
             "overlap": "Two fixes change the same place (both went in): markers",
             "stale": "Effect fix kept as made at an earlier marker place or setting (chosen on purpose): markers",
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
    if spv := r.get("stem_provenance"):
        used = ", ".join(spv.get("used_stems") or []) or "none directly in fixes"
        lic = f" ({spv['weights_license']})" if spv.get("weights_license") else ""
        model_info = f" `{spv['model']}`" if spv.get("model") else ""
        tier = models.classify_license(spv)
        notice_map = {
            "author_restricted": " — research/non-commercial weights notice (#327 / MUSDB18) applies.",
            "dataset_notice": " — open weights trained on non-commercial dataset(s) (MUSDB18 / MoisesDB); review before commercial release.",
            "unverified": " — unverified external stem provenance; confirm commercial rights independently.",
            "cleared": "",
        }
        notice = notice_map.get(tier, "")
        rows += ["", "## Stems", "",
                 f"- Source `{spv.get('provider')}`{model_info}{lic}; stems used: {used}{notice}"]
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
