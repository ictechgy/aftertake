"""AI-made markers: add_marks writes ai_marks.json (engine-owned); the app takes the entries into marks.json and
writes a receipt per entry (`taken_ai_marks`). Tools that take a mark_id resolve AI ids through find_mark."""
import asyncio
import itertools
import os
import re
import threading
import time
from pathlib import Path

import numpy as np
import pytest

from aftertake_engine import ai_marks as AM
from aftertake_engine import candidates as C
from aftertake_engine.project import Project, ProjectError, decode, encode, read_json, write_json

SR = 48000
APP = ["ai_marks", "numbers"]


def _m(id, start, end, **kw):
    return {"id": id, "start": start, "end": end, "kind": "noise", "note": "", "amount": "normal",
            "keep": ["melody", "timing"], "status": "open", "created": "", "updated": "", **kw}


@pytest.fixture
def project(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    root = tmp_path / "p"
    rng = np.random.default_rng(0)
    encode((rng.standard_normal((6 * SR, 2)) * 0.1).astype(np.float32), root / "audio.wav", SR)
    write_json(root / "project.json", {"schema_version": 1, "title": "t", "slug": "p", "audio": "audio.wav",
                                       "sample_rate": SR, "channels": 2, "duration": 6.0,
                                       "source": {"song_dir": "/x", "audio": "audio.wav", "imported_at": ""}})
    write_json(root / "marks.json", {"schema_version": 1, "marks": [_m("m1", 1.0, 1.2)]})
    write_json(root / "lyrics.json", {"lines": []})
    write_json(root / "stems.json", {"schema_version": 1, "parts": [
        {"part": "vocals", "name": "보컬", "file": "stems/vocals.wav", "fix": True},
        {"part": "drums", "name": "드럼", "file": "stems/drums.wav", "fix": False},
        {"part": "bass", "name": "베이스", "silent": True, "fix": True}]})      # no audio: not fixable
    return Project(root)


def _session(project, **kw):
    write_json(project.root / "session.json", {"pid": os.getpid(), "playhead": 0.0, **kw})


def _fake_app(project, decide):
    """The app's side: once entries appear, put the new marks and a receipt per entry in one marks.json write.
    decide(entry) -> "add", the id of the mark it duplicates, or "" to refuse it."""
    def run():
        end = time.monotonic() + 5
        while time.monotonic() < end:
            es = AM.entries(project)
            if es:
                data = read_json(project.root / "marks.json")
                taken = data.setdefault("taken_ai_marks", {})
                for e in es:
                    d = decide(e)
                    if d == "add":
                        data["marks"].append(_m(e["id"], e["start"], e["end"], note=e["note"], source="ai"))
                        data["marks"].sort(key=lambda m: m["start"])
                    taken[e["id"]] = e["id"] if d == "add" else d
                write_json(project.root / "marks.json", data)
                return
            time.sleep(0.02)

    th = threading.Thread(target=run)
    th.start()
    return th


def test_bad_entries_are_refused_with_a_reason_and_nothing_is_written(project):
    bad = [
        {"start": -0.1, "end": 0.5},                                  # before the song
        {"start": 5.0, "end": 6.5},                                   # past its end (6 s)
        {"start": 2.0, "end": 1.0},                                   # end before start
        {"end": 1.0},                                                 # no start
        {"start": "1.0"},                                             # not a number
        {"start": True},                                              # a bool is no time
        {"start": 1.0, "kind": "click"},                              # unknown kind: refused, not defaulted
        {"start": 1.0, "note": 3},                                    # note must be text
        {"start": 1.0, "end": 1.5, "fmin": 500},                      # half a band
        {"start": 1.0, "fmin": 500, "fmax": 900},                     # a band on a point
        {"start": 1.0, "end": 1.5, "fmin": 10, "fmax": 900},          # under 20 Hz
        {"start": 1.0, "end": 1.5, "fmin": 900, "fmax": 24001},       # over sample_rate / 2
        {"start": 1.0, "end": 1.5, "fmin": 900.4, "fmax": 899.6},     # both 900 Hz once rounded
        {"start": 1.0, "end": 1.5, "fmin": "500", "fmax": 900},       # a band in numbers
        {"start": 1.0, "end": 1.5, "stem": "drums"},                  # listen-only part
        {"start": 1.0, "end": 1.5, "stem": "bass"},                   # a part without audio
        {"start": 1.0, "end": 1.5, "stem": "guitar"},                 # no such part
        {"start": 1.0, "end": 1.5, "pitch": 64, "pitch_part": "vocals"},   # marks on one note are the app's
        "1.0",                                                        # not an entry
    ]
    out = AM.add_marks(project, bad)
    assert len(out) == len(bad)
    assert all(r["status"] == "rejected" and r["id"] is None and r["reason"] for r in out)
    why = [r["reason"] for r in out]
    assert "곡 길이" in why[0] and "곡 길이" in why[1] and "앞" in why[2]
    assert all("초(숫자)" in w for w in why[3:6])
    assert "kind" in why[6] and "click" in why[6] and "note" in why[7]
    assert "함께" in why[8] and "구간" in why[9] and all("20Hz" in w and "24000Hz" in w for w in why[10:13])
    assert "Hz(숫자)" in why[13]
    assert all("고칠 수 있는 스템: vocals" in w for w in why[14:17]) and "음표" in why[17]
    assert out[1]["start"] == 5.0 and out[1]["end"] == 6.5                 # echoed for the AI to match up
    assert not (project.root / "ai_marks.json").exists()


def test_a_huge_number_is_one_refused_entry_not_a_failed_call(project):
    """A time or band too large to scale (x 10^4) or to turn into a float is refused like any bad entry: the
    entries next to it still go through, and through MCP the AI gets the reasons, not "Error executing tool"."""
    from aftertake_engine import mcp_server as M

    out = AM.add_marks(project, [
        {"start": 2.0},
        {"start": 1e305},                                             # past the largest float once x 10^4
        {"start": 1.0, "end": 1e305},
        {"start": -1e305},
        {"start": 10 ** 305},                                         # an integer that turns into 1e305
        {"start": 10 ** 400},                                         # an integer no float holds
        {"start": 1.0, "end": 1.5, "fmin": 500, "fmax": 10 ** 400},
        {"start": 5.0, "end": 6.00004},                               # rounds onto the song's end: kept
    ])
    assert [r["status"] for r in out] == ["pending"] + ["rejected"] * 6 + ["pending"]
    why = [r["reason"] for r in out[1:7]]
    assert all("곡 길이" in w for w in why[:4]) and "초(숫자)" in why[4] and "Hz(숫자)" in why[5]
    assert [(e["start"], e["end"]) for e in AM.entries(project)] == [(2.0, 2.0), (5.0, 6.0)]
    res = asyncio.run(M.mcp.call_tool("add_marks", {"project": "p", "marks": [
        {"start": 3.0}, {"start": 1e305}, {"start": 10 ** 400}]}))
    assert not res.is_error
    got = res.structured_content["result"]
    assert [r["status"] for r in got] == ["pending", "rejected", "rejected"]
    assert "곡 길이" in got[1]["reason"] and "초(숫자)" in got[2]["reason"]


def test_an_entry_that_is_no_object_is_refused_on_its_own_through_mcp(project):
    """MCP checks a call's arguments against the tool's types before add_marks runs: with the entries typed as
    objects, one null or string among them failed the whole call ("Error executing tool") and nothing was written.
    Each is refused on its own instead, with the reason, and the entries next to it go through."""
    from aftertake_engine import mcp_server as M

    res = asyncio.run(M.mcp.call_tool("add_marks", {"project": "p", "marks": [
        {"start": 2.0}, None, {"start": 3.0, "end": 3.5}, "1.0", 4, [1.0, 1.5]]}))
    assert not res.is_error
    got = res.structured_content["result"]
    assert [r["status"] for r in got] == ["pending", "rejected", "pending"] + ["rejected"] * 3
    assert all("꼴로" in r["reason"] and r["id"] is None for r in got if r["status"] == "rejected")
    assert [(e["start"], e["end"]) for e in AM.entries(project)] == [(2.0, 2.0), (3.0, 3.5)]


def test_an_entry_is_stored_with_the_apps_defaults(project):
    out = AM.add_marks(project, [
        {"start": 2.123456, "end": 2.5, "kind": "noise", "note": "칙 소리\n둘째 줄", "fmin": 3000.4,
         "fmax": 7999.5, "stem": "vocals", "amount": "hard", "requested": "now"},
        {"start": 4.0, "end": None, "note": None},
    ])
    data = read_json(project.root / "ai_marks.json")
    assert data["schema_version"] == 1
    a, b = data["marks"]
    assert a == {"id": out[0]["id"], "start": 2.1235, "end": 2.5, "kind": "noise", "note": "칙 소리\n둘째 줄",
                 "amount": "normal", "keep": ["melody", "timing"], "fmin": 3000.0, "fmax": 8000.0,
                 "stem": "vocals", "created": a["created"]}                # halves round up, as the app rounds
    assert re.fullmatch(r"m[0-9a-f]{8}", a["id"]) and a["id"] != b["id"] and "." in a["created"]
    assert b == {"id": out[1]["id"], "start": 4.0, "end": 4.0, "kind": "other", "note": "", "amount": "normal",
                 "keep": ["melody", "timing"], "created": b["created"]}
    assert out[0] == {"id": a["id"], "status": "pending", "start": 2.1235, "end": 2.5,
                      "reason": "앱에서 이 곡을 열면 마커가 생겨요"}


def test_the_same_spot_is_not_marked_twice(project):
    write_json(project.root / "marks.json", {"schema_version": 1, "marks": [
        _m("m1", 1.0, 1.2), _m("m2", 4.0, 4.3, pitch=64, pitch_part="vocals")]})
    (first,) = AM.add_marks(project, [{"start": 3.0, "end": 3.4, "fmin": 500, "fmax": 900}])
    out = AM.add_marks(project, [
        {"start": 1.005, "end": 1.195},                                # m1, both ends within 10 ms
        {"start": 1.0, "end": 1.2, "fmin": 500, "fmax": 900},           # m1's range with a band: another mark
        {"start": 1.0, "end": 1.2, "stem": "vocals"},                   # on one instrument: another mark
        {"start": 3.004, "end": 3.396, "fmin": 500.3, "fmax": 899.8},  # the pending one (same band, rounded)
        {"start": 5.0, "end": 5.5},
        {"start": 5.009, "end": 5.491},                                # the entry before it, in this call
        {"start": 4.0, "end": 4.3},                                    # m2 was made on a note: not the same
        {"start": 1.0, "end": 1.215},                                  # m1's end is 15 ms off: not the same
    ])
    assert out[0] == {"id": "m1", "status": "exists", "start": 1.005, "end": 1.195, "number": 1}
    assert [r["status"] for r in out] == ["exists", "pending", "pending", "exists", "pending", "exists",
                                          "pending", "pending"]
    assert out[3]["id"] == first["id"] and "number" not in out[3]       # pending: no 마커 N yet
    assert out[5]["id"] == out[4]["id"]
    assert [e["id"] for e in AM.entries(project)] == [first["id"]] + [out[i]["id"] for i in (1, 2, 4, 6, 7)]


def test_overlapping_marks_are_named_but_not_refused(project):
    write_json(project.root / "marks.json", {"schema_version": 1, "marks": [
        _m("m1", 1.0, 1.2), _m("m2", 2.0, 2.0)]})                     # m2 is a point
    (pend,) = AM.add_marks(project, [{"start": 3.0, "end": 4.0}])
    out = AM.add_marks(project, [
        {"start": 1.1, "end": 1.9},       # m1
        {"start": 3.5},                   # a point inside the pending entry
        {"start": 4.0, "end": 4.5},       # only touches the pending entry's end
        {"start": 2.0, "end": 2.5},       # m2 sits on its edge
        {"start": 0.5, "end": 3.2},       # m1, m2, the pending entry, and two of this call's
    ])
    assert all(r["status"] == "pending" for r in out)
    assert out[0]["overlaps"] == ["m1"] and out[1]["overlaps"] == [pend["id"]] and "overlaps" not in out[2]
    assert out[3]["overlaps"] == ["m2"]
    assert out[4]["overlaps"] == ["m1", "m2", pend["id"], out[0]["id"], out[3]["id"]]


def test_ids_are_unique_against_every_source(project, monkeypatch):
    write_json(project.root / "marks.json", {"schema_version": 1, "marks": [_m("m1", 1.0, 1.2)],
                                             "taken_ai_marks": {"mtaken": "m1", "mdup": "mdeleted"}})
    write_json(project.root / "candidates.json", {"schema_version": 1, "candidates": [
        {"id": "c1", "mark_id": "mcand", "file": "candidates/c1.wav", "label": "x", "number": 1}]})
    write_json(project.root / "suggestions.json", {"schema_version": 1, "searches": [{"mark_id": "msugg"}]})
    write_json(project.root / "donors.json", {"schema_version": 1, "searches": [{"mark_id": "mdonor"}]})
    write_json(project.root / "ai_marks.json", {"schema_version": 1, "marks": [
        {"id": "mtaken", "start": 1.0, "end": 1.2}, {"id": "mpend", "start": 5.0, "end": 5.2}]})
    tries = iter(["m1", "mtaken", "mdup", "mdeleted", "mcand", "msugg", "mdonor", "mpend", "mfree"])
    monkeypatch.setattr(AM, "_new_id", lambda: next(tries))
    (r,) = AM.add_marks(project, [{"start": 3.0}])
    assert r["id"] == "mfree"
    assert [e["id"] for e in AM.entries(project)] == ["mpend", "mfree"]   # the taken entry is dropped


def test_entries_the_app_took_are_dropped_on_the_next_call(project):
    write_json(project.root / "marks.json", {"schema_version": 1, "marks": [_m("m1", 1.0, 1.2),
                                                                            _m("maaaaaaaa", 2.0, 2.5)],
                                             "taken_ai_marks": {"maaaaaaaa": "maaaaaaaa", "mbbbbbbbb": ""}})
    write_json(project.root / "ai_marks.json", {"schema_version": 1, "marks": [
        {"id": "maaaaaaaa", "start": 2.0, "end": 2.5}, {"id": "mbbbbbbbb", "start": 3.0, "end": 3.0},
        {"id": "mcccccccc", "start": 4.0, "end": 4.0}]})
    assert [e["id"] for e in AM.pending(project)] == ["mcccccccc"]
    (r,) = AM.add_marks(project, [{"start": 2.0, "end": 2.5}])          # the mark that entry became
    assert r == {"id": "maaaaaaaa", "status": "exists", "start": 2.0, "end": 2.5, "number": 2}
    assert [e["id"] for e in AM.entries(project)] == ["mcccccccc"]


def test_an_entry_the_app_cannot_read_is_left_out(project):
    """Only a hand edit makes an entry without an id, or with a start or end that is no number. The app skips it
    without a receipt, so it never leaves the file; the tools leave it out too instead of failing on it (every
    listing, and each tool that takes a mark_id), and the next add_marks write drops it. An entry without an end
    is a point, as the app takes it."""
    from aftertake_engine import mcp_server as M

    write_json(project.root / "lyrics.json", {"lines": [{"text": "가", "start": 0.5, "end": 1.0, "words": [
        {"w": "가", "s": 0.5, "e": 1.0, "est": False}]}]})            # a word to compare the bad times with
    write_json(project.root / "ai_marks.json", {"schema_version": 1, "marks": [
        {"id": "mnostart1", "end": 0.6},
        {"id": "mstring01", "start": "soon", "end": 0.6},
        {"id": "mnull0001", "start": None, "end": 0.6},
        {"id": "mbadend01", "start": 0.5, "end": "later"},
        {"id": 7, "start": 0.5}, {"id": "", "start": 0.5}, {"start": 0.5}, "m00000000",
        {"id": "mgood0001", "start": 2.0, "end": 2.5, "kind": "noise", "note": ""},
        {"id": "mnoend001", "start": 3.0, "kind": "noise", "note": ""}]})
    want = [("m1", 1.0, 1.2, None), ("mgood0001", 2.0, 2.5, True), ("mnoend001", 3.0, 3.0, True)]
    assert [(m["id"], m["start"], m["end"], m.get("pending")) for m in M.get_marks("p")] == want
    assert [(m["id"], m["start"], m["end"], m.get("pending")) for m in M.get_project("p")["marks"]] == want
    for bad in ("mnostart1", "mstring01", "mnull0001", "mbadend01"):
        with pytest.raises(ProjectError, match="마커가 없어요"):
            AM.find_mark(project, bad)
    assert M.extract_region("p", mark_id="mnoend001", pad=0.5)["offset"] == 2.5
    (r,) = AM.add_marks(project, [{"start": 4.0}])
    assert [e["id"] for e in read_json(project.root / "ai_marks.json")["marks"]] == ["mgood0001", "mnoend001", r["id"]]


def test_without_the_app_on_this_song_they_stay_pending_at_once(project):
    def one(start):
        t0 = time.monotonic()
        (r,) = AM.add_marks(project, [{"start": start}])
        assert time.monotonic() - t0 < 0.5 and r["status"] == "pending"
        return r["reason"]

    assert one(1.5) == "앱에서 이 곡을 열면 마커가 생겨요"                       # no session yet
    write_json(project.root / "session.json", {"pid": 999999, "playhead": 0.0, "open": True, "caps": APP})
    assert one(2.0) == "앱에서 이 곡을 열면 마커가 생겨요"                       # the app has quit
    _session(project)
    assert one(2.5) == "앱을 새로 빌드해야 AI 마커를 받아요"                     # a build from before AI marks
    _session(project, open=False, caps=APP)
    assert one(3.0) == "앱에서 이 곡을 열면 마커가 생겨요"                       # the app is on another song


def test_the_app_taking_them_during_the_wait_is_reported(project):
    write_json(project.root / "marks.json", {"schema_version": 1, "marks": [_m("m1", 1.0, 1.2), _m("m2", 4.0, 4.2)]})
    _session(project, open=True, caps=APP)
    th = _fake_app(project, lambda e: {"add": "add", "dup": "m2"}.get(e["note"], ""))
    out = AM.add_marks(project, [{"start": 2.0, "end": 2.5, "note": "add"}, {"start": 3.0, "note": "dup"},
                                 {"start": 5.0, "note": "refuse"}, {"start": 2.003, "end": 2.497}])
    th.join()
    assert [r["status"] for r in out] == ["added", "exists", "rejected", "exists"]
    assert out[0]["number"] == 2 and out[3]["id"] == out[0]["id"] and out[3]["number"] == 2
    assert out[1]["id"] == "m2" and out[1]["number"] == 3                # the duplicate's original, now 마커 3
    assert out[2]["reason"] == "앱이 받지 않았어요" and "number" not in out[2]
    assert AM.add_marks(project, []) == [] and AM.entries(project) == []   # taken entries are dropped


def test_an_app_that_does_not_answer_in_time_leaves_them_pending(project, monkeypatch):
    monkeypatch.setattr(AM, "WAIT", 0.25)
    _session(project, open=True, caps=APP)
    t0 = time.monotonic()
    (r,) = AM.add_marks(project, [{"start": 2.0}])
    assert time.monotonic() - t0 >= 0.25
    assert r["status"] == "pending" and r["reason"] == "앱이 아직 받지 않았어요"


def test_at_most_twenty_per_call(project):
    with pytest.raises(ProjectError, match="20개"):
        AM.add_marks(project, [{"start": 0.1 * i} for i in range(21)])
    assert not (project.root / "ai_marks.json").exists()
    assert [r["status"] for r in AM.add_marks(project, [{"start": 0.1 * i} for i in range(20)])] == ["pending"] * 20


def test_tools_resolve_ai_ids_in_four_cases(project):
    from aftertake_engine import mcp_server as M

    write_json(project.root / "marks.json", {"schema_version": 1, "marks": [
        _m("m1", 1.0, 1.2), _m("morig", 2.0, 2.6, fmin=1000.0, fmax=3000.0)],
        "taken_ai_marks": {"mdup": "morig", "mgone": "mgone", "mrefused": ""}})
    write_json(project.root / "ai_marks.json", {"schema_version": 1, "marks": [
        {"id": "mpend", "start": 3.0, "end": 3.5, "kind": "noise", "note": "", "amount": "normal",
         "keep": ["melody", "timing"], "fmin": 2000.0, "fmax": 4000.0, "created": ""}]})
    orig = decode(project.audio_path, SR, 2)
    f = project.root / "r.wav"
    encode(orig[int(2.0 * SR):int(3.0 * SR)] * 0.7, f, SR)
    add = lambda mark_id: C.add_candidate(project, f, "x", mark_id, offset=2.0, align=False)
    # 1. a mark in marks.json
    assert add("m1")["mark_id"] == "m1"
    # 2. an AI id the app took as a duplicate: the mark it duplicates; one deleted or refused is refused here
    assert add("mdup")["mark_id"] == "morig"
    r = M.extract_region("p", mark_id="mdup", pad=0.5)
    assert r["offset"] == 1.5 and r["band"] == [1000.0, 3000.0]
    for tool in (add, lambda i: M.extract_region("p", mark_id=i)):
        with pytest.raises(Exception, match="사용자가 지운 마커예요"):
            tool("mgone")
        with pytest.raises(Exception, match="앱이 받지 않은 마커예요"):
            tool("mrefused")
    # 3. a pending entry: its own range and band, and the fix keeps the pending id
    made = add("mpend")
    assert made["mark_id"] == "mpend" and made["number"] == 1
    r = M.extract_region("p", mark_id="mpend", pad=0.5)
    assert r["offset"] == 2.5 and r["band"] == [2000.0, 4000.0] and os.path.exists(r["band_path"])
    draft = M.render_chain("p", "mpend", [{"kind": "declick", "on": True, "amount": 0.5}], "AI 초안: 칙 줄임")
    assert draft["mark_id"] == "mpend" and draft["number"] == 2
    assert M.render_chain("p", "mdup", [{"kind": "eq", "on": True, "amount": 0.5}])["mark_id"] == "morig"
    # 4. anything else
    for tool in (add, lambda i: M.extract_region("p", mark_id=i)):
        with pytest.raises(Exception, match="마커가 없어요"):
            tool("mnope")
    # when the app takes the pending one, its fixes are that mark's (same id)
    data = read_json(project.root / "marks.json")
    data["marks"].append(_m("mpend", 3.0, 3.5, fmin=2000.0, fmax=4000.0, source="ai"))
    data["taken_ai_marks"]["mpend"] = "mpend"
    write_json(project.root / "marks.json", data)
    listed = M.get_marks("p")
    assert [(m["id"], m.get("number"), m.get("pending")) for m in listed] == [
        ("m1", 1, None), ("morig", 2, None), ("mpend", 3, None)]


def _region(project):
    """A processed 2-3 s region file (offset 2.0)."""
    orig = decode(project.audio_path, SR, 2)
    f = project.root / "r.wav"
    encode(orig[int(2.0 * SR):int(3.0 * SR)] * 0.7, f, SR)
    return f


def _while_it_renders(monkeypatch, write):
    """Run `write` (the app's marks.json write) once inside add_candidate's render: after it looked the mark up,
    before its locked save."""
    real, done = C.melody_check, []

    def melody_check(*a, **kw):
        if not done:
            done.append(True)
            write()
        return real(*a, **kw)

    monkeypatch.setattr(C, "melody_check", melody_check)


def test_a_fix_goes_to_the_mark_the_app_takes_its_pending_mark_as_while_it_renders(project, monkeypatch):
    """add_candidate looks the mark up when it starts and saves after the render. When the app takes the pending AI
    mark as another mark's duplicate in between, the fix goes to that mark, numbered there: kept under the pending
    id, which never becomes a mark, it sat with the loose fixes (마커 없는 수정본), not under the marker."""
    (e,) = AM.add_marks(project, [{"start": 2.0, "end": 2.5, "kind": "noise"}])   # the app is not running: pending
    f = _region(project)
    data = read_json(project.root / "marks.json")
    data["marks"].append(_m("mB", 2.0, 2.5))          # the user marks the same spot, saved after add_marks looked
    write_json(project.root / "marks.json", data)
    assert C.add_candidate(project, f, "B의 수정", "mB", offset=2.0, align=False)["number"] == 1
    _while_it_renders(monkeypatch, lambda: write_json(project.root / "marks.json",
                                                      {**data, "taken_ai_marks": {e["id"]: "mB"}}))
    made = C.add_candidate(project, f, "AI 수정", e["id"], offset=2.0, align=False)
    assert (made["mark_id"], made["number"]) == ("mB", 2)
    assert [(c["mark_id"], c["number"]) for c in project.candidates] == [("mB", 1), ("mB", 2)]
    assert project.numbering == {"mB": 2}


@pytest.mark.parametrize("meanwhile", ["refused", "gone", "unreadable"])
def test_a_fix_on_a_pending_mark_is_saved_whatever_marks_json_says_by_then(project, monkeypatch, meanwhile):
    """That second look comes after the fix's audio is written, so it never refuses the fix: a receipt that names
    no mark (the app refused the entry; the mark is gone) or a marks.json that does not read keeps the id."""
    (e,) = AM.add_marks(project, [{"start": 2.0, "end": 2.5, "kind": "noise"}])
    data = read_json(project.root / "marks.json")

    def write():
        if meanwhile == "unreadable":
            (project.root / "marks.json").write_text('{"marks": [', encoding="utf-8")    # a hand edit cut short
        else:
            write_json(project.root / "marks.json",
                       {**data, "taken_ai_marks": {e["id"]: "" if meanwhile == "refused" else "mgone"}})

    _while_it_renders(monkeypatch, write)
    made = C.add_candidate(project, _region(project), "AI 수정", e["id"], offset=2.0, align=False)
    assert (made["mark_id"], made["number"]) == (e["id"], 1)
    assert [c["id"] for c in project.candidates] == [made["id"]] and (project.root / made["file"]).exists()


def _bursts(times, sec=6.0):
    """A chord with 40 ms 3-10 kHz bursts at `times` (as test_engine's _song_with_bursts, without the beat)."""
    rng = np.random.default_rng(3)
    t = np.arange(int(sec * SR)) / SR
    x = sum(0.05 * np.sin(2 * np.pi * f * t) for f in (220, 277, 330))
    n = int(0.04 * SR)
    f = np.fft.rfftfreq(n, 1 / SR)
    for k in times:
        spec = np.fft.rfft(rng.standard_normal(n))
        spec[(f < 3000) | (f > 10000)] = 0
        b = np.fft.irfft(spec, n) * np.hanning(n)
        x[int(k * SR):int(k * SR) + n] += 0.15 * b / np.abs(b).max()
    return np.stack([x, x * 0.9], axis=1).astype(np.float32)


def test_find_similar_and_find_donors_take_ai_ids(project):
    from aftertake_engine import mcp_server as M

    encode(_bursts([1.13, 3.61]), project.audio_path, SR)
    (p,) = AM.add_marks(project, [{"start": 1.15, "kind": "noise", "note": "칙"}])
    found = M.find_similar("p", p["id"])
    assert found["mark_id"] == p["id"] and found["algorithm"] == "stand-out-v1"   # no cards: not a tone search
    assert any(abs(s["start"] - 3.63) < 0.03 for s in found["suggestions"])
    assert M.find_donors("p", p["id"])["mark_id"] == p["id"]                       # no lyrics: no donors
    data = read_json(project.root / "marks.json")
    data["taken_ai_marks"] = {p["id"]: "m1"}                                      # the app took it as m1's double
    write_json(project.root / "marks.json", data)
    assert M.find_similar("p", p["id"])["mark_id"] == "m1"
    saved = read_json(project.root / "suggestions.json")["searches"]
    assert [x["mark_id"] for x in saved] == [p["id"], "m1"]


def test_get_marks_numbers_the_marks_and_lists_pending_ones_last(project):
    from aftertake_engine import mcp_server as M

    write_json(project.root / "marks.json", {"schema_version": 1, "marks": [
        _m("m1", 1.0, 1.2), _m("m2", 2.0, 2.2, status="resolved", source="ai"),
        _m("m3", 3.0, 3.2, requested="2026-11-23T10:00:00.000+09:00")]})
    (p,) = AM.add_marks(project, [{"start": 5.0, "note": "AI가 찾은 곳"}])
    out = M.get_marks("p")
    assert [(m["id"], m.get("number"), m["source"]) for m in out] == [
        ("m1", 1, None), ("m2", 2, "ai"), ("m3", 3, None), (p["id"], None, "ai")]
    assert out[3]["pending"] is True and out[3]["note"] == "AI가 찾은 곳" and "words_nearby" in out[3]
    assert [m.get("number") for m in M.get_marks("p", "open")] == [1, 3, None]
    assert [m["number"] for m in M.get_marks("p", "resolved")] == [2]
    assert [m["number"] for m in M.get_marks("p", "requested")] == [3]
    assert [m["number"] for m in M.get_requests("p")[0]["marks"]] == [3]
    assert [m.get("number") for m in M.get_project("p")["marks"]] == [1, 2, 3, None]


@pytest.mark.parametrize("tool", ["get_marks", "get_project"])
def test_an_ai_mark_the_app_takes_during_a_listing_is_listed_once(project, monkeypatch, tool):
    """The app can take an AI mark between any two file reads of a listing. The mark is then listed once: as a
    numbered mark, or still pending. Numbering the marks from a marks.json read made before ai_marks.json was
    read lost it (not a mark yet in that read, and its receipt in the later one). get_project's open marker
    (app_session) has the number its own marks list gives it: counted in another marks.json read, m2 was 3 next
    to a list where it is 2."""
    from aftertake_engine import mcp_server as M

    write_json(project.root / "marks.json", {"schema_version": 1, "marks": [_m("m1", 1.0, 1.2), _m("m2", 4.0, 4.2)]})
    (e,) = AM.add_marks(project, [{"start": 2.0, "end": 2.5, "note": "AI"}])
    _session(project, open_mark="m2", open=True, caps=APP)            # after add_marks: it would wait for the app
    before = read_json(project.root / "marks.json")
    taken = {**before, "marks": [before["marks"][0], _m(e["id"], 2.0, 2.5, note="AI", source="ai"),
                                 before["marks"][1]], "taken_ai_marks": {e["id"]: e["id"]}}
    real = Path.read_text
    for k in itertools.count(1):                    # the app's write lands just before the k-th file read
        write_json(project.root / "marks.json", before)
        reads = 0

        def read_text(path, *a, **kw):
            nonlocal reads
            if path.parent == project.root:
                reads += 1
                if reads == k:
                    write_json(project.root / "marks.json", taken)   # the mark and its receipt in one write
            return real(path, *a, **kw)

        with monkeypatch.context() as mp:
            mp.setattr(Path, "read_text", read_text)
            got = getattr(M, tool)("p")
        listed = got if tool == "get_marks" else got["marks"]
        shown = [(m["id"], m.get("number"), m.get("pending")) for m in listed]
        assert shown in ([("m1", 1, None), (e["id"], 2, None), ("m2", 3, None)],    # a mark by the time it is read
                         [("m1", 1, None), ("m2", 2, None), (e["id"], None, True)]), (k, shown)   # not yet
        if tool == "get_project":
            assert got["app_session"]["open_mark_number"] == {i: n for i, n, _ in shown}["m2"], (k, shown)
        if reads < k:                               # the write came after the call's last read
            break


def test_selection_names_the_open_marker_and_the_apps_caps(project):
    from aftertake_engine import mcp_server as M

    write_json(project.root / "marks.json", {"schema_version": 1, "marks": [_m("m1", 1.0, 1.2), _m("m2", 2.0, 2.2)]})
    _session(project, open_mark="m2", open=True, caps=APP)
    s = M.get_selection("p")
    assert s["open_mark"] == "m2" and s["open_mark_number"] == 2 and s["caps"] == APP and s["open"] is True
    assert M.get_project("p")["app_session"]["open_mark_number"] == 2
    _session(project)                                                   # a build from before these fields
    s = M.get_selection("p")
    assert s["caps"] == [] and "open_mark_number" not in s


def test_the_mcp_tool_and_instructions(project):
    from aftertake_engine import mcp_server as M

    (r,) = M.add_marks("p", [{"start": 2.0, "end": 2.4, "kind": "noise", "note": "칙"}])
    assert r["status"] == "pending" and AM.entries(project)[0]["id"] == r["id"]
    with pytest.raises(Exception, match="20개"):
        M.add_marks("p", [{"start": 0.1 * i} for i in range(21)])
    text = M.mcp.instructions
    assert len(text) <= 3200 and "add_marks" in text and "never write marks.json" in text
    assert "Rules first" in text[:200]
