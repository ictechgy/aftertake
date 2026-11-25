"""stdio MCP server: lets an AI coding tool (Claude Code, Codex, Grok, ...) read what the user pointed at in AfterTake and hand back candidates."""
from __future__ import annotations

import functools
from datetime import datetime

from mcp.server.mcpserver import MCPServer
from mcp.server.mcpserver.exceptions import ToolError

from . import ai_marks as AM
from . import candidates as C
from .melody import name as name_of_pitch
from .importer import import_song as _import_song
from .importer import retime_lyrics as _retime_lyrics
from . import beat as B
from .messages import t as tr
from .project import Project, ProjectError, list_projects as _list, read_json

mcp = MCPServer(
    "aftertake",
    instructions=(
        "AfterTake is the user's macOS app for refining Suno songs. Rules first: work only on the files these "
        "tools return; never edit the original song folder or open the user's local media folders; ask the user "
        "before anything that spends Suno credits; never write marks.json or app.json (the app owns them). "
        "The user marks spots (마커) on a lyric-aligned timeline: kind (noise, beat, melody, ending, other), a "
        "note, and optionally a band (fmin/fmax Hz), a stem, a picked note (pitch, pitch_part) and harmonics. "
        "Times are seconds in the project's audio.wav. To propose a fix, render a WAV and call add_candidate "
        "with mark_id; the user compares it with the original in the app and chooses. When the user asks you to "
        "mark or fix a spot that has no marker, make it with add_marks (findings you were not asked about stay "
        "suggestions). Fix numbers count from 1 per marker: '3번 수정본' is fix 3 of the marker the user means "
        "(get_selection open_mark if unsaid). Keep what `keep` lists "
        "(melody and timing): prefer local processing over regenerating with Suno. '요청한 곳 고쳐 줘' or "
        "'부탁한 곳 고쳐 줘' means get_requests: fix those marks, skipping any with a candidate made after the "
        "request unless asked again. Prefer one recipe at three strengths (group + strength soft/normal/hard). "
        "add_candidate reports `melody`: kept false means notes moved or a sound was added (`differs`): make it "
        "gentler before saying it is ready. `melody.removed` is where a sound was taken out: right when the mark "
        "asks to remove a sound (tell the user to check it with 차이 듣기), too much otherwise. `seams` are sudden "
        "jumps the original lacks: hints to check. Candidates with `archived: true` are rejected tries. "
        "For common defects, draft with render_chain using the app's effects (직접 수정; its docstring lists "
        "them): the user can open the draft and adjust it. tonal notches tones that stay at one frequency (hum, "
        "whine, Suno's whistle); attenuate (기준만큼 줄이기) only turns down what stands above the clean stretches "
        "around the mark (needs a band) or above the same lyric in another repetition (find_donors). A mark's "
        "`harmonics` keeps the effects but declick and tonal on the note's partials or between them. find_similar finds more places "
        "like a mark (for a whistle, the same tone). A band mark: fix only the band (extract_region gives "
        "band_path; add_candidate band_only=true). A `stem` mark is fixed on that instrument only. A `pitch` "
        "mark is one note of `pitch_part` (10 ms before to 40 ms after it). Stems: the user may ask you to split "
        "with the Suno MCP audio-stems-create (two: 10 credits, twelve: 50); confirm the clip ID and cost first, "
        "save <part>-<take>.wav outside the project and call import_stems. Notes: see import_midi. make_master "
        "(완성본) only when asked: export_dir only for a folder the user named; pass on get_project `master` "
        "warnings. codec_preview (완성본 → 코덱 미리듣기) only when asked; pass on any decoded peak over full scale. "
        "A project of kind beat is a beat laid down in the app: read get_beat (it says how to make a song from it)."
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


@mcp.tool()
def list_projects() -> list[dict]:
    """AfterTake projects: slug, title, duration, number of marks and candidates."""
    out = []
    for d in _list():
        p = Project(d)
        m = p.meta
        if B.is_beat(p):
            try:
                doc = read_json(p.root / "beat.json") or {}
                bars = sum(int(s.get("bars", 0)) for s in doc.get("sections", []))
                out.append({"slug": m["slug"], "title": m["title"], "kind": "beat", "tempo": doc.get("tempo"),
                            "bars": bars})
            except (ValueError, TypeError, AttributeError):
                out.append({"slug": m["slug"], "title": m["title"], "kind": "beat", "unreadable": True})
            continue
        out.append({"slug": m["slug"], "title": m["title"], "kind": "song", "duration": m["duration"],
                    "marks": len(p.marks), "candidates": len(p.candidates)})
    return out


@mcp.tool()
def get_project(project: str) -> dict:
    """Everything about one project: audio path (absolute), sample rate, lyric lines with times, marks with the
    lyric words around them (as get_marks gives them: `number` is the 마커 N the user says), candidates (each
    with its fix `number`, counted per marker) and what the user is doing in the app right now (`app_session`,
    as get_selection gives it). A beat project gives what get_beat gives."""
    p = Project.open(project)
    if B.is_beat(p):
        return B.summary(p)
    m = p.meta
    marks = _marks(p)
    return {
        "slug": m["slug"], "title": m["title"], "folder": str(p.root), "audio_path": str(p.audio_path),
        "sample_rate": m["sample_rate"], "channels": m["channels"], "duration": m["duration"],
        "source_song_dir": m["source"]["song_dir"],
        "lyrics_source": p.lyrics.get("source"),
        "lyrics_offset": p.lyrics_offset,
        "lines": [{"n": i, "text": ln["text"], "start": round(ln["start"] + p.lyrics_offset, 3),
                   "end": round(ln["end"] + p.lyrics_offset, 3)}
                  for i, ln in enumerate(p.lyrics.get("lines", []), 1)],
        "marks": marks,
        "candidates": _candidates(p),
        "stems": _stems_summary(p),
        "master": _master_summary(p),
        "app_session": _session(p, marks),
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
            "checks": m.get("checks"), "settings": m["inputs"]["settings"],
            "codec": _codec_summary(status_codec(p, m["file"]))}


def status_codec(p: Project, master_file: str) -> dict | None:
    """The preview as it stands against that 완성본 file (the one this answer reports)."""
    from .codec import status

    return status(p, master_file)


def _codec_summary(c: dict | None) -> dict | None:
    if c is None:
        return None
    return {"out_of_date": c["out_of_date"], "created": c["created"], "master_tp": c.get("master_tp"),
            "versions": [{k: v.get(k) for k in ("preset", "service", "codec", "kbps", "encoder", "peak_db", "tp",
                                                "i", "overs")} for v in c["versions"]],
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
    clips = (data.get("source") or {}).get("clips") or {}
    notes = {t["part"]: (t["source"], len(t["notes"]))
             for t in (read_json(p.root / "melody.json") or {}).get("tracks", [])}
    return [{**{k: q.get(k) for k in ("part", "name", "file", "fix", "mag_r", "gain", "lag", "take", "silent")},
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
    dirs = [_song(project).root] if project else _list()
    out = []
    for d in dirs:
        p = Project(d)
        if B.is_beat(p):
            continue
        reqs = _requests(p)
        if reqs:
            out.append({"project": p.meta["slug"], "title": p.meta["title"], "marks": reqs})
    return out


def _song(project: str) -> Project:
    """A song project: a beat has no audio, marks or fixes of its own (get_beat reads it)."""
    p = Project.open(project)
    if B.is_beat(p):
        raise ProjectError(tr("비트 프로젝트예요. get_beat으로 읽어 주세요: {slug}", slug=p.root.name))
    return p


@mcp.tool()
def get_beat(project: str) -> dict:
    """A beat the user laid down in the app (project kind "beat"): tempo, swing, key, the sections in order (name,
    bars, start bar, start/end seconds, one chord per bar with holds filled in, which drums play, whether keys
    and bass play), and the beat files saved from it (`bases`, newest first: the WAV to upload to Suno and the
    beat it was made from). Song tools refuse a beat; beat.json is the app's (never write it).

    To make a song from it when asked: the user saves the beat file in the app (비트 파일 저장). Upload the
    newest base with the official Suno MCP (audio-upload-create, send the file, audio-upload-complete), then
    make the song with the user's lyrics, style and voice, writing lyrics to these sections' bars and times
    (a rap line usually fills a bar). Cover (audio-covers-create, audio_influence 0.85 unless the user says how
    closely to follow) re-plays the beat: tempo and form hold, the sound is new, the song can come out shorter.
    Extend (audio-extensions-create) keeps the beat as it is up to a section boundary (the end of the intro by
    default) and continues from there; audio-full-song joins it. Add vocal (audio-create, the upload in
    reference_audio_ids, a description naming it by title) keeps the beat's own audio, turned down, under a
    new layer of voice and instruments. With a clean beat the user found all three keep the beat alive."""
    return B.summary(Project.open(project))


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
    bare "3번 수정본" means. `open`: the app has this song open. `caps`: what this app build supports
    ("ai_marks", "numbers"); empty for an older build."""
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
def find_similar(project: str, mark_id: str, limit: int = 12) -> dict:
    """비슷한 곳 찾기: search the whole song for sounds like the one at a mark (a 「칙」, a click, a burst of
    shimmer; marks up to 1 s). Results are saved for the app, which shows them as suggestions the user
    accepts as marks or dismisses; they are not marks yet. Returns {template: [s, e] (the sound used),
    suggestions: [{id, start, end, score}]}, best first. score ranks similarity; it is not a probability,
    and some suggestions will be other sounds that stand out the same way (sibilants, cymbals). Use it when
    the user asks for it or says a defect repeats; tell the user to check the suggestions in the app.
    A mark whose tonal effect is on (in its chain in marks.json, set by the user) is searched as the tone
    that effect finds there (a whistle): the places where that same frequency stands out (algorithm "tone-v1",
    `tone_hz` in the result; any length)."""
    from .similar import find_similar as _find

    return _find(_song(project), mark_id, limit)


@mcp.tool()
def render_chain(project: str, mark_id: str, chain: list[dict], label: str = "AI 초안") -> dict:
    """Draft a fix with the app's processing cards (직접 수정). chain: [{kind, on, amount, ...}], kind one of
    declick (클릭 제거: pulls down what jumps above the sound on both sides, at the marked spot only),
    tonal (고정음 제거: notches at up to 3 tones that stay at one frequency while the music moves: hum, whine,
    Suno's whistle. Without a band it looks above 1 kHz (and below 80 Hz); a tone that comes and goes is cut
    only in the frames where it stands out, and only when the sung pitch (melody.json from stems, or a picked
    note) shows it is no partial of the note, else it is left and named in the candidate's `tones.left`. A
    tone standing out through nearly all of the mark +-2 s is cut throughout without that test, so in a song
    without stems a note held that long can lose a partial (listed in `tones.cut`). A band makes it take any
    tone in the band),
    attenuate (기준만큼 줄이기: inside the mark, turns down only what stands above a reference, never up. "ref":
    "near" compares with the clean stretches just before and after and needs a band on the mark; "repeat"
    compares with the same lyric moment in another repetition, "offset" seconds away (from find_donors; left
    out, the best one is picked and recorded as the candidate's `donor`)),
    denoise (노이즈 제거: ffmpeg afftdn), deess (디에서: 5-10 kHz down where it jumps above the voice's body,
    at the marked syllable only), deshimmer (쇳소리 제거: cuts narrow peaks above 4 kHz or in the band),
    eq (the mark's band, or above 6 kHz, turned down by up to 12 dB). amount 0-1 (0.3 gentle, 0.5 normal,
    0.8 strong). They always run in that order; with a band, only the change inside it is kept; with the
    mark's `harmonics` ("partials" / "gaps"), only the change on the note's partials / between them (declick
    and tonal are left out of that, and on a stem mark with declick on nothing is masked). On a `stem` mark only
    declick, deess and deshimmer run: a draft with another effect on is refused.
    It becomes a candidate of its own with `chain`; the app shows "이펙트로 열기" so the user can take it as
    the starting point and adjust it. label: short Korean, plain words (e.g. "AI 초안: 칙 줄임").
    Returns the candidate (with its fix `number` and the melody check), like add_candidate. The mark's own
    cards (`chain` in get_marks) are the user's; read them, never assume they are yours."""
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
def make_master(project: str, export_dir: str | None = None, rebuild: bool = False) -> dict:
    """Make the 완성본 (finished song) from the fixes the user chose on the marks, with the app's settings
    (song pass, loudness). Only when the user asks. It is rebuilt when missing, out of date or `rebuild`.
    `export_dir`: a folder the user named; writes <title>-<date>/ there with the WAV, lyrics (TXT, LRC, TTML)
    and how it was made. Returns the master's summary (and the export folder)."""
    from .master import build, export, status

    p = _song(project)
    if export_dir:
        if rebuild:
            build(p)
        r = export(p, export_dir)
        return {"export_folder": r["folder"], "files": r["files"], "master": _master_summary(p)}
    st = status(p)
    if st is None or st["out_of_date"] or rebuild:
        build(p)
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
    """Make a project from a song folder with song.md and audio.wav (copies audio; the song folder is only read). Only for songs
    the user named. suno_words: optional path to a saved Suno audio-lyrics-alignment JSON for word timings."""
    logs: list[str] = []
    d = _import_song(song_dir, suno_words, log=logs.append)
    return {"project": d.name, "folder": str(d), "log": logs}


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
                 clips: dict[str, str] | None = None) -> dict:
    """Bring Suno stems into a project: every file in `folder` named <part>[-<take>].wav|mp3 (parts: vocals,
    backing_vocals, instrumental, drums, bass, guitar, keyboard, percussion, strings, synth, fx, brass,
    woodwinds). Each is lined up with the original (delay, level), the better-fitting take of each part is kept,
    near-silent parts are dropped. Writes stems/ and stems.json; the app shows them as lanes the user can
    hear alone or leave out, and marks can then be fixed on one instrument. Returns, per part, the delay,
    level, whether its loudness follows the song well enough to fix on (`fix`, from `mag_r`), and how much of the mix the kept stems leave
    unexplained (`leftover_db`). Also measures the vocal and bass notes (melody.json, shown as a piano roll).
    clips: each file's Suno clip id ({"vocals-1.wav": "<audio_id>", ...}, from audio-stems-create), so the
    kept take's clip can later be transcribed with audio-midi (see import_midi). After a twelve split, adding
    the vocals take of an earlier two split as another take (vocals-3.wav ...) lets the take picker keep the
    one that follows the song best."""
    from .stems import import_stems as _import

    logs: list[str] = []
    source = {"clip_id": clip_id, "mode": mode, **({"clips": clips} if clips else {})}
    data = _import(_song(project), folder, source, log=logs.append)
    data = {**data, "parts": [{k: v for k, v in q.items() if k != "pieces"} for q in data["parts"]]}
    return {**data, "log": logs}


@mcp.tool()
def import_midi(project: str, folder: str) -> dict:
    """Bring Suno MIDI transcriptions of the project's stems in, for the piano-roll view (음표). `folder` holds
    <part>.mid files (vocals.mid, keyboard.mid, guitar.mid ...), each made with the Suno MCP `audio-midi` from
    the clip of the take the project kept (get_project stems[].clip_id: free for a Get Stems stem on Premier).
    Times are moved onto the song with the stem's alignment. Drum tracks are left out. View only: nothing
    changes the sound. Never transcribe the whole song with audio-midi (10 credits) without asking.
    import_stems already measures the vocal and bass notes; this adds every pitched part (chords too).
    Returns the parts with notes and how they were found."""
    from .melody import import_midi as _import

    logs: list[str] = []
    data = _import(_song(project), folder, log=logs.append) or {"tracks": []}
    return {"tracks": [{"part": t["part"], "name": t["name"], "source": t["source"], "notes": len(t["notes"])}
                       for t in data["tracks"]], "log": logs}


@mcp.tool()
def retime_lyrics(project: str, suno_alignment: str) -> dict:
    """Replace the project's lyric word timings with Suno's own alignment (more exact than Whisper, which runs
    early). Get it with the Suno MCP `audio-lyrics-alignment` tool (free) for the clip the user confirmed is this
    song, then pass the result here as a JSON string or a saved file path. The lyric text stays; an alignment
    that matches under 60% of the words is refused as probably another take."""
    logs: list[str] = []
    out = _retime_lyrics(_song(project), suno_alignment, log=logs.append)
    return {**out, "log": logs}


def run() -> None:
    mcp.run()
