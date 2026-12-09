"""Tests for multi-track MIDI splitting, stemless MIDI import, clock manifest, Beat MIDI export, and models."""
from pathlib import Path

import mido
import numpy as np
import pytest

from aftertake_engine import beat as B
from aftertake_engine import melody, midi, models
from aftertake_engine.project import Project, ProjectError, encode, read_json, write_json


def _make_multitrack_mid(path: Path) -> Path:
    mid = mido.MidiFile(type=1, ticks_per_beat=480)
    # Track 0: tempo (120 BPM -> 500000 us/beat)
    t0 = mido.MidiTrack()
    t0.append(mido.MetaMessage("set_tempo", tempo=500000, time=0))
    t0.append(mido.MetaMessage("end_of_track", time=0))
    mid.tracks.append(t0)

    # Track 1: Grand Piano -> keyboard
    t1 = mido.MidiTrack()
    t1.append(mido.MetaMessage("track_name", name="Piano", time=0))
    t1.append(mido.Message("program_change", channel=0, program=0, time=0))
    t1.append(mido.Message("note_on", channel=0, note=60, velocity=90, time=0))
    t1.append(mido.Message("note_off", channel=0, note=60, velocity=0, time=480))
    t1.append(mido.MetaMessage("end_of_track", time=0))
    mid.tracks.append(t1)

    # Track 2: Finger Bass (prog 33) -> bass
    t2 = mido.MidiTrack()
    t2.append(mido.MetaMessage("track_name", name="Instrument 2", time=0))
    t2.append(mido.Message("program_change", channel=1, program=33, time=0))
    t2.append(mido.Message("note_on", channel=1, note=36, velocity=100, time=0))
    t2.append(mido.Message("note_off", channel=1, note=36, velocity=0, time=960))
    t2.append(mido.MetaMessage("end_of_track", time=0))
    mid.tracks.append(t2)

    # Track 3: Drums on ch 9 -> drums
    t3 = mido.MidiTrack()
    t3.append(mido.MetaMessage("track_name", name="Kit", time=0))
    t3.append(mido.Message("note_on", channel=9, note=36, velocity=110, time=0))
    t3.append(mido.Message("note_off", channel=9, note=36, velocity=0, time=240))
    t3.append(mido.MetaMessage("end_of_track", time=0))
    mid.tracks.append(t3)

    mid.save(str(path))
    return path


def _song_project(tmp_path: Path, dur: float = 4.0) -> Project:
    root = tmp_path / "song"
    root.mkdir()
    sr = 48000
    audio = np.zeros((int(dur * sr), 2), np.float32)
    encode(audio, root / "audio.wav", sr)
    write_json(
        root / "project.json",
        {"schema_version": 1, "title": "t", "slug": "song", "audio": "audio.wav",
         "sample_rate": sr, "channels": 2, "duration": dur},
    )
    return Project(root)


def test_split_multitrack_and_stemless_import_preserves_notes(tmp_path):
    p = _song_project(tmp_path)
    src_mid = _make_multitrack_mid(tmp_path / "neuralnote_v2.mid")

    mel = melody.import_midi(p, src_mid, log=lambda *_: None)
    assert mel is not None
    by_part = {t["part"]: t for t in mel["tracks"]}
    assert set(by_part.keys()) == {"keyboard", "bass"}  # drums excluded from pitched melody view
    assert by_part["keyboard"]["name"] == "건반"
    assert by_part["keyboard"]["source"] == "midi"
    assert by_part["keyboard"]["notes"][0]["pitch"] == 60
    assert by_part["keyboard"]["notes"][0]["e"] == pytest.approx(0.5, abs=1e-3)
    assert by_part["bass"]["notes"][0]["pitch"] == 36
    assert by_part["bass"]["notes"][0]["e"] == pytest.approx(1.0, abs=1e-3)

    manifest = read_json(p.root / "midi" / "manifest.json")
    assert manifest["files"]["keyboard.mid"]["clock"] == "song"
    assert manifest["files"]["bass.mid"]["clock"] == "song"

    # Rebuilding melody without stems still preserves stemless song-clock MIDI tracks
    rebuilt = melody.build(p, log=lambda *_: None)
    assert {t["part"] for t in rebuilt["tracks"]} == {"keyboard", "bass"}


def test_write_beat_midi_roundtrip(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    created = B.create_beat(
        "미디 테스트",
        vibe="hiphop",
        tempo=120,
        swing=0.5,
        keys_sound="piano",
        bass_sound="finger-bass",
        sections=[{"name": "1절", "bars": 2, "pattern": {"bars": 1, "hits": {"kick": "x...x...x...x..."}}, "chords": ["Cmaj7", "Am7"]}],
    )
    p = Project(Path(created["folder"]))
    res = B.export_beat_midi(p)
    out_mid = Path(res["file"])
    assert out_mid.exists() and res["tempo"] == 120 and res["bars"] == 2
    tracks = midi.read(out_mid)
    names = [t["name"] for t in tracks]
    assert "Keys" in names and "Bass" in names and "Drums" in names
    drums = next(t for t in tracks if t["is_drum"])
    assert len(drums["notes"]) == 8  # 4 kicks/bar * 2 bars


def test_models_registry_and_non_commercial_gate(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_MODEL_CACHE", str(tmp_path / "cache"))
    listed = {m["id"]: m for m in models.list_models()}
    assert listed["kim-melband-roformer"]["commercial_safe"] is True
    assert listed["htdemucs"]["commercial_safe"] is False
    assert listed["basic-pitch-onnx"]["code_license"] == "Apache-2.0"

    # Demucs research weights are blocked before any download/load without explicit consent
    with pytest.raises(ProjectError, match="상업 사용 주의"):
        models.resolve_model("htdemucs", allow_download=False, accept_non_commercial_notice=False)

    # Pre-seeded verified cache works cleanly once consent is granted
    monkeypatch.setitem(models.MODELS["basic-pitch-onnx"], "sha256", None)
    target = models.cache_root() / "basic-pitch-onnx" / "nmp.onnx"
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_bytes(b"fake-onnx")
    resolved = models.resolve_model("basic-pitch-onnx", allow_download=False)
    assert resolved == target
    man = read_json(models.manifest_path())
    assert man["models"]["basic-pitch-onnx"]["sha256"] == models.sha256_file(target)


def test_legacy_suno_midi_without_manifest_and_overlap_multitrack_and_symlink_guards(tmp_path):
    from aftertake_engine import stems as stems_mod

    p = _song_project(tmp_path)
    sr = 48000
    encode(np.zeros((sr * 2, 2), np.float32), p.root / "stems/vocals.wav", sr, float32=True)
    write_json(p.root / "stems.json", {
        "schema_version": 1, "at": "2026-12-06T00:00:00Z", "source": {},
        "parts": [{"part": "vocals", "name": "보컬", "file": "stems/vocals.wav", "fix": True, "pieces": [{"start": 0.0, "end": 2.0, "lag": 0}]}],
    })
    # Legacy Suno vocals.mid with NO midi/manifest.json must still build cleanly
    mid = mido.MidiFile(type=1, ticks_per_beat=480)
    tr = mido.MidiTrack()
    tr.append(mido.Message("note_on", channel=0, note=69, velocity=90, time=0))
    tr.append(mido.Message("note_off", channel=0, note=69, velocity=0, time=480))
    tr.append(mido.MetaMessage("end_of_track", time=0))
    mid.tracks.append(tr)
    (p.root / "midi").mkdir(exist_ok=True)
    mid.save(str(p.root / "midi/vocals.mid"))
    built = melody.build(p, log=lambda *_: None)
    assert built["tracks"][0]["part"] == "vocals" and built["tracks"][0]["notes"][0]["pitch"] == 69

    # Multi-track SMF with two separate piano tracks both using channel 0 overlapping on pitch 60 stays intact
    mt = mido.MidiFile(type=1, ticks_per_beat=480)
    t0 = mido.MidiTrack([mido.MetaMessage("set_tempo", tempo=500000, time=0), mido.MetaMessage("end_of_track", time=0)])
    t1 = mido.MidiTrack([
        mido.MetaMessage("track_name", name="Piano LH", time=0),
        mido.Message("note_on", channel=0, note=60, velocity=90, time=0),
        mido.Message("note_off", channel=0, note=60, velocity=0, time=960),  # 1.0s
        mido.MetaMessage("end_of_track", time=0),
    ])
    t2 = mido.MidiTrack([
        mido.MetaMessage("track_name", name="Piano RH", time=0),
        mido.Message("note_on", channel=0, note=60, velocity=80, time=240),   # 0.25s
        mido.Message("note_off", channel=0, note=60, velocity=0, time=240),  # 0.50s
        mido.MetaMessage("end_of_track", time=0),
    ])
    mt.tracks.extend([t0, t1, t2])
    mt_path = tmp_path / "two_pianos.mid"
    mt.save(str(mt_path))
    mel = melody.import_midi(p, mt_path, log=lambda *_: None)
    kb = next(tr for tr in mel["tracks"] if tr["part"] == "keyboard")
    spans = sorted((round(n["s"], 2), round(n["e"], 2)) for n in kb["notes"])
    assert spans == [(0.0, 1.0), (0.25, 0.5)]

    # Suno import_stems keeps song-clock MIDI (keyboard.mid) while removing stale stem-clock MIDI (vocals.mid)
    raw_stems = tmp_path / "raw_stems"
    raw_stems.mkdir()
    encode(np.zeros((sr * 2, 2), np.float32), raw_stems / "vocals-1.wav", sr, float32=True)
    (p.root / "midi/manifest.json").write_text(
        '{"schema_version":1,"files":{"vocals.mid":{"clock":"stem","source":"suno"},"keyboard.mid":{"clock":"song","source":"midi"}}}',
        encoding="utf-8",
    )
    stems_mod.import_stems(p, raw_stems, log=lambda *_: None)
    assert not (p.root / "midi/vocals.mid").exists()
    assert (p.root / "midi/keyboard.mid").exists()

    # Symlink file in import folder & corrupt batch atomicity check
    bad_dir = tmp_path / "bad_mid"
    bad_dir.mkdir()
    outside_mid = tmp_path / "outside.mid"
    mid.save(str(outside_mid))
    (bad_dir / "vocals.mid").symlink_to(outside_mid)
    with pytest.raises(ProjectError, match="심볼릭 링크"):
        melody.import_midi(p, bad_dir, log=lambda *_: None)

    corrupt_dir = tmp_path / "corrupt_mid"
    corrupt_dir.mkdir()
    mid.save(str(corrupt_dir / "vocals.mid"))
    (corrupt_dir / "keyboard.mid").write_bytes(b"not-a-midi")
    before_kb = (p.root / "midi/keyboard.mid").read_bytes()
    before_man = read_json(p.root / "midi/manifest.json")
    with pytest.raises(ProjectError):
        melody.import_midi(p, corrupt_dir, log=lambda *_: None)
    assert (p.root / "midi/keyboard.mid").read_bytes() == before_kb
    assert read_json(p.root / "midi/manifest.json") == before_man


def test_write_beat_midi_with_instruments_clips_fills_and_ratchets(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    created = B.create_beat(
        "DAW 미디 테스트",
        vibe="hiphop",
        tempo=120,
        swing=0.5,
        keys_sound="piano",
        bass_sound="finger-bass",
        instruments=[
            {"id": "lead1", "name": "Lead Synth", "sound": "lead", "octave": 1},
            {"id": "muted1", "name": "Muted Pad", "sound": "pad-synth", "muted": True},
        ],
        clips=[
            {
                "track_id": "keys",
                "start_bar": 0,
                "bars": 1,
                "notes": [{"pitch": "C5", "step": 0, "len": 2, "vel": 0.9}],
            },
            {
                "track_id": "lead1",
                "start_bar": 0,
                "bars": 2,
                "loop_bars": 1,
                "notes": [
                    {"pitch": "C4", "step": 0, "len": 1, "vel": 0.8},
                    {"pitch": "G4", "step": 8, "len": 1, "vel": 0.7},
                ],
            },
        ],
        sections=[{
            "name": "1절",
            "bars": 2,
            "pattern": {
                "bars": 1,
                "hits": {
                    "kick": [{"step": 0, "vel": 1.0, "offset": 0.05}],
                    "hat": [{"step": 4, "vel": 0.8, "ratchet": 3}],
                },
            },
            "chords": ["Cmaj7", "Am7"],
            "fill_preset": "snare-roll",
        }],
    )
    p = Project(Path(created["folder"]))
    res = B.export_beat_midi(p)
    tracks = midi.read(Path(res["file"]))
    by_name = {t["name"]: t for t in tracks}
    assert "Lead Synth" in by_name
    assert "Muted Pad" not in by_name
    lead_notes = by_name["Lead Synth"]["notes"]
    assert len(lead_notes) == 4  # 2 notes per bar looped across 2 bars
    assert [n["pitch"] for n in lead_notes[:2]] == [72, 79]  # C4/G4 + 1 octave

    keys_notes = by_name["Keys"]["notes"]
    # Bar 0 (< 2.0s at 120 BPM) uses clip override (only C5=72), bar 1 falls back to Am7 chord
    bar0_keys = [n for n in keys_notes if n["s"] < 1.9]
    bar1_keys = [n for n in keys_notes if n["s"] >= 1.9]
    assert [n["pitch"] for n in bar0_keys] == [72]
    assert len(bar1_keys) >= 3

    drums = next(t for t in tracks if t["is_drum"])
    # Bar 0: 1 kick + 3 hat ratchets = 4 hits; Bar 1 (snare-roll fill): 1 kick + 14 snare sub-hits + 3 hats = 18 hits
    assert len(drums["notes"]) >= 20

