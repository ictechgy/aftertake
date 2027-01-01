"""stdio MCP server: lets an AI coding tool (Claude Code, Codex, Grok, ...) read what the user pointed at in AfterTake and hand back candidates."""
from __future__ import annotations

import functools
import os
import subprocess
from datetime import datetime
from pathlib import Path

from mcp.server.mcpserver import MCPServer
from mcp.server.mcpserver.exceptions import ToolError

from . import _os
from . import ai_marks as AM
from . import candidates as C
from .melody import name as name_of_pitch
from .importer import import_song as _import_song
from .importer import retime_lyrics as _retime_lyrics
from .lyrics import LyricsError
from . import beat as B
from .messages import t as tr
from .project import Project, ProjectError, list_projects as _list, now_iso, projects_root, read_json, write_json

mcp = MCPServer(
    "aftertake",
    instructions=(
        "AfterTake is the user's desktop app for refining Suno songs. Rules first: work only on the files these "
        "tools return; never edit the original song folder or open the user's local media folders; ask the user "
        "before anything that spends Suno credits; never write marks.json or app.json (the app owns them). "
        "The user marks spots (마커) on a lyric-aligned timeline: kind (noise, beat, melody, ending, other), a "
        "note, and optionally a band (fmin/fmax Hz), a stem, a picked note (pitch, pitch_part) and harmonics. "
        "Times are seconds in audio.wav. Propose fixes by rendering a WAV and calling add_candidate with mark_id. "
        "Use add_marks when asked to mark or fix an unmarked spot (unasked findings stay suggestions). Fix numbers "
        "count from 1 per marker ('3번 수정본' is fix 3 of get_selection open_mark if unsaid). Keep `keep` "
        "(melody, timing): prefer local fixes over Suno regen. For requests call get_requests and skip marks "
        "with a candidate since the request unless asked again. Prefer one recipe at three strengths "
        "(group + strength soft/normal/hard). add_candidate reports `melody` (kept/differs/removed: tell user "
        "to check removed with 차이 듣기) and `seams` (hints >= 1.6 dB); `archived: true` are rejected tries. "
        "For common defects draft with render_chain: declick, tonal (fixed whistle/hum), attenuate (near band "
        "or repeat via find_donors), denoise, deess, deshimmer, eq, dyneq (cut-only dynamic mud/glare control), "
        "warmth (vocal harmonic warmth & HF slew control), and pitch (note cents/shift_ms/formant on local stems "
        "with pitch_ok true; refused on Suno stems or harmonics). find_similar finds matching spots, tones, or "
        "CLAP semantic descriptions; search_audio searches text queries across the mix. extract_region cuts a "
        "region (and band_path when banded; pass band_only=true). Stems: prefer free local separation via "
        "separate_local_stems (MIT vocal split, or ask before 4/6-stem research weights) or import Suno stems "
        "(two/twelve; confirm credits first) via import_stems. Notes: import_midi (Suno or multi-track .mid), "
        "transcribe_local (free local Basic Pitch), analyze_beats / verify_beat_alignment. make_master "
        "(완성본; export_daw='reaper' creates .rpp, export_format='alac'|'aac' adds Apple M4A) and "
        "codec_preview only when asked; report warnings and peaks "
        "> 0 dBFS. Beat projects: get_beat, create_beat, propose_beat, transcribe_to_beat (hum->beat), import_midi_to_beat, export_beat_midi. "
        "Use compare_similarity only for user-specified sibling songs or local audio files. Its scores suggest "
        "passages to hear and cannot determine plagiarism or rights. Profile builds omit unlisted tools."
    ),
)


_tool = mcp.tool
_REGISTERED_TOOLS: dict[str, object] = {}
_ACTIVE_PROFILE = "full"
_SERVER_RUNNING = False


def _mcp_state_path() -> Path:
    """`AFTERTAKE_MCP_STATE`, else `mcp_seen.json` in this user's cache folder. The app reads the same path
    (it cannot hand this server an environment: the AI tool starts it), so both compute it alike."""
    env = os.environ.get("AFTERTAKE_MCP_STATE")
    if env:
        return Path(env).expanduser()
    return _os.user_cache_dir() / "mcp_seen.json"


def _record_mcp_seen(
    tool_name: str,
    *,
    profile: str | None = None,
    seen_request_slugs: list[str] | None = None,
) -> None:
    if not (_SERVER_RUNNING or os.environ.get("AFTERTAKE_MCP_STATE")):
        return
    try:
        path = _mcp_state_path()
        try:
            existing = read_json(path, {})
        except (ValueError, OSError):
            existing = {}
        state = existing if isinstance(existing, dict) else {}
        now = now_iso()
        reqs = state.get("project_requests_seen")
        if not isinstance(reqs, dict):
            reqs = {}
        else:
            # keys are project folder names, composed (NFC): a Mac may hand one out decomposed, and the two
            # forms are different strings to everything but macOS's file system
            reqs = {_os.nfc(k): str(v) for k, v in sorted(reqs.items(), key=lambda kv: str(kv[1]))
                    if isinstance(k, str) and isinstance(v, str)}
        if seen_request_slugs:
            for slug in seen_request_slugs:
                if slug:
                    reqs[_os.nfc(slug)] = now
        if len(reqs) > 64:
            reqs = dict(sorted(reqs.items(), key=lambda kv: kv[1])[-64:])
        state["schema_version"] = 1
        state["last_seen"] = now
        state["last_tool"] = tool_name
        state["profile"] = profile or _ACTIVE_PROFILE
        state["project_requests_seen"] = reqs
        write_json(path, state)
    except OSError:
        pass


def _tool_with_messages(*a, **k):
    register = _tool(*a, **k)

    def deco(fn):
        @functools.wraps(fn)
        def wrapper(*args, **kwargs):
            if wrapper.__name__ != "get_requests":
                _record_mcp_seen(wrapper.__name__)
            try:
                return fn(*args, **kwargs)
            except (ProjectError, LyricsError, ValueError, FileNotFoundError) as e:
                raise ToolError(str(e)) from e
            except subprocess.CalledProcessError as e:
                detail = (e.stderr or e.stdout or str(e)).strip() if hasattr(e, "stderr") else str(e)
                if isinstance(detail, bytes):
                    detail = detail.decode("utf-8", errors="replace").strip()
                raise ToolError(f"오디오 처리(ffmpeg)에 실패했어요: {detail or e}") from e
            except OSError as e:
                raise ToolError(f"파일을 읽거나 쓰지 못했어요: {e}") from e

        _REGISTERED_TOOLS[wrapper.__name__] = wrapper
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


def _mark(p: Project, mk: dict) -> dict:
    """A mark as the tools give it: the words around it, and the note's name when it was made on one note."""
    out = {**mk, **_ctx(p, mk["start"], mk["end"])}
    if isinstance(mk.get("pitch"), int):
        out["pitch_name"] = name_of_pitch(mk["pitch"])
    return out


def _marks(p: Project, status: str | None = None) -> list[dict]:
    """Marks with `number` (마커 N: the place in the app's list, counted before any filter) and `source` ("ai"
    for marks made with add_marks), then the AI marks the app has not taken yet (pending, no number). Both come
    from one read of each file, so an AI mark the app takes during the call is listed once, not dropped."""
    marks, pending = AM.marks_and_pending(p)
    out = [{"number": n, **_mark(p, mk), "source": mk.get("source")}
           for n, mk in enumerate(marks, 1) if _wanted(mk, status)]
    if status in (None, "open"):                     # a pending mark becomes an open one
        out += [{**_mark(p, e), "pending": True, "source": "ai"} for e in pending]
    return out


def _reject_links_under(base: Path, target: Path) -> None:
    if not target.is_relative_to(base) or target == base:
        return
    cur = base
    for part in target.relative_to(base).parts:
        cur = cur / part
        if _os.is_link(cur):
            raise ProjectError(tr("심볼릭 링크는 다룰 수 없어요: {path}", path=cur))


def _project_dirs() -> list[Path]:
    base = _os.resolve(projects_root())
    out: list[Path] = []
    for d in _list():
        if _os.is_link(d):
            continue
        res = _os.resolve(d)
        if res.is_relative_to(base) and res != base:
            out.append(d)
    return out


def _open_project(project: str) -> Project:
    """Open a project strictly confined inside `projects_root()`, rejecting external paths and symlinks."""
    p = Project.open(project)
    base_raw = projects_root()
    base_res = _os.resolve(base_raw)
    if _os.is_link(p.root):
        raise ProjectError(tr("심볼릭 링크는 다룰 수 없어요: {path}", path=p.root))
    abs_root = Path(os.path.normpath(os.path.abspath(p.root)))
    if _os.is_link(abs_root):
        raise ProjectError(tr("심볼릭 링크는 다룰 수 없어요: {path}", path=abs_root))
    _reject_links_under(base_raw, p.root)
    _reject_links_under(base_raw, abs_root)
    _reject_links_under(base_res, abs_root)
    cand_res = _os.resolve(p.root)
    if not cand_res.is_relative_to(base_res) or cand_res == base_res:
        raise ProjectError(tr("프로젝트 폴더 밖의 경로는 MCP에서 열 수 없어요: {path}", path=project))
    _reject_links_under(base_res, cand_res)
    return p


def _validate_export_dir(export_dir: str) -> Path:
    """Confine MCP master export destinations to projects_root, sibling Exports, or AFTERTAKE_MCP_EXPORT_DIRS."""
    if not isinstance(export_dir, str) or not export_dir.strip() or "\x00" in export_dir:
        raise ProjectError(tr("내보낼 폴더가 없습니다: {path}", path=export_dir))
    raw_path = Path(export_dir.strip()).expanduser()
    if _os.is_link(raw_path):
        raise ProjectError(tr("심볼릭 링크는 다룰 수 없어요: {path}", path=raw_path))
    proj_raw = projects_root()
    projects_res = _os.resolve(proj_raw)
    raw_roots: list[Path] = [proj_raw, proj_raw.parent / "Exports"]
    allowed_roots: list[Path] = [projects_res, projects_res.parent / "Exports"]
    extra = os.environ.get("AFTERTAKE_MCP_EXPORT_DIRS", "")
    for part in extra.split(os.pathsep):
        if part.strip():
            ep = Path(part.strip()).expanduser()
            raw_roots.append(ep)
            allowed_roots.append(_os.resolve(ep))
    target = _os.resolve(raw_path)
    if not any(target == root or target.is_relative_to(root) for root in allowed_roots):
        raise ProjectError(tr("허용된 내보내기 폴더 밖에는 저장할 수 없어요: {path}", path=export_dir))
    abs_raw = Path(os.path.normpath(os.path.abspath(raw_path)))
    for base in (*allowed_roots, *raw_roots):
        _reject_links_under(base, raw_path)
        _reject_links_under(base, abs_raw)
        _reject_links_under(base, target)
    if not target.is_dir():
        raise ProjectError(tr("내보낼 폴더가 없습니다: {path}", path=export_dir))
    return target


@mcp.tool()
def list_projects() -> list[dict]:
    """AfterTake projects: slug, title, duration, number of marks and candidates."""
    out = []
    for d in _project_dirs():
        try:
            p = Project(d)
            m = p.meta
            if B.is_beat(p):
                try:
                    doc = read_json(p.root / "beat.json") or {}
                    bars = sum(int(s.get("bars", 0)) for s in doc.get("sections", []))
                    out.append({"slug": m["slug"], "title": m["title"], "kind": "beat", "tempo": doc.get("tempo"),
                                "bars": bars})
                except (ProjectError, ValueError, TypeError, AttributeError, OSError):
                    out.append({"slug": m["slug"], "title": m["title"], "kind": "beat", "unreadable": True})
                continue
            out.append({"slug": m["slug"], "title": m["title"], "kind": "song", "duration": m["duration"],
                        "marks": len(p.marks), "candidates": len(p.candidates)})
        except (ProjectError, ValueError, KeyError, TypeError, OSError):
            out.append({"slug": d.name, "unreadable": True})
    return out


@mcp.tool()
def get_project(project: str) -> dict:
    """Everything about one project: audio path (absolute), sample rate, lyric lines with times, marks with the
    lyric words around them (as get_marks gives them: `number` is the 마커 N the user says), candidates (each
    with its fix `number`, counted per marker) and what the user is doing in the app right now (`app_session`,
    as get_selection gives it). A beat project gives what get_beat gives."""
    p = _open_project(project)
    if B.is_beat(p):
        return B.summary(p)
    m = p.meta
    marks = _marks(p)
    return {
        "slug": m["slug"], "title": m["title"], "folder": str(p.root), "audio_path": str(p.audio_path),
        "sample_rate": m["sample_rate"], "channels": m["channels"], "duration": m["duration"],
        "source_song_dir": (m.get("source") or {}).get("song_dir"),
        "lyrics_source": p.lyrics.get("source"),
        "lyrics_offset": p.lyrics_offset,
        "lines": [{"n": i, "text": ln["text"], "start": round(ln["start"] + p.lyrics_offset, 3),
                   "end": round(ln["end"] + p.lyrics_offset, 3)}
                  for i, ln in enumerate(p.lyrics.get("lines", []), 1)],
        "marks": marks,
        "candidates": _candidates(p),
        "stems": _stems_summary(p),
        "tempo": _tempo_summary(p),
        "master": _master_summary(p),
        "app_session": _session(p, marks),
    }


def _tempo_summary(p: Project) -> dict | None:
    t = read_json(p.root / "tempo.json", None)
    if not isinstance(t, dict):
        return None
    return {
        "bpm": t.get("bpm"),
        "time_signature": t.get("time_signature"),
        "key": t.get("key"),
        "bars": len(t.get("bars") or []),
        "algorithm": t.get("algorithm"),
    }


def _session(p: Project, listed: list[dict] | None = None) -> dict | None:
    """session.json plus `open_mark_number` (the open marker's 마커 N) and `caps` (empty from an app build that
    predates AI marks and per-marker fix numbers). `listed`: the marks of the same answer (_marks), so the open
    marker has the number they give it; a marks.json read of its own could count a mark the app added earlier
    in the song meanwhile."""
    s = p.session
    if s is None:
        return None
    s["caps"] = s.get("caps") if isinstance(s.get("caps"), list) else []
    if s.get("open_mark"):
        if listed is None:
            listed = [{"id": mk.get("id"), "number": n} for n, mk in enumerate(p.marks, 1)]
        n = next((mk.get("number") for mk in listed if mk.get("id") == s["open_mark"]), None)
        if n is not None:                            # none: not listed, or a pending AI mark (no number yet)
            s["open_mark_number"] = n
    return s


def _master_summary(p: Project) -> dict | None:
    from .master import settings, status

    m = status(p)
    if m is None:
        return {"exists": False, "settings": settings(p)}
    return {"exists": True, "out_of_date": m["out_of_date"], "file": str(p.root / m["file"]),
            "duration": m["duration"], "created": m["created"], "fixes": m["fixes"],
            "song_pass": m["song_pass"], "loudness": m["loudness"], "warnings": m["warnings"],
            "checks": m.get("checks"), "diagnostics": m.get("diagnostics"),
            "settings": m["inputs"]["settings"], "codec": _codec_summary(status_codec(p, m["file"]))}


def status_codec(p: Project, master_file: str) -> dict | None:
    """The preview as it stands against that 완성본 file (the one this answer reports)."""
    from .codec import status

    return status(p, master_file)


def _codec_summary(c: dict | None) -> dict | None:
    if c is None:
        return None
    return {"out_of_date": c["out_of_date"], "created": c["created"], "master_tp": c.get("master_tp"),
            "suggested_ceiling": c.get("suggested_ceiling"),
            "versions": [{k: v.get(k) for k in ("preset", "service", "codec", "kbps", "encoder", "peak_db", "tp",
                                                "peak_margin", "i", "overs")} for v in c["versions"]],
            "skipped": c["skipped"]}


def _archived(p: Project) -> set[str]:
    return set(p.app_settings.get("archived_candidates") or [])


def _candidates(p: Project) -> list[dict]:
    """Candidates with their fix numbers (also before the file has them stored), `archived: true` on the ones
    the user put away in the app (보관), and without an old file's global `slot`, which would read as a number."""
    gone = _archived(p)
    out = []
    for c in C.numbered(p):                          # copies: safe to change
        c.pop("slot", None)
        out.append({**c, "archived": True} if c["id"] in gone else c)
    return out


def _stems_summary(p: Project) -> list[dict] | None:
    from .stems import read
    data = read(p)
    if not data:
        return None
    source = data.get("source") or {}
    clips = source.get("clips") or {}
    provider = source.get("provider")
    notes = {t["part"]: (t["source"], len(t["notes"]))
             for t in (read_json(p.root / "melody.json") or {}).get("tracks", [])}
    return [{**{k: q.get(k) for k in ("part", "name", "file", "fix", "pitch_ok", "mag_r", "gain", "lag", "take",
                                      "silent")},
             **({"provider": provider} if provider else {}),
             "clip_id": clips.get(q.get("source_file")),
             "notes": {"source": notes[q["part"]][0], "count": notes[q["part"]][1]} if q["part"] in notes else None}
            for q in data["parts"]]


@mcp.tool()
def get_marks(project: str, status: str | None = None) -> list[dict]:
    """The spots marked in the app, in its list order, each with the sung words inside and around it.

    Fields: number (마커 N, how the user names it: its place in the list, which moves when a mark is added
    earlier in the song), source ("ai" for marks made with add_marks, else null), kind
    (noise/beat/melody/ending/other), note, amount (soft/normal/hard: how strongly the user wants
    it fixed), keep (what must not change, e.g. ["melody", "timing"]), anchor (the nearest word: line, word
    index, text, word_start, offset from it), status (open/resolved), chosen_candidate_id (a candidate id, or
    "original" when the user chose to keep the original), requested (time the user asked for a fix in the app,
    or null). A mark with start == end is a point. Optional: fmin/fmax (a frequency band), stem (fix on that
    instrument only), pitch/pitch_part/pitch_name (made on one note of that part in the notes view, e.g. D#4).
    AI marks the app has not taken yet come last, with pending: true and no number.
    status: filter, "open", "resolved", or "requested" (asked for and still open)."""
    if status not in (None, "open", "resolved", "requested"):
        raise ProjectError(f"status는 open, resolved, requested 중 하나여야 해요: {status}")
    return _marks(_song(project), status)


def _wanted(mk: dict, status: str | None) -> bool:
    if status == "requested":
        return bool(mk.get("requested")) and mk.get("status", "open") == "open"
    return status is None or mk.get("status", "open") == status


def _filter_marks(marks: list[dict], status: str | None) -> list[dict]:
    return [mk for mk in marks if _wanted(mk, status)]


def _when(s: str | None):
    """ISO time from the app ("+09:00") or the engine ("+0900"), or None."""
    if not s:
        return None
    try:
        return datetime.fromisoformat(s)
    except ValueError:
        return None


def _requests(p: Project) -> list[dict]:
    """Open marks the user asked to have fixed, with how many candidates already answer each (not counting
    the ones the user archived: those are rejected tries)."""
    out = []
    gone = _archived(p)
    cands = [c for c in p.candidates if c["id"] not in gone]
    for n, mk in enumerate(p.marks, 1):              # numbered before the filter: 마커 N as the user sees it
        if not _wanted(mk, "requested"):
            continue
        mine = [c for c in cands if c.get("mark_id") == mk["id"]]
        asked = _when(mk["requested"])
        since = [c for c in mine if asked is None or ((t := _when(c.get("created"))) is not None and t >= asked)]
        out.append({"number": n, **_mark(p, mk),
                    "candidates": len(mine), "candidates_since_request": len(since)})
    return out


@mcp.tool()
def get_requests(project: str | None = None) -> list[dict]:
    """What the user asked to have fixed: marks they put on the request list in the app (요청 목록에 추가) and have not
    chosen a result yet, across all projects (or one). Each item: project slug and title, plus the mark with
    the words around it, `candidates` (how many already answer it) and `candidates_since_request`.
    Work on the ones with candidates_since_request == 0 first."""
    dirs = [_song(project).root] if project else _project_dirs()
    out = []
    for d in dirs:
        try:
            p = Project(d)
            if B.is_beat(p):
                continue
            reqs = _requests(p)
            if reqs:
                out.append({"project": p.meta["slug"], "title": p.meta["title"], "marks": reqs})
        except (ProjectError, ValueError, KeyError, TypeError, OSError):
            if project is not None:
                raise
            continue
    _record_mcp_seen("get_requests", seen_request_slugs=[item["project"] for item in out])
    return out


def _song(project: str) -> Project:
    """A song project: a beat has no audio, marks or fixes of its own (get_beat reads it)."""
    p = _open_project(project)
    if B.is_beat(p):
        raise ProjectError(tr("비트 프로젝트예요. get_beat으로 읽어 주세요: {slug}", slug=p.root.name))
    return p


@mcp.tool()
def get_beat(project: str) -> dict:
    """A beat laid down in the app or created by the AI (project kind "beat"): tempo, swing, key, keys/bass
    settings, the sections in order (id, name, bars, start bar, start/end seconds, chords, pattern, drums, mute),
    mixer, delay, master and automation when set, audio tracks and clips (including take/comp metadata),
    Audio Unit descriptors saved with the beat, and MIDI CC mappings. Audio Unit metadata includes
    component codes, names, bypass and preset, without the opaque state_b64 payload.
    linked Song slug, AI proposals, and the beat files saved from it (`bases`,
    newest first). Song tools refuse a beat; beat.json is the app's once created (use create_beat for a new
    beat, or propose_beat to suggest changes on an existing beat).

    To make a song from it when asked: the user saves the beat file in the app (비트 저장 / 반주 파일 만들기).
    Upload the newest base with the official Suno MCP (audio-upload-create, send the file, audio-upload-complete),
    then make the song with the user's lyrics, style and voice, writing lyrics to these sections' bars and times
    (a rap line usually fills a bar). Cover (audio-covers-create, audio_influence 0.85 unless the user says how
    closely to follow) re-plays the beat: tempo and form hold, the sound is new, the song can come out shorter.
    Extend (audio-extensions-create) keeps the beat as it is up to a section boundary (the end of the intro by
    default) and continues from there; audio-full-song joins it. Add vocal (audio-create, the upload in
    reference_audio_ids, a description naming it by title) keeps the beat's own audio, turned down, under a
    new layer of voice and instruments. With a clean beat the user found all three keep the beat alive."""
    return B.summary(_open_project(project))


@mcp.tool()
def create_beat(title: str, vibe: str = "hiphop", tempo: float | None = None, swing: float | None = None,
                key: str | dict | None = None, mood: str | None = None, sections: list[dict] | None = None,
                keys_rhythm: str | None = None, bass_rhythm: str | None = None,
                keys_sound: str | None = None, bass_sound: str | None = None,
                humanize: bool = True, room: float | None = None, seed: int | None = None,
                instruments: list[dict] | None = None, clips: list[dict] | None = None,
                mixer: dict | None = None, delay: dict | None = None, master: dict | None = None,
                automation: list[dict] | None = None, audio_tracks: list[dict] | None = None,
                audio_clips: list[dict] | None = None, linked_song: str | None = None,
                midi_mappings: list[dict] | None = None) -> dict:
    """Create a brand-new beat project ready to open and play in AfterTake.

    - vibe: hiphop (90 BPM), ballad (72), lofi (80), pop (112), dance (124), dark (92), or empty.
    - tempo: 50–200 BPM (defaults to vibe); swing: 0.5–0.75 (0.5 straight, 0.57 light, 0.64 heavy).
    - key: e.g. "C", "Dm", "F#m", "B♭", or {"root": 0..11, "mode": "major"|"minor"}.
    - mood: warm (2516), wistful (4536), bright (1564), dark (m 1637), tender (6415), chill (4321), calm (41),
      cool (m 16), lonely (m 1765), deep (m 1451). Sets mode and default chords.
    - keys_rhythm: hold | comp | stabs | half; bass_rhythm: kick | root | half | eighth.
    - keys_sound: ep | piano | rhodes | pad | acoustic-guitar | sf2:<file[:preset]>.
    - bass_sound: 808 | sub-bass | finger-bass | synth-bass | upright-bass | sf2:<file[:preset]>.
    - room: 0.0–1.0 studio room ambience (defaults to 0.22).
    - sections: optional list of {name, bars (1..64), energy ("quiet"|"normal"|"full"), drum_preset (boombap,
      boombap-full, lofi, lofi-full, halftime, trap, trap-full, four, ballad, ballad-full, pop, kick-hat, hats,
      none), pattern ({bars: 1|2|4, hits: {track: [step_or_{step, vel, offset?, ratchet?, prob?}_or_"x..x"]}}
      where drums are kick, 808-kick, snare, clap, rim, tom-hi, tom-lo, hat, openhat, crash, shaker, perc),
      fills ([{preset: "snare-roll"|"trap-roll"|"tom-fill"|"buildup"|"dropout"|"crash-in", start_bar}] or custom),
      fill_preset, chords (1–8 symbols), mute (track ids, "keys", "bass")}.
    - instruments: optional list of Piano Roll instrument tracks [{id?, name?, sound (lead, pluck, pad-synth,
      bell, ep, 808, sub-bass, piano, rhodes, pad, acoustic-guitar, electric-guitar, strings, flute, brass,
      organ, marimba, synth-lead, synth-pad, or sf2:...), gain_db?, pan?, room_send?, octave? (-2..2), color?,
      au_instrument?}]. The sound remains the fallback for an unavailable or bypassed AU instrument.
    - clips: optional list of Piano Roll MIDI clips [{id?, track_id (instrument id, "keys", or "bass"), name?,
      start_bar, bars, loop_bars?, notes: [{pitch (MIDI 21..108 or "C4"/"F#5"), step, len, vel?}]}].
    - audio_tracks (max 16): {id?, name?, gain_db?, pan?, room_send?, color?, muted?, input_channel?, monitor?}.
    - audio_clips (max 128): {id?, track_id, start_bar, length_bars, name?, file?, offset_s?, gain_db?,
      fade_in_ms?, fade_out_ms?, muted?, takes?, active_take_id?, comp?}. Files use recordings/ or samples/.
      Takes (max 32): {id, file, duration_s, latency_comp_ms?, gain_db?, name?, recorded_at?}.
      Comp: {id, take_id, start_s, end_s, fade_ms?}. linked_song is a sibling Song folder name.
    - mixer maps row IDs to {eq?, comp?, delay_send? (0..1), mute? (bool)}. EQ and compressor fields match propose_beat.
    - delay fields are enabled/ping_pong (bool), division (1/4|1/8|1/8d|1/16|1/4t), feedback (0..0.85),
      mix (0..1), hp_hz (40..1000), lp_hz (1000..16000).
    - master fields are gain_db (-12..6), eq, comp, limiter_ceiling_db (-3..0), limiter_drive_db (0..12).
      Master also accepts pan (-1..1) and delay_send (0..1).
    - au_inserts on mixer rows or master holds up to four ordered AU effects. Each instrument/insert descriptor
      uses {type, subtype, manufacturer} (unsigned 32-bit FourCC integers), name, manufacturer_name, optional
      bypass, preset_name, and opaque state_b64 (strict base64, 2 MiB decoded maximum).
    - midi_mappings (max 64) uses {id, cc (0..127), channel? (0..15, omit for omni), target, param,
      min_val?, max_val?}. Targets and parameter ranges match automation.
    - automation lanes use {id?, target (row ID or master), param, points, muted? (bool)}. Points use
      {id?, step (>=0), value, curve? (linear|step|exp)}. Params are gain_db (-24..12, master -12..6),
      pan (-1..1), room_send/delay_send (0..1), eq_low_db/eq_mid_db/eq_high_db (-12..12), hp_hz (20..500)."""
    return B.create_beat(
        title, vibe=vibe, tempo=tempo, swing=swing, key=key, mood=mood, sections=sections,
        keys_rhythm=keys_rhythm, bass_rhythm=bass_rhythm, keys_sound=keys_sound, bass_sound=bass_sound,
        humanize=humanize, room=room, seed=seed, instruments=instruments, clips=clips,
        mixer=mixer, delay=delay, master=master, automation=automation,
        audio_tracks=audio_tracks, audio_clips=audio_clips, linked_song=linked_song, midi_mappings=midi_mappings,
    )


@mcp.tool()
def propose_beat(project: str, label: str, note: str = "", vibe: str | None = None, tempo: float | None = None,
                 swing: float | None = None, key: str | dict | None = None, mood: str | None = None,
                 sections: list[dict] | None = None, section_edits: list[dict] | None = None,
                 keys_rhythm: str | None = None, bass_rhythm: str | None = None,
                 keys_sound: str | None = None, bass_sound: str | None = None,
                 keys_gain_db: float | None = None, bass_gain_db: float | None = None,
                 humanize: bool | None = None, room: float | None = None,
                 instruments: list[dict] | None = None, instrument_edits: list[dict] | None = None,
                 clips: list[dict] | None = None, clip_edits: list[dict] | None = None,
                 mixer: dict | None = None, mixer_edits: dict | None = None,
                 delay: dict | None = None, master: dict | None = None,
                 automation: list[dict] | None = None, automation_edits: list[dict] | None = None,
                 keys_pan: float | None = None, bass_pan: float | None = None,
                 keys_room_send: float | None = None, bass_room_send: float | None = None,
                 audio_track_edits: list[dict] | None = None, audio_clip_edits: list[dict] | None = None,
                 midi_mapping_edits: list[dict] | None = None, au_bypass_edits: list[dict] | None = None) -> dict:
    """Propose an edited version of an existing beat for the user to A/B audition and apply/dismiss in the app
    (beat.json is owned by the app and never overwritten directly).

    Pass a short `label` (shown on the A/B switcher), optional `note`, and only what should change. Read get_beat
    first so section/instrument/clip ids, names and tempos match the user's current beat.
    - `sections` (full list) OR `section_edits` (update/add/remove/move; supports `fills` / `fill_preset` and
      StepHit `offset`, `ratchet`, `prob`).
    - `instruments` (full list) OR `instrument_edits` ([{"action": "add"|"update"|"remove", ...}]).
    - `clips` (full list) OR `clip_edits` ([{"action": "add"|"update"|"remove", ...}] for Piano Roll melodies,
      counter-melodies, or overriding keys/bass on specific bar ranges).
    - audio_track_edits / audio_clip_edits: add, update, or remove by ID. Updates merge supplied fields.
      Read get_beat first for take IDs and safe relative audio paths. Unspecified audio and Song link are kept.
    - keys_gain_db/bass_gain_db (-24..12), keys_pan/bass_pan (-1..1), keys_room_send/bass_room_send (0..1).
    - mixer OR mixer_edits maps row IDs to {eq?, comp?, delay_send? (0..1), mute? (bool)}. Edits merge fields
      and null removes a row's settings.
    - eq fields are hp_hz (20..500), low_db/mid_db/high_db (-12..12), low_hz (40..400), mid_hz (250..6000),
      mid_q (0.3..8), high_hz (2000..16000), bypass (bool).
    - comp fields are threshold_db (-48..0), ratio (1..20), attack_ms (0.5..100), release_ms (20..1000),
      makeup_db (0..24), sidechain_source (row ID), bypass (bool).
    - delay patches use enabled/ping_pong (bool), division (1/4|1/8|1/8d|1/16|1/4t), feedback (0..0.85),
      mix (0..1), hp_hz (40..1000), lp_hz (1000..16000). Pass {} to clear delay.
    - master patches use gain_db (-12..6), eq, comp, limiter_ceiling_db (-3..0), limiter_drive_db (0..12).
      They also accept pan (-1..1) and delay_send (0..1). Pass {} to clear the ordinary master controls.
    - Existing Audio Unit state is carried through by default. Use au_bypass_edits with
      {target, slot?, bypass} for a track instrument (omit slot) or a channel/master insert (slot 0..3).
      Explicit au_instrument: null or au_inserts: [] removes the corresponding plugins. The tool returns
      concise descriptors, and the app reads the captured state from the stored proposal.
    - midi_mapping_edits adds, updates or removes mappings by id (add may omit id). Use the create_beat
      mapping fields. A new route replaces any conflicting CC/channel or target/parameter pair.
    - automation OR automation_edits (action add|update|remove by ID). Lanes use {id?, target (row ID or
      master), param, points, muted? (bool)}. Points use {id?, step (>=0), value, curve? (linear|step|exp)}.
      Params are gain_db (-24..12, master -12..6), pan (-1..1), room_send/delay_send (0..1),
      eq_low_db/eq_mid_db/eq_high_db (-12..12), hp_hz (20..500)."""
    return B.propose_beat(
        _open_project(project), label=label, note=note, vibe=vibe, tempo=tempo, swing=swing, key=key, mood=mood,
        sections=sections, section_edits=section_edits, keys_rhythm=keys_rhythm, bass_rhythm=bass_rhythm,
        keys_sound=keys_sound, bass_sound=bass_sound, keys_gain_db=keys_gain_db, bass_gain_db=bass_gain_db,
        keys_pan=keys_pan, bass_pan=bass_pan, keys_room_send=keys_room_send, bass_room_send=bass_room_send,
        humanize=humanize, room=room, instruments=instruments, instrument_edits=instrument_edits,
        clips=clips, clip_edits=clip_edits,
        mixer=mixer, mixer_edits=mixer_edits, delay=delay, master=master,
        automation=automation, automation_edits=automation_edits,
        audio_track_edits=audio_track_edits, audio_clip_edits=audio_clip_edits,
        midi_mapping_edits=midi_mapping_edits, au_bypass_edits=au_bypass_edits,
    )


@mcp.tool()
def get_lyrics(project: str, start: float | None = None, end: float | None = None) -> list[dict]:
    """Word timings (seconds) between start and end, or the whole song. `est` words were interpolated."""
    p = _song(project)
    words = p.words()
    if start is not None or end is not None:
        lo, hi = start or 0.0, end if end is not None else 1e9
        words = [w for w in words if w["e"] >= lo and w["s"] <= hi]
    return words


@mcp.tool()
def get_selection(project: str) -> dict:
    """What the user is doing in the app: playhead, selected range (with its words), source being heard
    (`active_source`: "original", a candidate id, "master" for the 완성본, or "codec:<preset>" for a 코덱
    미리듣기 version; `residual` true: the difference against what it is compared with).
    `app_running` false means the app is closed and this is stale: work from the marks instead. A selection
    is only something the user is listening to; fix marks, not selections, unless the user says so.
    `open_mark`: the marker open in the app (null: none), with `open_mark_number` its 마커 N; it is the marker a
    bare "3번 수정본" means. `open`: the app has this song open. `solo_stems` / `muted_stems`: stem parts soloed
    or muted in the app right now; `open_mark_chain`: current unsaved slider cards of `open_mark`. `caps`: what
    this app build supports ("ai_marks", "numbers"); empty for an older build."""
    p = _song(project)
    s = _session(p) or {}
    sel = s.get("selection")
    if sel:
        s = {**s, **_ctx(p, sel["start"], sel["end"])}
    return s


@mcp.tool()
def add_candidate(project: str, file: str, label: str, mark_id: str | None = None, note: str = "",
                  offset: float | None = None, align: bool = True, xfade_ms: float = 10.0,
                  base_candidate_id: str | None = None, group: str | None = None,
                  strength: str | None = None, band_only: bool = False) -> dict:
    """Add a processed version for the user to A/B in the app. It gets a fix `number` counted from 1 per marker
    (fixes without a mark_id count on their own): the user calls it "N번 수정본" and presses N to hear it while
    that marker is open. A number never changes and is never given to another fix of the marker, even after
    removal. "3번 수정본" is fix 3 of the marker the user means (the open marker, get_selection `open_mark`, if
    they do not say). `changed` lists where it differs from the original.

    file: an audio file you rendered (any format ffmpeg reads; it is converted to the project's rate).
    Full-length files must keep the original timeline (same start, same tempo). They may be longer (a new
    ending).
    offset: if the file only covers a region, the time in the original (seconds) of the file's first sample;
    it is laid into a copy of the original with `xfade_ms` crossfades at both edges. Give the region at
    least 0.5 s of unchanged audio on each side so the crossfade lands on matching signal.
    align: measure and remove a small constant delay against the original (up to 60 ms), e.g. the 1200
    samples ffmpeg afftdn adds. The result reports `aligned_by_samples`.
    label: short Korean name the user will see, in plain words about the sound, never tool or filter
    names (no "afftdn", "adeclick", dB values): e.g. "칙 소리 약하게 줄임", "잡음 조금 정리". Put the
    technical recipe in `note`; the app shows it only as a tooltip. For strength variants, add one
    candidate per strength with labels like "약하게 / 보통 / 세게" so the user can A/B them in one pass.
    mark_id: the mark this answers, if any (an id from add_marks works too, also while it is pending).
    base_candidate_id: lay the region into this candidate instead of the original, to stack fixes (e.g. the
    candidate the user already chose for an earlier mark).
    group, strength: for one recipe at three strengths, add three candidates with the same `group` (any short
    name, e.g. "declick-m1") and `strength` "soft", "normal", "hard", and the same label without the strength
    (e.g. "칙 소리 줄임"). The app shows them as one row with a 약하게 | 보통 | 세게 switch. Center the three on
    the mark's `amount`. The user can also hear what each one removed (original minus candidate), so a fix
    that takes out voice or drums shows itself.
    band_only: the file is only the mark's frequency band (its fmin..fmax), processed: cut it with
    extract_region's `band_path`, keep `offset`. The engine adds back the base's audio outside the band, so only
    the band changes. Needs mark_id of a mark with fmin/fmax.
    Returns the candidate with `number`, `mark_id`, `changed`, `melody` and `seams`. melody: {kept, similarity,
    differs, removed}. kept false means the pitch content changed or a sound was added in `differs` (seconds):
    the melody was not kept. `removed` (seconds) is where a pitched sound was taken out without moving notes; it does not make
    kept false. seams: [{at, kind: "jump" | "drop", db}], where the candidate changes suddenly and the original
    does not (db: mean dB per band in 5 ms past the original's own change; 1.6 and up for a jump is worth a
    listen, a missing crossfade is usually 2.5 or more). Hints, not verdicts.
    """
    return C.add_candidate(_song(project), file, label, mark_id, note, offset, align, xfade_ms,
                           base_candidate_id, group, strength, band_only)


@mcp.tool()
def add_marks(project: str, marks: list) -> list[dict]:
    """Make markers (마커) in the app when the user asks you to mark spots, or to fix a spot that has no marker
    (what you find unasked stays a suggestion: tell the user). Up to 20 per call. Each: start (seconds), end
    (left out or equal to start: a point), kind (noise, beat, melody, ending, other; default other), note (plain
    Korean like the user's own memos; its first line is the marker's name in the app), optional fmin/fmax (a
    band in Hz, ranges only) and stem (a part with fix true in get_project stems). amount is normal and keep
    melody and timing; markers on one note are made in the app. A spot already marked (start and end within
    10 ms, same band and stem) is not marked again.
    Returns per entry, in order: {id, status, start, end, number?, overlaps?, reason?}. status "added": a marker
    now (`number`: its 마커 N); "exists": `id` is the marker, or pending entry, already there; "pending": the app
    takes it when it has this song open (`reason` says what is missing); "rejected": see `reason`. `overlaps`:
    markers whose range overlaps it. The id works at once with add_candidate, render_chain, extract_region,
    find_similar and find_donors: fixes made on a pending id join its marker when the app takes it."""
    # a plain list, not list[dict]: a null or a string among the entries is refused on its own (with a reason),
    # not the whole call by MCP's argument check
    return AM.add_marks(_song(project), marks)


@mcp.tool()
def check_candidates(project: str, force: bool = False) -> list[dict]:
    """Run the melody and seam checks on candidates made before they existed (or on all with force). Returns
    each candidate's id, fix number, mark_id, label, melody {kept, similarity, differs, removed} and seams."""
    return C.check_candidates(_song(project), force)


@mcp.tool()
def compare_similarity(project: str, target_projects: list[str] | None = None,
                       ref_audio_paths: list[str] | None = None, top_k: int = 5) -> dict:
    """유사 구간 후보 비교. Compare original audio only with explicitly selected sibling song slugs/paths
    or local WAV/MP3/M4A/FLAC/AIFF files. Returns listening spans, relative speed, transposition and
    separate melodic, harmonic and rhythmic scores. Never infer plagiarism, rights or release clearance."""
    from .similarity import compare_similarity as compare

    return compare(project, target_projects, ref_audio_paths, top_k)


@mcp.tool()
def find_similar(project: str, mark_id: str, limit: int = 12, mode: str = "auto") -> dict:
    """비슷한 곳 찾기: search the whole song for sounds like the one at a mark (standout defect, fixed tone, or
    CLAP semantic query from the marker's note). Results are saved to suggestions.json; not marks until accepted.
    mode: "auto" (tone when tonal card is on; CLAP semantic when >1 s with note & cached; else standout <= 1 s),
    "standout", "tone", or "semantic" (requires marker note & [ml-onnx] CLAP model)."""
    from .similar import find_similar as _find

    if limit < 1:
        raise ProjectError("limit은 1 이상이어야 해요")
    return _find(_song(project), mark_id, limit, mode=mode)


@mcp.tool()
def render_chain(project: str, mark_id: str, chain: list[dict], label: str = "AI 초안") -> dict:
    """Draft a fix with the app's processing cards (직접 수정). chain: [{kind, on, amount, ...}], kind one of
    declick, tonal, attenuate (ref near/repeat, offset), denoise, deess, deshimmer, eq, dyneq, warmth, pitch
    (single-note pitch and timing shift on sample-locked local stems: `cents` -200..200, `shift_ms` -120..120,
    `formant` bool default True; keeps `intended` on the candidate and sets keep=["timing"] when timing stays;
    refused on Suno stems or harmonics). amount 0-1. Effects run in order; bands and harmonics scope edits; on
    stems only declick/deess/deshimmer/dyneq/warmth/pitch work. Draft becomes a candidate with `chain` so the
    user can open and adjust it in the app."""
    from .chain import render

    return render(_song(project), mark_id, chain, label, draft=True)


@mcp.tool()
def find_donors(project: str, mark_id: str, limit: int = 3) -> dict:
    """다른 반복: places where the mark's lyric line is sung again (another chorus), lined up with the mark on
    band envelopes, as references for attenuate with ref "repeat". Suno renders every repetition anew, so a
    donor is a level reference, never audio to copy in. Results are saved for the app (donors.json), where the
    user listens to each and picks one (the pick goes into the mark's attenuate card, which only the app
    writes). Returns {mark_id, mark, band, donors: [{line, section, text, start, end, offset, score, clean_db,
    context_db, flags}]}, best first. offset: seconds from the mark to the donor (pass it as the card's
    "offset"). score ranks the alignment (0-1, not a probability). flags: "key" (pitch classes differ: another
    key), "level" (another arrangement around it), "timing" (the sides before and after the mark line up at
    different offsets), "same" (the donor may hold the same sound): flagged ones are listed last and never
    picked automatically. Empty when the line does not repeat."""
    from .donors import find_donors as _find

    if limit < 1:
        raise ProjectError("limit은 1 이상이어야 해요")
    return _find(_song(project), mark_id, limit)


@mcp.tool()
def extract_region(project: str, start: float | None = None, end: float | None = None,
                   mark_id: str | None = None, pad: float = 0.5, candidate_id: str | None = None) -> dict:
    """Cut a region (a mark's range, or start/end seconds) plus `pad` seconds each side to a WAV you can
    process. Returns {path, offset, ...}: pass `offset` unchanged to add_candidate with the processed file.
    candidate_id: cut from that candidate instead of the original.
    For a mark with a frequency band (fmin/fmax), it also returns `band` and `band_path`: the same region with
    only that band. Process band_path and add it with add_candidate(..., band_only=True, mark_id=...)."""
    from .bands import mark_band

    p = _song(project)
    band = None
    if mark_id:
        mk = AM.find_mark(p, mark_id)
        start, end = mk["start"], mk["end"]
        band = mark_band(mk)
    if start is None or end is None:
        raise ValueError("mark_id 또는 start와 end가 필요합니다.")
    return C.extract_region(p, start, end, pad, candidate_id, band)


@mcp.tool()
def make_master(project: str, export_dir: str | None = None, rebuild: bool = False,
                export_daw: str | None = None, export_format: str | None = None,
                allow_stale: bool = False) -> dict:
    """Make the 완성본 (finished song) from the fixes the user chose on the marks, with the app's settings
    (song pass, loudness). Only when the user asks. It is rebuilt when missing, out of date or `rebuild`.
    `export_dir`: a folder the user named; writes <title>-<date>/ there with the WAV, lyrics (TXT, LRC, TTML)
    and how it was made. `export_daw`: optional "reaper" to also write a REAPER `.rpp` project + muted stems
    in the exported folder (requires `export_dir`). `export_format`: optional "wav", "alac" (Apple Lossless
    24-bit `.m4a`), or "aac" (Apple Digital Masters 256 kbps `.m4a`). Refused while a chosen card fix was made
    before its mark moved or changed; `allow_stale` only when the user says to keep that old fix as it is.
    Returns the master's summary (and the export folder)."""
    from .master import build, export, refuse_stale, status

    if (export_daw is not None or export_format is not None) and export_dir is None:
        raise ProjectError(tr("export_daw를 쓰려면 export_dir도 함께 지정해 주세요."))
    p = _song(project)
    refuse_stale(p, allow_stale)         # also when the 완성본 on disk is current: it holds the older card fix
    if export_dir is not None:
        dest = _validate_export_dir(export_dir)
        if rebuild:
            build(p, allow_stale=allow_stale)
        r = export(p, str(dest), export_daw=export_daw, export_format=export_format, allow_stale=allow_stale)
        return {"export_folder": r["folder"], "files": r["files"], "master": _master_summary(p)}
    st = status(p)
    if st is None or st["out_of_date"] or rebuild:
        build(p, allow_stale=allow_stale)
    return {"master": _master_summary(p)}


@mcp.tool()
def codec_preview(project: str, rebuild: bool = False) -> dict:
    """코덱 미리듣기: encode the 완성본 with the codecs streaming services use (Apple Music AAC 256, YouTube Opus
    128, Spotify Vorbis 96) and decode it back on the song's clock, so the user can switch between it and each
    version in the app. Only when the user asks; needs a 완성본 (make_master). Made again when missing, made
    from an older 완성본, or `rebuild`. Returns per version the decoded peaks: `tp` (dBTP), `peak_db` and
    `overs` (samples over full scale, where a 16-bit decode clips, with their times); `master_tp` is the
    완성본's own true peak. It changes nothing in the 완성본; a new 완성본 removes it."""
    from .codec import ensure

    return {"codec": _codec_summary(ensure(_song(project), rebuild))}


@mcp.tool()
def remove_candidate(project: str, candidate_id: str) -> bool:
    """Delete a candidate and its audio file. The marker's other fixes keep their numbers, and its number is
    not given again."""
    return C.remove_candidate(_song(project), candidate_id)


@mcp.tool()
def import_song(song_dir: str, suno_words: str | None = None) -> dict:
    """Import a song from a single audio file (.wav, .mp3, .m4a, .flac, .aiff), a Suno `.zip` export archive,
    or a song folder. Match the mix and stems, then load included MIDI. Report skipped files.
    Only for songs the user named. suno_words: optional
    path to a saved Suno audio-lyrics-alignment JSON for word timings."""
    logs: list[str] = []
    report = {}
    d = _import_song(song_dir, suno_words, log=logs.append, report=report)
    return {"project": d.name, **report, "log": logs}


@mcp.tool()
def checkup(project: str) -> dict:
    """곡 전체 점검: measure problems common in AI songs (harsh ㅅ·ㅈ·ㅊ, a ring that runs through the song,
    a section louder/quieter than its repeats, lows cancelling between left and right, clipping, a cut-off top,
    an abrupt ending, and, when stems gave the vocal's notes, a note sung steadily off its pitch). Writes
    checkup.json; the app lists them as suggestions the user accepts (becomes a mark with a proposed band and
    cards, or the note) or dismisses. Never treat a finding as a decision: tell the user what was
    found and let them listen."""
    from .checkup import checkup as _checkup

    return _checkup(_song(project))


@mcp.tool()
def import_stems(project: str, folder: str, clip_id: str | None = None, mode: str | None = None,
                 clips: dict[str, str] | None = None, provider: str | None = None,
                 tool: str | None = None, terms_url: str | None = None,
                 commercial_cleared: bool = False, sample_locked: bool = False) -> dict:
    """Bring stems from a folder or ZIP into a project (Suno stems, external DAW/commercial WAVs, and MIDI). Match title suffixes or <part>[-<take>].wav|mp3 (parts: vocals,
    backing_vocals, instrumental, drums, bass, guitar [merges complementary electric_guitar + acoustic_guitar], keyboard, percussion, strings, synth, fx, brass,
    woodwinds, other). Each is lined up with the original (delay, level), the better-fitting take of each part is kept,
    near-silent parts are dropped. Set sample_locked=True for lossless external WAV stems that sum cleanly to the mix (verifies uniform lag and residual). Writes stems/ and stems.json; the app shows them as lanes the user can
    hear alone or leave out, and marks can then be fixed on one instrument. Also measures the vocal and bass notes (melody.json, shown as a piano roll).
    Note: commercial_cleared cannot be enabled through MCP; only the desktop UI or CLI may mark commercial clearance."""
    from .stems import import_stems as _import

    if commercial_cleared:
        raise ProjectError(tr("상업 이용 확인(commercial_cleared)은 MCP 에이전트가 아닌 앱이나 CLI에서 사용자가 직접 지정해야 해요."))

    logs: list[str] = []
    source = {k: v for k, v in (
        ("clip_id", clip_id),
        ("mode", mode),
        ("provider", provider),
        ("tool", tool),
        ("terms_url", terms_url),
        ("clips", clips),
    ) if v is not None}
    data = _import(
        _song(project),
        folder,
        source or None,
        sample_locked=True if sample_locked else None,
        log=logs.append,
    )
    data = {**data, "parts": [{k: v for k, v in q.items() if k != "pieces"} for q in data["parts"]]}
    return {**data, "log": logs}


@mcp.tool()
def import_midi(project: str, folder: str) -> dict:
    """Import MIDI transcriptions into the project's piano-roll view (`melody.json`). `folder` may be EITHER:
    - A folder of `<part>.mid` Suno stem transcriptions (moves stem-clock times onto the song timeline).
    - A single multi-track `.mid` / `.midi` file (e.g. NeuralNote v2 or DAW export), split by GM program &
      channel 9 into song-clock parts even without stems.json. Drum tracks are skipped from pitch view."""
    from . import stems as _stems
    from .melody import import_midi as _import

    logs: list[str] = []
    data = _import(_song(project), folder, log=logs.append) or {"tracks": []}
    return {"tracks": [{"part": t["part"], "name": _stems.PARTS.get(t["part"], t["name"]), "source": t["source"], "notes": len(t["notes"])}
                       for t in data["tracks"]], "log": logs}


@mcp.tool()
def separate_local_stems(project: str, mode: str = "vocals", accept_research_weights: bool = False,
                         replace_midi: bool = False, allow_download: bool = False, quality: str = "fast",
                         model: str | None = None) -> dict:
    """Separate the project mix on this computer (MLX on a Mac with Apple silicon, `[ml-mlx]`; elsewhere ONNX
    Runtime, `[ml-onnx]` / `[ml-win]`), sample-locked (`pitch_ok: true`, residual < -100 dB) so the `pitch` card
    works cleanly without doubling. Free (0 Suno credits).
    - mode: "vocals" (Kim MelBand RoFormer, MIT weights since 2026-04-22 #18, trained on ~1,400 tracks incl.
      MUSDB18 & MoisesDB per author #3 -> `dataset_notice`; both runtimes),
      "4stems" (defaults: HTDemucs on MLX; on ONNX Runtime — or MLX with AFTERTAKE_4STEM_BACKEND=hybrid —
      Kim's vocals plus SCNet-large's drums and bass from the rest, `model` "kim-melband-roformer+scnet-large",
      `dataset_notice`; or specify `model`: `"subroformer"` for 48 kHz native 207 MB MIT / MUSDB18-HQ+500-song
      `dataset_notice` SOTA on MLX or ONNX, `"scnet"` for 12.9 MB `scnet-onnx` fast single-stage 4-stem
      `dataset_notice`, `"hybrid"`, or `"htdemucs"`),
      or "6stems" (HTDemucs-6s, MLX only, `author_restricted` #327 + Meta internal CC-BY-NC).
      All local split modes (`vocals`, `4stems`, `6stems`) require prior stored user consent in the app's
      license/dataset notice or via `aftertake-engine models --download <id> --accept-non-commercial-notice`
      (<id>: `kim-melband-roformer`, `kim-melband-roformer-onnx`, `scnet-large-onnx`, `scnet-onnx`, `subroformer`, `htdemucs`, `htdemucs_6s`)
      for every stage model that runs, plus `accept_research_weights=True`. Ask the user before running.
    - model: optional 4stems model override (`"subroformer"`, `"scnet"`, `"hybrid"`, `"htdemucs"`).
    - quality: "fast" (default) or "precise" (more overlap / Demucs shifts, about twice the time).
    - replace_midi: set True to remove stale stem MIDI files from earlier splits.
    - allow_download: False by default; ask before downloading large weights.
    Replacing Suno stems, or more parts than the split makes, keeps the old set in stems/.backup
    (`backup` in the result); restore_stems_backup puts it back."""
    from .stems_local import separate_local_stems as _sep

    logs: list[str] = []
    data = _sep(
        _song(project),
        mode=mode,
        quality=quality,
        model=model,
        accept_research_weights=accept_research_weights,
        replace_midi=replace_midi,
        allow_download=allow_download,
        require_stored_consent=True,
        log=logs.append,
    )
    return {**data, "log": logs}


@mcp.tool()
def restore_stems_backup(project: str) -> dict:
    """Put back the stems a local split replaced (kept in stems/.backup when it replaced Suno stems or more
    parts; stems.json `backup` describes them). Refused when there is none or the song audio changed since.
    The current stems are removed. Ask the user first."""
    from .stems import restore_stems_backup as _restore

    logs: list[str] = []
    data = _restore(_song(project), log=logs.append)
    return {**data, "log": logs}


@mcp.tool()
def transcribe_local(project: str, parts: list[str] | None = None, overwrite_midi: bool = False,
                     allow_download: bool = False) -> dict:
    """Transcribe chord-instrument stems (`keyboard`, `guitar`, `strings`, `synth`, `other`, `bass`; skips
    vocals and drums) locally with Spotify Basic Pitch (`nmp.onnx`, Apache-2.0, `[ml-onnx]`), writing song-clock
    `midi/<part>.mid` files and merging them into `melody.json`."""
    from . import stems as _stems
    from .transcribe import transcribe_stems as _tr_stems

    logs: list[str] = []
    data = _tr_stems(
        _song(project),
        parts=parts,
        allow_download=allow_download,
        overwrite_midi=overwrite_midi,
        log=logs.append,
    ) or {"tracks": []}
    return {"tracks": [{"part": t["part"], "name": _stems.PARTS.get(t["part"], t["name"]), "source": t["source"], "notes": len(t["notes"])}
                       for t in data["tracks"]], "log": logs}


@mcp.tool()
def transcribe_to_beat(audio_path: str, title: str | None = None, tempo: float | None = None,
                       create: bool = True, allow_download: bool = False) -> dict:
    """Turn a hummed or sung audio file into a chord-and-tempo beat sketch (Basic Pitch when cached/ready, else
    SwiftF0 or YIN fallback). When `create=True` (default), creates a new beat project ready to edit in the app."""
    from .transcribe import hum_to_beat as _hum

    res = _hum(audio_path, title=title, tempo=tempo, allow_download=allow_download)
    if create:
        created = B.create_beat(**res["beat_args"])
        return {**res, "project": created}
    return res


@mcp.tool()
def analyze_beats(project: str, force: bool = False, allow_download: bool = False) -> dict:
    """Analyze beats, downbeats, bars, BPM, and musical key on the song's clock and store `tempo.json`.
    Uses Beat This! ONNX (`[ml-onnx]`) when available/downloaded, else pure-NumPy onset + DP beat tracking."""
    from .beats_map import analyze_beats as _analyze

    return _analyze(_song(project), force=force, allow_download=allow_download)


@mcp.tool()
def verify_beat_alignment(song_project: str, beat_project: str) -> dict:
    """Compare a generated song project against its source beat project (BPM delta, 8-bar alignment ratio,
    early vocal entry warning <= 0.2 s)."""
    from .beats_map import verify_beat_alignment as _verify

    bp = _open_project(beat_project)
    if not B.is_beat(bp):
        raise ProjectError(tr("비트 프로젝트가 아니에요: {slug}", slug=bp.root.name))
    return _verify(_song(song_project), bp)


@mcp.tool()
def search_audio(project: str, query: str, limit: int = 8, allow_download: bool = False) -> dict:
    """Search the song locally using LAION CLAP (`[ml-onnx]`, Apache-2.0 weights) for regions matching a free-text
    description (e.g. 'metallic shimmer on chorus', 'breath before verse') and save to suggestions.json."""
    from .semantic import search_audio as _search

    return _search(_song(project), query, limit, allow_download=allow_download)


@mcp.tool()
def import_midi_to_beat(path: str, project: str | None = None, title: str | None = None) -> dict:
    """Import a user-selected SMF 0/1 (.mid/.midi) or Suno part folder as editable clips and drums.
    Supply exactly one of title (new beat) or project (append proposal only, never overwrite beat.json).
    Report the returned approximations to the user."""
    return B.import_midi_to_beat(path, project=_open_project(project) if project is not None else None, title=title)


@mcp.tool()
def export_beat_midi(project: str, out_path: str | None = None) -> dict:
    """Export an AfterTake beat project (`beat.json`) as a standard Type-1 `.mid` file (markers, chords,
    voiced keys, bassline, and channel-9 drums). `out_path` must be a `.mid` file inside `<project>/bases/`
    (defaults to `<project>/bases/beat-<slug>.mid`)."""
    return B.export_beat_midi(_open_project(project), out_path, confine_to_project=True)


@mcp.tool()
def retime_lyrics(project: str, suno_alignment: str) -> dict:
    """Replace the project's lyric word timings with Suno's own alignment (more exact than Whisper, which runs
    early). Get it with the Suno MCP `audio-lyrics-alignment` tool (free) for the clip the user confirmed is this
    song, then pass the result here as a JSON string or a saved file path. The lyric text stays; an alignment
    that matches under 60% of the words is refused as probably another take."""
    logs: list[str] = []
    out = _retime_lyrics(_song(project), suno_alignment, log=logs.append)
    return {**out, "log": logs}


PROFILES: dict[str, tuple[str, ...]] = {
    "core": (
        "list_projects", "get_project", "get_marks", "get_requests", "get_lyrics", "get_selection",
        "add_candidate", "add_marks", "check_candidates", "find_similar", "compare_similarity", "render_chain",
        "find_donors", "extract_region", "remove_candidate", "checkup", "make_master", "codec_preview",
    ),
    "beat": (
        "list_projects", "get_beat", "create_beat", "propose_beat", "import_midi_to_beat", "export_beat_midi",
        "transcribe_to_beat", "analyze_beats", "verify_beat_alignment",
    ),
    "studio": (
        "list_projects", "get_project", "import_song", "import_stems", "separate_local_stems",
        "restore_stems_backup", "import_midi", "transcribe_local", "transcribe_to_beat", "analyze_beats",
        "verify_beat_alignment", "search_audio", "find_similar", "compare_similarity", "checkup", "retime_lyrics",
        "make_master", "import_midi_to_beat", "export_beat_midi",
    ),
    "full": tuple(_REGISTERED_TOOLS),
}


def build_server(profile: str = "full") -> MCPServer:
    """Build an MCPServer exposing a named tool profile (`full`, `core`, `beat`, `studio`)."""
    if profile not in PROFILES:
        raise ProjectError(
            tr("지원하지 않는 MCP 프로파일이에요: {profile} ({names} 중 하나)",
               profile=profile, names=", ".join(PROFILES))
        )
    if profile == "full":
        return mcp
    srv = MCPServer("aftertake", instructions=mcp.instructions)
    for name in PROFILES[profile]:
        fn = _REGISTERED_TOOLS[name]
        srv.add_tool(fn)  # type: ignore[arg-type]
    return srv


def run(profile: str = "full") -> None:
    global _ACTIVE_PROFILE, _SERVER_RUNNING
    srv = build_server(profile)
    _ACTIVE_PROFILE = profile
    _SERVER_RUNNING = True
    _record_mcp_seen("server_start", profile=profile)
    srv.run()
