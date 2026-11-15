"""Importing a song folder (song.md + audio) without any outside package."""
import json

import numpy as np
import pytest

from songstudio_engine.importer import import_song
from songstudio_engine.project import ProjectError, encode, read_json
from songstudio_engine.songfile import SongFormatError, parse_song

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
    monkeypatch.setenv("SONGSTUDIO_PROJECTS", str(tmp_path / "projects"))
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
    monkeypatch.setenv("SONGSTUDIO_PROJECTS", str(tmp_path / "projects"))
    with pytest.raises(ProjectError):
        import_song(tmp_path, log=lambda *_: None)
