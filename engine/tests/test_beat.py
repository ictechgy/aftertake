"""Beat projects (2026-11-25): new-beat, get_beat, and song tools that refuse a beat."""
import base64
import json
import plistlib
import copy
import wave

import pytest

from aftertake_engine import beat as B
from aftertake_engine.project import Project, ProjectError, list_projects, write_json

SR = 48000


def _au(kind=b"aufx", **fields):
    return {
        "type": int.from_bytes(kind, "big"), "subtype": int.from_bytes(b"test", "big"),
        "manufacturer": int.from_bytes(b"demo", "big"), "name": "Synthetic AU",
        "manufacturer_name": "Synthetic", **fields,
    }


def _mapping(**fields):
    return {"id": "m1", "cc": 74, "target": "keys", "param": "hp_hz", **fields}


def test_create_audio_units_and_midi_mappings_with_concise_mcp_summary(tmp_path, monkeypatch):
    from aftertake_engine.mcp_server import create_beat, get_beat

    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    opaque = base64.b64encode(plistlib.dumps({"mode": "synthetic"}, fmt=plistlib.FMT_BINARY)).decode("ascii")
    created = create_beat("AU starter", instruments=[{"id": "voice", "au_instrument": _au(b"aumu", state_b64=opaque)}],
                          mixer={"keys": {"au_inserts": [_au(state_b64=opaque)] * 4}},
                          master={"au_inserts": [_au(b"aumf", state_b64=opaque, bypass=True)]},
                          midi_mappings=[_mapping(cc=0), _mapping(id="m2", cc=127, target="master", param="gain_db", channel=15)])
    saved = json.loads((tmp_path / created["slug"] / "beat.json").read_text(encoding="utf-8"))
    assert saved["instruments"][0]["au_instrument"]["state_b64"] == opaque
    assert len(saved["mixer"]["keys"]["au_inserts"]) == 4
    assert saved["master"]["au_inserts"][0]["state_b64"] == opaque
    assert saved["midi_mappings"] == created["midi_mappings"]
    summary = get_beat(created["slug"])
    assert "state_b64" not in json.dumps(summary)
    assert summary["instruments"][0]["au_instrument"]["name"] == "Synthetic AU"
    assert summary["master"]["au_inserts"][0]["bypass"] is True
    assert summary["midi_mappings"] == saved["midi_mappings"]


@pytest.mark.parametrize("mapping", [
    _mapping(cc=-1), _mapping(cc=128), _mapping(cc=True), _mapping(channel=-1),
    _mapping(channel=16), _mapping(param="invalid"), _mapping(target="missing"),
])
def test_phase4_midi_rejects_invalid_routes(tmp_path, mapping):
    with pytest.raises(ProjectError, match="midi_mappings"):
        B.create_beat("Invalid MIDI", root=tmp_path, midi_mappings=[mapping])


def test_phase4_midi_and_au_limits_deduplicate_and_omit(beat):
    with pytest.raises(ProjectError, match="4 insert slots"):
        B.propose_beat(beat, label="Too many inserts", mixer_edits={"kick": {"au_inserts": [_au()] * 5}})
    with pytest.raises(ProjectError, match="64 entries"):
        B.create_beat("Too many mappings", root=beat.root.parent, midi_mappings=[_mapping()] * 65)

    doc = _beat_doc()
    doc["midi_mappings"] = [
        _mapping(cc=1), _mapping(id="same CC", cc=1, target="bass"),
        _mapping(id="same target", cc=2), _mapping(id="invalid", cc=300),
        _mapping(id="specific", cc=1, channel=3, target="bass", min_val=0, max_val=999),
    ]
    doc["mixer"] = {"kick": {"au_inserts": [_au()] * 6}, "hat": {"au_inserts": []}}
    doc["master"] = {"au_inserts": []}
    clean = B._sanitize_doc(doc)
    assert len(clean["mixer"]["kick"]["au_inserts"]) == 4
    assert "hat" not in clean["mixer"]
    assert "master" not in clean
    assert [mapping["id"] for mapping in clean["midi_mappings"]] == ["m1", "specific"]
    assert clean["midi_mappings"][1]["max_val"] == 500
    legacy = B.create_beat("Legacy omission", root=beat.root.parent, midi_mappings=[], master={"au_inserts": []},
                           mixer={"keys": {"au_inserts": []}}, instruments=[{"id": "plain", "au_instrument": None}])
    saved = json.loads((beat.root.parent / legacy["slug"] / "beat.json").read_text(encoding="utf-8"))
    assert all(key not in saved for key in ("midi_mappings", "mixer", "master"))
    assert "au_instrument" not in saved["instruments"][0]


@pytest.mark.parametrize("value", ["not base64!", "YWJj\n", "aB==", "aA", b"bytes"])
def test_phase4_rejects_invalid_au_state(beat, value):
    with pytest.raises(ProjectError, match="state_b64"):
        B.propose_beat(beat, label="Invalid state", master={"au_inserts": [_au(state_b64=value)]})
    doc = _beat_doc()
    doc["instruments"] = [{"id": "voice", "au_instrument": _au(b"aumu", state_b64=value)}]
    assert "state_b64" not in B._sanitize_doc(doc)["instruments"][0]["au_instrument"]


def test_phase4_au_state_byte_limit(beat):
    at_limit = base64.b64encode(b"\0" * B.MAX_AU_STATE_BYTES).decode()
    oversized = base64.b64encode(b"\0" * (B.MAX_AU_STATE_BYTES + 1)).decode()
    assert len(at_limit) == len(oversized) == B.MAX_AU_BASE64_BYTES
    B.propose_beat(beat, label="At limit", master={"au_inserts": [_au(state_b64=at_limit)]})
    with pytest.raises(ProjectError, match="2 MiB"):
        B.propose_beat(beat, label="Too much state", master={"au_inserts": [_au(state_b64=oversized)]})


def test_phase4_proposal_preserves_state_and_edits_bypass_mapping(beat):
    from aftertake_engine.mcp_server import get_beat, propose_beat

    opaque = base64.b64encode(plistlib.dumps({"data": b"\xff" * 256})).decode("ascii")
    path = beat.root / "beat.json"
    doc = _beat_doc()
    doc["instruments"] = [{"id": "voice", "sound": "lead", "au_instrument": _au(b"aumu", state_b64=opaque)}]
    doc["mixer"] = {"kick": {"au_inserts": [_au(state_b64=opaque)]}}
    doc["master"] = {"au_inserts": [_au(state_b64=opaque)]}
    doc["midi_mappings"] = [_mapping()]
    write_json(path, doc)
    before = path.read_bytes()

    out = propose_beat(
        beat.root.name, label="AU and MIDI", tempo=100, instrument_edits=[{"action": "update", "id": "voice", "pan": -0.5}],
        mixer={"kick": {"delay_send": 0.2}}, master={"gain_db": -2},
        au_bypass_edits=[{"target": "voice", "bypass": True}, {"target": "kick", "slot": 0, "bypass": True}],
        midi_mapping_edits=[{"action": "add", "id": "new", "cc": 74, "target": "master", "param": "pan"}],
    )
    assert path.read_bytes() == before
    proposal = json.loads((beat.root / "beat_proposals.json").read_text(encoding="utf-8"))["proposals"][-1]["beat"]
    assert proposal["instruments"][0]["au_instrument"]["state_b64"] == opaque
    assert proposal["mixer"]["kick"]["au_inserts"][0]["state_b64"] == opaque
    assert proposal["master"]["au_inserts"][0]["state_b64"] == opaque
    assert proposal["instruments"][0]["au_instrument"]["bypass"] is True
    assert proposal["mixer"]["kick"]["au_inserts"][0]["bypass"] is True
    assert proposal["midi_mappings"] == [_mapping(id="new", target="master", param="pan")]
    assert "state_b64" not in json.dumps(out)
    assert "state_b64" not in json.dumps(get_beat(beat.root.name))


@pytest.mark.parametrize("field", ["mixer", "mixer_edits", "master"])
@pytest.mark.parametrize("order", [(1, 0, 2), (3, 0, 1, 2), (1, 2)])
def test_phase4_proposal_preserves_insert_states_by_component_and_occurrence(beat, field, order):
    # Slots 1 and 2 share a component but have distinct opaque settings.
    inserts = [_au(subtype=1), _au(subtype=2), _au(subtype=2), _au(subtype=3)]
    states = [base64.b64encode(plistlib.dumps({"slot": index})).decode("ascii") for index in range(3)]
    saved = {"au_inserts": [{**plugin, "state_b64": state} for plugin, state in zip(inserts, states)]}
    doc = _beat_doc()
    doc["mixer"] = {"kick": saved}
    doc["master"] = saved
    path = beat.root / "beat.json"
    write_json(path, doc)
    before = path.read_bytes()

    patch = {"au_inserts": [inserts[index] for index in order]}
    B.propose_beat(beat, label="Edit inserts", **{field: patch if field == "master" else {"kick": patch}})

    proposed = json.loads((beat.root / "beat_proposals.json").read_text(encoding="utf-8"))["proposals"][-1]["beat"]
    result = proposed["master"] if field == "master" else proposed["mixer"]["kick"]
    assert [(plugin["subtype"], plugin.get("state_b64")) for plugin in result["au_inserts"]] == [
        (inserts[index]["subtype"], states[index] if index < len(states) else None) for index in order
    ]
    assert path.read_bytes() == before


@pytest.mark.parametrize("source", [{"beat": "demo-beat", "audio": "audio.wav"}, None])
def test_get_project_opens_bounced_song_with_or_without_source(tmp_path, monkeypatch, source):
    from aftertake_engine.mcp_server import get_project

    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    song = tmp_path / "demo-beat-song"
    (song / "stems").mkdir(parents=True)
    meta = {"slug": song.name, "title": "Demo", "kind": "song", "linked_beat": "demo-beat",
            "audio": "audio.wav", "sample_rate": SR, "channels": 2, "duration": 0.01}
    if source is not None:
        meta["source"] = source
    write_json(song / "project.json", meta)
    write_json(song / "stems.json", {"source": {"provider": "aftertake-beat", "sample_locked": True},
                                    "parts": [{"part": "vocals", "name": "Vocals", "file": "stems/vocals.wav",
                                               "fix": True, "lag": 0}]})
    for path in [song / "audio.wav", song / "stems" / "vocals.wav"]:
        with wave.open(str(path), "wb") as wav:
            wav.setparams((2, 3, SR, 0, "NONE", ""))
            wav.writeframes(b"\0" * (480 * 2 * 3))
    result = get_project(song.name)
    assert result["slug"] == song.name
    assert result["source_song_dir"] is None
    assert result["audio_path"] == str(song / "audio.wav")
    assert result["stems"][0]["provider"] == "aftertake-beat"


def test_list_projects_ignores_dot_directories_even_with_metadata(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    for slug in ["finished-song", ".aftertake-crashed-bounce", ".other"]:
        write_json(tmp_path / slug / "project.json", {"slug": slug})
    assert [p.name for p in list_projects()] == ["finished-song"]


def test_propose_audio_clip_add_without_id_generates_unique_ids_and_round_trips(beat):
    from aftertake_engine.mcp_server import get_beat, propose_beat

    path = beat.root / "beat.json"
    live = {**_beat_doc(), **_audio_fields()}
    write_json(path, live)
    propose_beat(
        beat.root.name, label="Add two audio clips",
        audio_clip_edits=[
            {"action": "add", "track_id": "voice", "start_bar": bar, "length_bars": 1, "file": "samples/guide.m4a"}
            for bar in (2, 3)
        ],
    )
    assert json.loads(path.read_text(encoding="utf-8")) == live
    proposal = json.loads((beat.root / "beat_proposals.json").read_text(encoding="utf-8"))["proposals"][-1]["beat"]
    clips = proposal["audio_clips"]
    assert clips[0]["id"] == "verse"
    assert len({clip["id"] for clip in clips}) == 3
    assert all(clip["id"].startswith("audio-clip-") for clip in clips[1:])
    write_json(path, proposal)
    assert get_beat(beat.root.name)["audio_clips"] == clips


def _audio_fields():
    return {
        "audio_tracks": [{"id": "voice", "name": "Voice", "gain_db": 1.5, "pan": -0.15, "room_send": 0.3,
                          "color": "cyan", "muted": False, "input_channel": 1, "monitor": True}],
        "audio_clips": [{
            "id": "verse", "track_id": "voice", "name": "Verse", "start_bar": 1.5, "length_bars": 2.5,
            "offset_s": 0.03, "gain_db": -2, "fade_in_ms": 12, "fade_out_ms": 300,
            "file": "samples/guide.m4a", "active_take_id": "t1", "takes": [
                {"id": "t1", "file": "recordings/rec-one.wav", "duration_s": 5, "latency_comp_ms": 22.5,
                 "recorded_at": "2026-12-09T17:00:00+09:00", "gain_db": -1},
                {"id": "t2", "file": "recordings/rec-two.wav", "duration_s": 4},
            ], "comp": [
                {"id": "choose1", "take_id": "t1", "start_s": 0, "end_s": 2.1},
                {"id": "choose2", "take_id": "t2", "start_s": 2.1, "end_s": 3.8, "fade_ms": 20},
            ],
        }],
        "linked_song": "polished-song",
    }


def test_get_and_propose_keep_user_recordings_takes_comp_and_song_link(beat):
    from aftertake_engine.mcp_server import get_beat, propose_beat

    audio = _audio_fields()
    path = beat.root / "beat.json"
    write_json(path, {**_beat_doc(), **audio, "mixer": {"voice": {"eq": {"hp_hz": 90}}}})
    original_bytes = path.read_bytes()
    summary = get_beat(beat.root.name)
    assert {key: summary[key] for key in audio} == audio
    assert summary["mixer"]["voice"]["eq"]["hp_hz"] == 90
    propose_beat(beat.root.name, label="Different tempo", tempo=105.0)
    first = json.loads((beat.root / "beat_proposals.json").read_text(encoding="utf-8"))["proposals"][0]
    assert {key: first["beat"][key] for key in audio} == audio
    assert "audio_base" not in first
    propose_beat(
        beat.root.name, label="Comp and track",
        audio_track_edits=[{"action": "update", "id": "voice", "gain_db": 3, "input_channel": 0}],
        audio_clip_edits=[{"action": "update", "id": "verse", "active_take_id": "t2", "offset_s": 0.15}],
        automation_edits=[{"action": "add", "id": "v", "target": "voice", "param": "gain_db",
                           "points": [{"id": "p", "step": 0, "value": -2}]}],
    )
    last = json.loads((beat.root / "beat_proposals.json").read_text(encoding="utf-8"))["proposals"][-1]
    assert last["audio_base"] == {key: audio[key] for key in ("audio_tracks", "audio_clips")}
    assert last["beat"]["audio_tracks"] == [{**audio["audio_tracks"][0], "gain_db": 3, "input_channel": 0}]
    assert last["beat"]["audio_clips"] == [{**audio["audio_clips"][0], "active_take_id": "t2", "offset_s": 0.15}]
    assert last["beat"]["linked_song"] == audio["linked_song"]
    assert last["beat"]["automation"][0]["target"] == "voice"
    assert path.read_bytes() == original_bytes


@pytest.mark.parametrize("path", ["../a.wav", "recordings/../a.wav", "samples/a/b.wav", "samples\\a.wav",
                                  "/recordings/a.wav", "other/a.wav", "samples/a\0.wav"])
def test_audio_media_path_traversal_rejected_before_writing(tmp_path, path):
    source = _audio_fields()
    source["audio_clips"][0]["file"] = path
    with pytest.raises(ProjectError, match="audio_clip.file"):
        B.create_beat("Invalid file", root=tmp_path, **source)
    source = _audio_fields()
    source["audio_clips"][0]["takes"][0]["file"] = path
    with pytest.raises(ProjectError, match="take.file"):
        B.create_beat("Invalid take", root=tmp_path, **source)
    assert list(tmp_path.iterdir()) == []


@pytest.mark.parametrize("slug", ["", ".", "../song", "song/part", "song\\part", "song..other", "bad\0song"])
def test_linked_song_is_a_single_sibling_name(tmp_path, slug):
    with pytest.raises(ProjectError, match="linked_song"):
        B.create_beat("Invalid link", linked_song=slug, root=tmp_path)
    assert list(tmp_path.iterdir()) == []


@pytest.mark.parametrize("field,value", [("length_bars", 0), ("start_bar", -1), ("fade_in_ms", 5001),
                                          ("active_take_id", "absent"), ("comp", [
                                              {"id": "c", "take_id": "t2", "start_s": 4, "end_s": 5}
                                          ])])
def test_invalid_audio_ranges_or_take_references_rejected(tmp_path, field, value):
    audio = _audio_fields()
    audio["audio_clips"][0][field] = value
    with pytest.raises(ProjectError):
        B.create_beat("Invalid clip", root=tmp_path, **audio)
    assert list(tmp_path.iterdir()) == []


def test_audio_tracks_share_the_drum_and_instrument_id_space(tmp_path, beat):
    for ident, instruments in [("kick", []), ("hat", []), ("bass", []), ("keys", []), ("master", []),
                               ("synth", [{"id": "synth", "sound": "lead"}])]:
        with pytest.raises(ProjectError, match="id가 겹쳐요"):
            B.create_beat("Collision", root=tmp_path, instruments=instruments, audio_tracks=[{"id": ident}])
    path = beat.root / "beat.json"
    audio = _audio_fields()
    write_json(path, {**_beat_doc(), **audio})
    with pytest.raises(ProjectError, match="id가 겹쳐요"):
        B.propose_beat(beat, label="Conflicting MIDI track", instrument_edits=[{"action": "add", "id": "voice"}])
    with pytest.raises(ProjectError, match="id가 겹쳐요"):
        B.propose_beat(beat, label="Conflicting audio track", audio_track_edits=[{"action": "add", "id": "kick"}])
    with pytest.raises(ProjectError, match="audio_clip.file"):
        B.propose_beat(beat, label="Bad take file",
                       audio_clip_edits=[{"action": "update", "id": "verse", "file": "recordings/../a.wav"}])
    assert not (beat.root / "beat_proposals.json").exists()
    collided = copy.deepcopy(audio)
    collided["audio_tracks"][0]["id"] = "hat"
    write_json(path, {**_beat_doc(), **collided})
    with pytest.raises(ProjectError, match="id가 겹쳐요"):
        B.summary(beat)


def test_audio_create_and_structured_add_remove_keep_only_explicit_fields(tmp_path):
    created = B.create_beat("Recording session", root=tmp_path, **_audio_fields())
    p = Project(tmp_path / created["slug"])
    assert created["audio_tracks"][0]["input_channel"] == 1
    assert created["audio_clips"][0]["takes"][1]["file"] == "recordings/rec-two.wav"
    with pytest.raises(ProjectError, match="트랙이 없어요"):
        B.propose_beat(p, label="Would orphan a clip", audio_track_edits=[{"action": "remove", "id": "voice"}])
    B.propose_beat(
        p, label="Replace audio row",
        audio_track_edits=[{"action": "remove", "id": "voice"}, {"action": "add", "id": "guitar"}],
        audio_clip_edits=[{"action": "remove", "id": "verse"},
                          {"action": "add", "id": "riff", "track_id": "guitar", "file": "samples/guitar.mp3"}],
    )
    candidate = json.loads((p.root / "beat_proposals.json").read_text(encoding="utf-8"))["proposals"][0]["beat"]
    assert candidate["audio_tracks"][0]["id"] == "guitar"
    assert candidate["audio_clips"] == [{"id": "riff", "track_id": "guitar", "file": "samples/guitar.mp3",
                                          "length_bars": 1.0, "start_bar": 0.0}]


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


def test_create_beat_builds_canonical_beat_json_and_refuses_bad_input_before_mkdir(tmp_path, monkeypatch):
    from pathlib import Path

    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    out = B.create_beat("밤 산책", vibe="lofi", key="Dm", tempo=82, seed=42)
    root = Path(out["folder"])
    assert out["created"] is True and out["tempo"] == 82 and out["key"] == {"root": 2, "mode": "minor"}
    assert [s["name"] for s in out["sections"]] == ["전주", "1절", "후렴", "후주"]
    assert all(s["id"] for s in out["sections"])
    doc = json.loads((root / "beat.json").read_text(encoding="utf-8"))
    meta = json.loads((root / "project.json").read_text(encoding="utf-8"))
    assert meta["kind"] == "beat" and doc["tempo"] == 82 and doc["swing"] == pytest.approx(0.62)
    assert set(doc.keys()) == {
        "schema_version", "tempo", "swing", "key", "tracks", "sections", "keys", "bass", "humanize", "room", "seed", "updated"
    }
    assert doc["room"] == pytest.approx(0.22)
    # validation errors never leave an empty project directory behind
    before = sorted(p.name for p in tmp_path.iterdir())
    with pytest.raises(Exception, match="tempo"):
        B.create_beat("깨진 비트", tempo=300)
    with pytest.raises(Exception, match="코드"):
        B.create_beat("깨진 코드", sections=[{"name": "1절", "bars": 4, "chords": ["Hmaj7"]}])
    assert sorted(p.name for p in tmp_path.iterdir()) == before


def test_create_beat_supports_custom_step_patterns_and_shorthand(tmp_path, monkeypatch):
    from pathlib import Path

    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    out = B.create_beat(
        "트랩 스케치",
        vibe="dark",
        key="F#m",
        sections=[
            {"name": "1절", "bars": 4, "pattern": {"bars": 1, "hits": {"kick": [0, 7, {"step": 10, "vel": 0.9}], "hat": [0, 2, 4, 6]}},
             "chords": ["F#m7", None, "Dmaj7", "C#7"], "mute": ["shaker"]},
            {"name": "휴식", "bars": 2, "drum_preset": "none", "chords": ["N.C."], "mute": ["keys", "bass"]},
        ],
    )
    root = Path(out["folder"])
    doc = json.loads((root / "beat.json").read_text(encoding="utf-8"))
    assert doc["key"] == {"root": 6, "mode": "minor"}
    assert doc["sections"][0]["pattern"]["hits"]["kick"] == [
        {"step": 0, "vel": 0.9}, {"step": 7, "vel": 0.5}, {"step": 10, "vel": 0.9}
    ]
    assert out["sections"][1]["chords"] == ["N.C.", "N.C."]
    assert out["sections"][1]["keys"] is False and out["sections"][1]["bass"] is False


def test_propose_beat_edits_without_touching_beat_json_and_tracks_receipts(beat):
    before_beat_text = (beat.root / "beat.json").read_text(encoding="utf-8")

    # 1) No-op proposal is refused
    with pytest.raises(Exception, match="바뀐 내용"):
        B.propose_beat(beat, label="변화 없음", tempo=90)

    # 2) Targeted section_edits + tempo + key transpose
    p1 = B.propose_beat(
        beat,
        label="드럼 강화 + 브릿지",
        note="후렴 전 브릿지를 넣고 속도를 올렸어요",
        tempo=96,
        key="D",
        section_edits=[
            {"action": "update", "name": "1절", "drum_preset": "trap", "bars": 8},
            {"action": "add", "name": "브릿지", "after": "1절", "bars": 4, "energy": "quiet"},
            {"action": "update", "index": 0, "mute_remove": ["bass"]},
        ],
    )
    assert p1["status"] == "pending" and p1["tempo"] == 96 and p1["bars"] == 14
    assert [s["name"] for s in p1["sections"]] == ["인트로", "1절", "브릿지"]
    # Transposed +2 semitones: Dm9 -> Em9, G13 -> A13 (4-bar cycle repeated twice over 8 bars)
    assert p1["sections"][0]["chords"] == ["Em9", "Em9"]
    assert p1["sections"][1]["chords"] == ["A13", "A13", "N.C.", "N.C.", "A13", "A13", "N.C.", "N.C."]
    # App-owned beat.json stayed completely untouched!
    assert (beat.root / "beat.json").read_text(encoding="utf-8") == before_beat_text

    # get_beat reports proposals newest-first
    s = B.summary(beat)
    assert s["pending_proposals"] == 1 and s["proposals"][0]["id"] == p1["id"]
    assert s["proposals"][0]["current_base"] is True

    # 3) Simulate app handling p1 in app.json; next propose_beat drops p1 from beat_proposals.json
    write_json(beat.root / "app.json", {"schema_version": 1, "handled_proposals": {p1["id"]: "applied"}})
    assert B.summary(beat)["proposals"][0]["status"] == "applied"
    assert B.summary(beat)["pending_proposals"] == 0

    p2 = B.propose_beat(beat, label="로파이 전환", vibe="lofi")
    raw_file = json.loads((beat.root / "beat_proposals.json").read_text(encoding="utf-8"))
    assert [pr["id"] for pr in raw_file["proposals"]] == [p2["id"]]

    # 4) move / remove / full sections replacement
    p3 = B.propose_beat(
        beat,
        label="인트로 뒤로 + 브릿지 교체",
        section_edits=[
            {"action": "add", "name": "후렴", "bars": 4, "energy": "full"},
            {"action": "move", "name": "인트로", "to": 2},
            {"action": "remove", "id": "b"},
        ],
    )
    assert [s["name"] for s in p3["sections"]] == ["후렴", "인트로"]

    p4 = B.propose_beat(
        beat,
        label="전체 구조 새로 짜기",
        sections=[{"name": "후렴", "bars": 8, "drum_preset": "four", "chords": ["C", "G", "Am", "F"]}],
    )
    assert len(p4["sections"]) == 1 and p4["sections"][0]["name"] == "후렴" and p4["bars"] == 8


def test_mcp_create_and_propose_beat_and_instructions_limit(tmp_path, monkeypatch):
    from aftertake_engine import mcp_server as M

    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    assert len(M.mcp.instructions) <= 3200

    created = M.create_beat("AI 테스트 비트", vibe="pop", mood="bright")
    assert created["slug"] == "AI-테스트-비트" and created["tempo"] == 112
    proposed = M.propose_beat(
        created["slug"],
        label="후렴 4마디 늘리기",
        section_edits=[{"name": "후렴", "bars": 12}],
    )
    assert proposed["bars"] == 36
    info = M.get_beat(created["slug"])
    assert info["pending_proposals"] == 1 and info["proposals"][0]["label"] == "후렴 4마디 늘리기"


def test_propose_beat_vibe_with_minor_key_and_unicode_chords(tmp_path, monkeypatch):
    from pathlib import Path

    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    created = B.create_beat("코드 정규화", vibe="hiphop")
    p = Project(Path(created["folder"]))

    res = B.propose_beat(p, label="단조 로파이", vibe="lofi", key="Dm")
    assert res["key"] == {"root": 2, "mode": "minor"}
    chords = res["sections"][1]["chords"]
    # Minor progression at D should never turn into major F#m/Dmaj chords
    assert any(c.startswith("Dm") for c in chords)
    assert all("♯" not in c and "#" not in c for c in chords if c != "N.C.")

    norm = B.propose_beat(
        p,
        label="유니코드 플랫",
        section_edits=[{"action": "update", "name": "1절", "chords": ["Bbmaj7", "F♯m7", "G13", "N.C."]}],
    )
    assert norm["sections"][1]["chord_cycle"] == ["B♭maj7", "F#m7", "G13", "N.C."]


def test_propose_beat_null_new_name_nc_intro_and_zero_tempo(tmp_path, monkeypatch):
    from pathlib import Path

    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    created = B.create_beat(
        "무음 인트로",
        sections=[
            {"name": "전주", "bars": 4, "drum_preset": "hats", "chords": ["N.C."]},
            {"name": "1절", "bars": 8, "drum_preset": "boombap", "chords": ["Dm9", "G13", "Cmaj9", "A7"]},
        ],
    )
    root = Path(created["folder"])
    doc = json.loads((root / "beat.json").read_text(encoding="utf-8"))
    doc["tempo"] = 0
    write_json(root / "beat.json", doc)

    p = Project(root)
    info = B.summary(p)
    assert info["tempo"] == 50.0

    prop = B.propose_beat(
        p,
        label="널 이름 + 후렴 추가",
        section_edits=[
            {"action": "update", "name": "1절", "new_name": None, "bars": 12},
            {"action": "add", "name": "후렴", "bars": 8, "energy": "full"},
        ],
    )
    chorus = next(s for s in prop["sections"] if s["name"] == "후렴")
    assert prop["sections"][1]["name"] == "1절"
    assert chorus["chord_cycle"] == ["Dm9", "G13", "Cmaj9", "A7"]


def test_propose_beat_humanize_change_described(beat):
    res = B.propose_beat(beat, label="손맛 끄기", humanize=False)
    assert "사람 손맛" in res["changes"]


def test_presets_match_swift():
    import re
    from pathlib import Path

    swift_path = Path(__file__).resolve().parents[2] / "app/Sources/AfterTake/Beat/BeatPresets.swift"
    if not swift_path.exists():
        pytest.skip("BeatPresets.swift not found")
    src = swift_path.read_text(encoding="utf-8")

    # 1. DrumPreset IDs
    drum_ids = set(re.findall(r'DrumPreset\(\s*id:\s*"([^"]+)"', src))
    assert drum_ids == set(B.DRUM_PRESETS.keys())

    # 2. ChordProgression IDs & (step, quality) tuples
    prog_pat = re.compile(
        r'ChordProgression\(\s*id:\s*"([^"]+)"(?:(?!ChordProgression\().)*?chords:\s*\[([^\]]+)\]',
        re.DOTALL,
    )
    swift_progs = {}
    for pid, chords_raw in prog_pat.findall(src):
        tuples = [(int(s), q) for s, q in re.findall(r'\((\d+),\s*"([^"]*)"\)', chords_raw)]
        swift_progs[pid] = tuples
    assert swift_progs == B.PROGRESSIONS

    # 3. BeatMood IDs, isMinor, progressionID
    mood_pat = re.compile(
        r'BeatMood\(\s*id:\s*"([^"]+)"(?:(?!BeatMood\().)*?isMinor:\s*(true|false),\s*progressionID:\s*"([^"]+)"',
        re.DOTALL,
    )
    swift_moods = {mid: (minor == "true", pid) for mid, minor, pid in mood_pat.findall(src)}
    assert swift_moods == B.MOODS

    # 4. BeatVibe IDs, tempos, swing, rhythms, defaultMoodID, and EnergyRecipes
    vibe_pat = re.compile(
        r'BeatVibe\(\s*id:\s*"([^"]+)"(?:(?!BeatVibe\().)*?'
        r'slowTempo:\s*([\d.]+),\s*normalTempo:\s*([\d.]+),\s*fastTempo:\s*([\d.]+),\s*swing:\s*([\d.]+),\s*'
        r'keysRhythm:\s*"([^"]+)",\s*bassRhythm:\s*"([^"]+)",\s*defaultMoodID:\s*"([^"]+)",\s*'
        r'quiet:\s*EnergyRecipe\(drumID:\s*"([^"]+)",\s*mute:\s*\[([^\]]*)\]\),\s*'
        r'normal:\s*EnergyRecipe\(drumID:\s*"([^"]+)",\s*mute:\s*\[([^\]]*)\]\),\s*'
        r'full:\s*EnergyRecipe\(drumID:\s*"([^"]+)",\s*mute:\s*\[([^\]]*)\]\)',
        re.DOTALL,
    )
    swift_vibes = {}
    for m in vibe_pat.finditer(src):
        vid, _slow, normal, _fast, swing, kr, br, dm, qd, qm, nd, nm, fd, fm = m.groups()
        swift_vibes[vid] = {
            "tempo": float(normal),
            "swing": float(swing),
            "keys_rhythm": kr,
            "bass_rhythm": br,
            "default_mood": dm,
            "recipes": {
                "quiet": (qd, re.findall(r'"([^"]+)"', qm)),
                "normal": (nd, re.findall(r'"([^"]+)"', nm)),
                "full": (fd, re.findall(r'"([^"]+)"', fm)),
            },
        }
    py_vibes = {k: v for k, v in B.VIBES.items() if k != "empty"}
    assert swift_vibes == py_vibes


def test_beat_shorthand_and_sound_presets(tmp_path, monkeypatch):
    from pathlib import Path

    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    out = B.create_beat(
        "스트루델 단축",
        vibe="pop",
        keys_sound="rhodes",
        bass_sound="upright-bass",
        sections=[
            {
                "name": "1절",
                "bars": 4,
                "pattern": {
                    "bars": 1,
                    "hits": {
                        "kick": "X... ..o. x...",
                        "hat": "x.x.x.x.x.x.x.x.",
                    },
                },
                "chords": ["Cmaj7", "Am7", "Dm9", "G13"],
            }
        ],
    )
    doc = json.loads((Path(out["folder"]) / "beat.json").read_text(encoding="utf-8"))
    assert doc["keys"]["sound"] == "rhodes"
    assert doc["bass"]["sound"] == "upright-bass"
    assert doc["sections"][0]["pattern"]["hits"]["kick"] == [
        {"step": 0, "vel": 1.0},
        {"step": 6, "vel": 0.4},
        {"step": 8, "vel": 0.9},
    ]

    # SoundFont identifier round-trip via propose_beat
    prop = B.propose_beat(Project(Path(out["folder"])), label="SF2 테스트", keys_sound="sf2:FluidR3Mono_GM.sf2:4")
    assert prop["status"] == "pending"
    with pytest.raises(Exception, match="keys_sound"):
        B.create_beat("나쁜 경로", keys_sound="sf2:../evil.sf2")


def test_mcp_beat_room_create_get_propose_and_validation(tmp_path, monkeypatch):
    from pathlib import Path
    from aftertake_engine import mcp_server

    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    created = mcp_server.create_beat("공간감 테스트", vibe="lofi", room=0.45)
    assert mcp_server.get_beat(created["slug"])["room"] == pytest.approx(0.45)

    prop = mcp_server.propose_beat(created["slug"], label="공간감 줄이기", room=0.1)
    assert any("공간감 45%→10%" in c for c in prop["changes"])
    saved_props = json.loads((Path(created["folder"]) / "beat_proposals.json").read_text(encoding="utf-8"))
    assert saved_props["proposals"][-1]["beat"]["room"] == pytest.approx(0.1)

    # Legacy beat without room defaults effective room to 0.0
    legacy = _beat_doc()
    legacy_dir = tmp_path / "legacy-beat"
    legacy_dir.mkdir()
    write_json(legacy_dir / "project.json", {
        "schema_version": 1, "kind": "beat", "title": "legacy", "created": "2026-11-25T01:00:00.000+09:00",
    })
    write_json(legacy_dir / "beat.json", legacy)
    assert mcp_server.get_beat("legacy-beat")["room"] == 0.0
    with pytest.raises(Exception, match="바뀐 내용이 없어요"):
        mcp_server.propose_beat("legacy-beat", label="동일", room=0.0)

    for bad in (-0.1, 1.5, True):
        with pytest.raises(Exception, match="room"):
            mcp_server.create_beat("잘못된 공간감", room=bad)


def test_beat_daw_instruments_clips_fills_and_ratchets(tmp_path, monkeypatch):
    from pathlib import Path
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    from aftertake_engine import mcp_server

    assert B._parse_pitch(60) == 60
    assert B._parse_pitch("C4") == 60
    assert B._parse_pitch("F#5") == 78
    assert B._parse_pitch("B♭3") == 58
    assert B._parse_pitch("Eb4") == 63
    with pytest.raises(Exception, match="음높이"):
        B._parse_pitch("Z9")

    created = mcp_server.create_beat(
        "DAW 비트 테스트",
        vibe="hiphop",
        tempo=132,
        sections=[
            {
                "id": "verse",
                "name": "벌스",
                "bars": 4,
                "pattern": {
                    "bars": 1,
                    "hits": {
                        "kick": [{"step": 0, "vel": 1.0, "offset": 0.05}],
                        "hat": [{"step": 2, "vel": 0.75, "ratchet": 3, "prob": 0.6}],
                    },
                },
                "chords": ["Am7", "Dm7", "Fmaj7", "E7"],
                "fill_preset": "snare-roll",
            },
            {
                "id": "hook",
                "name": "후렴",
                "bars": 2,
                "pattern": {"bars": 1, "hits": {"kick": "x...x..."}},
                "chords": ["Am7", "Fmaj7"],
                "fills": [{
                    "start_bar": 1,
                    "bars": 1,
                    "name": "커스텀 롤",
                    "replace": False,
                    "hits": {"snare": [{"step": 14, "vel": 0.9, "ratchet": 2}]},
                }],
            },
        ],
        instruments=[
            {"id": "lead1", "name": "톱신스", "sound": "lead", "octave": 1, "pan": -0.25, "room_send": 0.4},
        ],
        clips=[
            {
                "id": "clip1",
                "track_id": "lead1",
                "name": "벌스 훅",
                "start_bar": 0,
                "bars": 4,
                "loop_bars": 2,
                "notes": [
                    {"pitch": "C4", "step": 0, "len": 1.5, "vel": 0.9},
                    {"pitch": "E♭4", "step": 18, "len": 1.0, "vel": 0.7},
                ],
            },
        ],
    )
    info = mcp_server.get_beat(created["slug"])
    assert len(info["instruments"]) == 1
    assert info["instruments"][0]["id"] == "lead1"
    assert info["instruments"][0]["octave"] == 1
    assert len(info["clips"]) == 1
    assert info["clips"][0]["loop_bars"] == 2
    assert [n["pitch"] for n in info["clips"][0]["notes"]] == [60, 63]
    verse = info["sections"][0]
    assert len(verse["fills"]) == 1 and verse["fills"][0]["start_bar"] == 3
    hat_hit = verse["pattern"]["hits"]["hat"][0]
    assert hat_hit["ratchet"] == 3 and hat_hit["prob"] == 0.6

    prop = mcp_server.propose_beat(
        created["slug"],
        label="신스 패드 추가 및 클립 수정",
        instrument_edits=[
            {"action": "add", "id": "pad1", "name": "패드", "sound": "pad-synth", "room_send": 0.6},
            {"action": "update", "id": "lead1", "sound": "pluck", "octave": 0},
        ],
        clip_edits=[
            {"action": "add", "id": "keys_ov", "track_id": "keys", "start_bar": 0, "bars": 2,
             "notes": [{"pitch": "C5", "step": 0, "len": 4}]},
            {"action": "update", "id": "clip1", "muted": True},
        ],
    )
    assert prop["status"] == "pending"
    proposals_doc = json.loads((Path(created["folder"]) / "beat_proposals.json").read_text(encoding="utf-8"))
    prop_beat = proposals_doc["proposals"][0]["beat"]
    assert {i["id"]: i["sound"] for i in prop_beat["instruments"]} == {"lead1": "pluck", "pad1": "pad-synth"}
    by_clip = {c["id"]: c for c in prop_beat["clips"]}
    assert by_clip["clip1"]["muted"] is True
    assert by_clip["keys_ov"]["track_id"] == "keys"

    # Legacy beats omit optional DAW arrays when empty
    plain = mcp_server.create_beat("기본 비트")
    plain_raw = json.loads((Path(plain["folder"]) / "beat.json").read_text(encoding="utf-8"))
    assert "instruments" not in plain_raw and "clips" not in plain_raw
    plain_info = mcp_server.get_beat(plain["slug"])
    assert plain_info["instruments"] == [] and plain_info["clips"] == []

    # Validation rejections
    for kwargs, pattern in [
        ({"sections": [{"name": "A", "bars": 2, "pattern": {"bars": 1, "hits": {"hat": [{"step": 0, "ratchet": 5}]}}, "chords": ["Am"]}]}, "ratchet"),
        ({"sections": [{"name": "A", "bars": 2, "pattern": {"bars": 1, "hits": {"hat": [{"step": 0, "offset": 0.9}]}}, "chords": ["Am"]}]}, "offset"),
        ({"sections": [{"name": "A", "bars": 2, "pattern": {"bars": 1, "hits": {"hat": [{"step": 0, "prob": 0.05}]}}, "chords": ["Am"]}]}, "prob"),
        ({"sections": [{"name": "A", "bars": 2, "fill_preset": "unknown-fill", "chords": ["Am"]}]}, "preset"),
        ({"instruments": [{"id": "keys", "sound": "lead"}]}, "keys"),
        ({"clips": [{"track_id": "nonexistent", "start_bar": 0, "bars": 2, "notes": []}]}, "track_id"),
    ]:
        with pytest.raises(Exception, match=pattern):
            mcp_server.create_beat("오류 검증", **kwargs)




def test_mcp_creates_and_proposes_mixer_automation_without_rewriting_beat(tmp_path, monkeypatch):
    from aftertake_engine import mcp_server as M

    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    created = M.create_beat(
        "믹서 테스트",
        instruments=[{"id": "lead-1", "sound": "lead"}],
        mixer={
            "kick": {"eq": {"hp_hz": 52, "low_db": 3}, "delay_send": 0.12},
            "bass": {"comp": {"threshold_db": -24, "ratio": 5, "attack_ms": 1,
                              "release_ms": 150, "sidechain_source": "kick"}},
            "lead-1": {"mute": True},
        },
        delay={"enabled": True, "division": "1/8d", "mix": 0.3, "feedback": 0.58, "ping_pong": True},
        master={"gain_db": -2, "limiter_ceiling_db": -1.5, "limiter_drive_db": 2},
        automation=[{"id": "bass-pan", "target": "bass", "param": "pan", "points": [
            {"id": "end", "step": 8, "value": 0.5}, {"id": "start", "step": 0, "value": -0.5, "curve": "exp"},
        ]}],
    )
    project = Project.open(created["slug"])
    path = project.root / "beat.json"
    original = path.read_bytes()
    canonical = json.loads(original)
    summary = M.get_beat(created["slug"])
    for field in ("mixer", "delay", "master", "automation"):
        assert summary[field] == canonical[field] == created[field]
    assert canonical["mixer"]["kick"]["eq"] == {"hp_hz": 52, "low_db": 3, "mid_db": 0, "high_db": 0}
    assert canonical["mixer"]["bass"]["comp"]["sidechain_source"] == "kick"
    assert [p["id"] for p in canonical["automation"][0]["points"]] == ["start", "end"]

    result = M.propose_beat(
        created["slug"], label="다운비트와 딜레이",
        mixer_edits={"kick": {"delay_send": 0.2, "eq": {"high_db": -3}}, "lead-1": None},
        delay={"division": "1/4t"}, master={"comp": {"threshold_db": -12}},
        automation_edits=[
            {"action": "update", "id": "bass-pan", "muted": True},
            {"action": "add", "id": "master-hp", "target": "master", "param": "hp_hz",
             "points": [{"step": 1.5, "value": 20, "curve": "step"}]},
        ],
    )
    assert path.read_bytes() == original
    assert {"믹서", "딜레이", "마스터", "오토메이션"} <= set(result["changes"])
    stored = json.loads((project.root / "beat_proposals.json").read_text(encoding="utf-8"))["proposals"][-1]["beat"]
    assert stored["mixer"]["kick"]["eq"] == {"hp_hz": 52, "low_db": 3, "mid_db": 0, "high_db": -3}
    assert stored["mixer"]["kick"]["delay_send"] == 0.2
    assert "lead-1" not in stored["mixer"]
    assert stored["delay"] == {**canonical["delay"], "division": "1/4t"}
    assert stored["master"]["gain_db"] == -2
    assert stored["master"]["comp"] == {"threshold_db": -12, "ratio": 3, "attack_ms": 10, "release_ms": 100}
    assert stored["automation"][0]["muted"] is True
    assert stored["automation"][1]["points"][0]["id"]
    assert stored["automation"][1]["points"][0]["curve"] == "step"

    removed = B.propose_beat(project, label="설정 초기화", mixer={}, delay={}, master={},
                             automation_edits=[{"action": "remove", "id": "bass-pan"}])
    assert all(k not in removed for k in ("mixer", "delay", "master", "automation"))
    assert path.read_bytes() == original


@pytest.mark.parametrize(("options", "field"), [
    ({"mixer": {"kick": {"delay_send": 1.5}}}, r"mixer\.kick\.delay_send"),
    ({"mixer": {"missing": {"mute": True}}}, "트랙 ID"),
    ({"mixer": {"kick": {"eq": {"mid_q": 0.1}}}}, r"eq\.mid_q"),
    ({"mixer": {"bass": {"comp": {"sidechain_source": "missing"}}}}, "sidechain_source"),
    ({"mixer": {"kick": {"comp": {"ratio": float("nan")}}}}, "ratio"),
    ({"delay": {"feedback": 0.86}}, "delay.feedback"),
    ({"delay": {"mix": 10**1000}}, "delay.mix"),
    ({"delay": {"enabled": 1}}, "true/false"),
    ({"delay": {"division": "1/32"}}, "division"),
    ({"master": {"limiter_ceiling_db": -4}}, "limiter_ceiling_db"),
    ({"automation": [{"target": "master", "param": "gain_db", "points": [{"step": 0, "value": 7}]}]}, "value"),
    ({"automation": [{"target": "kick", "param": "room_send", "points": [{"step": -1, "value": 0.2}]}]}, "step"),
    ({"automation": [{"target": "kick", "param": "pan", "points": [{"step": 0, "value": 0, "curve": "sine"}]}]}, "curve"),
    ({"automation": [{"target": "kick", "param": "bad"}]}, "param"),
])
def test_mix_validation_happens_before_project_creation(tmp_path, options, field):
    with pytest.raises(ProjectError, match=field):
        B.create_beat("오류 테스트", root=tmp_path, **options)
    assert list(tmp_path.iterdir()) == []


def test_legacy_mix_omission_and_recovery_of_out_of_range_stored_values(beat, tmp_path):
    fields = ("mixer", "delay", "master", "automation")
    assert all(k not in B.summary(beat) for k in fields)
    empty = B.create_beat("빈 믹서", root=tmp_path, mixer={}, delay={}, master={}, automation=[])
    assert all(k not in empty for k in fields)

    doc = _beat_doc()
    doc["mixer"] = {"kick": {"eq": {"hp_hz": -1, "low_db": 90, "high_hz": 99_000},
                             "comp": {"release_ms": 5000, "sidechain_source": "kick"},
                             "delay_send": 99}, "missing": {"mute": True}}
    doc["delay"] = {"enabled": True, "division": "bogus", "feedback": 9}
    doc["master"] = {"gain_db": -100, "limiter_ceiling_db": 7}
    doc["automation"] = [{"id": "a", "target": "kick", "param": "pan",
                          "points": [{"id": "p", "step": -5, "value": 9}]}]
    write_json(beat.root / "beat.json", doc)
    data = B.summary(beat)
    assert sorted(data["mixer"]) == ["kick"]
    assert data["mixer"]["kick"]["eq"] == {"hp_hz": 20, "low_db": 12, "mid_db": 0, "high_db": 0, "high_hz": 16_000}
    assert data["mixer"]["kick"]["comp"]["release_ms"] == 1000
    assert "sidechain_source" not in data["mixer"]["kick"]["comp"]
    assert data["mixer"]["kick"]["delay_send"] == 1
    assert data["delay"] == {"enabled": True, "feedback": 0.85}
    assert data["master"] == {"gain_db": -12, "limiter_ceiling_db": 0}
    assert data["automation"][0]["points"] == [{"id": "p", "step": 0, "value": 1}]

    original = (beat.root / "beat.json").read_bytes()
    with pytest.raises(ProjectError, match=r"eq\.high_db"):
        B.propose_beat(beat, label="오류", mixer_edits={"kick": {"eq": {"high_db": -13}}})
    with pytest.raises(ProjectError, match="없는 오토메이션 레인"):
        B.propose_beat(beat, label="오류", automation_edits=[{"action": "remove", "id": "missing"}])
    assert (beat.root / "beat.json").read_bytes() == original
    assert not (beat.root / "beat_proposals.json").exists()


def test_automation_normalization_keeps_last_lane_per_route(beat, tmp_path):
    lanes = [
        {"id": "old", "target": "kick", "param": "pan", "points": [{"id": "p1", "step": 0, "value": -1}]},
        {"id": "send", "target": "kick", "param": "room_send", "points": []},
        {"id": "new", "target": "kick", "param": "pan", "points": [{"id": "p2", "step": 1, "value": 0.5}]},
    ]
    created = B.create_beat("Curves", root=tmp_path, automation=lanes)
    assert created["automation"] == lanes[1:]
    write_json(beat.root / "beat.json", {**_beat_doc(), "automation": lanes})
    assert B.summary(beat)["automation"] == lanes[1:]
    changes = B.propose_beat(beat, label="Pan", automation_edits=[
        {"action": "add", "id": "replacement", "target": "kick", "param": "pan", "points": []},
    ])
    assert [lane["id"] for lane in changes["automation"]] == ["send", "replacement"]


@pytest.mark.parametrize(("ids", "duplicate"), [
    (["kick"], "kick"), (["keys"], "keys"), (["bass"], "bass"), (["master"], "master"),
    (["lead", " lead "], "lead"),
])
def test_create_rejects_colliding_row_ids(tmp_path, ids, duplicate):
    with pytest.raises(ProjectError, match=duplicate):
        B.create_beat("Collision", root=tmp_path, instruments=[{"id": row} for row in ids])
    assert list(tmp_path.iterdir()) == []


def test_proposal_rejects_drum_and_instrument_id_collisions(beat):
    original = (beat.root / "beat.json").read_bytes()
    with pytest.raises(ProjectError, match="kick"):
        B.propose_beat(beat, label="Clash", instruments=[{"id": "kick"}])
    with pytest.raises(ProjectError, match="hat"):
        B.propose_beat(beat, label="Clash", instrument_edits=[{"action": "add", "id": "hat"}])
    assert (beat.root / "beat.json").read_bytes() == original

    doc = _beat_doc()
    for duplicate in ("kick", "keys", "bass"):
        bad = {**doc, "tracks": [*doc["tracks"], {**doc["tracks"][0], "id": duplicate}]}
        write_json(beat.root / "beat.json", bad)
        with pytest.raises(ProjectError, match=duplicate):
            B.propose_beat(beat, label="Bad rows", tempo=131)
    assert not (beat.root / "beat_proposals.json").exists()


def test_mcp_proposes_keys_and_bass_pan_and_room_sends(beat):
    from aftertake_engine import mcp_server as M

    path = beat.root / "beat.json"
    original = path.read_bytes()
    result = M.propose_beat(beat.root.name, label="Stereo placement", keys_pan=-0.4, bass_pan=0.25,
                            keys_room_send=0.7, bass_room_send=0)
    assert result["changes"] == ["건반 설정", "베이스 설정"]
    proposal = json.loads((beat.root / "beat_proposals.json").read_text(encoding="utf-8"))["proposals"][0]["beat"]
    assert (proposal["keys"]["pan"], proposal["keys"]["room_send"]) == (-0.4, 0.7)
    assert (proposal["bass"]["pan"], proposal["bass"]["room_send"]) == (0.25, 0)
    assert path.read_bytes() == original
    for field, value in (("keys_pan", -1.01), ("bass_pan", 1.01), ("keys_room_send", 1.01), ("bass_room_send", -0.01)):
        with pytest.raises(ProjectError, match=field):
            B.propose_beat(beat, label="Out of range", **{field: value})


def test_unknown_mix_field_error_lists_allowed_keys(tmp_path, beat):
    with pytest.raises(ProjectError) as unknown_eq:
        B.create_beat("Typo", root=tmp_path, mixer={"kick": {"eq": {"hz": 80}}})
    assert "mixer.kick.eq" in str(unknown_eq.value)
    assert "hz (사용 가능: bypass, high_db, high_hz, hp_hz, low_db, low_hz, mid_db, mid_hz, mid_q)" in str(unknown_eq.value)
    with pytest.raises(ProjectError) as unknown_delay:
        B.propose_beat(beat, label="Typo", delay={"tempo_sync": True})
    assert "tempo_sync (사용 가능: division, enabled, feedback, hp_hz, lp_hz, mix, ping_pong)" in str(unknown_delay.value)


def test_import_midi_to_beat_cli_and_mcp_keep_single_writer(tmp_path, monkeypatch, capsys):
    import mido
    from aftertake_engine import cli, mcp_server as mcp

    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    path = tmp_path / "flute.mid"
    mid = mido.MidiFile(type=0)
    track = mid.add_track("Flute")
    track.append(mido.Message("note_on", note=67, velocity=99))
    track.append(mido.Message("note_off", note=67, time=480))
    mid.save(path)
    assert cli.main(["beat-import-midi", str(path), "--title", "new"]) == 0
    created = json.loads(capsys.readouterr().out)
    root = tmp_path / "projects" / created["slug"]
    before = (root / "beat.json").read_bytes()
    assert json.loads(before)["instruments"][0]["sound"] == "flute"
    cmd = ["beat-import-midi", "--project", created["slug"], str(path)]
    assert cli.main([*cmd, "--preview"]) == 0
    preview = json.loads(capsys.readouterr().out)
    assert preview["report"]["start_bar"] == 1
    assert not (root / "beat_proposals.json").exists()
    assert cli.main(cmd) == 0
    assert json.loads(capsys.readouterr().out)["status"] == "pending"
    assert mcp.import_midi_to_beat(str(path), project=created["slug"])["status"] == "pending"
    assert mcp.import_midi_to_beat(str(path), title="another")["created"]
    assert (root / "beat.json").read_bytes() == before
    proposals = json.loads((root / "beat_proposals.json").read_text(encoding="utf-8"))["proposals"]
    assert len(proposals) == 2
    for proposal in proposals:
        assert proposal["base_updated"] == json.loads(before)["updated"]
        assert [c["start_bar"] for c in proposal["beat"]["clips"]] == [0, 1]
    assert "import_midi_to_beat" in mcp.PROFILES["beat"]
