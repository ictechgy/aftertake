"""Read song.md, the text file that sits next to the audio in a song folder.

Only what SongStudio needs is read: the title, whether the song is instrumental, and the lyrics. Other
front-matter keys are ignored, so a richer song.md (style, YouTube details ...) works too. The lyrics run
from the lyrics heading to a "## Description" heading or the end of the file (as in songpipe, where the
format comes from).

    ---
    title: "Song title"
    instrumental: false        # optional
    ---

    ## Lyrics                  # or "## 가사"
    [Verse 1]
    first line
    ...
"""

from __future__ import annotations

import re
import unicodedata
from dataclasses import dataclass

import yaml

_LYRICS_HEADINGS = {"lyrics", "가사"}
_FENCE_RE = re.compile(r"^[ \t]*```[\w-]*[ \t]*\n(.*?)\n[ \t]*```[ \t]*$", re.S | re.M)
_TRUE = {"true", "yes", "on", "1"}
_FALSE = {"false", "no", "off", "0", ""}


class SongFormatError(ValueError):
    pass


@dataclass
class Song:
    title: str
    lyrics: str
    instrumental: bool = False


def _strip_fences(text: str) -> str:
    """Accept a bare song.md, a ```markdown block, or a chat reply that contains one."""
    text = unicodedata.normalize("NFC", text).replace("\r\n", "\n").strip()
    if text.startswith("---"):
        return text
    for m in _FENCE_RE.finditer(text):
        if m.group(1).lstrip().startswith("---"):
            return m.group(1).strip()
    m = re.search(r"^---[ \t]*$", text, re.M)
    return text[m.start():].strip() if m else text


def _front_matter(text: str) -> tuple[dict, str]:
    if not text.startswith("---"):
        raise SongFormatError("song.md must start with a --- front matter block.")
    parts = re.split(r"^---[ \t]*$", text, maxsplit=2, flags=re.M)
    if len(parts) < 3:
        raise SongFormatError("song.md front matter has no closing --- line.")
    try:
        # BaseLoader keeps every scalar a string (`title: yes` stays "yes").
        meta = yaml.load(parts[1], Loader=yaml.BaseLoader) or {}
    except yaml.YAMLError as e:
        raise SongFormatError(f"song.md front matter is not valid YAML: {e}") from e
    if not isinstance(meta, dict):
        raise SongFormatError("song.md front matter must be key: value lines.")
    return meta, parts[2]


def _lyrics_section(body: str) -> str:
    out: list[str] = []
    inside = False
    for line in body.split("\n"):
        m = re.match(r"^##\s+(.+?)\s*$", line)
        if m:
            name = m.group(1).strip().lower()
            if name in _LYRICS_HEADINGS:
                inside = True
                continue
            if inside and name in {"description", "설명", "youtube description"}:
                inside = False
                continue
        if inside:
            out.append(line)
    return "\n".join(out).strip()


def parse_song(text: str) -> Song:
    meta, body = _front_matter(_strip_fences(text))
    title = meta.get("title", "")
    if not isinstance(title, str):
        raise SongFormatError("title must be a single line of text.")
    raw = meta.get("instrumental", "")
    if not isinstance(raw, str) or raw.strip().lower() not in _TRUE | _FALSE:
        raise SongFormatError(f"instrumental must be true or false (now: {raw!r}).")
    return Song(title=title.strip(), lyrics=_lyrics_section(body), instrumental=raw.strip().lower() in _TRUE)
