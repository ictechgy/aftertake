"""The file contract, checked against the same fixtures the Mac app (Swift) and the Windows core (Rust) check:
`contract/fixtures/*.json`, one made-up example of every file a project holds and of every Link message.

The engine has no model layer: it reads these files as plain dicts. So this side checks three things:

1. every fixture goes through `read_json` / `write_json` and comes back the same, in the bytes the engine
   writes (UTF-8, LF, Korean as it is);
2. the values the engine reads with care are read as the app reads them (whole numbers written `3.0`);
3. the fixtures are not behind the engine: every field the engine writes today, for a small made-up song, is
   a field of the fixture. When the engine starts writing a new field this fails, the field is added to the
   fixture, and the Swift and Rust tests then see it too.

Nothing here comes from a real song: the fixtures are invented, and the live run uses synthetic audio.
"""
from __future__ import annotations

import json
import re
from pathlib import Path, PureWindowsPath

import pytest

from aftertake_engine import _os
from aftertake_engine.project import SCHEMA_VERSION, Project, clean_numbering, json_int, read_json, write_json

CONTRACT = Path(__file__).resolve().parents[2] / "contract"
FIXTURES = CONTRACT / "fixtures"

# which side writes each file (DESIGN.md "Single writer per file")
ENGINE_FILES = ["project-song", "project-song-from-beat", "project-beat", "lyrics", "candidates", "ai_marks", "stems",
                "melody", "tempo", "master", "codec", "checkup", "suggestions", "donors", "beat_proposals"]
APP_FILES = ["marks", "app", "session", "beat"]
WIRE = ["link-messages"]
ALL = ENGINE_FILES + APP_FILES + WIRE


def _fixture(name: str):
    return read_json(FIXTURES / f"{name}.json")


def test_every_fixture_is_covered():
    """A new file in the folder fails here until it is listed above (and in the Swift and Rust tests)."""
    assert sorted(p.stem for p in FIXTURES.glob("*.json")) == sorted(ALL)


@pytest.mark.parametrize("name", ALL)
def test_fixture_round_trips_through_the_engines_json(name, tmp_path):
    raw = (FIXTURES / f"{name}.json").read_bytes()
    assert b"\r" not in raw and raw.endswith(b"\n")
    text = raw.decode("utf-8")
    assert "\\u" not in text                                  # Korean is written as it is, not escaped
    data = json.loads(text)
    out = tmp_path / f"{name}.json"
    write_json(out, data)
    assert read_json(out) == data
    written = out.read_bytes()
    assert b"\r" not in written and written.endswith(b"}\n")
    assert not list(tmp_path.glob(".*.tmp"))                  # the temp file was renamed into place
    # written twice, the same bytes
    write_json(out, read_json(out))
    assert out.read_bytes() == written


@pytest.mark.parametrize("path", [
    *(FIXTURES / f"{name}.json" for name in ALL),
    *sorted((CONTRACT / "product").glob("*.json")),
    CONTRACT / "cases" / "language-resolution.json",
    CONTRACT / "cases" / "link-http.json",
    CONTRACT / "cases" / "stem-runners.json",
    CONTRACT / "golden" / "beat-schedule.json",
    CONTRACT / "schemas" / "core-commands.json",
], ids=lambda p: p.name)
def test_fixtures_hold_nothing_from_a_real_machine(path):
    text = path.read_text(encoding="utf-8")
    home = Path.home()
    assert str(home) not in text
    if home.name.lower() not in {"runner", "runneradmin", "root", "admin", "user", "example", "ubuntu"}:
        assert home.name not in text
    # a path in a fixture is a made-up user's
    users = set(re.findall(r"(?:/Users/|/home/|\\\\Users\\\\)([^/\\\\\"]+)", text))
    assert users <= {"example"}, users
    assert not re.search(r"[\w.+-]+@[\w-]+\.[\w.]+", text)       # no e-mail address


@pytest.mark.parametrize("name", [n for n in ALL if n != "link-messages"])
def test_schema_version_is_this_contracts(name):
    data = _fixture(name)
    if "schema_version" in data:
        assert json_int(data["schema_version"], 0) == SCHEMA_VERSION


def test_whole_numbers_are_read_however_they_are_written():
    """candidates.json holds `3.0` and `2e0` on purpose: the app's decoder reads them as 3 and 2, and so does
    the engine. (JSON has one number type; a file that went through another tool may come back like this.)"""
    text = (FIXTURES / "candidates.json").read_text(encoding="utf-8")
    assert '"m3f9a2c": 3.0' in text and re.search(r'"number": 2e0\b', text)
    data = json.loads(text)
    numbering = clean_numbering(data["numbering"])
    assert numbering["m3f9a2c"] == 3 and all(type(n) is int for n in numbering.values())
    numbers = [json_int(c.get("number"), 1) for c in data["candidates"]]
    assert 2 in numbers and all(n is None or type(n) is int for n in numbers)
    assert any(json_int(c.get("slot"), 1) == 3 for c in data["candidates"])           # the legacy project-wide key
    assert json_int(2.5, 1) is None and json_int("3", 1) is None and json_int(True, 0) is None


def test_beat_schedule_matches_section_times_canonical_mix_and_midi(tmp_path):
    import mido

    from aftertake_engine import beat, midi

    golden = read_json(CONTRACT / "golden" / "beat-schedule.json")
    doc = beat._sanitize_doc(golden["document"])
    rate = golden["sample_rate"]
    tempo, bars, sections = beat._frame(doc)
    assert rate == beat.SAMPLE_RATE
    assert golden["frames_per_step"] == rate * 60 / tempo / 4
    boundaries = [round(s["start"] * rate) for s in sections] + [round(sections[-1]["end"] * rate)]
    assert boundaries == golden["section_boundaries"]
    assert bars * 16 * golden["frames_per_step"] == golden["section_boundaries"][-1]
    assert any(s["pattern"]["bars"] >= 2 for s in sections)
    assert any(f["bars"] >= 2 for s in sections for f in s.get("fills", []))

    assert "mixer" not in golden["document"]
    rows = {t["id"]: t for t in doc["tracks"] + doc["instruments"]}
    rows.update(keys=doc["keys"], bass=doc["bass"])
    assert {name: {field: row[field] for field in ("gain_db", "pan", "room_send")}
            for name, row in rows.items()} == golden["mix"]

    # Use the engine's exported note times, independent of either app's scheduler.
    path = midi.write_beat_midi(doc, tmp_path / "schedule.mid")
    events = []
    elapsed = 0.0
    for message in mido.MidiFile(path, charset="utf-8"):
        elapsed += message.time
        if message.type == "note_on" and message.velocity:
            if message.channel == 9:
                row = {36: "kick", 38: "snare"}[message.note]
            else:
                row = {0: "keys", 1: "bass", 2: "lead"}[message.channel]
            frame = round(elapsed * rate)
            events.append({"row": row, "step": frame // golden["frames_per_step"], "frame": frame})
    assert events == golden["events"]


def _lost(ours, theirs, at: str = "$") -> list[str]:
    """Where two documents differ, a null counting as a missing field."""
    if isinstance(ours, dict) and isinstance(theirs, dict):
        out = []
        for k in sorted(set(ours) | set(theirs)):
            x, y = ours.get(k), theirs.get(k)
            if x is not None or y is not None:
                out += [f"{at}.{k}: {x!r} against {y!r}"] if x is None or y is None else _lost(x, y, f"{at}.{k}")
        return out
    if isinstance(ours, list) and isinstance(theirs, list) and len(ours) == len(theirs):
        return [d for i, (x, y) in enumerate(zip(ours, theirs)) for d in _lost(x, y, f"{at}[{i}]")]
    return [] if ours == theirs and isinstance(ours, bool) == isinstance(theirs, bool) else [f"{at}: {ours!r} against {theirs!r}"]


def test_the_engine_reads_a_whole_beat_without_changing_it():
    """`get_beat` and `propose_beat` start from the tidied document (`_sanitize_doc`). A beat whose values are
    all in range, with every optional part filled in, must come out of it as it went in: what is dropped here
    is dropped from every proposal the user then applies."""
    from aftertake_engine import beat

    doc = _fixture("beat")
    assert _lost(beat._sanitize_doc(doc), doc) == []
    for p in _fixture("beat_proposals")["proposals"]:
        assert _lost(beat._sanitize_doc(p["beat"]), p["beat"]) == [], p["id"]
    # the comparison can tell a lost field from a kept one
    worse = json.loads(json.dumps(doc))
    worse["tracks"][0].pop("room_send")
    assert _lost(worse, doc) == ["$.tracks[0].room_send: None against 0"]


def test_beat_and_its_proposals_belong_together():
    doc, proposals = _fixture("beat"), _fixture("beat_proposals")["proposals"]
    assert len({p["id"] for p in proposals}) == len(proposals) >= 2
    assert {p["base_updated"] for p in proposals} == {doc["updated"]}          # made from this very beat
    assert any("audio_base" in p for p in proposals) and any("audio_base" not in p for p in proposals)
    assert doc["linked_song"] == _fixture("project-song")["slug"]
    rows = {r["id"] for part in ("tracks", "instruments", "audio_tracks") for r in doc[part]} | {"keys", "bass", "master"}
    assert {a["target"] for a in doc["automation"] + doc["midi_mappings"]} | set(doc["mixer"]) <= rows
    assert {c["track_id"] for c in doc["clips"] + doc["audio_clips"]} <= rows


def test_fixture_marks_and_candidates_belong_together():
    """The fixtures describe one made-up project: what points at something points at something that is there."""
    marks = {m["id"]: m for m in _fixture("marks")["marks"]}
    candidates = _fixture("candidates")
    ids = {c["id"] for c in candidates["candidates"]}
    for c in candidates["candidates"]:
        assert c.get("mark_id") is None or c["mark_id"] in marks, c["id"]
    for m in marks.values():
        chosen = m.get("chosen_candidate_id")
        assert chosen is None or chosen == "original" or chosen in ids, m["id"]      # "original": kept as it was
    assert set(clean_numbering(candidates["numbering"])) <= set(marks) | {""}          # "": fixes of the whole song
    project = _fixture("project-song")
    state = _fixture("link-messages")["project_state"]
    assert state["project"]["slug"] == project["slug"]
    for search in _fixture("donors")["searches"] + _fixture("suggestions")["searches"]:
        assert search["mark_id"] in marks


# -- where each side puts its folders -----------------------------------------------------------------
def _as_written(platform: str, path) -> str:
    """A path as that platform writes it: asking for a Windows path on a Mac gives a POSIX Path object, and
    the other way round on Windows."""
    return str(PureWindowsPath(str(path))) if platform == "win32" else Path(path).as_posix()


def test_folders_are_where_the_windows_core_puts_them():
    cases = read_json(CONTRACT / "cases" / "paths.json")["cases"]
    assert len(cases) >= 6
    for case in cases:
        platform, env, home = case["platform"], case["env"], case["home"]
        cache = _os.user_cache_dir(platform, env, home)
        assert _as_written(platform, cache) == case["user_cache_dir"], case["name"]
        assert _as_written(platform, _os.default_projects_dir(platform, env, home)) == case["default_projects_dir"], case["name"]
        # mcp_server._mcp_state_path and models.cache_root join these names onto the cache folder
        assert _as_written(platform, cache / "mcp_seen.json") == case["mcp_seen"], case["name"]
        assert _as_written(platform, cache / "models") == case["model_cache"], case["name"]


# -- the fixtures are not behind the engine -----------------------------------------------------------
# objects whose keys are ids or names, not fields: one `*` stands for all of them
_MAPS = ("numbering", "findings[].msg.args", "marks[].msg.args", "mixer", "sections[].pattern.hits", "sections[].fills[].hits",
         "proposals[].beat.mixer", "proposals[].beat.sections[].pattern.hits", "proposals[].beat.sections[].fills[].hits")


def _key_paths(data, at: str = "") -> set[str]:
    out: set[str] = set()
    if isinstance(data, dict):
        for k, v in data.items():
            path = f"{at}.*" if at in _MAPS else (f"{at}.{k}" if at else k)
            out.add(path)
            out |= _key_paths(v, path)
    elif isinstance(data, list):
        for v in data:
            out |= _key_paths(v, f"{at}[]")
    return out


@pytest.fixture(scope="module")
def live(tmp_path_factory):
    """A small made-up song taken through the engine's own steps; returns {file name: what the engine wrote}."""
    np = pytest.importorskip("numpy")
    from test_engine import _song, _stem_project

    from aftertake_engine import ai_marks, beat, beats_map, chain, checkup, codec, donors, master, melody, similar
    from aftertake_engine.stems import import_stems

    tmp = tmp_path_factory.mktemp("contract-live")
    mp = pytest.MonkeyPatch()
    mp.setenv("AFTERTAKE_PROJECTS", str(tmp))
    mp.setenv("AFTERTAKE_MODEL_CACHE", str(tmp / "models"))
    mp.setenv("AFTERTAKE_MCP_STATE", str(tmp / "mcp_seen.json"))
    try:
        voc, inst = _song(30, seed=1, s_at=(4.0, 12.0, 20.0))
        p, raw = _stem_project(tmp, voc + inst, {"vocals-1": voc, "instrumental-1": inst})

        def words(t0, ws):
            return [{"w": w, "s": t0 + i * 0.5, "e": t0 + i * 0.5 + 0.4, "est": False} for i, w in enumerate(ws)]

        lines = [{"text": "가 나 다", "start": 2.0, "end": 3.5, "section": "1절", "stanza": 0, "words": words(2.0, ["가", "나", "다"])},
                 {"text": "라 마 사", "start": 10.0, "end": 11.5, "section": "후렴", "stanza": 1, "words": words(10.0, ["라", "마", "사"])},
                 {"text": "가 나 다", "start": 18.0, "end": 19.5, "section": "2절", "stanza": 2, "words": words(18.0, ["가", "나", "다"])}]
        write_json(p.root / "lyrics.json", {"schema_version": 1, "source": "suno", "lines": lines})
        quiet = lambda *a, **k: None                           # noqa: E731
        import_stems(p, raw, log=quiet)
        melody.build(p, log=quiet)
        beats_map.analyze_beats(p)
        ai_marks.add_marks(p, [{"start": 4.0, "end": 4.3, "kind": "noise", "note": "치찰음", "fmin": 5000, "fmax": 9000,
                                "stem": "vocals"}])
        now = "2026-12-14T10:00:00.000+09:00"
        mark = {"id": "m2", "start": 2.0, "end": 3.5, "kind": "noise", "note": "", "amount": "normal",
                "keep": ["melody", "timing"], "anchor": None, "status": "open", "chosen_candidate_id": None,
                "created": now, "updated": now, "fmin": 2000.0, "fmax": 6000.0,
                "chain": [{"kind": "eq", "on": True, "amount": 0.5}]}
        short = dict(mark, id="m1", start=4.0, end=4.3, fmin=5000.0, fmax=9000.0, chain=None)   # 비슷한 곳: 1 s at most
        write_json(p.root / "marks.json", {"schema_version": 1, "marks": [mark, short]})
        donors.find_donors(p, "m2")
        chain.render(p, "m2")
        similar.find_similar(p, "m1")
        checkup.checkup(p)
        made = read_json(p.root / "candidates.json")
        marks = read_json(p.root / "marks.json")
        marks["marks"][0].update(chosen_candidate_id=made["candidates"][0]["id"], status="resolved")
        write_json(p.root / "marks.json", marks)                # the app's part: choosing a fix
        master.build(p)
        codec.build(p)
        made_beat = Project(tmp / beat.create_beat("가상 비트", tempo=96.0)["slug"])
        beat.propose_beat(made_beat, label="느리게", note="가상 제안", tempo=88)

        out = {f.name: read_json(f) for f in sorted(p.root.glob("*.json"))}
        out["project-beat.json"] = read_json(made_beat.root / "project.json")
        out["beat.json"] = read_json(made_beat.root / "beat.json")
        out["beat_proposals.json"] = read_json(made_beat.root / "beat_proposals.json")
        yield out
    finally:
        mp.undo()


@pytest.fixture(scope="module")
def live_split(tmp_path_factory):
    """stems.json as a local split writes it (`live` has an import of Suno stems): the two-stage hybrid, whose
    `source` has the most fields, with made-up stems in the place of the models."""
    np = pytest.importorskip("numpy")
    from test_engine import SR, _stem_project

    from aftertake_engine import models, stems_local

    tmp = tmp_path_factory.mktemp("contract-split")
    weights = tmp / "weights.onnx"
    weights.write_bytes(b"synthetic")
    with pytest.MonkeyPatch.context() as mp:
        mp.setenv("AFTERTAKE_MODEL_CACHE", str(tmp / "models"))
        mp.setenv(stems_local.BACKEND_ENV, "onnx")
        mp.setattr(models, "resolve_model", lambda *a, **k: weights)
        p, _ = _stem_project(tmp, np.random.default_rng(1).normal(0, 0.1, (2 * SR, 2)).astype(np.float32), {})
        stems_local.separate_local_stems(
            p, "4stems", accept_research_weights=True, allow_download=False, log=lambda *a: None,
            _runner=lambda mix, sr, path: {"vocals": 0.5 * mix, "drums": 0.2 * mix, "bass": 0.2 * mix})
        return read_json(p.root / "stems.json")


def test_every_field_a_local_split_writes_is_in_the_fixture(live_split):
    source = live_split["source"]
    assert {"execution_provider", "cpu_fallback"} <= source.keys() and len(source["pipeline"]) == 2
    new = sorted(_key_paths(live_split) - _key_paths(_fixture("stems")))
    assert not new, f"stems.json: a local split writes fields contract/fixtures/stems.json does not have: {new}"


@pytest.mark.parametrize("written, fixture", [
    ("project.json", "project-song"), ("project-beat.json", "project-beat"), ("candidates.json", "candidates"),
    ("ai_marks.json", "ai_marks"), ("stems.json", "stems"), ("melody.json", "melody"), ("tempo.json", "tempo"),
    ("master.json", "master"), ("codec.json", "codec"), ("checkup.json", "checkup"), ("suggestions.json", "suggestions"),
    ("donors.json", "donors"), ("beat.json", "beat"), ("beat_proposals.json", "beat_proposals"),
])
def test_every_field_the_engine_writes_is_in_the_fixture(live, written, fixture):
    assert written in live, f"the engine did not write {written} (wrote {sorted(live)})"
    known = _key_paths(_fixture(fixture))
    new = sorted(_key_paths(live[written]) - known)
    assert not new, (f"{written}: the engine writes fields contract/fixtures/{fixture}.json does not have: {new}. "
                     "Add them to the fixture (and to the Swift and Rust models if the apps read them).")
