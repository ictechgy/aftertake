"""stdio MCP server: lets Claude Code read what the user pointed at in SongStudio and hand back candidates."""
from __future__ import annotations

import functools

from mcp.server.mcpserver import MCPServer
from mcp.server.mcpserver.exceptions import ToolError

from . import candidates as C
from .importer import import_song as _import_song
from .project import Project, ProjectError, list_projects as _list

mcp = MCPServer(
    "songstudio",
    instructions=(
        "SongStudio is the user's macOS app for refining Suno songs. The user marks spots on a lyric-aligned "
        "timeline (kind: noise, beat, melody, ending, other, with a note). Times are seconds in the project's "
        "audio.wav, which is a copy of the songpipe song audio; never edit files in the songpipe song folder. "
        "To propose a fix, render a WAV and call add_candidate; the user compares it with the original in the "
        "app. Keep the melody: prefer local processing over regenerating with Suno."
    ),
)


_tool = mcp.tool


def _tool_with_messages(*a, **k):
    register = _tool(*a, **k)

    def deco(fn):
        @functools.wraps(fn)
        def wrapper(*args, **kwargs):
            try:
                return fn(*args, **kwargs)
            except (ProjectError, ValueError, FileNotFoundError) as e:
                raise ToolError(str(e)) from e

        return register(wrapper)

    return deco


mcp.tool = _tool_with_messages  # type: ignore[method-assign]


def _ctx(p: Project, start: float, end: float, pad: float = 1.5) -> dict:
    words = p.words_between(start, end, pad)
    inside = [w["w"] for w in words if w["e"] > start and w["s"] < end]
    return {
        "words_inside": inside,
        "words_nearby": [{"w": w["w"], "s": w["s"], "e": w["e"], "line": w["line"], "est": w["est"]} for w in words],
    }


@mcp.tool()
def list_projects() -> list[dict]:
    """SongStudio projects: slug, title, duration, number of marks and candidates."""
    out = []
    for d in _list():
        p = Project(d)
        m = p.meta
        out.append({"slug": m["slug"], "title": m["title"], "duration": m["duration"],
                    "marks": len(p.marks), "candidates": len(p.candidates)})
    return out


@mcp.tool()
def get_project(project: str) -> dict:
    """Everything about one project: audio path (absolute), sample rate, lyric lines with times, marks with the
    lyric words around them, candidates, and what the user has selected in the app right now."""
    p = Project.open(project)
    m = p.meta
    return {
        "slug": m["slug"], "title": m["title"], "folder": str(p.root), "audio_path": str(p.audio_path),
        "sample_rate": m["sample_rate"], "channels": m["channels"], "duration": m["duration"],
        "source_song_dir": m["source"]["song_dir"],
        "lyrics_source": p.lyrics.get("source"),
        "lyrics_offset": p.lyrics_offset,
        "lines": [{"n": i, "text": ln["text"], "start": round(ln["start"] + p.lyrics_offset, 3),
                   "end": round(ln["end"] + p.lyrics_offset, 3)}
                  for i, ln in enumerate(p.lyrics.get("lines", []), 1)],
        "marks": [{**mk, **_ctx(p, mk["start"], mk["end"])} for mk in p.marks],
        "candidates": p.candidates,
        "app_session": p.session,
    }


@mcp.tool()
def get_marks(project: str, status: str | None = None) -> list[dict]:
    """The spots the user marked, oldest first, each with the sung words inside and around it.

    Fields: kind (noise/beat/melody/ending/other), note, amount (soft/normal/hard: how strongly the user wants
    it fixed), keep (what must not change, e.g. ["melody", "timing"]), anchor (the nearest word: line, word
    index, text, word_start, offset from it), status (open/resolved), chosen_candidate_id. A mark with
    start == end is a point. status: filter, e.g. "open"."""
    p = Project.open(project)
    marks = [mk for mk in p.marks if status is None or mk.get("status", "open") == status]
    return [{**mk, **_ctx(p, mk["start"], mk["end"])} for mk in marks]


@mcp.tool()
def get_lyrics(project: str, start: float | None = None, end: float | None = None) -> list[dict]:
    """Word timings (seconds) between start and end, or the whole song. `est` words were interpolated."""
    p = Project.open(project)
    words = p.words()
    if start is not None or end is not None:
        lo, hi = start or 0.0, end if end is not None else 1e9
        words = [w for w in words if w["e"] >= lo and w["s"] <= hi]
    return words


@mcp.tool()
def get_selection(project: str) -> dict:
    """What the user is doing in the app: playhead, selected range (with its words), source being heard.
    `app_running` false means the app is closed and this is stale: work from the marks instead. A selection
    is only something the user is listening to; fix marks, not selections, unless the user says so."""
    p = Project.open(project)
    s = p.session or {}
    sel = s.get("selection")
    if sel:
        s = {**s, **_ctx(p, sel["start"], sel["end"])}
    return s


@mcp.tool()
def add_candidate(project: str, file: str, label: str, mark_id: str | None = None, note: str = "",
                  offset: float | None = None, align: bool = True, xfade_ms: float = 10.0,
                  base_candidate_id: str | None = None) -> dict:
    """Add a processed version for the user to A/B in the app. It gets a fixed slot number 1-9 (the key the
    user presses), and `changed` lists where it differs from the original.

    file: an audio file you rendered (any format ffmpeg reads; it is converted to the project's rate).
    Full-length files must keep the original timeline (same start, same tempo). They may be longer (a new
    ending).
    offset: if the file only covers a region, the time in the original (seconds) of the file's first sample;
    it is laid into a copy of the original with `xfade_ms` crossfades at both edges. Give the region at
    least 0.5 s of unchanged audio on each side so the crossfade lands on matching signal.
    align: measure and remove a small constant delay against the original (up to 60 ms), e.g. the 1200
    samples ffmpeg afftdn adds. The result reports `aligned_by_samples`.
    label: short Korean name the user will see, e.g. "「어」 앞 칙 약하게". For strength variants, add one
    candidate per strength with labels like "약하게 / 중간 / 세게" so the user can A/B them in one pass.
    mark_id: the mark this answers, if any.
    base_candidate_id: lay the region into this candidate instead of the original, to stack fixes (e.g. the
    candidate the user already chose for an earlier mark).
    """
    return C.add_candidate(Project.open(project), file, label, mark_id, note, offset, align, xfade_ms,
                           base_candidate_id)


@mcp.tool()
def extract_region(project: str, start: float | None = None, end: float | None = None,
                   mark_id: str | None = None, pad: float = 0.5, candidate_id: str | None = None) -> dict:
    """Cut a region (a mark's range, or start/end seconds) plus `pad` seconds each side to a WAV you can
    process. Returns {path, offset, ...}: pass `offset` unchanged to add_candidate with the processed file.
    candidate_id: cut from that candidate instead of the original."""
    p = Project.open(project)
    if mark_id:
        mk = next((m for m in p.marks if m.get("id") == mark_id), None)
        if mk is None:
            raise ValueError(f"짚은 표시가 없습니다: {mark_id}")
        start, end = mk["start"], mk["end"]
    if start is None or end is None:
        raise ValueError("mark_id 또는 start와 end가 필요합니다.")
    return C.extract_region(p, start, end, pad, candidate_id)


@mcp.tool()
def remove_candidate(project: str, candidate_id: str) -> bool:
    """Delete a candidate and its audio file."""
    return C.remove_candidate(Project.open(project), candidate_id)


@mcp.tool()
def import_song(song_dir: str, suno_words: str | None = None) -> dict:
    """Make a project from a songpipe song folder (copies audio; the song folder is only read). Only for songs
    the user named. suno_words: optional path to a saved Suno audio-lyrics-alignment JSON for word timings."""
    logs: list[str] = []
    d = _import_song(song_dir, suno_words, log=logs.append)
    return {"project": d.name, "folder": str(d), "log": logs}


def run() -> None:
    mcp.run()
