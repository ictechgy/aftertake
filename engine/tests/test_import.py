"""Importing song folders and Suno ZIP archives."""
import json
import stat
import zipfile

import numpy as np
import pytest

from contextlib import contextmanager
from pathlib import Path

from aftertake_engine.importer import import_song
from aftertake_engine.project import ProjectError, decode, encode, read_json
from aftertake_engine.songfile import SongFormatError, parse_song
from oshelp import symlink

SR = 48000

SONG_MD = """---
title: "작은 노래"
style: "indie folk"
youtube:
  title: ignored here
---

## Lyrics
[Verse 1]
잘 지내니 나는 그래

[Chorus]
(아-) 오늘도 걷는다

## Description
not lyrics
"""


def test_parse_song_reads_title_and_lyrics_only():
    song = parse_song(SONG_MD)
    assert song.title == "작은 노래" and not song.instrumental
    assert "not lyrics" not in song.lyrics
    assert song.lyrics.splitlines()[0] == "[Verse 1]"


def test_parse_song_accepts_a_fenced_reply_and_korean_heading():
    song = parse_song("here you go\n```markdown\n---\ntitle: t\ninstrumental: yes\n---\n## 가사\n라라\n```")
    assert song.title == "t" and song.instrumental and song.lyrics == "라라"


def test_parse_song_rejects_bad_files():
    with pytest.raises(SongFormatError):
        parse_song("no front matter")
    with pytest.raises(SongFormatError):
        parse_song("---\ntitle: t\ninstrumental: maybe\n---\n")


def test_import_song_folder_with_suno_alignment(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    src = tmp_path / "my-song"
    src.mkdir()
    (src / "song.md").write_text(SONG_MD, encoding="utf-8")
    encode((np.random.default_rng(0).standard_normal((SR * 8, 2)) * 0.1).astype(np.float32), src / "audio.wav", SR)
    words = [("잘", 1.0, 1.3), ("지내니", 1.3, 2.0), ("나는", 2.1, 2.5), ("그래", 2.5, 3.2),
             ("[Chorus]", 3.5, 3.5), ("오늘도", 4.0, 4.6), ("걷는다", 4.7, 5.5)]
    align = tmp_path / "align.json"
    align.write_text(json.dumps({"words": [{"word": w, "start_s": s, "end_s": e, "success": True}
                                           for w, s, e in words]}), encoding="utf-8")

    dst = import_song(src, suno_words=align, log=lambda *_: None)

    meta = read_json(dst / "project.json")
    assert meta["title"] == "작은 노래" and meta["sample_rate"] == SR and abs(meta["duration"] - 8.0) < 0.01
    lyrics = read_json(dst / "lyrics.json")
    assert lyrics["source"] == "suno"
    assert [ln["text"] for ln in lyrics["lines"]] == ["잘 지내니 나는 그래", "(아-) 오늘도 걷는다"]
    assert [ln.get("section") for ln in lyrics["lines"]] == ["1절", "후렴"]
    first = lyrics["lines"][0]["words"]
    assert first[0]["s"] == pytest.approx(1.0) and not first[0]["est"]
    assert (src / "song.md").read_text(encoding="utf-8") == SONG_MD   # the song folder is only read

    with pytest.raises(ProjectError):
        import_song(src, log=lambda *_: None)                           # already there, no --force


def test_import_refuses_a_folder_without_song_md(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    with pytest.raises(ProjectError):
        import_song(tmp_path, log=lambda *_: None)


def test_import_refuses_path_escape_slug(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    src = tmp_path / "my-song"
    src.mkdir()
    (src / "song.md").write_text(SONG_MD, encoding="utf-8")
    encode((np.random.default_rng(1).standard_normal((SR * 2, 2)) * 0.1).astype(np.float32), src / "audio.wav", SR)
    with pytest.raises(ProjectError):
        import_song(src, slug="../escape", log=lambda *_: None)
    assert not (tmp_path / "escape").exists()


def test_import_wrapped_suno_zip_selects_the_mix_and_imports_stems_and_lyrics(tmp_path, monkeypatch):
    projects = tmp_path / "projects"
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(projects))
    t = np.arange(SR * 3) / SR
    vocals = (0.12 * np.sin(2 * np.pi * 440 * t) * (0.7 + 0.3 * np.sin(2 * np.pi * t))).astype(np.float32)
    drums = (0.04 * np.random.default_rng(0).standard_normal(len(t))).astype(np.float32)
    mix = vocals + drums
    archive = tmp_path / "Suno Take.zip"
    with zipfile.ZipFile(archive, "w") as z:
        for name, frames in (("Moon Theme.wav", mix), ("Alternate.wav", mix[:SR]),
                             ("stems/Vocals (Take 1).wav", vocals), ("stems/drums-2.wav", drums)):
            audio = tmp_path / name
            encode(np.column_stack((frames, frames)), audio, SR)
            z.write(audio, f"Suno Export/{name}")
        z.writestr("Suno Export/lyrics.txt", "[Verse 1]\n잘 지내니\n\n[Chorus]\n오늘도 걷는다\n")
        z.writestr("Suno Export/lyrics.lrc", "[ti:작은 노래]\n[00:00.50]잘 지내니\n[00:01.80]오늘도 걷는다\n")
        z.writestr("__MACOSX/Suno Export/._Moon Theme.wav", b"metadata")

    dst = import_song(archive, log=lambda *_: None)

    assert dst == projects / "Suno-Take"
    meta = read_json(dst / "project.json")
    assert meta["title"] == "작은 노래" and meta["audio"] == "audio.wav" and meta["duration"] == 3.0
    assert meta["source"]["song_dir"] == str(archive.resolve()) and meta["source"]["audio"] == "Moon Theme.wav"
    assert np.allclose(decode(dst / "audio.wav", SR, 2)[:, 0], mix, atol=2e-7)
    lyrics = read_json(dst / "lyrics.json")
    assert [(ln["text"], ln["start"], ln["section"]) for ln in lyrics["lines"]] == [
        ("잘 지내니", 0.5, "1절"), ("오늘도 걷는다", 1.8, "후렴")]
    parts = {p["part"]: p["file"] for p in read_json(dst / "stems.json")["parts"]}
    assert set(parts) == {"vocals", "drums"}
    assert all(len(decode(dst / rel, SR, 2)) == len(mix) for rel in parts.values())


def test_import_flat_zip_with_untimed_lyrics_and_the_canonical_mix_name(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    long, short = tmp_path / "Longer.wav", tmp_path / "audio.wav"
    encode(np.zeros((SR * 3, 1), np.float32), long, SR)
    encode(np.zeros((SR * 2, 1), np.float32), short, SR)
    archive = tmp_path / "On the Hill.ZIP"
    with zipfile.ZipFile(archive, "w") as z:
        z.write(long, long.name)
        z.write(short, short.name)
        z.writestr("lyrics.txt", "first line\nsecond line\n")

    dst = import_song(archive, log=lambda *_: None)

    meta = read_json(dst / "project.json")
    assert meta["title"] == "On the Hill" and meta["duration"] == 2.0
    lyrics = read_json(dst / "lyrics.json")
    assert lyrics["source"] == "text" and [ln["text"] for ln in lyrics["lines"]] == ["first line", "second line"]
    assert all(w["est"] for ln in lyrics["lines"] for w in ln["words"])


@pytest.mark.parametrize("unsafe_name", ["../evil", "/evil", "C:/evil", "nested/../evil", "nested\\..\\evil", "nulZevil"])
def test_zip_checks_every_path_before_extraction(tmp_path, monkeypatch, unsafe_name):
    projects = tmp_path / "projects"
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(projects))
    archive = tmp_path / "unsafe.zip"
    with zipfile.ZipFile(archive, "w") as z:
        z.writestr("safe/lyrics.txt", "first member")
        z.writestr(unsafe_name, "last member")
    if unsafe_name == "nulZevil":
        archive.write_bytes(archive.read_bytes().replace(b"nulZevil", b"nul\x00evil"))
    monkeypatch.setattr(zipfile.ZipFile, "extractall", lambda *_: pytest.fail("unsafe archive reached extraction"))

    with pytest.raises(ProjectError):
        import_song(archive, log=lambda *_: None)

    assert not projects.exists()


def test_zip_rejects_symbolic_links_before_extraction(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    archive = tmp_path / "symlink.zip"
    link = zipfile.ZipInfo("stems/vocals.wav")
    link.create_system = 3
    link.external_attr = (stat.S_IFLNK | 0o777) << 16
    with zipfile.ZipFile(archive, "w") as z:
        z.writestr(link, "../evil")
    monkeypatch.setattr(zipfile.ZipFile, "extractall", lambda *_: pytest.fail("symlink archive reached extraction"))

    with pytest.raises(ProjectError):
        import_song(archive, log=lambda *_: None)


def test_zip_rejects_bomb_limits_and_case_collisions_and_single_track_mix(tmp_path, monkeypatch):
    projects = tmp_path / "projects"
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(projects))

    # Case-insensitive collision (APFS)
    dup = tmp_path / "dup.zip"
    with zipfile.ZipFile(dup, "w") as z:
        z.writestr("Vocals.wav", b"1")
        z.writestr("vocals.wav", b"2")
    monkeypatch.setattr(zipfile.ZipFile, "extractall", lambda *_: pytest.fail("collision reached extraction"))
    with pytest.raises(ProjectError, match="중복 경로"):
        import_song(dup, log=lambda *_: None)

    # Too many files (>512)
    many = tmp_path / "many.zip"
    with zipfile.ZipFile(many, "w") as z:
        for i in range(513):
            z.writestr(f"f/{i}.txt", b"x")
    with pytest.raises(ProjectError, match="너무 많아요"):
        import_song(many, log=lambda *_: None)

    # Oversized total uncompressed bytes (>4 GiB) or compression ratio >200 on >4 MiB entry
    bomb = tmp_path / "bomb.zip"
    with zipfile.ZipFile(bomb, "w", compression=zipfile.ZIP_DEFLATED) as z:
        z.writestr("huge.wav", b"\x00" * (5 * 1024 * 1024))
    with pytest.raises(ProjectError, match="압축률"):
        import_song(bomb, log=lambda *_: None)


def test_single_audio_with_stem_word_is_mix_and_symlink_dest_and_force_stems_invalidation(tmp_path, monkeypatch):
    projects = tmp_path / "projects"
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(projects))

    # Single audio named "Drums of War.wav" must import as the mix, not stems
    mix = (np.sin(2 * np.pi * 220 * np.arange(SR * 2) / SR) * 0.2).astype(np.float32)
    mix_wav = tmp_path / "Drums of War.wav"
    encode(np.column_stack((mix, mix)), mix_wav, SR)
    archive = tmp_path / "Drums of War.zip"
    with zipfile.ZipFile(archive, "w") as z:
        z.write(mix_wav, "Drums of War.wav")
    dst = import_song(archive, log=lambda *_: None)
    assert read_json(dst / "project.json")["source"]["audio"] == "Drums of War.wav"

    # Symlink project directory inside AFTERTAKE_PROJECTS must be rejected before reading/writing project.json
    outside = tmp_path / "outside"
    outside.mkdir()
    symlink(projects / "link-proj", outside)
    with pytest.raises(ProjectError, match="심볼릭 링크"):
        import_song(archive, slug="link-proj", log=lambda *_: None)
    assert not (outside / "project.json").exists()

    # --force re-import with different audio invalidates stale stems.json so pitch fixes are refused
    from aftertake_engine import chain, stems_local
    from aftertake_engine.project import Project, write_json

    p = Project(dst)
    voc = (0.15 * np.sin(2 * np.pi * 440 * np.arange(SR * 2) / SR)).astype(np.float32)
    voc2 = np.column_stack((voc, voc))
    encode(voc2, dst / "stems/vocals-aaa111.wav", SR, float32=True)
    write_json(dst / "stems.json", {
        "schema_version": 1, "at": "2026-12-06T00:00:00Z", "audio_sha256": "oldsha",
        "source": {"provider": "local-mlx", "sample_locked": True},
        "parts": [
            {"part": "vocals", "name": "보컬", "file": "stems/vocals-aaa111.wav", "fix": True, "pitch_ok": True},
            {"part": "instrumental", "name": "반주", "file": "stems/vocals-aaa111.wav", "fix": True, "pitch_ok": True},
        ],
    })
    write_json(dst / "marks.json", {"schema_version": 1, "marks": [
        {"id": "m1", "start": 0.3, "end": 0.9, "kind": "melody", "note": "", "stem": "vocals",
         "keep": ["melody"], "chain": [{"kind": "pitch", "on": True, "amount": 1.0, "cents": -50.0, "shift_ms": 0.0}]}
    ]})
    alt_mix = (np.sin(2 * np.pi * 330 * np.arange(SR * 2) / SR) * 0.25).astype(np.float32)
    encode(np.column_stack((alt_mix, alt_mix)), mix_wav, SR)
    archive2 = tmp_path / "Updated.zip"
    with zipfile.ZipFile(archive2, "w") as z:
        z.write(mix_wav, "audio.wav")
    import_song(archive2, slug=dst.name, force=True, log=lambda *_: None)
    sdata = read_json(dst / "stems.json")
    assert all(part["fix"] is False and part["pitch_ok"] is False for part in sdata["parts"])
    with pytest.raises(ProjectError, match="원곡 오디오가 바뀌어"):
        chain.render(p, "m1")


def test_import_single_audio_file_and_rejects_unsupported(tmp_path, monkeypatch):
    projects = tmp_path / "projects"
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(projects))
    downloads = tmp_path / "downloads"
    downloads.mkdir()
    (downloads / "lyrics.txt").write_text("should be ignored for single file", encoding="utf-8")
    (downloads / "build").mkdir()
    (downloads / "build" / "transcript.json").write_text("{broken", encoding="utf-8")

    tone = (0.15 * np.sin(2 * np.pi * 440 * np.arange(SR * 2) / SR)).astype(np.float32)
    stereo = np.column_stack((tone, tone))
    wav_file = downloads / "Moonlight (Demo).wav"
    encode(stereo, wav_file, SR)

    dst = import_song(wav_file, log=lambda *_: None)
    assert dst == projects / "Moonlight-Demo"
    meta = read_json(dst / "project.json")
    assert meta["title"] == "Moonlight (Demo)"
    assert meta["audio"] == "audio.wav"
    assert meta["source"]["song_dir"] == str(wav_file.resolve())
    assert meta["source"]["audio"] == "Moonlight (Demo).wav"
    assert read_json(dst / "lyrics.json")["lines"] == []
    assert (downloads / "lyrics.txt").read_text(encoding="utf-8") == "should be ignored for single file"

    mp3_file = downloads / "Single Take.mp3"
    # the release ffmpeg is an LGPL build with no MP3 encoder (it decodes MP3 only): two seconds of silent
    # MPEG-1 Layer III frames (128 kbit/s, 44.1 kHz, mono) stand in for a Suno MP3 download
    mp3_file.write_bytes((bytes([0xFF, 0xFB, 0x90, 0xC0]) + bytes(413)) * 77)
    dst_mp3 = import_song(mp3_file, log=lambda *_: None)
    meta_mp3 = read_json(dst_mp3 / "project.json")
    assert meta_mp3["title"] == "Single Take" and meta_mp3["audio"] == "audio.mp3"

    bad_file = downloads / "readme.txt"
    bad_file.write_text("hello", encoding="utf-8")
    with pytest.raises(ProjectError, match="지원하지 않는 파일 형식"):
        import_song(bad_file, log=lambda *_: None)


def test_import_loose_folder_without_song_md_keeps_source_readonly(tmp_path, monkeypatch):
    projects = tmp_path / "projects"
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(projects))

    # 1. Loose folder with audio + untimed lyrics.txt and no song.md
    plain = tmp_path / "plain-folder"
    plain.mkdir()
    audio = np.column_stack((
        (0.12 * np.sin(2 * np.pi * 330 * np.arange(SR * 2) / SR)).astype(np.float32),
        (0.12 * np.sin(2 * np.pi * 330 * np.arange(SR * 2) / SR)).astype(np.float32),
    ))
    encode(audio, plain / "My Song.wav", SR)
    (plain / "lyrics.txt").write_text("첫째 줄\n둘째 줄\n", encoding="utf-8")
    dst1 = import_song(plain, log=lambda *_: None)
    assert read_json(dst1 / "project.json")["title"] == "My Song"
    lyrics1 = read_json(dst1 / "lyrics.json")
    assert lyrics1["source"] == "text" and [ln["text"] for ln in lyrics1["lines"]] == ["첫째 줄", "둘째 줄"]

    # 2. Loose folder with mix + stem files copies stems read-only without renaming or deleting sources
    multi = tmp_path / "multi-folder"
    multi.mkdir()
    t = np.arange(SR * 2) / SR
    voc = (0.12 * np.sin(2 * np.pi * 440 * t)).astype(np.float32)
    drm = (0.04 * np.random.default_rng(1).standard_normal(len(t))).astype(np.float32)
    mix = voc + drm
    encode(np.column_stack((mix, mix)), multi / "Full Song.wav", SR)
    encode(np.column_stack((voc, voc)), multi / "Vocals (Take 1).wav", SR)
    encode(np.column_stack((drm, drm)), multi / "Drums.wav", SR)
    before_names = sorted(p.name for p in multi.iterdir())

    dst2 = import_song(multi, log=lambda *_: None)
    assert sorted(p.name for p in multi.iterdir()) == before_names
    assert read_json(dst2 / "project.json")["source"]["audio"] == "Full Song.wav"
    parts = {p["part"] for p in read_json(dst2 / "stems.json")["parts"]}
    assert parts == {"vocals", "drums"}


def _suno_bundle(folder):
    import mido

    folder.mkdir()
    tone = (0.1 * np.sin(2 * np.pi * 330 * np.arange(SR * 2) / SR)).astype(np.float32)
    for name in ("Title.wav", "Title - Drums.wav", "Title_Vocals.wav"):
        encode(np.column_stack((tone, tone)), folder / name, SR)
    (folder / "Title - Mystery.wav").write_bytes(b"must never be probed as a mix")
    for name, pitch in (("Title (Vocals).MIDI", 67), ("keyboard.mid", 61)):
        mid = mido.MidiFile(type=0)
        track = mid.add_track()
        track.append(mido.Message("note_on", note=pitch, velocity=80))
        track.append(mido.Message("note_off", note=pitch, time=480))
        mid.save(folder / name)


@pytest.mark.parametrize("source", ["zip", "folder", "drop"])
def test_bundle_import_matches_stems_then_midi_and_reports_skipped(tmp_path, monkeypatch, source):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    folder = tmp_path / "bundle"
    _suno_bundle(folder)
    before = {f: f.read_bytes() for f in folder.iterdir()}
    items = folder
    if source == "zip":
        items = tmp_path / "song.zip"
        with zipfile.ZipFile(items, "w") as z:
            for f in before:
                z.write(f, "Wrapped/" + f.name)
    elif source == "drop":
        items = sorted(before, reverse=True)
    report = {}
    dst = import_song(items, report=report)
    assert report["skipped"] == ["Title - Mystery.wav"] and report["mix"] == "Title.wav"
    assert {p["part"] for p in read_json(dst / "stems.json")["parts"]} == {"drums", "vocals"}
    assert {t["part"]: t["notes"][0]["pitch"] for t in read_json(dst / "melody.json")["tracks"]} == {
        "vocals": 67, "keyboard": 61}
    manifest = read_json(dst / "midi/manifest.json")["files"]
    assert manifest["vocals.mid"]["clock"] == "stem"
    assert manifest["keyboard.mid"]["clock"] == "song"
    assert all(f.read_bytes() == data for f, data in before.items())


def test_stems_only_never_make_a_song_but_attach_to_open_song(tmp_path, monkeypatch):
    from aftertake_engine.project import Project
    from aftertake_engine import stems

    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    folder = tmp_path / "stems"
    _suno_bundle(folder)
    mix = folder / "Title.wav"
    project = Project(import_song(mix))
    mix.unlink()
    archive = tmp_path / "stems.zip"
    with zipfile.ZipFile(archive, "w") as z:
        for f in folder.iterdir():
            z.write(f, "stems/" + f.name)
    for item in (archive, folder, folder / "Title - Drums.wav", list(folder.iterdir())):
        with pytest.raises(ProjectError, match="전체 믹스.*비트"):
            import_song(item)
    monkeypatch.setenv("AFTERTAKE_LANG", "en")
    with pytest.raises(ProjectError, match="full mix.*beat project"):
        import_song(folder)
    before = (project.root / "audio.wav").read_bytes()
    data = stems.import_stems(project, archive)
    assert data["skipped"] == ["Title - Mystery.wav"]
    assert {p["part"] for p in data["parts"]} == {"vocals", "drums"}
    assert (project.root / "melody.json").exists()
    assert (project.root / "audio.wav").read_bytes() == before


def test_suno_stem_suffixes_and_takes():
    from aftertake_engine.stems import _part_of, _split_stem_part

    for name in ("Title_Vocals.wav", "Title (Vocals).wav", "vocals-1.wav", "Vocals (Take 1).wav"):
        assert _part_of(name) == ("vocals", 1)
    assert _part_of("Title - Backing Vocals-12.flac") == ("backing_vocals", 12)
    assert _part_of("Moon (Drums) (Take 2).wav") == ("drums", 2)
    assert _split_stem_part("Drums of War.wav") is None


def test_unknown_stem_is_not_a_mix_when_siblings_are_parts(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    for name in ("vocals-1.wav", "drums.wav", "Mystery.wav"):
        (tmp_path / name).write_bytes(b"none of these should be probed")
    with pytest.raises(ProjectError, match=r"전체 믹스.*Mystery.wav"):
        import_song(tmp_path)
    assert not (tmp_path / "projects").exists()


def test_concurrent_import_exclusively_claims_destination(tmp_path, monkeypatch):
    from concurrent.futures import ThreadPoolExecutor
    from threading import Event
    from aftertake_engine import importer

    projects = tmp_path / "projects"
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(projects))
    source = tmp_path / "mix.wav"
    encode(np.zeros((SR, 2), dtype=np.float32), source, SR)
    claimed, release = Event(), Event()
    original_duration = importer.audio_duration

    def paused_duration(*args):
        claimed.set()
        assert release.wait(10)
        return original_duration(*args)

    monkeypatch.setattr(importer, "audio_duration", paused_duration)
    with ThreadPoolExecutor(max_workers=1) as pool:
        winner = pool.submit(import_song, source, slug="race")
        try:
            assert claimed.wait(10)
            assert not (projects / "race/project.json").exists()
            with pytest.raises(ProjectError):
                import_song(source, slug="race")
        finally:
            release.set()
        dst = winner.result(timeout=10)
    assert (dst / "audio.wav").read_bytes() == source.read_bytes()
    assert read_json(dst / "project.json")["slug"] == "race"


def test_failed_new_import_only_removes_its_own_claim(tmp_path, monkeypatch):
    from aftertake_engine import importer

    projects = tmp_path / "projects"
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(projects))
    source = tmp_path / "mix.wav"
    encode(np.zeros((SR, 2), dtype=np.float32), source, SR)
    existing = projects / "busy"
    existing.mkdir(parents=True)
    (existing / "owner").write_text("in progress", encoding="utf-8")

    def fail(*args):
        raise OSError("decode failure")

    monkeypatch.setattr(importer, "audio_duration", fail)
    with pytest.raises(ProjectError):
        import_song(source, slug="busy")
    assert (existing / "owner").read_text(encoding="utf-8") == "in progress"
    with pytest.raises(OSError, match="decode failure"):
        import_song(source, slug="new", force=True)
    assert not (projects / "new").exists()


def test_force_restores_audio_metadata_and_replaced_stems_on_interruption(tmp_path, monkeypatch):
    from aftertake_engine import melody
    from aftertake_engine.project import write_json

    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    source = tmp_path / "original.wav"
    encode(np.zeros((SR, 2), dtype=np.float32), source, SR)
    dst = import_song(source, slug="existing")
    (dst / "stems").mkdir()
    (dst / "stems/vocals-abc123.wav").write_bytes(source.read_bytes())
    write_json(dst / "stems.json", {"schema_version": 1, "parts": [
        {"part": "vocals", "name": "vocals", "file": "stems/vocals-abc123.wav"}
    ]})
    for name in ("marks.json", "candidates.json", "suno-alignment.json", "melody.json"):
        write_json(dst / name, {"previous": name})
    bundle = tmp_path / "bundle"
    _suno_bundle(bundle)
    before = {p.relative_to(dst): p.read_bytes() for p in dst.rglob("*") if p.is_file() and not p.name.endswith(".lock")}

    def interrupt(project, *args, **kwargs):
        assert project.root == dst
        assert (dst / "audio.wav").read_bytes() != before[Path("audio.wav")]
        assert read_json(dst / "stems.json").get("generation")
        (dst / "suno-alignment.json").write_bytes(b"replaced")
        # Existing app-owned marks.json and candidates.json are never rewritten by --force,
        # so rollback must preserve concurrent app edits rather than restoring stale snapshots.
        for name in ("marks.json", "candidates.json"):
            (dst / name).write_bytes(b"concurrent-app-edit")
        (dst / "midi").mkdir(exist_ok=True)
        (dst / "midi/manifest.json").write_bytes(b"partial")
        raise KeyboardInterrupt("interrupted after stems")

    monkeypatch.setattr(melody, "import_midi", interrupt)
    with pytest.raises(KeyboardInterrupt, match="interrupted after stems"):
        import_song(bundle, slug="existing", force=True)
    assert not list(dst.glob(".import-backup-*"))
    assert {p.relative_to(dst): p.read_bytes() for p in dst.rglob("*")
            if p.is_file() and not p.name.endswith(".lock")} == {
        **before,
        Path("marks.json"): b"concurrent-app-edit",
        Path("candidates.json"): b"concurrent-app-edit",
    }


def test_force_rollback_removes_new_audio_extension_and_previously_absent_files(tmp_path, monkeypatch):
    from aftertake_engine import importer

    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    src = tmp_path / "song.wav"
    encode(np.zeros((SR, 2), dtype=np.float32), src, SR)
    dst = import_song(src, slug="existing")
    (dst / "audio.wav").rename(dst / "old.wav")
    meta = read_json(dst / "project.json")
    meta["audio"] = "old.wav"
    importer.write_json(dst / "project.json", meta)
    for name in ("marks.json", "candidates.json", "lyrics.json"):
        (dst / name).unlink()
    real_mkdir = Path.mkdir

    def fail_on_candidates_dir(self, *args, **kwargs):
        if self == dst / "candidates":
            raise OSError("failed after publish")
        return real_mkdir(self, *args, **kwargs)

    monkeypatch.setattr(Path, "mkdir", fail_on_candidates_dir)
    with pytest.raises(OSError, match="failed after publish"):
        import_song(src, slug="existing", force=True)
    assert read_json(dst / "project.json") == meta
    assert (dst / "old.wav").read_bytes() == src.read_bytes()
    for name in ("audio.wav", "marks.json", "candidates.json", "lyrics.json"):
        assert not (dst / name).exists()


def test_import_measures_duration_via_streaming_without_full_decode(tmp_path, monkeypatch):
    from aftertake_engine import importer
    from aftertake_engine.project import audio_duration, probe

    projects = tmp_path / "projects"
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(projects))
    src_pcm = tmp_path / "pcm.wav"
    src_f32 = tmp_path / "f32.wav"
    x = (np.sin(2 * np.pi * 220 * np.arange(int(1.25 * SR)) / SR) * 0.2).astype(np.float32)
    stereo = np.stack([x, x], axis=1)
    encode(stereo, src_pcm, SR)
    encode(stereo, src_f32, SR, float32=True)

    sr1, ch1 = probe(src_pcm)
    assert audio_duration(src_pcm, sr1, ch1) == pytest.approx(len(decode(src_pcm, sr1, ch1)) / sr1, abs=1e-6)
    sr2, ch2 = probe(src_f32)
    assert audio_duration(src_f32, sr2, ch2) == pytest.approx(len(decode(src_f32, sr2, ch2)) / sr2, abs=1e-6)

    def forbid_decode(*args, **kwargs):
        raise AssertionError("import_song must use streaming audio_duration, not full decode()")

    monkeypatch.setattr(importer, "decode", forbid_decode, raising=False)
    dst = import_song(src_f32, slug="streamed")
    assert read_json(dst / "project.json")["duration"] == pytest.approx(1.25, abs=1e-4)


def test_force_rollback_preserves_concurrent_marks_and_candidates_edits(tmp_path, monkeypatch):
    from aftertake_engine import importer

    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    src = tmp_path / "song.wav"
    encode(np.zeros((SR, 2), dtype=np.float32), src, SR)
    dst = import_song(src, slug="existing")
    old_marks = {"schema_version": 1, "marks": [{"id": "m-old"}]}
    old_cands = {"schema_version": 1, "candidates": [{"id": "c-old"}]}
    importer.write_json(dst / "marks.json", old_marks)
    importer.write_json(dst / "candidates.json", old_cands)
    original_write = importer.write_json
    concurrent_marks = {"schema_version": 1, "marks": [{"id": "m-concurrent"}]}
    concurrent_cands = {"schema_version": 1, "candidates": [{"id": "c-concurrent"}]}

    def fail_after_concurrent_app_save(path, data):
        original_write(path, data)
        if path.name == "project.json":
            original_write(dst / "marks.json", concurrent_marks)
            original_write(dst / "candidates.json", concurrent_cands)
            raise OSError("failed after project.json")

    monkeypatch.setattr(importer, "write_json", fail_after_concurrent_app_save)
    with pytest.raises(OSError, match="failed after project.json"):
        import_song(src, slug="existing", force=True)
    assert read_json(dst / "marks.json") == concurrent_marks
    assert read_json(dst / "candidates.json") == concurrent_cands


def test_force_rollback_preserves_concurrent_first_save_when_initially_absent(tmp_path, monkeypatch):
    from aftertake_engine import importer

    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    src = tmp_path / "song.wav"
    encode(np.zeros((SR, 2), dtype=np.float32), src, SR)
    dst = import_song(src, slug="existing")
    for name in ("marks.json", "candidates.json"):
        (dst / name).unlink()
    original_write = importer.write_json
    first_marks = {"schema_version": 1, "marks": [{"id": "first-mark"}]}
    first_cands = {"schema_version": 1, "candidates": [{"id": "first-cand"}]}

    def concurrent_first_save_then_fail(path, data):
        original_write(path, data)
        if path.name == "project.json":
            original_write(dst / "marks.json", first_marks)
            original_write(dst / "candidates.json", first_cands)
            raise OSError("failed before creating empty files")

    monkeypatch.setattr(importer, "write_json", concurrent_first_save_then_fail)
    with pytest.raises(OSError, match="failed before creating empty files"):
        import_song(src, slug="existing", force=True)
    assert read_json(dst / "marks.json") == first_marks
    assert read_json(dst / "candidates.json") == first_cands


def test_force_rollback_preserves_absent_file_overwritten_after_seed_creation(tmp_path, monkeypatch):
    from aftertake_engine import importer

    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    src = tmp_path / "song.wav"
    encode(np.zeros((SR, 2), dtype=np.float32), src, SR)
    dst = import_song(src, slug="existing")
    old_meta = read_json(dst / "project.json")
    for name in ("marks.json", "candidates.json"):
        (dst / name).unlink()
    original_create = importer._create_json_exclusive
    original_write = importer.write_json
    app_marks = {"schema_version": 1, "marks": [{"id": "mac-lockless-save"}]}

    def mac_overwrite_then_fail_candidates(path, data):
        created = original_create(path, data)
        if path.name == "marks.json":
            # Simulate a lock-free Mac write immediately replacing the newly seeded file.
            original_write(path, app_marks)
            return created
        if path.name == "candidates.json":
            raise OSError("failed while seeding candidates")
        return created

    monkeypatch.setattr(importer, "_create_json_exclusive", mac_overwrite_then_fail_candidates)
    with pytest.raises(OSError, match="failed while seeding candidates"):
        import_song(src, slug="existing", force=True)
    assert read_json(dst / "project.json") == old_meta
    assert read_json(dst / "marks.json") == app_marks


def test_create_json_exclusive_publishes_complete_bytes_and_preserves_existing_on_mode_error(tmp_path, monkeypatch):
    from aftertake_engine import _os, importer

    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    src = tmp_path / "song.wav"
    encode(np.zeros((SR, 2), dtype=np.float32), src, SR)
    dst = import_song(src, slug="existing")
    for name in ("marks.json", "candidates.json"):
        (dst / name).unlink()

    observed = []
    real_publish = _os.publish_exclusive

    def spy_publish(tmp, target):
        target_p = Path(target)
        if target_p.name in ("marks.json", "candidates.json"):
            assert not target_p.exists()
            staged = json.loads(Path(tmp).read_text(encoding="utf-8"))
            result = real_publish(tmp, target)
            assert json.loads(target_p.read_text(encoding="utf-8")) == staged
            observed.append(target_p.name)
            return result
        return real_publish(tmp, target)

    monkeypatch.setattr(_os, "publish_exclusive", spy_publish)
    import_song(src, slug="existing", force=True)
    assert observed == ["marks.json", "candidates.json"]

    # publish_mode failure on the private temp file must leave existing marks.json untouched and clean tmp files.
    existing = {"schema_version": 1, "marks": [{"id": "keep-me"}]}
    importer.write_json(dst / "marks.json", existing)

    def fail_mode(path, mode=0o644):
        raise OSError("chmod failed")

    monkeypatch.setattr(_os, "publish_mode", fail_mode)
    with pytest.raises(OSError, match="chmod failed"):
        importer._create_json_exclusive(dst / "marks.json", {"schema_version": 1, "marks": []})
    assert read_json(dst / "marks.json") == existing
    assert not list(dst.glob(".marks.json.*.tmp"))


def test_force_rollback_does_not_snapshot_marks_or_candidates_via_bogus_audio_meta(tmp_path, monkeypatch):
    from aftertake_engine import importer

    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    src = tmp_path / "song.wav"
    encode(np.zeros((SR, 2), dtype=np.float32), src, SR)
    for target_json in ("marks.json", "candidates.json"):
        dst = import_song(src, slug=f"bogus-{target_json.split('.')[0]}")
        meta = read_json(dst / "project.json")
        meta["audio"] = target_json
        importer.write_json(dst / "project.json", meta)
        concurrent = {"schema_version": 1, "marker": f"concurrent-{target_json}"}
        original_write = importer.write_json

        def concurrent_edit_then_fail(path, data):
            if path.name == "project.json":
                original_write(dst / target_json, concurrent)
                raise OSError("failed after bogus audio snapshot")
            return original_write(path, data)

        monkeypatch.setattr(importer, "write_json", concurrent_edit_then_fail)
        with pytest.raises(OSError, match="failed after bogus audio snapshot"):
            import_song(src, slug=dst.name, force=True)
        assert read_json(dst / "project.json") == meta
        assert read_json(dst / target_json) == concurrent
        monkeypatch.setattr(importer, "write_json", original_write)


def test_import_on_volume_without_atomic_exclusive_publish(tmp_path, monkeypatch):
    import errno
    from aftertake_engine import _os, importer
    from aftertake_engine.project import Project

    if _os.IS_WINDOWS:
        pytest.skip("POSIX atomic-exclusive unsupported test")
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    monkeypatch.setattr(_os.os, "link", lambda s, d: (_ for _ in ()).throw(OSError(errno.ENOTSUP, "not supported")))
    monkeypatch.setattr(_os, "_rename_excl_mac", lambda s, d: None)

    src = tmp_path / "song.wav"
    encode(np.zeros((SR, 2), dtype=np.float32), src, SR)

    # Brand-new project succeeds and writes complete marks.json and candidates.json atomically.
    fresh = import_song(src, slug="exfat-new")
    assert read_json(fresh / "marks.json") == {"schema_version": 1, "marks": []}
    assert read_json(fresh / "candidates.json") == {"schema_version": 1, "candidates": []}

    # Existing --force project skips missing optional seeds (never leaving 0-byte files or .tmp files).
    for name in ("marks.json", "candidates.json"):
        (fresh / name).unlink()
    reimported = import_song(src, slug="exfat-new", force=True)
    for name in ("marks.json", "candidates.json"):
        assert not (reimported / name).exists()
        assert not list(reimported.glob(f".{name}.*.tmp"))
    proj = Project(reimported)
    assert proj.marks == []
    assert proj.candidates == []

    # Pre-existing marks.json is preserved untouched.
    saved_marks = {"schema_version": 1, "marks": [{"id": "keep-exfat"}]}
    importer.write_json(reimported / "marks.json", saved_marks)
    import_song(src, slug="exfat-new", force=True)
    assert read_json(reimported / "marks.json") == saved_marks
    assert not (reimported / "candidates.json").exists()

    # Symlink swapped at marks.json is still refused with ProjectError.
    outside = tmp_path / "outside.json"
    outside.write_text('{"keep": true}\n', encoding="utf-8")
    (reimported / "marks.json").unlink()
    symlink(reimported / "marks.json", outside)
    with pytest.raises(ProjectError, match="심볼릭 링크"):
        import_song(src, slug="exfat-new", force=True)
    assert outside.read_text(encoding="utf-8") == '{"keep": true}\n'


def test_force_rollback_does_not_mask_original_error_when_app_write_lock_is_symlink(tmp_path, monkeypatch):
    from aftertake_engine import importer

    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    src = tmp_path / "song.wav"
    encode(np.zeros((SR, 2), dtype=np.float32), src, SR)
    dst = import_song(src, slug="existing")
    old_meta = read_json(dst / "project.json")
    for name in ("marks.json", "candidates.json"):
        (dst / name).unlink()
    outside = tmp_path / "lock-target"
    outside.write_text("keep\n", encoding="utf-8")
    original_write = importer.write_json

    def swap_lock_and_fail(path, data):
        if path.name == "project.json":
            lock = dst / ".app-write.lock"
            lock.unlink(missing_ok=True)
            symlink(lock, outside)
            raise OSError("original import failure")
        return original_write(path, data)

    monkeypatch.setattr(importer, "write_json", swap_lock_and_fail)
    with pytest.raises(OSError, match="original import failure"):
        import_song(src, slug="existing", force=True)
    assert read_json(dst / "project.json") == old_meta
    assert outside.read_text(encoding="utf-8") == "keep\n"


def test_force_import_rejects_marks_symlink_swapped_after_precheck(tmp_path, monkeypatch):
    from aftertake_engine import importer

    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    src = tmp_path / "song.wav"
    encode(np.zeros((SR, 2), dtype=np.float32), src, SR)
    dst = import_song(src, slug="existing")
    outside = tmp_path / "outside.json"
    outside.write_text('{"keep": true}\n', encoding="utf-8")
    (dst / "marks.json").unlink()
    real_lock = importer.file_lock

    @contextmanager
    def swap_symlink_before_import_lock(lock_path):
        if Path(lock_path).name == ".import.lock":
            symlink(dst / "marks.json", outside)
        with real_lock(lock_path):
            yield

    monkeypatch.setattr(importer, "file_lock", swap_symlink_before_import_lock)
    with pytest.raises(ProjectError, match="심볼릭 링크"):
        import_song(src, slug="existing", force=True)
    assert outside.read_text(encoding="utf-8") == '{"keep": true}\n'
