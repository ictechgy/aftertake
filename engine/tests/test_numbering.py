"""Fix numbers per marker: candidates.json `number` and `numbering`. The golden cases are shared with the app's
tests (NumberingTests.swift), so both give a file the engine has not rewritten yet the same numbers."""
import copy
import json
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import numpy as np
import pytest

from aftertake_engine import candidates as C
from aftertake_engine.project import INT_MAX, Project, decode, encode, read_json, write_json

SR = 48000
CASES = json.loads((Path(__file__).parent / "fixtures" / "numbering_cases.json").read_text(encoding="utf-8"))["cases"]


@pytest.fixture
def project(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    root = tmp_path / "p"
    rng = np.random.default_rng(0)
    encode((rng.standard_normal((6 * SR, 2)) * 0.1).astype(np.float32), root / "audio.wav", SR)
    write_json(root / "project.json", {"schema_version": 1, "title": "t", "slug": "p", "audio": "audio.wav",
                                       "sample_rate": SR, "channels": 2, "duration": 6.0,
                                       "source": {"song_dir": "/x", "audio": "audio.wav", "imported_at": ""}})
    write_json(root / "marks.json", {"schema_version": 1, "marks": [
        {"id": "m1", "start": 1.0, "end": 1.2, "kind": "noise", "note": ""},
        {"id": "m2", "start": 3.0, "end": 3.2, "kind": "noise", "note": ""}]})
    write_json(root / "lyrics.json", {"lines": []})
    return Project(root)


def _region(project, gain=0.7, name="r.wav"):
    """A processed 2-3 s region file (offset 2.0)."""
    orig = decode(project.audio_path, SR, 2)
    f = project.root / name
    encode(orig[int(2.0 * SR):int(3.0 * SR)] * gain, f, SR)
    return f


def _legacy(project):
    """candidates.json as an engine from before fix numbers wrote it: global slots, no numbers."""
    write_json(project.root / "candidates.json", {"schema_version": 1, "candidates": [
        {"id": "a", "slot": 2, "mark_id": "m1", "file": "candidates/a.wav", "label": "a"},
        {"id": "b", "slot": 5, "mark_id": "m2", "file": "candidates/b.wav", "label": "b"},
        {"id": "c", "slot": None, "mark_id": "m1", "file": "candidates/c.wav", "label": "c"},
        {"id": "d", "slot": 1, "mark_id": "m1", "file": "candidates/d.wav", "label": "d"},
        {"id": "e", "slot": 3, "mark_id": None, "file": "candidates/e.wav", "label": "e"},
    ]})


@pytest.mark.parametrize("case", CASES, ids=[c["name"] for c in CASES])
def test_golden_cases(case):
    _check_case(case)


def _check_case(case):
    items = copy.deepcopy(case["candidates"])
    numbering = C.backfill_numbers(items, dict(case["numbering"]))
    assert {c["id"]: c["number"] for c in items} == case["expected"]
    assert all(type(c["number"]) is int for c in items)                  # stored as ints, never 3.0
    assert all(numbering[C.group_of(c)] >= c["number"] for c in items)   # high-water marks cover every number
    again = copy.deepcopy(items)
    assert C.backfill_numbers(again, dict(numbering)) == numbering and again == items   # a second pass is a no-op


def test_a_file_with_float_or_out_of_range_numbers_reads_as_the_app_reads_it(project):
    """Slots, numbers and high-water marks written as floats (2.0, 1e0) count as the integers; a number below 1, a
    high-water mark below 1 or one not whole, and a number past the app's 64-bit Int count as none. The numbers
    read before any write are those, and the first write stores them as ints (a file the app can decode)."""
    (project.root / "candidates.json").write_text("""{"schema_version": 1,
      "numbering": {"m1": 2.0, "m2": -3, "": 0.5},
      "candidates": [
        {"id": "a", "mark_id": "m1", "slot": 5, "file": "candidates/a.wav", "label": "a"},
        {"id": "b", "mark_id": "m1", "slot": 2.0, "file": "candidates/b.wav", "label": "b"},
        {"id": "c", "mark_id": "m1", "slot": 1e0, "file": "candidates/c.wav", "label": "c"},
        {"id": "d", "mark_id": "m2", "number": 3.0, "file": "candidates/d.wav", "label": "d"},
        {"id": "e", "mark_id": "m2", "number": 0, "file": "candidates/e.wav", "label": "e"},
        {"id": "f", "mark_id": null, "number": 9223372036854775808, "file": "candidates/f.wav", "label": "f"}
      ]}""", encoding="utf-8")
    want = {"c": 3, "b": 4, "a": 5, "d": 3, "e": 4, "f": 1}
    assert {c["id"]: c["number"] for c in C.numbered(project)} == want
    C.check_candidates(project)                                         # a write (no audio files: no checks)
    data = read_json(project.root / "candidates.json")
    assert {c["id"]: c["number"] for c in data["candidates"]} == want
    assert all(type(c["number"]) is int for c in data["candidates"])
    assert data["numbering"] == {"m1": 5, "m2": 4, "": 1} and all(type(v) is int for v in data["numbering"].values())
    assert [c.get("slot") for c in data["candidates"]] == [5, 2, 1, None, None, None]   # old slots stay as they were


def test_numbers_stop_at_the_apps_int(project, capsys):
    """The app holds a fix number in a 64-bit Int, so a group at INT_MAX (only a hand-edited file gets there)
    numbers no further: a fix past it has no number, as the app numbers it. Written as INT_MAX + 1, the app
    read it as none and counted past its Int itself (a crash), and the next read here said 1."""
    from aftertake_engine.cli import main

    items = [{"id": "s", "mark_id": "m", "number": INT_MAX}, {"id": "a", "mark_id": "m"}]
    numbering = C.backfill_numbers(items, {})
    assert items[1]["number"] is None and numbering == {"m": INT_MAX}
    assert C.next_number(items, numbering, "m") is None and numbering == {"m": INT_MAX}
    items = [{"id": "a", "mark_id": "m", "slot": 2}, {"id": "b", "mark_id": "m", "slot": 1},
             {"id": "c", "mark_id": "n"}]
    assert C.backfill_numbers(items, {"m": INT_MAX - 1}) == {"m": INT_MAX, "n": 1}
    assert [c["number"] for c in items] == [None, INT_MAX, 1]           # slot 1 comes first and takes the last one
    # in a file: what a read says is what the next write stores, and nothing past INT_MAX is written
    write_json(project.root / "candidates.json", {"schema_version": 1, "numbering": {"m1": INT_MAX}, "candidates": [
        {"id": "a", "mark_id": "m1", "file": "candidates/a.wav", "label": "a"},
        {"id": "x", "mark_id": "m2", "number": 1, "file": "candidates/x.wav", "label": "x"}]})
    assert {c["id"]: c["number"] for c in C.numbered(project)} == {"a": None, "x": 1}
    assert C.remove_candidate(project, "x")
    data = read_json(project.root / "candidates.json")
    assert [(c["id"], c["number"]) for c in data["candidates"]] == [("a", None)]
    assert data["numbering"] == {"m1": INT_MAX, "m2": 1}
    new = C.add_candidate(project, _region(project), "새 수정", "m1", offset=2.0, align=False)
    assert new["number"] is None and project.numbering == {"m1": INT_MAX, "m2": 1}
    assert [c["number"] for c in project.candidates] == [None, None]
    marks = read_json(project.root / "marks.json")
    marks["marks"][0]["chain"] = [{"kind": "declick", "on": True, "amount": 0.4}]
    write_json(project.root / "marks.json", marks)
    assert main(["render", str(project.root), "m1"]) == 0
    out = capsys.readouterr().out
    assert out.startswith("고친 소리: ") and "None" not in out           # never "None번"


def test_a_card_render_keeps_its_number(project):
    f = _region(project)
    first = C.add_candidate(project, f, "카드로 고친 소리", "m1", offset=2.0, align=False, candidate_id="cards-m1")
    draft = C.add_candidate(project, f, "AI 초안", "m1", offset=2.0, align=False)
    again = C.add_candidate(project, f, "카드로 고친 소리", "m1", offset=2.0, align=False, candidate_id="cards-m1")
    assert (first["number"], draft["number"], again["number"]) == (1, 2, 1)
    assert [c["id"] for c in project.candidates].count("cards-m1") == 1
    assert C.add_candidate(project, f, "또", "m1", offset=2.0, align=False)["number"] == 3


def test_each_marker_and_the_loose_fixes_count_from_one(project):
    f = _region(project)
    got = [C.add_candidate(project, f, "x", m, offset=2.0, align=False)["number"] for m in ("m1", "m2", None, "m1")]
    assert got == [1, 1, 1, 2]
    assert project.numbering == {"m1": 2, "m2": 1, "": 1}


def test_the_highest_number_removed_is_not_given_again(project):
    f = _region(project)
    made = [C.add_candidate(project, f, f"수정 {i}", "m1", offset=2.0, align=False) for i in range(3)]
    assert C.remove_candidate(project, made[2]["id"])
    assert read_json(project.root / "candidates.json")["numbering"] == {"m1": 3}
    assert C.add_candidate(project, f, "새 수정", "m1", offset=2.0, align=False)["number"] == 4
    # an engine from before numbers drops `numbering` when it writes: the highest stored number still holds
    data = read_json(project.root / "candidates.json")
    del data["numbering"]
    write_json(project.root / "candidates.json", data)
    assert C.add_candidate(project, f, "또", "m1", offset=2.0, align=False)["number"] == 5


def test_a_new_fix_on_a_legacy_project_numbers_its_group_first(project):
    _legacy(project)
    new = C.add_candidate(project, _region(project), "새 수정", "m1", offset=2.0, align=False)
    assert {c["id"]: c["number"] for c in project.candidates} == {"d": 1, "a": 2, "c": 3, "b": 1, "e": 1,
                                                                 new["id"]: 4}
    assert project.candidates[0]["slot"] == 2 and "slot" not in new    # old slots stay, only read for order
    assert project.numbering == {"m1": 4, "m2": 1, "": 1}


def test_numbers_read_before_any_write_are_the_ones_stored_later(project):
    from aftertake_engine import mcp_server as M

    _legacy(project)
    before = (project.root / "candidates.json").read_bytes()
    listed = M.get_project("p")["candidates"]
    assert (project.root / "candidates.json").read_bytes() == before    # reading writes nothing
    assert all("slot" not in c for c in listed)                         # the old global key is not shown
    shown = {c["id"]: c["number"] for c in listed}
    assert shown == {"a": 2, "b": 1, "c": 3, "d": 1, "e": 1}
    assert C.remove_candidate(project, "d")                             # the first write
    assert {c["id"]: c["number"] for c in project.candidates} == {k: v for k, v in shown.items() if k != "d"}


def test_check_candidates_numbers_a_legacy_file_and_keeps_the_high_water_marks(project):
    _legacy(project)
    data = read_json(project.root / "candidates.json")
    data["numbering"] = {"m1": 7, "junk": "3"}
    write_json(project.root / "candidates.json", data)
    out = C.check_candidates(project)                                   # no audio files: nothing to check
    assert {c["id"]: c["number"] for c in out} == {"d": 8, "a": 9, "c": 10, "b": 1, "e": 1}
    assert out[0]["mark_id"] == "m1"
    assert read_json(project.root / "candidates.json")["numbering"] == {"m1": 10, "m2": 1, "": 1}


def test_parallel_fixes_of_one_marker_get_distinct_numbers(project):
    files = [_region(project, 0.3 + 0.15 * i, f"p{i}.wav") for i in range(4)]
    with ThreadPoolExecutor(4) as ex:
        items = list(ex.map(lambda f: C.add_candidate(project, f, f.stem, "m1", offset=2.0, align=False), files))
    assert sorted(i["number"] for i in items) == [1, 2, 3, 4]
    assert sorted(c["number"] for c in project.candidates) == [1, 2, 3, 4]
    assert project.numbering == {"m1": 4}


def test_the_mcp_tools_and_the_cli_say_the_per_marker_number(project, capsys):
    from aftertake_engine import mcp_server as M
    from aftertake_engine.cli import main

    f = _region(project)
    C.add_candidate(project, f, "다른 마커", "m2", offset=2.0, align=False)
    item = M.add_candidate("p", str(f), "줄임", "m1", offset=2.0, align=False)
    assert item["number"] == 1 and item["mark_id"] == "m1" and "slot" not in item
    marks = read_json(project.root / "marks.json")
    marks["marks"][0]["chain"] = [{"kind": "declick", "on": True, "amount": 0.4}]
    write_json(project.root / "marks.json", marks)
    assert main(["render", str(project.root), "m1"]) == 0
    assert "고친 소리 2번" in capsys.readouterr().out                  # m1's second fix, whatever m2 holds
