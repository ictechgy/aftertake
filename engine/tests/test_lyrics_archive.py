"""Tests for standalone lyrics attachment, sibling metadata detection, and .aftertake project archives."""
from __future__ import annotations

import ast
import json
import stat
import string
import zipfile
from pathlib import Path

import numpy as np
import pytest

from aftertake_engine import _os, cli, importer, lyrics as L, messages
from aftertake_engine.project import SCHEMA_VERSION, Project, ProjectError, encode, read_json, write_json
from oshelp import symlink

SR = 48000


def _make_wav(path: Path, seconds: float = 4.0) -> None:
    t = np.arange(int(SR * seconds)) / SR
    wave = (0.1 * np.sin(2 * np.pi * 440 * t)).astype(np.float32)
    encode(np.column_stack((wave, wave)), path, SR)


def _make_song_project(tmp_path: Path, monkeypatch, slug: str = "demo-song", seconds: float = 4.0) -> Project:
    projects = tmp_path / "projects"
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(projects))
    src = tmp_path / f"{slug}.wav"
    if not src.exists():
        _make_wav(src, seconds)
    dst = importer.import_song(src, slug=slug, log=lambda *_: None)
    return Project(dst)


def _make_beat_project(tmp_path: Path, monkeypatch, title: str = "Demo Beat") -> Project:
    from aftertake_engine import beat

    projects = tmp_path / "projects"
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(projects))
    fixture_path = Path(__file__).resolve().parents[2] / "contract" / "fixtures" / "beat.json"
    beat_doc = json.loads(fixture_path.read_text(encoding="utf-8"))
    dst = Path(beat.new_beat(title))
    write_json(dst / "beat.json", beat_doc)
    return Project(dst)


def _placeholder_names(template: str) -> set[str]:
    return {
        field
        for _, field, _, _ in string.Formatter().parse(template)
        if field is not None
    }


def test_parse_srt_formats_tags_sections_and_errors():
    srt = (
        "\ufeff1\r\n"
        "00:00:01,5 --> 00:00:03.05\r\n"
        "[Chorus]\r\n"
        "<i>첫 줄</i>\r\n"
        '<font color="#fff">둘째 줄</font>\r\n\r\n'
        "2\r\n"
        "00:00:00,200 --> 00:00:01,000\r\n"
        "앞 줄\r\n"
    )
    entries = L._parse_srt_entries(srt)
    assert [e[0] for e in entries] == ["앞 줄", "첫 줄", "둘째 줄"]
    assert entries[0][1:] == (0.2, 1.0, None)
    assert entries[1][1] == pytest.approx(1.5)
    assert entries[2][2] == pytest.approx(3.05)
    assert entries[1][3] == "후렴" and entries[2][3] == "후렴"
    assert L.parse_srt(srt)[0] == ("앞 줄", 0.2, 1.0)

    with pytest.raises(L.LyricsError):
        L.parse_srt("1\n00:60:00,000 --> 00:60:01,000\nbad\n")
    with pytest.raises(L.LyricsError):
        L.parse_srt("1\n00:00:03,000 --> 00:00:02,000\nreversed\n")


def test_validate_lyrics_json_cases():
    valid = {
        "schema_version": SCHEMA_VERSION,
        "source": "custom",
        "lines": [
            {"text": "안녕 세상", "start": 0.0, "end": 2.0},
            {"text": "빈 단어", "start": 2.0, "end": 3.0, "words": []},
            {"text": "세 번째", "start": 3.0, "end": 4.0, "words": [{"w": "세", "s": 3.0, "e": 3.4, "est": False}], "section": "1절", "stanza": 0},
        ],
    }
    doc = L.validate_lyrics_json(valid)
    assert doc["source"] == "custom"
    assert len(doc["lines"][0]["words"]) == 2 and all(w["est"] for w in doc["lines"][0]["words"])
    assert doc["lines"][1]["words"] == []
    assert doc["lines"][2]["section"] == "1절" and doc["lines"][2]["stanza"] == 0

    for bad in (
        [],
        {"schema_version": SCHEMA_VERSION + 1, "lines": [{"text": "a", "start": 0, "end": 1}]},
        {"schema_version": "1", "lines": [{"text": "a", "start": 0, "end": 1}]},
        {"schema_version": True, "lines": [{"text": "a", "start": 0, "end": 1}]},
        {"lines": [{"text": "a", "start": float("nan"), "end": 1}]},
        {"lines": [{"text": "a", "start": -0.1, "end": 1}]},
        {"lines": [{"text": "a", "start": 2.0, "end": 1.0}]},
        {"lines": [{"text": "   ", "start": 0.0, "end": 1.0}]},
        {"lines": [{"text": "a", "start": 0.0, "end": 1.0, "section": 123}]},
        {"lines": [{"text": "a", "start": 0.0, "end": 1.0, "stanza": "0"}]},
        {"schema_version": SCHEMA_VERSION},
        {"lines": []},
        {"lines": [{"text": "x", "start": 0.0, "end": 1.0}] * (L.MAX_LYRIC_LINES + 1)},
    ):
        with pytest.raises(L.LyricsError):
            L.validate_lyrics_json(bad)


def test_suno_words_to_lines_newlines_and_gaps():
    raw_nl = json.dumps({
        "words": [
            {"word": "첫", "start_s": 0.0, "end_s": 0.4, "success": True},
            {"word": "단어\n", "start_s": 0.4, "end_s": 0.8, "success": True},
            {"word": "버려짐\n", "start_s": 0.9, "end_s": 1.0, "success": False},
            {"word": "둘째", "start_s": 1.1, "end_s": 1.5, "success": True},
            {"word": "\n셋째", "start_s": 1.6, "end_s": 2.0, "success": True},
        ]
    })
    doc = L.suno_words_to_lines(raw_nl, 5.0)
    assert [ln["text"] for ln in doc["lines"]] == ["첫 단어", "둘째", "셋째"]

    raw_gap = json.dumps({
        "words": [
            {"word": "a", "start_s": 0.0, "end_s": 0.3, "success": True},
            {"word": "b", "start_s": 0.3, "end_s": 0.6, "success": True},
            {"word": "c", "start_s": 2.5, "end_s": 2.8, "success": True},
        ]
    })
    doc_gap = L.suno_words_to_lines(raw_gap, 5.0)
    assert [ln["text"] for ln in doc_gap["lines"]] == ["a b", "c"]

    with pytest.raises(L.LyricsError):
        L.suno_words_to_lines(json.dumps({"words": [{"word": "x", "start_s": 0, "end_s": 1, "success": False}]}), 5.0)


def test_attach_lyrics_formats_cli_and_errors(tmp_path, monkeypatch, capsys):
    song = _make_song_project(tmp_path, monkeypatch, slug="attach-me")
    files = {
        "lyrics.json": json.dumps({
            "schema_version": SCHEMA_VERSION,
            "source": "custom",
            "lines": [{"text": "JSON 줄", "start": 0.2, "end": 1.2, "words": [{"w": "JSON", "s": 0.2, "e": 0.6, "est": False}, {"w": "줄", "s": 0.6, "e": 1.2, "est": False}]}],
        }),
        "align.json": json.dumps({"words": [{"word": "Suno", "start_s": 0.1, "end_s": 0.5, "success": True}, {"word": "라인", "start_s": 0.5, "end_s": 1.0, "success": True}]}),
        "lyrics.lrc": "[00:00.50]LRC 첫 줄\n[00:02.00]LRC 둘째 줄\n",
        "lyrics.srt": "1\n00:00:00,400 --> 00:00:01,800\n[Verse 1]\nSRT 가사\n",
        "lyrics.txt": "[Chorus]\n텍스트 줄\n",
        "song.md": "---\ntitle: t\n---\n## Lyrics\n[Bridge]\n마크다운 줄\n",
    }
    expected_sources = {
        "lyrics.json": "custom",
        "align.json": "suno",
        "lyrics.lrc": "lrc",
        "lyrics.srt": "srt",
        "lyrics.txt": "text",
        "song.md": "text",
    }
    for fname, body in files.items():
        p = tmp_path / fname
        p.write_text(body, encoding="utf-8")
        res = importer.attach_lyrics(song, p, log=lambda *_: None)
        assert res["source"] == expected_sources[fname]
        saved = read_json(song.root / "lyrics.json")
        assert saved["source"] == expected_sources[fname] and len(saved["lines"]) >= 1
    assert read_json(song.root / "lyrics.json")["lines"][0]["section"] == "브릿지"

    # CLI attach-lyrics --json and import --attach-to --lyrics-only --json
    assert cli.main(["attach-lyrics", str(song.root), str(tmp_path / "lyrics.srt"), "--json"]) == 0
    out = json.loads(capsys.readouterr().out)
    assert out["attached"] is True and out["source"] == "srt" and out["lines"] == 1

    assert cli.main(["import", "--attach-to", str(song.root), "--lyrics-only", "--json", str(tmp_path / "lyrics.lrc")]) == 0
    out2 = json.loads(capsys.readouterr().out)
    assert out2["attached"] is True and out2["source"] == "lrc" and out2["lines"] == 2

    # Dropping a single lyrics file onto an open song via import_song routes to attach_lyrics
    report: dict = {}
    importer.import_song(tmp_path / "lyrics.txt", attach_to=song, report=report, log=lambda *_: None)
    assert report["attached"] is True and report["source"] == "text"

    # Missing --attach-to or multiple files for --lyrics-only
    with pytest.raises(ProjectError):
        importer.import_song(tmp_path / "lyrics.lrc", lyrics_only=True, log=lambda *_: None)
    with pytest.raises(ProjectError):
        importer.import_song([tmp_path / "lyrics.lrc", tmp_path / "lyrics.txt"], attach_to=song, lyrics_only=True, log=lambda *_: None)

    # Error cases: non-UTF-8, corrupt JSON, oversized, unsupported, symlink source, symlink target, beat project
    bad_utf8 = tmp_path / "bad.txt"
    bad_utf8.write_bytes(b"\xff\xfe\x00")
    with pytest.raises(ProjectError):
        importer.attach_lyrics(song, bad_utf8, log=lambda *_: None)

    bad_json = tmp_path / "bad.json"
    bad_json.write_text('{"x": NaN}', encoding="utf-8")
    with pytest.raises(ProjectError):
        importer.attach_lyrics(song, bad_json, log=lambda *_: None)

    huge = tmp_path / "huge.txt"
    huge.write_bytes(b"a" * (L.MAX_LYRICS_BYTES + 1))
    with pytest.raises(ProjectError):
        importer.attach_lyrics(song, huge, log=lambda *_: None)

    bad_ext = tmp_path / "notes.csv"
    bad_ext.write_text("a,b\n", encoding="utf-8")
    with pytest.raises(ProjectError):
        importer.attach_lyrics(song, bad_ext, log=lambda *_: None)

    link_src = tmp_path / "link.lrc"
    symlink(link_src, tmp_path / "lyrics.lrc")
    with pytest.raises(ProjectError, match="심볼릭 링크"):
        importer.attach_lyrics(song, link_src, log=lambda *_: None)

    outside = tmp_path / "outside-lyrics.json"
    outside.write_text('{"keep": true}\n', encoding="utf-8")
    (song.root / "lyrics.json").unlink()
    symlink(song.root / "lyrics.json", outside)
    with pytest.raises(ProjectError, match="심볼릭 링크"):
        importer.attach_lyrics(song, tmp_path / "lyrics.lrc", log=lambda *_: None)
    assert outside.read_text(encoding="utf-8") == '{"keep": true}\n'

    beat_proj = _make_beat_project(tmp_path, monkeypatch, "No Lyrics Beat")
    with pytest.raises(ProjectError):
        importer.attach_lyrics(beat_proj, tmp_path / "lyrics.lrc", log=lambda *_: None)


def test_single_audio_sibling_detection(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))

    # 1. Matched project.json + lyrics.json
    d1 = tmp_path / "pair"
    d1.mkdir()
    _make_wav(d1 / "audio.wav", 4.0)
    write_json(d1 / "project.json", {"schema_version": SCHEMA_VERSION, "title": "짝 맞춤 곡", "slug": "paired-song", "audio": "audio.wav"})
    write_json(d1 / "lyrics.json", {"schema_version": SCHEMA_VERSION, "source": "custom", "lines": [{"text": "함께 온 가사", "start": 0.5, "end": 2.0}]})
    p1 = importer.import_song(d1 / "audio.wav", log=lambda *_: None)
    assert p1.name == "paired-song"
    assert read_json(p1 / "project.json")["title"] == "짝 맞춤 곡"
    assert read_json(p1 / "lyrics.json")["lines"][0]["text"] == "함께 온 가사"

    # 2. Mismatched project.json ignores both project.json and lyrics.json
    d2 = tmp_path / "mismatch"
    d2.mkdir()
    _make_wav(d2 / "track.wav", 4.0)
    write_json(d2 / "project.json", {"schema_version": SCHEMA_VERSION, "title": "다른 곡", "slug": "other-song", "audio": "other.wav"})
    write_json(d2 / "lyrics.json", {"schema_version": SCHEMA_VERSION, "source": "custom", "lines": [{"text": "무시돼야 함", "start": 0.5, "end": 2.0}]})
    p2 = importer.import_song(d2 / "track.wav", log=lambda *_: None)
    assert p2.name != "other-song"
    assert read_json(p2 / "lyrics.json")["lines"] == []

    # 3. Standalone <stem>.lyrics.json matching duration vs exceeding duration + 5s
    d3 = tmp_path / "standalone-ok"
    d3.mkdir()
    _make_wav(d3 / "solo.wav", 4.0)
    write_json(d3 / "solo.lyrics.json", {"schema_version": SCHEMA_VERSION, "source": "custom", "lines": [{"text": "맞는 길이", "start": 1.0, "end": 8.5}]})
    p3 = importer.import_song(d3 / "solo.wav", log=lambda *_: None)
    assert read_json(p3 / "lyrics.json")["lines"][0]["text"] == "맞는 길이"

    d4 = tmp_path / "standalone-too-long"
    d4.mkdir()
    _make_wav(d4 / "short.wav", 4.0)
    write_json(d4 / "lyrics.json", {"schema_version": SCHEMA_VERSION, "source": "custom", "lines": [{"text": "너무 김", "start": 1.0, "end": 12.0}]})
    p4 = importer.import_song(d4 / "short.wav", log=lambda *_: None)
    assert read_json(p4 / "lyrics.json")["lines"] == []

    # 4. Corrupt project.json and symlink lyrics.json skip gracefully
    d5 = tmp_path / "corrupt"
    d5.mkdir()
    _make_wav(d5 / "corrupt.wav", 4.0)
    (d5 / "project.json").write_text("{broken", encoding="utf-8")
    write_json(d5 / "lyrics.json", {"schema_version": SCHEMA_VERSION, "source": "custom", "lines": [{"text": "무시", "start": 0.1, "end": 1.0}]})
    p5 = importer.import_song(d5 / "corrupt.wav", log=lambda *_: None)
    assert read_json(p5 / "lyrics.json")["lines"] == []

    d6 = tmp_path / "symlink-lyr"
    d6.mkdir()
    _make_wav(d6 / "sym.wav", 4.0)
    symlink(d6 / "lyrics.json", d3 / "solo.lyrics.json")
    p6 = importer.import_song(d6 / "sym.wav", log=lambda *_: None)
    assert read_json(p6 / "lyrics.json")["lines"] == []


def test_bundle_lyrics_json_srt_and_project_json_precedence(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))

    # lyrics.json wins over .lrc, .srt, .txt; bundle project.json provides title and slug
    b1 = tmp_path / "bundle-json"
    b1.mkdir()
    _make_wav(b1 / "audio.wav", 4.0)
    write_json(b1 / "project.json", {"schema_version": SCHEMA_VERSION, "title": "번들 제목", "slug": "bundle-slug", "audio": "audio.wav"})
    write_json(b1 / "lyrics.json", {"schema_version": SCHEMA_VERSION, "source": "custom", "lines": [{"text": "우선 JSON", "start": 0.2, "end": 1.2}]})
    (b1 / "lyrics.lrc").write_text("[00:00.20]LRC\n", encoding="utf-8")
    (b1 / "lyrics.srt").write_text("1\n00:00:00,200 --> 00:00:01,200\nSRT\n", encoding="utf-8")
    (b1 / "lyrics.txt").write_text("TXT\n", encoding="utf-8")
    p1 = importer.import_song(b1, log=lambda *_: None)
    assert p1.name == "bundle-slug"
    assert read_json(p1 / "project.json")["title"] == "번들 제목"
    assert read_json(p1 / "lyrics.json")["lines"][0]["text"] == "우선 JSON"

    # .srt wins over .txt when no lyrics.json or .lrc exists
    b2 = tmp_path / "bundle-srt"
    b2.mkdir()
    _make_wav(b2 / "mix.wav", 4.0)
    (b2 / "lyrics.srt").write_text("1\n00:00:00,500 --> 00:00:02,000\n[Chorus]\nSRT 우선\n", encoding="utf-8")
    (b2 / "lyrics.txt").write_text("TXT\n", encoding="utf-8")
    p2 = importer.import_song(b2, log=lambda *_: None)
    lyr2 = read_json(p2 / "lyrics.json")
    assert lyr2["source"] == "srt" and lyr2["lines"][0]["text"] == "SRT 우선" and lyr2["lines"][0]["section"] == "후렴"


def test_archive_song_and_beat_round_trip(tmp_path, monkeypatch, capsys):
    song = _make_song_project(tmp_path, monkeypatch, slug="orig-song")
    _make_wav(song.root / "master-1234.wav", 4.0)
    write_json(song.root / "master.json", {"schema_version": SCHEMA_VERSION, "file": "master-1234.wav"})
    write_json(song.root / "marks.json", {"schema_version": SCHEMA_VERSION, "marks": [{"id": "m1", "start": 0.5, "end": 1.0}]})
    write_json(song.root / "session.json", {"secret": "must-not-export"})
    write_json(song.root / "codec.json", {"transient": True})
    (song.root / "codec-abc.f32").write_bytes(b"\x00" * 16)
    (song.root / "candidates" / "fix.wav").write_bytes(b"cand")
    (song.root / "candidates" / ".hidden").write_bytes(b"hide")
    (song.root / "candidates" / "wip.tmp").write_bytes(b"wip")
    (song.root / "stems").mkdir(exist_ok=True)
    (song.root / "stems" / "vocals.wav").write_bytes(b"vox")
    (song.root / "midi").mkdir(exist_ok=True)
    (song.root / "midi" / "melody.mid").write_bytes(b"mid")
    (song.root / "recordings").mkdir(exist_ok=True)
    (song.root / "recordings" / "take1.wav").write_bytes(b"rec")

    out_archive = tmp_path / "export" / "my-song.aftertake"
    assert cli.main(["export-project", str(song.root), str(out_archive), "--json"]) == 0
    exp = json.loads(capsys.readouterr().out)
    assert exp["kind"] == "song" and Path(exp["archive"]) == out_archive

    with zipfile.ZipFile(out_archive, "r") as zf:
        names = set(zf.namelist())
        assert "aftertake-archive.json" in names
        assert "project.json" in names and "audio.wav" in names and "master-1234.wav" in names
        assert "candidates/fix.wav" in names and "stems/vocals.wav" in names
        assert "midi/melody.mid" in names and "recordings/take1.wav" in names
        assert "session.json" not in names and "codec.json" not in names and "codec-abc.f32" not in names
        assert "candidates/.hidden" not in names and "candidates/wip.tmp" not in names
        archived_meta = json.loads(zf.read("project.json").decode("utf-8"))
        assert archived_meta["source"]["song_dir"] == "aftertake-archive"

    # Import via CLI import-project with new slug
    assert cli.main(["import-project", str(out_archive), "--slug", "imported-song", "--json"]) == 0
    imp = json.loads(capsys.readouterr().out)
    dst = Path(imp["folder"])
    assert dst.name == "imported-song"
    assert read_json(dst / "project.json")["slug"] == "imported-song"
    assert read_json(dst / "project.json")["source"]["song_dir"] == "aftertake-archive"
    assert (dst / "master-1234.wav").is_file()
    assert read_json(dst / "marks.json")["marks"][0]["id"] == "m1"
    assert not (dst / "session.json").exists()

    # Also verify duplicate master file == audio.wav does not create duplicate zip entries
    write_json(song.root / "master.json", {"schema_version": SCHEMA_VERSION, "file": "audio.wav"})
    dedup_arc = tmp_path / "dedup.aftertake"
    importer.export_project_archive(song, dedup_arc, log=lambda *_: None)
    with zipfile.ZipFile(dedup_arc, "r") as zf:
        assert len(zf.namelist()) == len(set(zf.namelist()))

    # Import via import_song() directly for .aftertake and manifest-carrying .zip
    dst2 = importer.import_song(out_archive, slug="via-import-song", log=lambda *_: None)
    assert dst2.name == "via-import-song"
    zip_copy = tmp_path / "renamed.zip"
    zip_copy.write_bytes(out_archive.read_bytes())
    dst3 = importer.import_song(zip_copy, slug="via-manifest-zip", log=lambda *_: None)
    assert dst3.name == "via-manifest-zip"

    # Beat round-trip using contract/fixtures/beat.json
    beat_proj = _make_beat_project(tmp_path, monkeypatch, "Archive Beat")
    expected_beat = read_json(beat_proj.root / "beat.json")
    (beat_proj.root / "bases").mkdir(exist_ok=True)
    (beat_proj.root / "bases" / "kick.wav").write_bytes(b"kick")
    beat_arc = tmp_path / "beat.aftertake"
    importer.export_project_archive(beat_proj, beat_arc, log=lambda *_: None)
    beat_dst = importer.import_project_archive(beat_arc, slug="beat-copy", log=lambda *_: None)
    assert beat_dst.name == "beat-copy" and read_json(beat_dst / "beat.json") == expected_beat
    assert read_json(beat_dst / "project.json")["title"] == "Archive Beat"
    assert (beat_dst / "bases" / "kick.wav").read_bytes() == b"kick"


def test_archive_security_and_negative_cases(tmp_path, monkeypatch):
    song = _make_song_project(tmp_path, monkeypatch, slug="sec-song")
    beat_proj = _make_beat_project(tmp_path, monkeypatch, "Sec Beat")
    valid_arc = tmp_path / "valid.aftertake"
    importer.export_project_archive(song, valid_arc, log=lambda *_: None)

    def _build_custom(path: Path, entries: list[tuple[str | zipfile.ZipInfo, bytes]]) -> Path:
        with zipfile.ZipFile(path, "w") as zf:
            for name, data in entries:
                zf.writestr(name, data)
        return path

    base_manifest = json.dumps({"schema_version": SCHEMA_VERSION, "format": importer.ARCHIVE_FORMAT, "kind": "song", "title": "t", "slug": "s"}).encode()
    base_proj = json.dumps({"schema_version": SCHEMA_VERSION, "title": "t", "slug": "s", "audio": "audio.wav"}).encode()
    wav_bytes = (song.root / "audio.wav").read_bytes()
    base = [(importer.ARCHIVE_MANIFEST, base_manifest), ("project.json", base_proj), ("audio.wav", wav_bytes)]

    # Unsafe paths, symlink entry, FIFO mode entry, disallowed files, hidden file, case-duplicate
    for idx, bad_name in enumerate(("../evil", "/abs", "C:evil", "a\\b", "nulZevil", "session.json", "evil.sh", ".hidden")):
        arc = tmp_path / f"bad-{idx}.aftertake"
        _build_custom(arc, base + [(bad_name, b"{}")])
        if bad_name == "nulZevil":
            arc.write_bytes(arc.read_bytes().replace(b"nulZevil", b"nul\x00evil"))
        with pytest.raises(ProjectError):
            importer.import_project_archive(arc, slug=f"bad-{idx}", log=lambda *_: None)

    for label, mode in (("symlink", stat.S_IFLNK | 0o777), ("fifo", stat.S_IFIFO | 0o644)):
        zi = zipfile.ZipInfo("marks.json")
        zi.create_system = 3
        zi.external_attr = mode << 16
        arc = _build_custom(tmp_path / f"{label}.aftertake", base + [(zi, b"{}")])
        with pytest.raises(ProjectError):
            importer.import_project_archive(arc, slug=f"bad-{label}", log=lambda *_: None)

    dup_arc = _build_custom(tmp_path / "dup.aftertake", base + [("marks.json", b"{}"), ("Marks.json", b"{}")])
    with pytest.raises(ProjectError, match="중복 경로"):
        importer.import_project_archive(dup_arc, slug="bad-dup", log=lambda *_: None)

    # Encrypted flag rejected
    enc_arc = tmp_path / "enc.aftertake"
    enc_arc.write_bytes(valid_arc.read_bytes())
    raw = bytearray(enc_arc.read_bytes())
    # Patch general-purpose bit flag in local file header (offset 6) and central directory header
    raw[6] |= 0x01
    cd_idx = raw.find(b"PK\x01\x02")
    assert cd_idx > 0
    raw[cd_idx + 8] |= 0x01
    enc_arc.write_bytes(raw)
    with pytest.raises(ProjectError, match="암호화"):
        importer.import_project_archive(enc_arc, slug="bad-enc", log=lambda *_: None)

    # Future schema_version in manifest, project.json, and marks.json
    future_man = json.dumps({"schema_version": SCHEMA_VERSION + 1, "format": importer.ARCHIVE_FORMAT, "kind": "song", "title": "t", "slug": "s"}).encode()
    with pytest.raises(ProjectError, match="버전"):
        importer.import_project_archive(_build_custom(tmp_path / "fm.aftertake", [(importer.ARCHIVE_MANIFEST, future_man), ("project.json", base_proj), ("audio.wav", wav_bytes)]), slug="fm", log=lambda *_: None)
    future_proj = json.dumps({"schema_version": SCHEMA_VERSION + 1, "title": "t", "slug": "s", "audio": "audio.wav"}).encode()
    with pytest.raises(ProjectError, match="버전"):
        importer.import_project_archive(_build_custom(tmp_path / "fp.aftertake", [(importer.ARCHIVE_MANIFEST, base_manifest), ("project.json", future_proj), ("audio.wav", wav_bytes)]), slug="fp", log=lambda *_: None)
    future_marks = json.dumps({"schema_version": SCHEMA_VERSION + 1, "marks": []}).encode()
    with pytest.raises(ProjectError, match="버전"):
        importer.import_project_archive(_build_custom(tmp_path / "fmk.aftertake", base + [("marks.json", future_marks)]), slug="fmk", log=lambda *_: None)

    # Format mismatch, kind mismatch, missing beat.json, missing audio
    bad_fmt = json.dumps({"schema_version": SCHEMA_VERSION, "format": "wrong", "kind": "song", "title": "t", "slug": "s"}).encode()
    with pytest.raises(ProjectError):
        importer.import_project_archive(_build_custom(tmp_path / "bf.aftertake", [(importer.ARCHIVE_MANIFEST, bad_fmt), ("project.json", base_proj), ("audio.wav", wav_bytes)]), slug="bf", log=lambda *_: None)
    beat_man = json.dumps({"schema_version": SCHEMA_VERSION, "format": importer.ARCHIVE_FORMAT, "kind": "beat", "title": "t", "slug": "s"}).encode()
    with pytest.raises(ProjectError, match="종류"):
        importer.import_project_archive(_build_custom(tmp_path / "km.aftertake", [(importer.ARCHIVE_MANIFEST, beat_man), ("project.json", base_proj)]), slug="km", log=lambda *_: None)
    beat_meta = json.dumps({"schema_version": SCHEMA_VERSION, "kind": "beat", "title": "t", "slug": "s"}).encode()
    with pytest.raises(ProjectError, match="beat.json"):
        importer.import_project_archive(_build_custom(tmp_path / "nb.aftertake", [(importer.ARCHIVE_MANIFEST, beat_man), ("project.json", beat_meta)]), slug="nb", log=lambda *_: None)
    with pytest.raises(ProjectError, match="오디오"):
        importer.import_project_archive(_build_custom(tmp_path / "na.aftertake", [(importer.ARCHIVE_MANIFEST, base_manifest), ("project.json", base_proj)]), slug="na", log=lambda *_: None)

    # Zip-bomb compression ratio (> 200 on > 4 MiB)
    bomb_arc = tmp_path / "bomb.aftertake"
    with zipfile.ZipFile(bomb_arc, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for name, data in base:
            zf.writestr(name, data)
        zf.writestr("stems/huge.wav", b"\x00" * (5 * 1024 * 1024))
    with pytest.raises(ProjectError, match="압축률"):
        importer.import_project_archive(bomb_arc, slug="bomb", log=lambda *_: None)

    # Duplicate without replace_existing, import_song(force=True) refusal, kind mismatch, explicit replace_existing
    with pytest.raises(ProjectError, match="--replace-existing"):
        importer.import_project_archive(valid_arc, slug="sec-song", log=lambda *_: None)
    with pytest.raises(ProjectError, match="--slug"):
        importer.import_song(valid_arc, slug="sec-song", force=True, log=lambda *_: None)
    with pytest.raises(ProjectError, match="종류"):
        importer.import_project_archive(valid_arc, slug=beat_proj.root.name, replace_existing=True, log=lambda *_: None)
    replaced = importer.import_project_archive(valid_arc, slug="sec-song", replace_existing=True, log=lambda *_: None)
    assert replaced == song.root

    # Actual decompressed byte limit enforced while streaming
    orig_max = importer.MAX_ZIP_BYTES
    monkeypatch.setattr(importer, "MAX_ZIP_BYTES", 1024)
    try:
        with pytest.raises(ProjectError, match="크기"):
            importer.import_project_archive(valid_arc, slug="too-big", log=lambda *_: None)
    finally:
        monkeypatch.setattr(importer, "MAX_ZIP_BYTES", orig_max)

    # Export inside project root and symlink source/dest refused
    with pytest.raises(ProjectError, match="프로젝트 폴더 안"):
        importer.export_project_archive(song, song.root / "inside.aftertake", log=lambda *_: None)
    sym_dest = tmp_path / "sym-out.aftertake"
    symlink(sym_dest, tmp_path / "target.aftertake")
    with pytest.raises(ProjectError, match="심볼릭 링크"):
        importer.export_project_archive(song, sym_dest, log=lambda *_: None)
    sym_arc = tmp_path / "sym-in.aftertake"
    symlink(sym_arc, valid_arc)
    with pytest.raises(ProjectError, match="심볼릭 링크"):
        importer.import_project_archive(sym_arc, slug="sym-in", log=lambda *_: None)

    # Non-audio extensions in project.json "audio" or master.json "file" must be rejected by the allowlist
    exe_proj = json.dumps({"schema_version": SCHEMA_VERSION, "title": "t", "slug": "s", "audio": "evil.exe"}).encode()
    with pytest.raises(ProjectError, match="오디오"):
        importer.import_project_archive(
            _build_custom(tmp_path / "exe-audio.aftertake", [(importer.ARCHIVE_MANIFEST, base_manifest), ("project.json", exe_proj), ("evil.exe", b"MZ")]),
            slug="exe-audio",
            log=lambda *_: None,
        )
    evil_master = json.dumps({"schema_version": SCHEMA_VERSION, "file": "evil.sh"}).encode()
    with pytest.raises(ProjectError, match="허용되지 않은"):
        importer.import_project_archive(
            _build_custom(tmp_path / "evil-master.aftertake", base + [("master.json", evil_master), ("evil.sh", b"echo pwn")]),
            slug="evil-master",
            log=lambda *_: None,
        )

    # Replace rollback restores original project cleanly without NameError or leftover temp dirs
    orig_meta = read_json(song.root / "project.json")
    real_rename = importer._os.rename
    calls = {"n": 0}

    def fail_second_rename(src, dst):
        calls["n"] += 1
        if calls["n"] == 2:
            raise OSError("simulated rename failure")
        return real_rename(src, dst)

    monkeypatch.setattr(importer._os, "rename", fail_second_rename)
    with pytest.raises(ProjectError, match="원래 프로젝트를 되돌렸어요"):
        importer.import_project_archive(valid_arc, slug="sec-song", replace_existing=True, log=lambda *_: None)
    assert calls["n"] == 3
    assert read_json(song.root / "project.json") == orig_meta
    assert not list(song.root.parent.glob(".archive-stage-*"))
    assert not list(song.root.parent.glob(".archive-bak-*"))
    assert not list(song.root.parent.glob(".archive-replace-*"))


def test_r1_regressions_replace_recovery_export_atomicity_and_lyrics(tmp_path, monkeypatch):
    from aftertake_engine import checkup

    # A2: import_song(force=True) preserves existing markers on .aftertake collision
    song = _make_song_project(tmp_path, monkeypatch, slug="r1-song", seconds=4.0)
    arc = tmp_path / "r1-song.aftertake"
    importer.export_project_archive(song, arc, log=lambda *_: None)
    write_json(song.root / "marks.json", {"schema_version": SCHEMA_VERSION, "marks": [{"id": "m1", "start": 0.2, "end": 0.5}]})
    with pytest.raises(ProjectError, match="--replace-existing"):
        importer.import_song(arc, slug="r1-song", force=True, log=lambda *_: None)
    assert [m["id"] for m in read_json(song.root / "marks.json")["marks"]] == ["m1"]

    # A3: publish fail + restore fail keeps backup and journal; next import recovers original
    real_rename = importer._os.rename
    state = {"n": 0}

    def fail_publish_and_restore(src, dst):
        state["n"] += 1
        if state["n"] in (2, 3):
            raise PermissionError("locked")
        return real_rename(src, dst)

    monkeypatch.setattr(importer._os, "rename", fail_publish_and_restore)
    with pytest.raises(ProjectError, match=r"원래 프로젝트 백업은 .*에 남아 있어요"):
        importer.import_project_archive(arc, slug="r1-song", replace_existing=True, log=lambda *_: None)
    monkeypatch.setattr(importer._os, "rename", real_rename)
    assert not song.root.exists()
    assert list(song.root.parent.glob(".archive-bak-*"))
    assert (song.root.parent / ".archive-replace-r1-song.json").is_file()
    # Next import runs recovery first and sees the restored project (refuses without replace_existing).
    with pytest.raises(ProjectError, match="--replace-existing"):
        importer.import_project_archive(arc, slug="r1-song", log=lambda *_: None)
    assert [m["id"] for m in read_json(song.root / "marks.json")["marks"]] == ["m1"]
    assert not (song.root.parent / ".archive-replace-r1-song.json").exists()

    # A3: publish succeeds + cleanup fails -> succeeds with pending_backup; next import cleans it up
    real_rm = importer._os.remove_tree
    monkeypatch.setattr(importer._os, "remove_tree", lambda p: (_ for _ in ()).throw(PermissionError("busy")) if ".archive-bak-" in str(p) else real_rm(p))
    rep: dict = {}
    importer.import_project_archive(arc, slug="r1-song", replace_existing=True, report=rep, log=lambda *_: None)
    assert "pending_backup" in rep and Path(rep["pending_backup"]).exists()
    assert (song.root.parent / ".archive-replace-r1-song.json").is_file()
    monkeypatch.setattr(importer._os, "remove_tree", real_rm)
    with pytest.raises(ProjectError, match="--replace-existing"):
        importer.import_project_archive(arc, slug="r1-song", log=lambda *_: None)
    assert not Path(rep["pending_backup"]).exists()
    assert not (song.root.parent / ".archive-replace-r1-song.json").exists()

    # A4: probe_path == "error" and os.walk error abort export and preserve existing output
    existing_out = tmp_path / "existing.aftertake"
    existing_out.write_bytes(b"keep-me")
    real_probe = importer._os.probe_path
    monkeypatch.setattr(importer._os, "probe_path", lambda p: "error" if Path(p).name == "marks.json" else real_probe(p))
    with pytest.raises(ProjectError, match="marks.json"):
        importer.export_project_archive(song, existing_out, log=lambda *_: None)
    assert existing_out.read_bytes() == b"keep-me"
    monkeypatch.setattr(importer._os, "probe_path", real_probe)

    (song.root / "candidates").mkdir(exist_ok=True)
    real_walk = importer.os.walk

    def fail_walk(top, followlinks=False, onerror=None):
        if Path(top).name == "candidates" and onerror is not None:
            onerror(PermissionError(13, "denied", str(top)))
        return real_walk(top, followlinks=followlinks, onerror=onerror)

    monkeypatch.setattr(importer.os, "walk", fail_walk)
    with pytest.raises(ProjectError, match="candidates"):
        importer.export_project_archive(song, existing_out, log=lambda *_: None)
    assert existing_out.read_bytes() == b"keep-me"
    monkeypatch.setattr(importer.os, "walk", real_walk)

    # A5: concurrent master.json change aborts after retries without overwriting existing output
    tick = {"n": 0}
    real_snap = importer._snapshot_archive_meta_stamps

    def changing_snap(root, names):
        tick["n"] += 1
        snap = real_snap(root, names)
        snap["master.json"] = (tick["n"], tick["n"])
        return snap

    monkeypatch.setattr(importer, "_snapshot_archive_meta_stamps", changing_snap)
    with pytest.raises(ProjectError, match="내보내는 동안"):
        importer.export_project_archive(song, existing_out, log=lambda *_: None)
    assert existing_out.read_bytes() == b"keep-me"
    monkeypatch.setattr(importer, "_snapshot_archive_meta_stamps", real_snap)

    # A6: Suno alignment object, array, and text formats round-trip through .aftertake
    init_lyr = tmp_path / "init.txt"
    init_lyr.write_text("하나 둘\n", encoding="utf-8")
    importer.attach_lyrics(song, init_lyr, log=lambda *_: None)
    for fmt_name, payload in (
        ("obj", json.dumps({"words": [{"word": "하나", "start_s": 0.1, "end_s": 0.4, "success": True}, {"word": "둘", "start_s": 0.5, "end_s": 0.8, "success": True}]})),
        ("arr", json.dumps([{"word": "하나", "start_s": 0.1, "end_s": 0.4, "success": True}, {"word": "둘", "start_s": 0.5, "end_s": 0.8, "success": True}])),
        ("txt", "0.1 0.4 하나\n0.5 0.8 둘\n"),
    ):
        align_f = tmp_path / f"align-{fmt_name}.txt"
        align_f.write_text(payload, encoding="utf-8")
        importer.retime_lyrics(Project(song.root), str(align_f), log=lambda *_: None)
        out_a = tmp_path / f"suno-{fmt_name}.aftertake"
        importer.export_project_archive(Project(song.root), out_a, log=lambda *_: None)
        restored = importer.import_project_archive(out_a, slug=f"suno-rt-{fmt_name}", log=lambda *_: None)
        assert (restored / "suno-alignment.json").read_text(encoding="utf-8").strip() == payload.strip()

    # A8: attach_lyrics updates or removes stale suno-alignment.json for checkup and exports
    old_align = tmp_path / "old-align.json"
    old_align.write_text(json.dumps({"words": [{"word": "기존", "start_s": 0.1, "end_s": 0.3, "success": True}]}), encoding="utf-8")
    importer.attach_lyrics(Project(song.root), old_align, log=lambda *_: None)
    assert any(w == "기존" for _, _, w in checkup._syllables(Project(song.root), read_json(song.root / "lyrics.json")["lines"]))
    new_align = tmp_path / "new-align.json"
    new_align.write_text(json.dumps({"words": [{"word": "새말", "start_s": 1.5, "end_s": 1.9, "success": True}]}), encoding="utf-8")
    importer.attach_lyrics(Project(song.root), new_align, log=lambda *_: None)
    syls = checkup._syllables(Project(song.root), read_json(song.root / "lyrics.json")["lines"])
    assert syls and all(w == "새말" for _, _, w in syls)
    lrc_f = tmp_path / "replace.lrc"
    lrc_f.write_text("[00:00.50]엘알씨\n", encoding="utf-8")
    importer.attach_lyrics(Project(song.root), lrc_f, log=lambda *_: None)
    assert not (song.root / "suno-alignment.json").exists()
    no_suno_arc = tmp_path / "no-suno.aftertake"
    importer.export_project_archive(Project(song.root), no_suno_arc, log=lambda *_: None)
    with zipfile.ZipFile(no_suno_arc, "r") as zf:
        assert "suno-alignment.json" not in zf.namelist()

    # A9: malformed beat.json ("key": "C") rejected before replacing valid beat project
    beat_proj = _make_beat_project(tmp_path, monkeypatch, "Valid Beat")
    valid_beat_doc = read_json(beat_proj.root / "beat.json")
    bad_beat_arc = tmp_path / "bad-beat.aftertake"
    with zipfile.ZipFile(bad_beat_arc, "w") as zf:
        zf.writestr(importer.ARCHIVE_MANIFEST, json.dumps({"schema_version": SCHEMA_VERSION, "format": importer.ARCHIVE_FORMAT, "kind": "beat", "title": "Bad", "slug": beat_proj.root.name}))
        zf.writestr("project.json", json.dumps({"schema_version": SCHEMA_VERSION, "kind": "beat", "title": "Bad", "slug": beat_proj.root.name}))
        zf.writestr("beat.json", json.dumps({"schema_version": SCHEMA_VERSION, "tempo": 120.0, "key": "C"}))
    with pytest.raises(ProjectError, match="beat.json"):
        importer.import_project_archive(bad_beat_arc, slug=beat_proj.root.name, replace_existing=True, log=lambda *_: None)
    assert read_json(beat_proj.root / "beat.json") == valid_beat_doc

    # B1: stems.json backup pointer is stripped in archive while kept on disk
    write_json(song.root / "stems.json", {"schema_version": SCHEMA_VERSION, "backup": {"part_count": 2}, "parts": []})
    b1_arc = tmp_path / "b1.aftertake"
    importer.export_project_archive(Project(song.root), b1_arc, log=lambda *_: None)
    with zipfile.ZipFile(b1_arc, "r") as zf:
        assert "backup" not in json.loads(zf.read("stems.json").decode("utf-8"))
    assert "backup" in read_json(song.root / "stems.json")

    # B4: UTF-16 .lrc beside valid lyrics.json; song.md + .srt; invalid .srt + .txt fallback
    b4a = tmp_path / "b4-utf16"
    b4a.mkdir()
    _make_wav(b4a / "audio.wav", 4.0)
    write_json(b4a / "lyrics.json", {"schema_version": SCHEMA_VERSION, "source": "custom", "lines": [{"text": "유지됨", "start": 0.2, "end": 1.0}]})
    (b4a / "lyrics.lrc").write_bytes("[00:00.20]깨짐\n".encode("utf-16"))
    p_b4a = importer.import_song(b4a, log=lambda *_: None)
    assert read_json(p_b4a / "lyrics.json")["lines"][0]["text"] == "유지됨"

    b4b = tmp_path / "b4-md-srt"
    b4b.mkdir()
    _make_wav(b4b / "audio.wav", 4.0)
    (b4b / "song.md").write_text("---\ntitle: MD제목\n---\n## Lyrics\n[Verse 1]\n한 줄\n", encoding="utf-8")
    (b4b / "lyrics.srt").write_text("1\n00:00:00,500 --> 00:00:02,000\n한 줄\n", encoding="utf-8")
    p_b4b = importer.import_song(b4b, log=lambda *_: None)
    assert read_json(p_b4b / "project.json")["title"] == "MD제목"
    assert read_json(p_b4b / "lyrics.json")["source"] == "srt"
    assert read_json(p_b4b / "lyrics.json")["lines"][0]["section"] == "1절"

    b4c = tmp_path / "b4-bad-srt"
    b4c.mkdir()
    _make_wav(b4c / "audio.wav", 4.0)
    (b4c / "lyrics.srt").write_text("1\n00:00:03,000 --> 00:00:01,000\n역순\n", encoding="utf-8")
    (b4c / "lyrics.txt").write_text("대체 텍스트\n", encoding="utf-8")
    p_b4c = importer.import_song(b4c, log=lambda *_: None)
    assert read_json(p_b4c / "lyrics.json")["lines"][0]["text"] == "대체 텍스트"

    # B5: multi-line SRT with mixed sections + overlapping cue stays per-line and sorted
    mixed_srt = (
        "1\n00:00:01,000 --> 00:00:05,000\n[Verse]\nverse line\n[Chorus]\nchorus line\n\n"
        "2\n00:00:02,000 --> 00:00:02,500\nmid line\n"
    )
    entries = L._parse_srt_entries(mixed_srt)
    assert [(t, sec) for t, _, _, sec in entries] == [("verse line", "절"), ("mid line", "후렴"), ("chorus line", "후렴")]
    assert [s for _, s, _, _ in entries] == sorted(s for _, s, _, _ in entries)

    # B6: est string, out-of-span word, out-of-order lines rejected; sibling duration uses word end
    for bad in (
        {"lines": [{"text": "a", "start": 0.5, "end": 1.0, "words": [{"w": "a", "s": 0.5, "e": 1.0, "est": "false"}]}]},
        {"lines": [{"text": "a", "start": 0.5, "end": 1.0, "words": [{"w": "a", "s": 3.0, "e": 3.5, "est": False}]}]},
        {"lines": [{"text": "a", "start": 2.0, "end": 3.0}, {"text": "b", "start": 1.0, "end": 1.5}]},
    ):
        with pytest.raises(L.LyricsError):
            L.validate_lyrics_json(bad)
    d_word = tmp_path / "b6-word-end"
    d_word.mkdir()
    _make_wav(d_word / "short.wav", 4.0)
    write_json(d_word / "lyrics.json", {"schema_version": SCHEMA_VERSION, "lines": [{"text": "a", "start": 0.5, "end": 8.8, "words": [{"w": "a", "s": 0.5, "e": 9.3, "est": False}]}]})
    p_b6 = importer.import_song(d_word / "short.wav", log=lambda *_: None)
    assert read_json(p_b6 / "lyrics.json")["lines"] == []

    # B7: null word skipped, failed token newline preserved, trailing-only newline keeps gap split
    doc_b7 = L.suno_words_to_lines(json.dumps({
        "words": [
            {"word": None, "start_s": 0.0, "end_s": 0.2, "success": True},
            {"word": "a", "start_s": 0.2, "end_s": 0.4, "success": True},
            {"word": "\n", "start_s": 0.4, "end_s": 0.5, "success": False},
            {"word": "b", "start_s": 0.6, "end_s": 0.8, "success": True},
        ]
    }), 5.0)
    assert [ln["text"] for ln in doc_b7["lines"]] == ["a", "b"]
    doc_b7_gap = L.suno_words_to_lines(json.dumps({
        "words": [
            {"word": "a", "start_s": 0.0, "end_s": 0.3, "success": True},
            {"word": "b\n", "start_s": 2.3, "end_s": 2.6, "success": True},
        ]
    }), 5.0)
    assert [ln["text"] for ln in doc_b7_gap["lines"]] == ["a", "b"]

    # B8: plain Markdown lyrics without front matter
    plain_md = tmp_path / "lyrics.md"
    plain_md.write_text("# My Song\n\n## Lyrics\n[Verse 1]\n첫 마크다운 줄\n", encoding="utf-8")
    md_doc = L.parse_lyrics_file(plain_md, 4.0)
    assert [ln["text"] for ln in md_doc["lines"]] == ["첫 마크다운 줄"]
    assert md_doc["lines"][0]["section"] == "1절"


def test_r2_regressions_journal_beat_consistency_and_md_locks(tmp_path, monkeypatch):
    from aftertake_engine import checkup

    # C1 (1): unreadable journal refuses import instead of hiding backup m2
    song = _make_song_project(tmp_path, monkeypatch, slug="r2-song", seconds=4.0)
    arc = tmp_path / "r2-song.aftertake"
    importer.export_project_archive(song, arc, log=lambda *_: None)
    write_json(song.root / "marks.json", {"schema_version": SCHEMA_VERSION, "marks": [{"id": "m2", "start": 0.2, "end": 0.5}]})
    real_rename = importer._os.rename
    cnt = {"n": 0}

    def fail_pub_and_restore(src, dst):
        cnt["n"] += 1
        if cnt["n"] in (2, 3):
            raise PermissionError("locked")
        return real_rename(src, dst)

    monkeypatch.setattr(importer._os, "rename", fail_pub_and_restore)
    with pytest.raises(ProjectError, match="원래 프로젝트 백업은"):
        importer.import_project_archive(arc, slug="r2-song", replace_existing=True, log=lambda *_: None)
    monkeypatch.setattr(importer._os, "rename", real_rename)
    journal_path = song.root.parent / ".archive-replace-r2-song.json"
    assert journal_path.is_file() and not song.root.exists()
    real_probe = importer._os.probe_path
    monkeypatch.setattr(importer._os, "probe_path", lambda p: "error" if Path(p) == journal_path else real_probe(p))
    with pytest.raises(ProjectError, match="교체 기록"):
        importer.import_project_archive(arc, slug="r2-song", log=lambda *_: None)
    assert not song.root.exists()
    monkeypatch.setattr(importer._os, "probe_path", real_probe)
    # Normal recovery succeeds once journal is readable again.
    with pytest.raises(ProjectError, match="--replace-existing"):
        importer.import_project_archive(arc, slug="r2-song", log=lambda *_: None)
    assert [m["id"] for m in read_json(song.root / "marks.json")["marks"]] == ["m2"]
    assert not journal_path.exists()

    # C1 (2): ENOSPC updating journal to cleanup_pending leaves replacing+publish-id; locked backup blocks overwrite
    real_write_text = importer._write_text_atomic

    def fail_cleanup_journal(path, text):
        if Path(path) == journal_path and '"cleanup_pending"' in text:
            raise OSError(28, "No space left on device")
        return real_write_text(path, text)

    monkeypatch.setattr(importer, "_write_text_atomic", fail_cleanup_journal)
    rep: dict = {}
    importer.import_project_archive(arc, slug="r2-song", replace_existing=True, report=rep, log=lambda *_: None)
    monkeypatch.setattr(importer, "_write_text_atomic", real_write_text)
    assert "pending_backup" in rep and Path(rep["pending_backup"]).exists()
    assert json.loads(journal_path.read_text(encoding="utf-8"))["state"] == "replacing"
    pub_marker = song.root / ".archive-publish-id"
    assert pub_marker.is_file()
    journal_before = journal_path.read_text(encoding="utf-8")

    real_rm = importer._os.remove_tree
    monkeypatch.setattr(importer._os, "remove_tree", lambda p: (_ for _ in ()).throw(PermissionError("busy")) if ".archive-bak-" in str(p) else real_rm(p))
    with pytest.raises(ProjectError, match="정리되지 않아"):
        importer.import_project_archive(arc, slug="r2-song", replace_existing=True, log=lambda *_: None)
    assert journal_path.read_text(encoding="utf-8") == journal_before
    monkeypatch.setattr(importer._os, "remove_tree", real_rm)
    with pytest.raises(ProjectError, match="--replace-existing"):
        importer.import_project_archive(arc, slug="r2-song", log=lambda *_: None)
    assert not Path(rep["pending_backup"]).exists()
    assert not pub_marker.exists()
    assert not journal_path.exists()

    # C2: nested BeatDocument defects rejected before replacing valid Beat project
    beat_proj = _make_beat_project(tmp_path, monkeypatch, "R2 Valid Beat")
    valid_beat = read_json(beat_proj.root / "beat.json")
    for label, mutate in (
        ("no-vel", lambda d: d["sections"][0]["pattern"]["hits"]["hat"][0].pop("vel")),
        ("bad-chord", lambda d: d["sections"][0]["chords"].__setitem__(0, 123)),
        ("bad-note-pitch", lambda d: d.__setitem__("clips", [{"id": "c1", "track_id": "t1", "notes": [{"id": "n1", "pitch": 999, "step": 0, "len": 1}]}])),
    ):
        broken = json.loads(json.dumps(valid_beat))
        mutate(broken)
        bad_arc = tmp_path / f"bad-beat-{label}.aftertake"
        with zipfile.ZipFile(bad_arc, "w") as zf:
            zf.writestr(importer.ARCHIVE_MANIFEST, json.dumps({"schema_version": SCHEMA_VERSION, "format": importer.ARCHIVE_FORMAT, "kind": "beat", "title": "Bad", "slug": beat_proj.root.name}))
            zf.writestr("project.json", json.dumps({"schema_version": SCHEMA_VERSION, "kind": "beat", "title": "Bad", "slug": beat_proj.root.name}))
            zf.writestr("beat.json", json.dumps(broken))
        with pytest.raises(ProjectError, match="beat.json"):
            importer.import_project_archive(bad_arc, slug=beat_proj.root.name, replace_existing=True, log=lambda *_: None)
        assert read_json(beat_proj.root / "beat.json") == valid_beat

    # C3 + D3: retime_lyrics concurrent with export succeeds without holding .app-write.lock during ZipFile.write
    init_lyr = tmp_path / "r2-init.txt"
    init_lyr.write_text("하나 둘\n", encoding="utf-8")
    importer.attach_lyrics(Project(song.root), init_lyr, log=lambda *_: None)
    align1 = tmp_path / "align1.json"
    align1.write_text(json.dumps({"words": [{"word": "하나", "start_s": 0.1, "end_s": 0.4, "success": True}, {"word": "둘", "start_s": 0.5, "end_s": 0.8, "success": True}]}), encoding="utf-8")
    importer.retime_lyrics(Project(song.root), str(align1), log=lambda *_: None)
    align2 = tmp_path / "align2.json"
    align2.write_text(json.dumps({"words": [{"word": "하나", "start_s": 2.1, "end_s": 2.4, "success": True}, {"word": "둘", "start_s": 2.5, "end_s": 2.8, "success": True}]}), encoding="utf-8")
    real_zip_write = zipfile.ZipFile.write
    fired = {"done": False, "lock_free": False}

    def write_hook(self, filename, arcname=None, compress_type=None, compresslevel=None):
        if not fired["done"] and arcname == "audio.wav":
            fired["done"] = True
            # Retime concurrently (C3): export must detect mismatch and retry cleanly.
            importer.retime_lyrics(Project(song.root), str(align2), log=lambda *_: None)
        return real_zip_write(self, filename, arcname=arcname, compress_type=compress_type, compresslevel=compresslevel)

    monkeypatch.setattr(zipfile.ZipFile, "write", write_hook)
    c3_arc = tmp_path / "c3.aftertake"
    importer.export_project_archive(Project(song.root), c3_arc, log=lambda *_: None)
    monkeypatch.setattr(zipfile.ZipFile, "write", real_zip_write)
    assert fired["done"]
    c3_dst = importer.import_project_archive(c3_arc, slug="c3-restored", log=lambda *_: None)
    assert read_json(c3_dst / "lyrics.json")["lines"][0]["words"][0]["s"] == pytest.approx(2.1)
    assert json.loads((c3_dst / "suno-alignment.json").read_text(encoding="utf-8"))["words"][0]["start_s"] == pytest.approx(2.1)

    # C4: regular force re-import with sibling lyrics.json clears stale suno-alignment.json
    old_suno = tmp_path / "old-suno.json"
    old_suno.write_text(json.dumps({"words": [{"word": "원래", "start_s": 0.1, "end_s": 0.3, "success": True}]}), encoding="utf-8")
    importer.attach_lyrics(Project(song.root), old_suno, log=lambda *_: None)
    assert (song.root / "suno-alignment.json").is_file()
    demo_dir = tmp_path / "c4-demo"
    demo_dir.mkdir()
    _make_wav(demo_dir / "demo.wav", 4.0)
    write_json(demo_dir / "demo.lyrics.json", {"schema_version": SCHEMA_VERSION, "source": "custom", "lines": [{"text": "새말", "start": 0.7, "end": 1.2}]})
    importer.import_song(demo_dir / "demo.wav", slug="r2-song", force=True, log=lambda *_: None)
    assert not (song.root / "suno-alignment.json").exists()
    syls = checkup._syllables(Project(song.root), read_json(song.root / "lyrics.json")["lines"])
    assert all(w != "원래" for _, _, w in syls)

    # C5: Suno JSON with invalid start_s ("N/A") stores only valid canonical tokens and round-trips
    na_suno = tmp_path / "na-suno.json"
    na_suno.write_text(json.dumps({"words": [
        {"word": "정상", "start_s": 0.2, "end_s": 0.6, "success": True},
        {"word": "깨짐", "start_s": "N/A", "end_s": 1.0, "success": True},
    ]}), encoding="utf-8")
    importer.attach_lyrics(Project(song.root), na_suno, log=lambda *_: None)
    c5_arc = tmp_path / "c5.aftertake"
    importer.export_project_archive(Project(song.root), c5_arc, log=lambda *_: None)
    c5_dst = importer.import_project_archive(c5_arc, slug="c5-restored", log=lambda *_: None)
    c5_syls = checkup._syllables(Project(c5_dst), read_json(c5_dst / "lyrics.json")["lines"])
    assert c5_syls and all(w == "정상" for _, _, w in c5_syls)

    # C6: corrupt marks.json aborts export and preserves existing archive bytes
    safe_arc = tmp_path / "safe.aftertake"
    safe_arc.write_bytes(b"existing-good-archive")
    (song.root / "marks.json").write_text('{"schema_version": 1, "marks": [', encoding="utf-8")
    with pytest.raises(ProjectError, match="marks.json"):
        importer.export_project_archive(Project(song.root), safe_arc, log=lambda *_: None)
    assert safe_arc.read_bytes() == b"existing-good-archive"
    write_json(song.root / "marks.json", {"schema_version": SCHEMA_VERSION, "marks": []})

    # D1: song.md + SRT + UTF-16 LRC imports SRT; title-only LRC + SRT keeps title and imports SRT
    d1a = tmp_path / "d1-utf16"
    d1a.mkdir()
    _make_wav(d1a / "audio.wav", 4.0)
    (d1a / "song.md").write_text("---\ntitle: D1제목\n---\n## Lyrics\n[Verse 1]\n한 줄\n", encoding="utf-8")
    (d1a / "lyrics.srt").write_text("1\n00:00:00,500 --> 00:00:02,000\n한 줄\n", encoding="utf-8")
    (d1a / "lyrics.lrc").write_bytes("[00:00.50]깨진LRC\n".encode("utf-16"))
    p_d1a = importer.import_song(d1a, log=lambda *_: None)
    assert read_json(p_d1a / "lyrics.json")["source"] == "srt"
    assert read_json(p_d1a / "lyrics.json")["lines"][0]["section"] == "1절"

    d1b = tmp_path / "d1-ti-only"
    d1b.mkdir()
    _make_wav(d1b / "audio.wav", 4.0)
    (d1b / "lyrics.lrc").write_text("[ti:제목만]\n", encoding="utf-8")
    (d1b / "lyrics.srt").write_text("1\n00:00:00,500 --> 00:00:02,000\n진짜 가사\n", encoding="utf-8")
    p_d1b = importer.import_song(d1b, log=lambda *_: None)
    assert read_json(p_d1b / "project.json")["title"] == "제목만"
    assert read_json(p_d1b / "lyrics.json")["source"] == "srt"
    assert read_json(p_d1b / "lyrics.json")["lines"][0]["text"] == "진짜 가사"

    # D2: broken front matter in .md raises LyricsError instead of turning metadata into lyrics
    broken_md = tmp_path / "broken.md"
    broken_md.write_text("---\ntitle: Demo\nStudio draft\n", encoding="utf-8")
    prev_lyrics = read_json(song.root / "lyrics.json")
    with pytest.raises(ProjectError, match="앞머리"):
        importer.attach_lyrics(Project(song.root), broken_md, log=lambda *_: None)
    assert read_json(song.root / "lyrics.json") == prev_lyrics


def test_export_does_not_hold_app_write_lock_during_zip_write(tmp_path, monkeypatch):
    """Cross-platform lock probe (E1/D3): .app-write.lock is free while streaming audio into the ZIP."""
    song = _make_song_project(tmp_path, monkeypatch, slug="lock-free-song", seconds=2.0)
    real_zip_write = zipfile.ZipFile.write
    observed = {"checked": False, "free": False}

    def probe_lock_nonblocking(path: Path) -> bool:
        import os

        with path.open("a+b") as lf:
            fd = lf.fileno()
            if _os._msvcrt is not None:
                os.lseek(fd, 0, os.SEEK_SET)
                try:
                    _os._msvcrt.locking(fd, _os._msvcrt.LK_NBLCK, 1)
                except OSError:
                    return False
                os.lseek(fd, 0, os.SEEK_SET)
                _os._msvcrt.locking(fd, _os._msvcrt.LK_UNLCK, 1)
                return True
            try:
                _os._fcntl.flock(fd, _os._fcntl.LOCK_EX | _os._fcntl.LOCK_NB)
            except BlockingIOError:
                return False
            _os._fcntl.flock(fd, _os._fcntl.LOCK_UN)
            return True

    def write_hook(self, filename, arcname=None, compress_type=None, compresslevel=None):
        if not observed["checked"] and arcname == "audio.wav":
            observed["checked"] = True
            observed["free"] = probe_lock_nonblocking(song.root / ".app-write.lock")
        return real_zip_write(self, filename, arcname=arcname, compress_type=compress_type, compresslevel=compresslevel)

    monkeypatch.setattr(zipfile.ZipFile, "write", write_hook)
    out = tmp_path / "lock-free.aftertake"
    importer.export_project_archive(Project(song.root), out, log=lambda *_: None)
    assert observed["checked"] and observed["free"]


def test_r3_regressions_beat_types_raw_json_backup_probe_and_locks(tmp_path, monkeypatch):
    import threading
    from aftertake_engine import checkup

    # E2: nested BeatDocument type/null defects rejected before replacing valid Beat project
    beat_proj = _make_beat_project(tmp_path, monkeypatch, "R3 Valid Beat")
    valid_beat = read_json(beat_proj.root / "beat.json")
    for label, mutate in (
        ("inst-gain-str", lambda d: d.__setitem__("instruments", [{"id": "i1", "gain_db": "0"}])),
        ("keys-muted-str", lambda d: d["keys"].__setitem__("muted", "false")),
        ("track-gain-null", lambda d: d["tracks"][0].__setitem__("gain_db", None)),
        ("note-vel-null", lambda d: d.__setitem__("clips", [{"id": "c1", "track_id": "i1", "notes": [{"id": "n1", "pitch": 60, "step": 0, "len": 1, "vel": None}]}])),
    ):
        broken = json.loads(json.dumps(valid_beat))
        mutate(broken)
        bad_arc = tmp_path / f"e2-{label}.aftertake"
        with zipfile.ZipFile(bad_arc, "w") as zf:
            zf.writestr(importer.ARCHIVE_MANIFEST, json.dumps({"schema_version": SCHEMA_VERSION, "format": importer.ARCHIVE_FORMAT, "kind": "beat", "title": "Bad", "slug": beat_proj.root.name}))
            zf.writestr("project.json", json.dumps({"schema_version": SCHEMA_VERSION, "kind": "beat", "title": "Bad", "slug": beat_proj.root.name}))
            zf.writestr("beat.json", json.dumps(broken))
        with pytest.raises(ProjectError, match="beat.json"):
            importer.import_project_archive(bad_arc, slug=beat_proj.root.name, replace_existing=True, log=lambda *_: None)
        assert read_json(beat_proj.root / "beat.json") == valid_beat

    # E3: preserve raw compact JSON bytes without indent=2 bloat; reject truly oversized JSON
    song = _make_song_project(tmp_path, monkeypatch, slug="r3-song", seconds=2.0)
    compact_payload = json.dumps({"schema_version": SCHEMA_VERSION, "marks": [{"id": f"m{i}", "start": 0.0, "end": 0.1} for i in range(18)]}, separators=(",", ":")).encode("utf-8")
    pretty_len = len((json.dumps(json.loads(compact_payload), indent=2) + "\n").encode("utf-8"))
    assert len(compact_payload) < pretty_len
    (song.root / "marks.json").write_bytes(compact_payload)
    orig_max_json = importer.MAX_ARCHIVE_JSON_BYTES
    limit = len(compact_payload) + 32
    assert pretty_len > limit
    monkeypatch.setattr(importer, "MAX_ARCHIVE_JSON_BYTES", limit)
    try:
        e3_arc = tmp_path / "e3-compact.aftertake"
        importer.export_project_archive(Project(song.root), e3_arc, log=lambda *_: None)
        e3_dst = importer.import_project_archive(e3_arc, slug="e3-restored", log=lambda *_: None)
        assert (e3_dst / "marks.json").read_bytes() == compact_payload

        e3_arc.write_bytes(b"keep-e3")
        oversized = json.dumps({"schema_version": SCHEMA_VERSION, "marks": [{"id": f"m{i}", "start": 0.0, "end": 0.1} for i in range(40)]}, separators=(",", ":")).encode("utf-8")
        (song.root / "marks.json").write_bytes(oversized)
        with pytest.raises(ProjectError, match="너무 커요"):
            importer.export_project_archive(Project(song.root), e3_arc, log=lambda *_: None)
        assert e3_arc.read_bytes() == b"keep-e3"
    finally:
        monkeypatch.setattr(importer, "MAX_ARCHIVE_JSON_BYTES", orig_max_json)
    write_json(song.root / "marks.json", {"schema_version": SCHEMA_VERSION, "marks": []})

    # E4: backup probe error preserves cleanup_pending journal and publish marker; retry cleans up idempotently
    arc = tmp_path / "r3-song.aftertake"
    importer.export_project_archive(Project(song.root), arc, log=lambda *_: None)
    real_rm = importer._os.remove_tree
    monkeypatch.setattr(importer._os, "remove_tree", lambda p: (_ for _ in ()).throw(PermissionError("busy")) if ".archive-bak-" in str(p) else real_rm(p))
    rep: dict = {}
    importer.import_project_archive(arc, slug="r3-song", replace_existing=True, report=rep, log=lambda *_: None)
    bak_path = Path(rep["pending_backup"])
    journal_path = song.root.parent / ".archive-replace-r3-song.json"
    pub_marker = song.root / ".archive-publish-id"
    monkeypatch.setattr(importer._os, "remove_tree", real_rm)
    real_probe = importer._os.probe_path
    monkeypatch.setattr(importer._os, "probe_path", lambda p: "error" if Path(p) == bak_path else real_probe(p))
    with pytest.raises(ProjectError, match="완전히 끝나지 않았어요"):
        importer.import_project_archive(arc, slug="r3-song", log=lambda *_: None)
    assert journal_path.is_file() and pub_marker.is_file() and bak_path.is_dir()
    monkeypatch.setattr(importer._os, "probe_path", real_probe)
    with pytest.raises(ProjectError, match="--replace-existing"):
        importer.import_project_archive(arc, slug="r3-song", log=lambda *_: None)
    assert not bak_path.exists() and not pub_marker.exists() and not journal_path.exists()
    # Second retry is cleanly idempotent.
    with pytest.raises(ProjectError, match="--replace-existing"):
        importer.import_project_archive(arc, slug="r3-song", log=lambda *_: None)

    # E5: concurrent attach_lyrics and import_song(force=True) serialize via .import.lock (success + rollback)
    for simulate_fail in (False, True):
        pair_dir = tmp_path / f"e5-{'fail' if simulate_fail else 'ok'}"
        pair_dir.mkdir()
        _make_wav(pair_dir / "e5.wav", 4.0)
        write_json(pair_dir / "e5.lyrics.json", {"schema_version": SCHEMA_VERSION, "source": "custom", "lines": [{"text": "형제", "start": 0.2, "end": 0.8}]})
        suno_f = tmp_path / f"e5-suno-{simulate_fail}.json"
        suno_f.write_text(json.dumps({"words": [{"word": "첨부", "start_s": 0.4, "end_s": 0.9, "success": True}]}), encoding="utf-8")
        attach_started = threading.Event()
        attach_done = threading.Event()
        attach_errors: list[BaseException] = []
        orig_write = importer.write_json

        def run_attach():
            attach_started.set()
            try:
                importer.attach_lyrics(Project(song.root), suno_f, log=lambda *_: None)
            except BaseException as exc:  # pragma: no cover - asserted empty
                attach_errors.append(exc)
            finally:
                attach_done.set()

        hook_state = {"spawned": False, "failed": False}

        def coordinated_write(path, data):
            res = orig_write(path, data)
            if Path(path) == song.root / "lyrics.json" and not hook_state["spawned"]:
                hook_state["spawned"] = True
                t = threading.Thread(target=run_attach)
                t.start()
                attach_started.wait(timeout=2.0)
                # attach_lyrics must block on .import.lock until import_song finishes/rolls back.
                assert not attach_done.wait(timeout=0.2)
            elif Path(path) == song.root / "project.json" and simulate_fail and not hook_state["failed"]:
                hook_state["failed"] = True
                raise OSError("simulated project.json failure")
            return res

        monkeypatch.setattr(importer, "write_json", coordinated_write)
        if simulate_fail:
            with pytest.raises(OSError, match="simulated project.json failure"):
                importer.import_song(pair_dir / "e5.wav", slug="r3-song", force=True, log=lambda *_: None)
        else:
            importer.import_song(pair_dir / "e5.wav", slug="r3-song", force=True, log=lambda *_: None)
        monkeypatch.setattr(importer, "write_json", orig_write)
        # Wait for the blocked attach thread if it started during the write hook.
        if attach_started.is_set():
            assert attach_done.wait(timeout=5.0)
        assert not attach_errors
        lyr_now = read_json(song.root / "lyrics.json")
        suno_exists = (song.root / "suno-alignment.json").exists()
        assert (lyr_now["source"] == "suno") == suno_exists

    # F1: suno-alignment.json probe error during re-import rolls back lyrics.json instead of leaving stale alignment
    old_suno_f1 = tmp_path / "f1-suno.json"
    old_suno_f1.write_text(json.dumps({"words": [{"word": "옛정렬", "start_s": 0.2, "end_s": 0.5, "success": True}]}), encoding="utf-8")
    importer.attach_lyrics(Project(song.root), old_suno_f1, log=lambda *_: None)
    prior_lyr = read_json(song.root / "lyrics.json")
    f1_dir = tmp_path / "f1-dir"
    f1_dir.mkdir()
    _make_wav(f1_dir / "f1.wav", 4.0)
    write_json(f1_dir / "f1.lyrics.json", {"schema_version": SCHEMA_VERSION, "source": "custom", "lines": [{"text": "새말", "start": 0.7, "end": 1.2}]})
    suno_p = song.root / "suno-alignment.json"
    real_probe_f1 = importer._os.probe_path
    monkeypatch.setattr(importer._os, "probe_path", lambda p: "error" if Path(p) == suno_p else real_probe_f1(p))
    with pytest.raises(ProjectError, match="suno-alignment.json"):
        importer.import_song(f1_dir / "f1.wav", slug="r3-song", force=True, log=lambda *_: None)
    monkeypatch.setattr(importer._os, "probe_path", real_probe_f1)
    assert read_json(song.root / "lyrics.json") == prior_lyr
    assert any(w == "옛정렬" for _, _, w in checkup._syllables(Project(song.root), read_json(song.root / "lyrics.json")["lines"]))

    # F2: plain Markdown with horizontal rule '---' parses as lyrics (excluding '---')
    hr_md = tmp_path / "hr.md"
    hr_md.write_text("# Verse\n첫 줄\n\n---\n\n# Chorus\n둘째 줄\n", encoding="utf-8")
    hr_doc = L.parse_lyrics_file(hr_md, 4.0)
    assert [ln["text"] for ln in hr_doc["lines"]] == ["첫 줄", "둘째 줄"]


def test_r4_regressions_beat_swift_fields_bom_attach_duration_project_limit_and_md_hr(tmp_path, monkeypatch):
    import threading

    # G1: Swift-required BeatDocument fields and optional typed sections rejected on export & replace
    beat_proj = _make_beat_project(tmp_path, monkeypatch, "R4 Valid Beat")
    fixture_path = Path(__file__).resolve().parents[2] / "contract" / "fixtures" / "beat.json"
    valid_beat = json.loads(fixture_path.read_text(encoding="utf-8"))
    round_arc = tmp_path / "r4-valid-beat.aftertake"
    importer.export_project_archive(Project(beat_proj.root), round_arc, log=lambda *_: None)
    round_dst = importer.import_project_archive(round_arc, slug="r4-valid-restored", log=lambda *_: None)
    assert read_json(round_dst / "beat.json") == valid_beat

    g1_cases = (
        ("track-missing-gain", lambda d: d["tracks"][0].pop("gain_db")),
        ("track-missing-pan", lambda d: d["tracks"][0].pop("pan")),
        ("section-missing-mute", lambda d: d["sections"][0].pop("mute")),
        ("mixer-null-strip", lambda d: d["mixer"].__setitem__("kick", None)),
        ("mixer-mute-str", lambda d: d["mixer"].__setitem__("kick", {"mute": "false"})),
        ("delay-enabled-str", lambda d: d.__setitem__("delay", {"enabled": "yes"})),
        ("master-gain-str", lambda d: d.__setitem__("master", {"gain_db": "0"})),
        ("automation-step-str", lambda d: d.__setitem__("automation", [{"id": "a", "target": "master", "param": "pan", "points": [{"id": "p", "step": "0", "value": 0}]}])),
        ("audio-track-gain-str", lambda d: d.__setitem__("audio_tracks", [{"gain_db": "0"}])),
        ("audio-clip-take-dur-str", lambda d: d.__setitem__("audio_clips", [{"takes": [{"duration_s": "5"}]}])),
    )
    valid_beat_bytes = (beat_proj.root / "beat.json").read_bytes()
    for label, mutate in g1_cases:
        broken = json.loads(json.dumps(valid_beat))
        mutate(broken)
        bad_beat_proj = _make_beat_project(tmp_path, monkeypatch, f"Bad {label}")
        write_json(bad_beat_proj.root / "beat.json", broken)
        bad_out = tmp_path / f"g1-export-{label}.aftertake"
        bad_out.write_bytes(b"keep-g1")
        with pytest.raises(ProjectError, match="beat.json"):
            importer.export_project_archive(Project(bad_beat_proj.root), bad_out, log=lambda *_: None)
        assert bad_out.read_bytes() == b"keep-g1"

        bad_arc = tmp_path / f"g1-{label}.aftertake"
        with zipfile.ZipFile(bad_arc, "w") as zf:
            zf.writestr(importer.ARCHIVE_MANIFEST, json.dumps({"schema_version": SCHEMA_VERSION, "format": importer.ARCHIVE_FORMAT, "kind": "beat", "title": "Bad", "slug": beat_proj.root.name}))
            zf.writestr("project.json", json.dumps({"schema_version": SCHEMA_VERSION, "kind": "beat", "title": "Bad", "slug": beat_proj.root.name}))
            zf.writestr("beat.json", json.dumps(broken))
        with pytest.raises(ProjectError, match="beat.json"):
            importer.import_project_archive(bad_arc, slug=beat_proj.root.name, replace_existing=True, log=lambda *_: None)
        assert (beat_proj.root / "beat.json").read_bytes() == valid_beat_bytes

    # G2: single UTF-8 BOM stripped on both export & import; double BOM rejected; compact JSON preserved
    bom = b"\xef\xbb\xbf"
    bom_beat_proj = _make_beat_project(tmp_path, monkeypatch, "R4 BOM Beat")
    compact_beat_raw = json.dumps(valid_beat, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    (bom_beat_proj.root / "beat.json").write_bytes(bom + compact_beat_raw)
    bom_beat_arc = tmp_path / "g2-bom-beat.aftertake"
    importer.export_project_archive(Project(bom_beat_proj.root), bom_beat_arc, log=lambda *_: None)
    with zipfile.ZipFile(bom_beat_arc, "r") as zf:
        archived_beat = zf.read("beat.json")
    assert archived_beat == compact_beat_raw and archived_beat.startswith(b"{")
    bom_beat_dst = importer.import_project_archive(bom_beat_arc, slug="g2-beat-restored", log=lambda *_: None)
    restored_beat = (bom_beat_dst / "beat.json").read_bytes()
    assert restored_beat == compact_beat_raw and restored_beat.startswith(b"{")
    assert read_json(bom_beat_dst / "beat.json") == valid_beat

    # G2 song: BOM on project.json, marks.json, and suno-alignment.json
    bom_song = _make_song_project(tmp_path, monkeypatch, slug="r4-bom-song", seconds=4.0)
    raw_proj_bytes = (bom_song.root / "project.json").read_bytes()
    raw_marks_bytes = json.dumps({"schema_version": SCHEMA_VERSION, "marks": [{"id": "m1", "start": 0.5, "end": 1.0}]}).encode("utf-8")
    raw_suno_bytes = json.dumps({"words": [{"word": "bom", "start_s": 0.1, "end_s": 0.4, "success": True}]}).encode("utf-8")
    (bom_song.root / "project.json").write_bytes(bom + raw_proj_bytes)
    (bom_song.root / "marks.json").write_bytes(bom + raw_marks_bytes)
    (bom_song.root / "suno-alignment.json").write_bytes(bom + raw_suno_bytes)
    bom_song_arc = tmp_path / "g2-bom-song.aftertake"
    importer.export_project_archive(Project(bom_song.root), bom_song_arc, log=lambda *_: None)
    with zipfile.ZipFile(bom_song_arc, "r") as zf:
        assert not zf.read("project.json").startswith(bom)
        assert not zf.read("marks.json").startswith(bom)
        assert not zf.read("suno-alignment.json").startswith(bom)
    bom_song_dst = importer.import_project_archive(bom_song_arc, slug="g2-song-restored", log=lambda *_: None)
    assert (bom_song_dst / "marks.json").read_bytes() == raw_marks_bytes
    assert (bom_song_dst / "suno-alignment.json").read_bytes() == raw_suno_bytes
    assert len(Project(bom_song_dst).marks) == 1
    assert read_json(bom_song_dst / "suno-alignment.json")["words"][0]["word"] == "bom"

    # G2 external ZIP with single BOM on beat.json & marks.json
    ext_bom_arc = tmp_path / "g2-ext-bom-beat.aftertake"
    with zipfile.ZipFile(ext_bom_arc, "w") as zf:
        zf.writestr(importer.ARCHIVE_MANIFEST, bom + json.dumps({"schema_version": SCHEMA_VERSION, "format": importer.ARCHIVE_FORMAT, "kind": "beat", "title": "Ext BOM", "slug": "g2-ext-beat"}).encode("utf-8"))
        zf.writestr("project.json", bom + json.dumps({"schema_version": SCHEMA_VERSION, "kind": "beat", "title": "Ext BOM", "slug": "g2-ext-beat"}).encode("utf-8"))
        zf.writestr("beat.json", bom + compact_beat_raw)
        zf.writestr("marks.json", bom + raw_marks_bytes)
    ext_bom_dst = importer.import_project_archive(ext_bom_arc, slug="g2-ext-beat", log=lambda *_: None)
    assert (ext_bom_dst / "beat.json").read_bytes().startswith(b"{")
    assert (ext_bom_dst / "marks.json").read_bytes().startswith(b"{")
    assert read_json(ext_bom_dst / "beat.json") == valid_beat
    assert len(Project(ext_bom_dst).marks) == 1

    # G2 double BOM rejected on both export and import without touching existing files
    (bom_beat_proj.root / "beat.json").write_bytes(bom + bom + compact_beat_raw)
    bom_beat_arc.write_bytes(b"keep-g2-export")
    with pytest.raises(ProjectError, match="beat.json"):
        importer.export_project_archive(Project(bom_beat_proj.root), bom_beat_arc, log=lambda *_: None)
    assert bom_beat_arc.read_bytes() == b"keep-g2-export"
    double_bom_arc = tmp_path / "g2-double-bom.aftertake"
    with zipfile.ZipFile(double_bom_arc, "w") as zf:
        zf.writestr(importer.ARCHIVE_MANIFEST, json.dumps({"schema_version": SCHEMA_VERSION, "format": importer.ARCHIVE_FORMAT, "kind": "beat", "title": "DB", "slug": beat_proj.root.name}))
        zf.writestr("project.json", json.dumps({"schema_version": SCHEMA_VERSION, "kind": "beat", "title": "DB", "slug": beat_proj.root.name}))
        zf.writestr("beat.json", bom + bom + compact_beat_raw)
    with pytest.raises(ProjectError, match="beat.json"):
        importer.import_project_archive(double_bom_arc, slug=beat_proj.root.name, replace_existing=True, log=lambda *_: None)
    assert (beat_proj.root / "beat.json").read_bytes() == valid_beat_bytes

    # H1: concurrent attach_lyrics waits for .import.lock and computes times from updated 10s duration
    h1_song = _make_song_project(tmp_path, monkeypatch, slug="r4-song", seconds=4.0)
    h1_txt = tmp_path / "h1.txt"
    h1_txt.write_text("첫 줄 가사\n둘째 줄 가사\n", encoding="utf-8")
    h1_dir = tmp_path / "h1-reimport"
    h1_dir.mkdir()
    _make_wav(h1_dir / "ten.wav", 10.0)
    write_json(h1_dir / "ten.lyrics.json", {"schema_version": SCHEMA_VERSION, "source": "custom", "lines": [{"text": "새 가사", "start": 0.5, "end": 1.5}]})
    orig_write = importer.write_json
    attach_started = threading.Event()
    attach_done = threading.Event()
    attach_errors: list[BaseException] = []
    spawned = {"done": False}

    def run_h1_attach():
        attach_started.set()
        try:
            importer.attach_lyrics(Project(h1_song.root), h1_txt, log=lambda *_: None)
        except BaseException as exc:  # pragma: no cover - surfaced by assert below
            attach_errors.append(exc)
        finally:
            attach_done.set()

    def h1_write_hook(path, data):
        res = orig_write(path, data)
        if Path(path) == h1_song.root / "lyrics.json" and not spawned["done"]:
            spawned["done"] = True
            threading.Thread(target=run_h1_attach).start()
            attach_started.wait(timeout=2.0)
            assert not attach_done.wait(timeout=0.2)
        return res

    monkeypatch.setattr(importer, "write_json", h1_write_hook)
    importer.import_song(h1_dir / "ten.wav", slug="r4-song", force=True, log=lambda *_: None)
    monkeypatch.setattr(importer, "write_json", orig_write)
    assert attach_started.is_set() and attach_done.wait(timeout=5.0)
    assert not attach_errors
    assert Project(h1_song.root).meta["duration"] == pytest.approx(10.0, abs=0.2)
    h1_lyr = read_json(h1_song.root / "lyrics.json")
    assert h1_lyr["lines"][-1]["end"] == pytest.approx(10.0, abs=0.2)

    # H2: compact project.json under 4 MiB stays bounded on slug update & re-exports cleanly
    h2_song = _make_song_project(tmp_path, monkeypatch, slug="h2-song", seconds=2.0)
    h2_meta = read_json(h2_song.root / "project.json")
    h2_meta["ext"] = [{"a": 1, "b": 2}] * 120_000
    h2_compact = (json.dumps(h2_meta, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8")
    assert len(h2_compact) < importer.ARCHIVE_CORE_JSON_LIMIT
    h2_after_slug = json.loads(json.dumps(h2_meta))
    h2_after_slug["slug"] = "h2-restored-longer-slug"
    if isinstance(h2_after_slug.get("source"), dict) and "song_dir" in h2_after_slug["source"]:
        h2_after_slug["source"]["song_dir"] = "aftertake-archive"
    h2_compact_after = (json.dumps(h2_after_slug, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8")
    h2_pretty_after = (json.dumps(h2_after_slug, ensure_ascii=False, indent=2) + "\n").encode("utf-8")
    assert len(h2_compact_after) <= importer.ARCHIVE_CORE_JSON_LIMIT < len(h2_pretty_after)
    (h2_song.root / "project.json").write_bytes(h2_compact)
    h2_arc = tmp_path / "h2-compact.aftertake"
    importer.export_project_archive(Project(h2_song.root), h2_arc, log=lambda *_: None)
    h2_dst = importer.import_project_archive(h2_arc, slug="h2-restored-longer-slug", log=lambda *_: None)
    assert (h2_dst / "project.json").stat().st_size == len(h2_compact_after) <= importer.ARCHIVE_CORE_JSON_LIMIT
    assert read_json(h2_dst / "project.json")["ext"] == h2_meta["ext"]
    h2_reexport = tmp_path / "h2-reexport.aftertake"
    importer.export_project_archive(Project(h2_dst), h2_reexport, log=lambda *_: None)
    assert h2_reexport.is_file()

    # H2 boundary failure: compact serialization exceeding ARCHIVE_CORE_JSON_LIMIT keeps existing target intact
    tight_slug = "h2-target-with-much-longer-slug"
    h2_target = _make_song_project(tmp_path, monkeypatch, slug=tight_slug, seconds=2.0)
    h2_target_proj_bytes = (h2_target.root / "project.json").read_bytes()
    small_meta = read_json(h2_target.root / "project.json")
    small_meta["slug"] = "h2"
    small_meta["ext"] = [{"a": 1}] * 20
    small_compact = (json.dumps(small_meta, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8")
    orig_core_limit = importer.ARCHIVE_CORE_JSON_LIMIT
    small_arc = tmp_path / "h2-small.aftertake"
    with zipfile.ZipFile(small_arc, "w") as zf:
        zf.writestr(importer.ARCHIVE_MANIFEST, json.dumps({"schema_version": SCHEMA_VERSION, "format": importer.ARCHIVE_FORMAT, "kind": "song", "title": "H2", "slug": "h2"}))
        zf.writestr("project.json", small_compact)
        zf.writestr(small_meta["audio"], (h2_target.root / small_meta["audio"]).read_bytes())
    # Set limit just above the input size, then slug rewrite pushes size past the limit.
    small_with_slug = dict(small_meta, slug=tight_slug)
    slug_compact_len = len((json.dumps(small_with_slug, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8"))
    assert len(small_compact) < slug_compact_len
    monkeypatch.setattr(importer, "ARCHIVE_CORE_JSON_LIMIT", len(small_compact) + 1)
    try:
        with pytest.raises(ProjectError, match="너무 커요"):
            importer.import_project_archive(small_arc, slug=tight_slug, replace_existing=True, log=lambda *_: None)
        assert (h2_target.root / "project.json").read_bytes() == h2_target_proj_bytes
    finally:
        monkeypatch.setattr(importer, "ARCHIVE_CORE_JSON_LIMIT", orig_core_limit)

    # H3: horizontal rules filtered in both Korean and English lyrics sections; broken front matter still rejected
    ko_hr = tmp_path / "h3-ko.md"
    ko_hr.write_text("## 가사\n첫 줄\n---\n두 번째\n", encoding="utf-8")
    assert [ln["text"] for ln in L.parse_lyrics_file(ko_hr, 4.0)["lines"]] == ["첫 줄", "두 번째"]
    en_hr = tmp_path / "h3-en.md"
    en_hr.write_text("## Lyrics\nLine 1\n---\nLine 2\n***\nLine 3\n___\nLine 4\n", encoding="utf-8")
    assert [ln["text"] for ln in L.parse_lyrics_file(en_hr, 4.0)["lines"]] == ["Line 1", "Line 2", "Line 3", "Line 4"]
    bad_fm = tmp_path / "h3-bad-fm.md"
    bad_fm.write_text("---\ntitle: Broken\n", encoding="utf-8")
    with pytest.raises(L.LyricsError):
        L.parse_lyrics_file(bad_fm, 4.0)


def test_r5_regressions_pending_midi_recovery_and_null_project_meta(tmp_path, monkeypatch, capsys):
    # I1: valid pending_midi_recordings round-trips identically
    beat_proj = _make_beat_project(tmp_path, monkeypatch, "R5 Valid Beat")
    fixture_path = Path(__file__).resolve().parents[2] / "contract" / "fixtures" / "beat.json"
    valid_beat = json.loads(fixture_path.read_text(encoding="utf-8"))
    valid_beat_bytes = (beat_proj.root / "beat.json").read_bytes()
    pending_ok = [
        {"mode": "overdub", "clip": valid_beat["clips"][0]},
        {"mode": "replace", "clip": {"track_id": "keys", "notes": [{"pitch": 60, "step": 0, "len": 1}]}},
    ]
    ok_proj = _make_beat_project(tmp_path, monkeypatch, "R5 Pending OK")
    ok_doc = json.loads(json.dumps(valid_beat))
    ok_doc["pending_midi_recordings"] = pending_ok
    write_json(ok_proj.root / "beat.json", ok_doc)
    ok_arc = tmp_path / "r5-pending-ok.aftertake"
    importer.export_project_archive(Project(ok_proj.root), ok_arc, log=lambda *_: None)
    ok_dst = importer.import_project_archive(ok_arc, slug="r5-pending-ok-restored", log=lambda *_: None)
    assert read_json(ok_dst / "beat.json")["pending_midi_recordings"] == pending_ok

    # I1: invalid pending_midi_recordings variants rejected on both export and replace_existing=True import
    i1_cases = (
        ("missing-mode", [{"clip": valid_beat["clips"][0]}]),
        ("invalid-mode", [{"mode": "append", "clip": valid_beat["clips"][0]}]),
        ("missing-track-id", [{"mode": "replace", "clip": {"id": "c1", "notes": [{"pitch": 60, "step": 0, "len": 1}]}}]),
        ("empty-notes", [{"mode": "replace", "clip": {"id": "c1", "track_id": "keys", "notes": []}}]),
        ("start-bar-overflow", [{"mode": "replace", "clip": {"id": "c1", "track_id": "keys", "start_bar": 2305, "notes": [{"pitch": 60, "step": 0, "len": 1}]}}]),
        ("bars-overflow", [{"mode": "replace", "clip": {"id": "c1", "track_id": "keys", "bars": 65, "notes": [{"pitch": 60, "step": 0, "len": 1}]}}]),
        ("all-notes-past-loop", [{"mode": "replace", "clip": {"id": "c1", "track_id": "keys", "bars": 1, "notes": [{"pitch": 60, "step": 16, "len": 1}]}}]),
        ("non-list-pending", "bad"),
    )
    for label, pending_val in i1_cases:
        broken = json.loads(json.dumps(valid_beat))
        broken["pending_midi_recordings"] = pending_val
        bad_proj = _make_beat_project(tmp_path, monkeypatch, f"R5 Bad {label}")
        write_json(bad_proj.root / "beat.json", broken)
        bad_out = tmp_path / f"i1-export-{label}.aftertake"
        bad_out.write_bytes(b"keep-i1")
        with pytest.raises(ProjectError, match="beat.json"):
            importer.export_project_archive(Project(bad_proj.root), bad_out, log=lambda *_: None)
        assert bad_out.read_bytes() == b"keep-i1"

        bad_arc = tmp_path / f"i1-{label}.aftertake"
        with zipfile.ZipFile(bad_arc, "w") as zf:
            zf.writestr(importer.ARCHIVE_MANIFEST, json.dumps({"schema_version": SCHEMA_VERSION, "format": importer.ARCHIVE_FORMAT, "kind": "beat", "title": "Bad", "slug": beat_proj.root.name}))
            zf.writestr("project.json", json.dumps({"schema_version": SCHEMA_VERSION, "kind": "beat", "title": "Bad", "slug": beat_proj.root.name}))
            zf.writestr("beat.json", json.dumps(broken))
        with pytest.raises(ProjectError, match="beat.json"):
            importer.import_project_archive(bad_arc, slug=beat_proj.root.name, replace_existing=True, log=lambda *_: None)
        assert (beat_proj.root / "beat.json").read_bytes() == valid_beat_bytes

    # J1: null project.json raises ProjectError (and CLI returns 1) instead of AttributeError
    song = _make_song_project(tmp_path, monkeypatch, slug="r5-null-meta", seconds=2.0)
    existing_lyr = json.dumps({"schema_version": SCHEMA_VERSION, "source": "custom", "lines": [{"text": "유지", "start": 0.0, "end": 1.0}]}).encode("utf-8")
    (song.root / "lyrics.json").write_bytes(existing_lyr)
    (song.root / "project.json").write_text("null\n", encoding="utf-8")
    txt = tmp_path / "j1.txt"
    txt.write_text("새 가사\n", encoding="utf-8")
    with pytest.raises(ProjectError, match="project.json"):
        importer.attach_lyrics(Project(song.root), txt, log=lambda *_: None)
    assert (song.root / "lyrics.json").read_bytes() == existing_lyr
    capsys.readouterr()
    rc = cli.main(["attach-lyrics", str(song.root), str(txt)])
    captured = capsys.readouterr()
    assert rc == 1 and "project.json" in captured.err
    assert (song.root / "lyrics.json").read_bytes() == existing_lyr


def test_messages_table_covers_lyrics_and_importer_tr_calls():
    engine_dir = Path(importer.__file__).parent
    msg_tree = ast.parse((engine_dir / "messages.py").read_text(encoding="utf-8"))
    seen_keys: set[str] = set()
    dupes: list[str] = []
    for node in msg_tree.body:
        if isinstance(node, ast.AnnAssign) and isinstance(node.target, ast.Name) and node.target.id == "TABLE":
            assert isinstance(node.value, ast.Dict)
            for k in node.value.keys:
                assert isinstance(k, ast.Constant) and isinstance(k.value, str)
                if k.value in seen_keys:
                    dupes.append(k.value)
                seen_keys.add(k.value)
    assert not dupes, f"duplicate keys in messages.TABLE: {dupes}"

    for filename in ("lyrics.py", "importer.py"):
        tree = ast.parse((engine_dir / filename).read_text(encoding="utf-8"))
        for node in ast.walk(tree):
            if (
                isinstance(node, ast.Call)
                and isinstance(node.func, ast.Name)
                and node.func.id == "tr"
                and node.args
                and isinstance(node.args[0], ast.Constant)
                and isinstance(node.args[0].value, str)
            ):
                key = node.args[0].value
                assert key in messages.TABLE, f"missing tr() key in messages.TABLE ({filename}): {key!r}"
                entry = messages.TABLE[key]
                expected_fields = _placeholder_names(key)
                for lang in messages.LANGS:
                    translated = entry.get(lang, "")
                    assert isinstance(translated, str) and translated.strip(), f"empty {lang} for {key!r}"
                    assert _placeholder_names(translated) == expected_fields, (
                        f"placeholder mismatch for {lang} on {key!r}: {translated!r}"
                    )
