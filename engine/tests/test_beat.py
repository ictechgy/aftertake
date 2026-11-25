"""Beat projects (2026-11-25): new-beat, get_beat, and song tools that refuse a beat."""
import json

import pytest

from aftertake_engine import beat as B
from aftertake_engine.project import Project, write_json

SR = 48000


def _beat_doc():
    """A beat.json as the app writes it: a 2-bar intro (hats, no bass) and a 4-bar verse whose chord cycle
    holds (null) and rests (N.C.)."""
    return {
        "schema_version": 1, "tempo": 90, "swing": 0.57, "key": {"root": 0, "mode": "major"},
        "tracks": [{"id": "kick", "name": "킥", "sound": "kick", "gain_db": 0, "pan": 0},
                   {"id": "hat", "name": "하이햇", "sound": "hat", "gain_db": 0, "pan": 0.25}],
        "sections": [
            {"id": "a", "name": "인트로", "bars": 2, "pattern": {"bars": 1, "hits": {"hat": [{"step": 0, "vel": 0.7}]}},
             "chords": ["Dm9"], "mute": ["bass"]},
            {"id": "b", "name": "1절", "bars": 4, "pattern": {"bars": 1, "hits": {
                "kick": [{"step": 0, "vel": 1}], "hat": [{"step": 2, "vel": 0.5}]}},
             "chords": ["G13", None, "N.C.", None], "mute": ["hat"]},
        ],
        "keys": {"sound": "ep", "rhythm": "comp", "gain_db": 0},
        "bass": {"sound": "808", "rhythm": "kick", "gain_db": 0},
        "humanize": True, "seed": 7, "updated": "2026-11-25T01:00:00.000+09:00",
    }


@pytest.fixture
def beat(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    root = B.new_beat("새 비트 1")
    write_json(root / "beat.json", _beat_doc())
    return Project(root)


def test_new_beat_writes_only_its_project_json_and_never_reuses_a_folder(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    a = B.new_beat("밤 비트")
    b = B.new_beat("밤 비트")
    assert a.name == "밤-비트" and b.name == "밤-비트-2"
    meta = json.loads((a / "project.json").read_text(encoding="utf-8"))
    assert meta["kind"] == "beat" and meta["title"] == "밤 비트" and meta["slug"] == "밤-비트"
    assert meta["sample_rate"] == SR and meta["channels"] == 2
    assert sorted(p.name for p in a.iterdir()) == ["project.json"]   # beat.json is the app's to write


def test_get_beat_gives_sections_times_and_one_chord_per_bar(beat):
    s = B.summary(beat)
    assert s["kind"] == "beat" and s["tempo"] == 90 and s["bars"] == 6
    bar = 4 * 60 / 90
    intro, verse = s["sections"]
    assert intro["start_bar"] == 1 and intro["start"] == 0 and intro["end"] == pytest.approx(2 * bar, abs=1e-3)
    assert verse["start_bar"] == 3 and verse["start"] == pytest.approx(2 * bar, abs=1e-3)
    assert intro["chords"] == ["Dm9", "Dm9"]
    # null holds the chord before it; N.C. rests, and a hold after a rest is still a rest
    assert verse["chords"] == ["G13", "G13", "N.C.", "N.C."]
    assert intro["drums"] == ["하이햇"] and intro["bass"] is False and intro["keys"] is True
    assert verse["drums"] == ["킥"]   # the hat is muted in this section
    assert s["duration"] == pytest.approx(6 * bar, abs=1e-3)
    assert s["bases"] == []


def test_saved_beat_files_say_whether_they_are_the_beat_as_it_is_now(beat):
    import os
    import time

    d = beat.root / "bases"
    d.mkdir()
    doc = _beat_doc()
    # the newest: the beat as it is (saved at another time: `updated` doesn't count)
    (d / "beat-bbbbbbbbbbbb.wav").write_bytes(b"RIFF")
    write_json(d / "beat-bbbbbbbbbbbb.json", {**doc, "updated": "2026-11-25T02:00:00.000+09:00"})
    # an older one, made at 120 BPM: it brings its own times (Codex p1: extend would cut at the wrong place)
    (d / "beat-aaaaaaaaaaaa.wav").write_bytes(b"RIFF")
    write_json(d / "beat-aaaaaaaaaaaa.json", {**doc, "tempo": 120})
    # a WAV whose beat copy never got written: an export that didn't finish, not offered
    (d / "beat-cccccccccccc.wav").write_bytes(b"RIFF")
    now = time.time()
    os.utime(d / "beat-aaaaaaaaaaaa.wav", (now - 60, now - 60))
    os.utime(d / "beat-cccccccccccc.wav", (now + 60, now + 60))
    bases = B.summary(beat)["bases"]
    assert [b["hash"] for b in bases] == ["bbbbbbbbbbbb", "aaaaaaaaaaaa"]
    assert bases[0]["current"] is True and "sections" not in bases[0]
    assert bases[1]["current"] is False and bases[1]["tempo"] == 120
    assert bases[1]["sections"][1]["start"] == pytest.approx(2 * 4 * 60 / 120, abs=1e-3)


def test_get_beat_reports_only_what_actually_plays(beat):
    doc = _beat_doc()
    # a 1-bar section whose only hat hit is in pattern bar 4, and chords that all rest
    doc["sections"].append({"id": "c", "name": "브릿지", "bars": 1,
                            "pattern": {"bars": 4, "hits": {"hat": [{"step": 48, "vel": 0.5}]}},
                            "chords": ["N.C."], "mute": []})
    write_json(beat.root / "beat.json", doc)
    bridge = B.summary(beat)["sections"][2]
    assert bridge["drums"] == [] and bridge["keys"] is False and bridge["bass"] is False


def test_an_unreadable_beat_doesnt_break_the_project_list(beat, tmp_path):
    from aftertake_engine import mcp_server as M

    (beat.root / "beat.json").write_text("{not json", encoding="utf-8")
    listed = {p["slug"]: p for p in M.list_projects()}
    assert listed["새-비트-1"]["unreadable"] is True
    with pytest.raises(Exception, match="beat.json"):
        M.get_beat("새-비트-1")


def test_importing_a_song_never_replaces_a_beat(beat, tmp_path):
    from aftertake_engine.importer import import_song

    song = tmp_path / "새 비트 1"    # its slug is the beat's folder name
    song.mkdir()
    (song / "song.md").write_text("---\ntitle: t\n---\n", encoding="utf-8")
    (song / "audio.wav").write_bytes(b"")
    for force in (False, True):
        with pytest.raises(Exception, match="비트 프로젝트"):
            import_song(song, slug="새-비트-1", force=force, log=lambda *a: None)
    assert json.loads((beat.root / "project.json").read_text(encoding="utf-8"))["kind"] == "beat"


def test_mcp_lists_beats_and_song_tools_refuse_them(beat, tmp_path):
    from aftertake_engine import mcp_server as M

    listed = {p["slug"]: p for p in M.list_projects()}
    assert listed["새-비트-1"]["kind"] == "beat" and listed["새-비트-1"]["bars"] == 6
    assert M.get_beat("새-비트-1")["sections"][1]["name"] == "1절"
    assert M.get_project("새-비트-1")["kind"] == "beat"   # get_project gives what get_beat gives
    for call in (lambda: M.get_marks("새-비트-1"), lambda: M.get_lyrics("새-비트-1"),
                 lambda: M.add_marks("새-비트-1", [{"start": 1, "end": 2, "kind": "noise"}])):
        with pytest.raises(Exception, match="get_beat"):
            call()
    assert M.get_requests() == []   # a beat has no request list


def test_get_beat_refuses_a_song(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    root = tmp_path / "song"
    write_json(root / "project.json", {"schema_version": 1, "title": "t", "slug": "song", "audio": "audio.wav",
                                       "sample_rate": SR, "channels": 2, "duration": 1.0})
    with pytest.raises(Exception, match="비트 프로젝트가 아니에요"):
        B.summary(Project(root))


def test_new_beat_cli_prints_the_folder_the_app_opens(tmp_path, monkeypatch, capsys):
    from aftertake_engine.cli import main

    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    assert main(["new-beat", "Like It's Nothing beat"]) == 0
    line = capsys.readouterr().out.strip().splitlines()[-1]
    assert line.startswith("프로젝트: ") and (tmp_path / "Like-It-s-Nothing-beat" / "project.json").exists()
