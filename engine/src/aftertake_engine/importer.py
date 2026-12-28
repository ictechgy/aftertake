"""Import a song folder or Suno ZIP as a copy in an AfterTake project."""
from __future__ import annotations

import json
import math
import os
import re
import shutil
import stat
import tempfile
import unicodedata
import zipfile
from contextlib import contextmanager, suppress
from pathlib import Path, PurePosixPath, PureWindowsPath

from . import _os
from . import lyrics as L
from . import stems
from .messages import t as tr
from .project import SCHEMA_VERSION, Project, ProjectError, audio_duration, file_lock, now_iso, probe, projects_root, read_json, safe_project_path, write_json
from .songfile import Song, parse_song

AUDIO_EXTENSIONS = stems.STEM_EXTENSIONS

# Suno section tags -> the names the app shows. Style tags like [Soft, Intimate] are not sections.
_SECTIONS = [("final chorus", "마지막 후렴"), ("pre-chorus", "프리코러스"), ("prechorus", "프리코러스"),
             ("post-chorus", "후렴 뒤"), ("chorus", "후렴"), ("hook", "후렴"), ("refrain", "후렴"),
             ("verse", "절"), ("bridge", "브릿지"), ("intro", "전주"), ("outro", "후주"), ("interlude", "간주"),
             ("solo", "간주"), ("break", "간주")]


def _section_name(tag: str) -> str | None:
    t = tag.strip().strip("[]").strip().casefold()
    for key, name in _SECTIONS:
        if t.startswith(key) or (key == "solo" and t.endswith("solo")):
            if name == "절":
                num = re.search(r"\d+", t)
                return f"{num.group()}절" if num else "절"
            return name
    return None


def line_sections(lyrics_text: str) -> list[str | None]:
    """The section of each display line (same order as lyrics.lyric_lines): the last section tag above it."""
    out, current = [], None
    for ln in lyrics_text.splitlines():
        if not ln.strip():
            continue
        if L._TAG_LINE.match(ln):
            current = _section_name(ln) or current
            continue
        out.append(current)
    return out


def line_stanzas(lyrics_text: str) -> list[int]:
    """The stanza of each display line (same order as lyrics.lyric_lines): a new one after a blank line or a
    tag line. The export's lyric files keep the song's own stanzas this way (a section can hold two)."""
    out: list[int] = []
    k, fresh = 0, False
    for ln in lyrics_text.splitlines():
        if not ln.strip() or L._TAG_LINE.match(ln):
            fresh = True
            continue
        if fresh and out:
            k += 1
        fresh = False
        out.append(k)
    return out


def stanzas_for(project, lines: list[str]) -> list[int] | None:
    """Stanzas from the project's song.md when its lyric lines are the project's lines, else None."""
    try:
        song = parse_song((Path(project.meta["source"]["song_dir"]) / "song.md").read_text(encoding="utf-8"))
    except (OSError, KeyError, ValueError):
        return None
    st = line_stanzas(song.lyrics)
    return st if L.lyric_lines(song) == lines and len(st) == len(lines) else None


def _sections_for(project, lines: list[str]) -> list[str | None] | None:
    """Sections from the project's song.md when its lyric lines are the project's lines, else None."""
    try:
        song = parse_song((Path(project.meta["source"]["song_dir"]) / "song.md").read_text(encoding="utf-8"))
    except (OSError, KeyError, ValueError):
        return None
    secs = line_sections(song.lyrics)
    return secs if L.lyric_lines(song) == lines and len(secs) == len(lines) else None


def _transcript_units(words: list[dict], cap_onsets: bool) -> tuple[list[str], list[float], list[float]]:
    """Jamo units with per-unit times, as in lyrics.align_lines."""
    units, t0s, t1s = [], [], []
    for w in words:
        u = L.match_units(w["w"])
        if not u:
            continue
        s, e = float(w["s"]), float(w["e"])
        if cap_onsets:
            s = max(s, e - (L.WORD_SLACK + L.WORD_PER_SYLLABLE * L._syllables(w["w"])))
        step = max(e - s, 0.0) / len(u)
        for q, ch in enumerate(u):
            units.append(ch)
            t0s.append(s + step * q)
            t1s.append(s + step * (q + 1))
    return units, t0s, t1s


def word_timings(lines: list[str], transcript: list[dict], line_spans: list[tuple[float, float]] | None,
                 duration: float, cap_onsets: bool) -> list[dict]:
    """Every lyric word gets {w, s, e, est}. Words matched in the transcript keep its times; the rest are
    spread over the gap they sit in by letter count and flagged `est`.

    `line_spans` (from a hand-checked lyrics.lrc) win over the transcript for where a line sits: a matched
    word outside its line's span (±0.6 s) is treated as unmatched.
    """
    units, t0s, t1s = _transcript_units(transcript, cap_onsets)
    lyric_words = [ln.split(" ") for ln in lines]
    flat, owner = [], []
    for li, ws in enumerate(lyric_words):
        for wi, w in enumerate(ws):
            u = L.match_units(w)
            flat.extend(u)
            owner.extend([(li, wi)] * len(u))
    matched = L._align(flat, units) if flat and units else [None] * len(flat)

    hits: dict[tuple[int, int], list[int]] = {}
    total: dict[tuple[int, int], int] = {}
    for pos, j in enumerate(matched):
        total[owner[pos]] = total.get(owner[pos], 0) + 1
        if j is not None:
            hits.setdefault(owner[pos], []).append(j)

    if line_spans is None:  # line spans from the matched words, interpolated where needed
        timed = L.align_lines(lines, transcript, duration, cap_onsets=cap_onsets)
        line_spans = [(t.start, t.end) for t in timed]

    out = []
    for li, ws in enumerate(lyric_words):
        ls, le = line_spans[li]
        row: list[dict | None] = []
        for wi, w in enumerate(ws):
            h = hits.get((li, wi), [])
            n = total.get((li, wi), 0)
            if n and len(h) / n >= 0.5:
                s, e = t0s[h[0]], t1s[h[-1]]
                if s >= ls - 0.6 and e <= le + 0.6:
                    s = min(max(s, ls), le)          # clamp both ends into the line: never s > e
                    e = min(max(e, s), le)
                    row.append({"w": w, "s": s, "e": e, "est": False})
                    continue
            row.append(None)
        # enforce order among matched words by start time (drop any that go backwards)
        last = ls
        for k, r in enumerate(row):
            if r is not None:
                if r["s"] < last - 1e-3:
                    row[k] = None
                else:
                    last = r["s"]
        # a matched word ends no later than the next matched word starts
        prev = None
        for r in row:
            if r is not None:
                if prev is not None:
                    prev["e"] = min(prev["e"], r["s"])
                prev = r
        # fill gaps between matched neighbours, never past them
        k = 0
        while k < len(row):
            if row[k] is not None:
                k += 1
                continue
            j = k
            while j < len(row) and row[j] is None:
                j += 1
            lo = row[k - 1]["e"] if k > 0 else ls
            hi = row[j]["s"] if j < len(row) else le
            if j == len(row) and hi - lo < 0.05 * (j - k):
                hi = lo + 0.05 * (j - k)   # trailing words may run a little past the line end
            hi = max(hi, lo)
            weights = [max(1, sum(ch.isalnum() for ch in ws[q])) for q in range(k, j)]
            t, step = lo, (hi - lo) / sum(weights)
            for q, wt in zip(range(k, j), weights):
                row[q] = {"w": ws[q], "s": t, "e": t + wt * step, "est": True}
                t += wt * step
            k = j
        for r in row:
            r["s"], r["e"] = round(r["s"], 3), round(r["e"], 3)
        out.append({"text": lines[li], "start": round(ls, 3), "end": round(le, 3), "words": row})
    return out


def _lrc_spans(lrc_text: str, lines: list[str], duration: float) -> list[tuple[float, float]] | None:
    """Line spans from lyrics.lrc when its lyric cues match song.md's lines one to one."""
    cues = L.parse_lrc(lrc_text)
    key = lambda s: "".join(L.match_units(s))  # noqa: E731
    lyric_cues = [(i, c) for i, c in enumerate(cues) if c.text]
    if len(lyric_cues) != len(lines) or any(key(c.text) != key(ln) for (_, c), ln in zip(lyric_cues, lines)):
        return None
    spans = []
    for i, c in lyric_cues:
        nxt = cues[i + 1].start if i + 1 < len(cues) else duration
        spans.append((c.start, nxt))
    return spans


MAX_SLUG = 80          # a project folder name: Windows paths stop at 260 characters, and files go inside it


def _slug(song_dir: Path) -> str:
    """A project folder name from a song folder or file name: composed Unicode (NFC), letters, digits, `_`
    and `-` only, at most MAX_SLUG long, and never a Windows device name (`con` becomes `con-song`)."""
    name = unicodedata.normalize("NFC", song_dir.name)
    slug = re.sub(r"[^\w\-]+", "-", name).strip("-")[:MAX_SLUG].strip("-") or "song"
    return f"{slug}-song" if _os.reserved_name(slug) else slug


_UTF8_BOM = b"\xef\xbb\xbf"


def _strip_utf8_bom(raw: bytes) -> bytes:
    """Strip at most one leading UTF-8 BOM so double-BOM inputs remain invalid."""
    return raw[len(_UTF8_BOM):] if raw.startswith(_UTF8_BOM) else raw


def _read_exact_prefix(fh, n: int) -> bytes:
    chunks: list[bytes] = []
    remaining = n
    while remaining > 0:
        chunk = fh.read(remaining)
        if not chunk:
            break
        chunks.append(chunk)
        remaining -= len(chunk)
    return b"".join(chunks)


def _write_bytes_atomic(path: Path, data: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        _os.publish_mode(tmp)
        _os.replace(tmp, path)
    except BaseException:
        Path(tmp).unlink(missing_ok=True)
        raise


def _write_text_atomic(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as f:      # LF on Windows too
            f.write(text)
        _os.publish_mode(tmp)
        _os.replace(tmp, path)
    except BaseException:
        Path(tmp).unlink(missing_ok=True)
        raise


MAX_ZIP_FILES = 512
MAX_ZIP_BYTES = 4 * 1024**3
MAX_ZIP_RATIO = 200
MAX_ARCHIVE_FILES = 2048
MAX_ARCHIVE_JSON_BYTES = 32 * 1024 * 1024
ARCHIVE_CORE_JSON_LIMIT = 4 * 1024 * 1024
MAX_SIBLING_META_BYTES = 1 * 1024 * 1024

ARCHIVE_FORMAT = "aftertake-project-archive"
ARCHIVE_MANIFEST = "aftertake-archive.json"
ARCHIVE_EXTENSION = ".aftertake"
ARCHIVE_ROOT_JSONS = frozenset({
    "project.json", "lyrics.json", "suno-alignment.json", "marks.json", "ai_marks.json",
    "candidates.json", "app.json", "suggestions.json", "donors.json", "checkup.json",
    "stems.json", "melody.json", "tempo.json", "master.json", "beat.json", "beat_proposals.json",
})
ARCHIVE_SUBDIRS = frozenset({"candidates", "stems", "midi", "bases", "samples", "recordings"})
ARCHIVE_STORED_EXTS = frozenset({".wav", ".flac", ".mp3", ".m4a", ".aif", ".aiff", ".ogg", ".opus", ".f32"})
LYRICS_EXTENSIONS = frozenset({".lrc", ".srt", ".txt", ".md", ".json"})


def _read_bounded_json(path: Path, max_bytes: int) -> dict | None:
    if _os.probe_path(path) != "file":
        return None
    try:
        with path.open("rb") as f:
            raw = f.read(max_bytes + 1)
    except OSError:
        return None
    if len(raw) > max_bytes:
        return None
    try:
        data = L._strict_json_loads(raw.decode("utf-8-sig"))
    except (UnicodeDecodeError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def _is_valid_portable_slug(value: object) -> str | None:
    if not isinstance(value, str):
        return None
    slug_s = _os.nfc(value.strip())
    if (not slug_s or slug_s in (".", "..") or Path(slug_s).name != slug_s or "/" in slug_s or "\\" in slug_s
            or "\x00" in slug_s or not _os.portable_name(slug_s)):
        return None
    return slug_s


def _is_single_portable_filename(value: object) -> str | None:
    if not isinstance(value, str):
        return None
    raw = value.strip()
    if not raw or "\x00" in raw or "/" in raw or "\\" in raw or ":" in raw or raw in (".", ".."):
        return None
    if not _os.portable_name(raw):
        return None
    return _os.nfc(raw)


def _is_project_archive_zip(archive: Path) -> bool:
    if _os.probe_path(archive) != "file":
        return False
    try:
        with zipfile.ZipFile(archive) as z:
            return ARCHIVE_MANIFEST in z.namelist()
    except (zipfile.BadZipFile, OSError):
        return False


def _read_archive_json(zf: zipfile.ZipFile, info: zipfile.ZipInfo, max_bytes: int = MAX_ARCHIVE_JSON_BYTES) -> dict:
    if info.file_size > max_bytes:
        raise ProjectError(tr("프로젝트 파일 안의 JSON이 너무 커요: {name}", name=info.orig_filename))
    with zf.open(info, "r") as fh:
        raw = fh.read(max_bytes + 1)
    if len(raw) > max_bytes:
        raise ProjectError(tr("프로젝트 파일 안의 JSON이 너무 커요: {name}", name=info.orig_filename))
    try:
        data = L._strict_json_loads(_strip_utf8_bom(raw).decode("utf-8"))
    except (UnicodeDecodeError, ValueError) as exc:
        raise ProjectError(tr("프로젝트 파일 안의 JSON을 읽지 못했어요: {name}", name=info.orig_filename)) from exc
    if not isinstance(data, dict):
        raise ProjectError(tr("프로젝트 파일 안의 JSON을 읽지 못했어요: {name}", name=info.orig_filename))
    return data


def _bundle_lyrics_json(files: list[Path], audio: Path) -> Path | None:
    stem_target = f"{_os.nfc(audio.stem).casefold()}.lyrics.json"
    jsons = [p for p in files if p.suffix.casefold() == ".json"]
    for wanted in (stem_target, "lyrics.json"):
        match = next((p for p in jsons if _os.nfc(p.name).casefold() == wanted), None)
        if match is not None:
            return match
    return None


def _bundle_project_json(files: list[Path], audio: Path) -> tuple[Path | None, dict | None]:
    from .project import json_int

    proj = next((p for p in files if _os.nfc(p.name).casefold() == "project.json"), None)
    if proj is None:
        return None, None
    data = _read_bounded_json(proj, MAX_SIBLING_META_BYTES)
    if not data or data.get("kind") == "beat":
        return None, None
    if "schema_version" in data and json_int(data["schema_version"], SCHEMA_VERSION, SCHEMA_VERSION) != SCHEMA_VERSION:
        return None, None
    audio_name = _is_single_portable_filename(data.get("audio"))
    if audio_name is None or audio_name.casefold() != _os.nfc(audio.name).casefold():
        return None, None
    return proj, data


def _probe_checked(path: Path, expected: str, *, required: bool = False) -> bool:
    """Probe `path` strictly: treat link/error as failures instead of silently skipping."""
    kind = _os.probe_path(path)
    if kind == "link":
        raise ProjectError(tr("심볼릭 링크는 다룰 수 없어요: {path}", path=path))
    if kind == "error":
        raise ProjectError(tr("프로젝트 파일을 읽지 못했어요: {path}", path=path))
    if kind == "missing":
        if required:
            raise ProjectError(tr("프로젝트 파일을 읽지 못했어요: {path}", path=path))
        return False
    if kind != expected:
        raise ProjectError(tr("프로젝트 파일을 읽지 못했어요: {path}", path=path))
    return True


def _validate_step_hits(hits_obj: object) -> bool:
    from .project import json_int

    if not isinstance(hits_obj, dict):
        return False
    for track_id, items in hits_obj.items():
        if not isinstance(track_id, str) or not isinstance(items, list):
            return False
        for hit in items:
            if not isinstance(hit, dict):
                return False
            if json_int(hit.get("step"), 0) is None:
                return False
            vel = hit.get("vel")
            if not (isinstance(vel, (int, float)) and not isinstance(vel, bool) and math.isfinite(float(vel))):
                return False
            for opt_num in ("offset", "prob"):
                ov = hit.get(opt_num)
                if ov is not None and not (isinstance(ov, (int, float)) and not isinstance(ov, bool) and math.isfinite(float(ov))):
                    return False
            rat = hit.get("ratchet")
            if rat is not None and json_int(rat, 1) is None:
                return False
    return True


def _read_bounded_bytes(path: Path, max_bytes: int) -> bytes:
    """Read at most `max_bytes` from a regular file, failing on link, error, or oversize."""
    if not _probe_checked(path, "file", required=True):
        raise ProjectError(tr("프로젝트 파일을 읽지 못했어요: {path}", path=path))
    try:
        with path.open("rb") as fh:
            raw = fh.read(max_bytes + 1)
    except OSError as exc:
        raise ProjectError(tr("프로젝트 파일을 읽지 못했어요: {path}", path=path)) from exc
    if len(raw) > max_bytes:
        raise ProjectError(tr("프로젝트 파일 안의 JSON이 너무 커요: {name}", name=path.name))
    return raw


def _serialize_bounded_json(doc: dict, name: str, limit: int) -> bytes:
    """Serialize JSON with pretty indent when within `limit`, falling back to compact before failing."""
    pretty = (json.dumps(doc, ensure_ascii=False, indent=2) + "\n").encode("utf-8")
    if len(pretty) <= limit:
        return pretty
    compact = (json.dumps(doc, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8")
    if len(compact) <= limit:
        return compact
    raise ProjectError(tr("프로젝트 파일 안의 JSON이 너무 커요: {name}", name=name))


def _validate_beat_archive_doc(doc: dict, archive: Path) -> None:
    """Verify required BeatDocument contract fields (including nested hits/chords/instruments/clips)."""
    from .project import json_int

    def _fail() -> None:
        raise ProjectError(tr("AfterTake 프로젝트 파일(.aftertake)의 beat.json 형식이 올바르지 않아요: {path}", path=archive))

    def _is_finite_num(v: object) -> bool:
        return isinstance(v, (int, float)) and not isinstance(v, bool) and math.isfinite(float(v))

    def _check_opt_num(obj: dict, field: str) -> None:
        val = obj.get(field)
        if val is not None and not _is_finite_num(val):
            _fail()

    def _check_nonnull_num(obj: dict, field: str) -> None:
        if field in obj and not _is_finite_num(obj[field]):
            _fail()

    def _check_opt_str(obj: dict, field: str) -> None:
        val = obj.get(field)
        if val is not None and not isinstance(val, str):
            _fail()

    def _check_nonnull_str(obj: dict, field: str) -> None:
        if field in obj and not isinstance(obj[field], str):
            _fail()

    def _check_opt_bool(obj: dict, field: str) -> None:
        val = obj.get(field)
        if val is not None and not isinstance(val, bool):
            _fail()

    def _validate_channel_eq(obj: object) -> None:
        if not isinstance(obj, dict):
            _fail()
        for nk in ("hp_hz", "low_db", "low_hz", "mid_db", "mid_hz", "mid_q", "high_db", "high_hz"):
            _check_opt_num(obj, nk)
        _check_opt_bool(obj, "bypass")

    def _validate_channel_comp(obj: object) -> None:
        if not isinstance(obj, dict):
            _fail()
        for nk in ("threshold_db", "ratio", "attack_ms", "release_ms", "makeup_db"):
            _check_opt_num(obj, nk)
        _check_opt_str(obj, "sidechain_source")
        _check_opt_bool(obj, "bypass")

    if json_int(doc.get("schema_version"), SCHEMA_VERSION, SCHEMA_VERSION) != SCHEMA_VERSION:
        _fail()
    tempo = doc.get("tempo")
    swing = doc.get("swing")
    if not _is_finite_num(tempo) or float(tempo) <= 0.0:
        _fail()
    if not _is_finite_num(swing) or not (0.0 <= float(swing) <= 1.0):
        _fail()
    key = doc.get("key")
    if not isinstance(key, dict) or json_int(key.get("root"), 0, 11) is None or key.get("mode") not in ("major", "minor"):
        _fail()
    if not isinstance(doc.get("humanize"), bool) or json_int(doc.get("seed"), -(2**63), 2**63 - 1) is None or not isinstance(doc.get("updated"), str):
        _fail()
    _check_opt_num(doc, "room")
    _check_opt_str(doc, "linked_song")
    _check_opt_str(doc, "stems_weights_license")
    mixer = doc.get("mixer")
    if mixer is not None:
        if not isinstance(mixer, dict):
            _fail()
        for mkey, strip in mixer.items():
            if not isinstance(mkey, str) or not isinstance(strip, dict):
                _fail()
            if strip.get("eq") is not None:
                _validate_channel_eq(strip["eq"])
            if strip.get("comp") is not None:
                _validate_channel_comp(strip["comp"])
            _check_opt_num(strip, "delay_send")
            _check_opt_bool(strip, "mute")
    delay = doc.get("delay")
    if delay is not None:
        if not isinstance(delay, dict):
            _fail()
        _check_opt_bool(delay, "enabled")
        _check_opt_bool(delay, "ping_pong")
        _check_opt_str(delay, "division")
        for nk in ("feedback", "mix", "hp_hz", "lp_hz"):
            _check_opt_num(delay, nk)
    master = doc.get("master")
    if master is not None:
        if not isinstance(master, dict):
            _fail()
        for nk in ("gain_db", "limiter_ceiling_db", "limiter_drive_db", "pan", "delay_send"):
            _check_opt_num(master, nk)
        if master.get("eq") is not None:
            _validate_channel_eq(master["eq"])
        if master.get("comp") is not None:
            _validate_channel_comp(master["comp"])
    automation = doc.get("automation")
    if automation is not None:
        if not isinstance(automation, list):
            _fail()
        for lane in automation:
            if (not isinstance(lane, dict)
                    or not isinstance(lane.get("id"), str)
                    or not isinstance(lane.get("target"), str)
                    or not isinstance(lane.get("param"), str)
                    or not isinstance(lane.get("points"), list)):
                _fail()
            _check_opt_bool(lane, "muted")
            for pt in lane["points"]:
                if (not isinstance(pt, dict)
                        or not isinstance(pt.get("id"), str)
                        or not _is_finite_num(pt.get("step"))
                        or not _is_finite_num(pt.get("value"))):
                    _fail()
                _check_opt_str(pt, "curve")
    audio_tracks = doc.get("audio_tracks")
    if audio_tracks is not None:
        if not isinstance(audio_tracks, list):
            _fail()
        for at in audio_tracks:
            if not isinstance(at, dict):
                _fail()
            for sk in ("id", "name", "color"):
                _check_opt_str(at, sk)
            for nk in ("gain_db", "pan", "room_send"):
                _check_opt_num(at, nk)
            for bk in ("muted", "monitor"):
                _check_opt_bool(at, bk)
            if at.get("input_channel") is not None and json_int(at.get("input_channel"), -(2**63), 2**63 - 1) is None:
                _fail()
    audio_clips = doc.get("audio_clips")
    if audio_clips is not None:
        if not isinstance(audio_clips, list):
            _fail()
        for ac in audio_clips:
            if not isinstance(ac, dict):
                _fail()
            for sk in ("id", "track_id", "name", "file", "active_take_id"):
                _check_opt_str(ac, sk)
            for nk in ("start_bar", "length_bars", "offset_s", "gain_db", "fade_in_ms", "fade_out_ms"):
                _check_opt_num(ac, nk)
            _check_opt_bool(ac, "muted")
            takes = ac.get("takes")
            if takes is not None:
                if not isinstance(takes, list):
                    _fail()
                for tk in takes:
                    if not isinstance(tk, dict):
                        _fail()
                    for sk in ("id", "file", "name", "recorded_at"):
                        _check_opt_str(tk, sk)
                    for nk in ("duration_s", "latency_comp_ms", "gain_db"):
                        _check_opt_num(tk, nk)
            comp = ac.get("comp")
            if comp is not None:
                if not isinstance(comp, list):
                    _fail()
                for seg in comp:
                    if not isinstance(seg, dict):
                        _fail()
                    for sk in ("id", "take_id"):
                        _check_opt_str(seg, sk)
                    for nk in ("start_s", "end_s", "fade_ms"):
                        _check_opt_num(seg, nk)
    for part_name in ("keys", "bass"):
        part = doc.get(part_name)
        if (not isinstance(part, dict)
                or not isinstance(part.get("sound"), str)
                or not isinstance(part.get("rhythm"), str)
                or not _is_finite_num(part.get("gain_db"))):
            _fail()
        _check_opt_num(part, "pan")
        _check_opt_num(part, "room_send")
        _check_opt_bool(part, "muted")
    tracks = doc.get("tracks")
    if not isinstance(tracks, list):
        _fail()
    for trk in tracks:
        if (not isinstance(trk, dict)
                or not isinstance(trk.get("id"), str)
                or not isinstance(trk.get("name"), str)
                or not isinstance(trk.get("sound"), str)
                or not _is_finite_num(trk.get("gain_db"))
                or not _is_finite_num(trk.get("pan"))):
            _fail()
        _check_opt_num(trk, "pitch_semi")
        _check_opt_num(trk, "room_send")
        _check_opt_str(trk, "sample")
        _check_opt_str(trk, "color")
    sections = doc.get("sections")
    if not isinstance(sections, list):
        _fail()
    for sec in sections:
        if (not isinstance(sec, dict)
                or not isinstance(sec.get("id"), str)
                or not isinstance(sec.get("name"), str)
                or json_int(sec.get("bars"), 1) is None
                or not isinstance(sec.get("chords"), list)
                or not isinstance(sec.get("mute"), list)):
            _fail()
        if any(ch is not None and not isinstance(ch, str) for ch in sec["chords"]):
            _fail()
        if any(not isinstance(m, str) for m in sec["mute"]):
            _fail()
        pat = sec.get("pattern")
        if not isinstance(pat, dict) or json_int(pat.get("bars"), 1) is None or not _validate_step_hits(pat.get("hits")):
            _fail()
        fills = sec.get("fills")
        if fills is not None:
            if not isinstance(fills, list):
                _fail()
            for fill in fills:
                if (not isinstance(fill, dict)
                        or not isinstance(fill.get("id"), str)
                        or json_int(fill.get("start_bar"), 0) is None):
                    _fail()
                _check_nonnull_str(fill, "name")
                if "bars" in fill and json_int(fill["bars"], 1) is None:
                    _fail()
                if "hits" in fill and not _validate_step_hits(fill["hits"]):
                    _fail()
                if "replace" in fill and not isinstance(fill["replace"], bool):
                    _fail()
    instruments = doc.get("instruments")
    if instruments is not None:
        if not isinstance(instruments, list):
            _fail()
        for inst in instruments:
            if not isinstance(inst, dict) or not isinstance(inst.get("id"), str):
                _fail()
            _check_nonnull_str(inst, "name")
            _check_nonnull_str(inst, "sound")
            _check_nonnull_num(inst, "gain_db")
            _check_nonnull_num(inst, "pan")
            _check_nonnull_num(inst, "room_send")
            if inst.get("octave") is not None and json_int(inst.get("octave"), -(2**63), 2**63 - 1) is None:
                _fail()
            _check_opt_str(inst, "color")
            if inst.get("muted") is not None and not isinstance(inst.get("muted"), bool):
                _fail()
    clips = doc.get("clips")
    if clips is not None:
        if not isinstance(clips, list):
            _fail()
        for clip in clips:
            if (not isinstance(clip, dict)
                    or not isinstance(clip.get("id"), str)
                    or not isinstance(clip.get("track_id"), str)):
                _fail()
            _check_nonnull_str(clip, "name")
            if "start_bar" in clip and json_int(clip["start_bar"], 0) is None:
                _fail()
            if "bars" in clip and json_int(clip["bars"], 1) is None:
                _fail()
            if clip.get("loop_bars") is not None and json_int(clip.get("loop_bars"), 0) is None:
                _fail()
            if clip.get("muted") is not None and not isinstance(clip.get("muted"), bool):
                _fail()
            if "notes" in clip:
                notes = clip["notes"]
                if not isinstance(notes, list):
                    _fail()
                for note in notes:
                    if (not isinstance(note, dict)
                            or not isinstance(note.get("id"), str)
                            or json_int(note.get("pitch"), 0, 127) is None
                            or not _is_finite_num(note.get("step"))
                            or not _is_finite_num(note.get("len"))):
                        _fail()
                    _check_nonnull_num(note, "vel")
    pending = doc.get("pending_midi_recordings")
    if pending is not None:
        if not isinstance(pending, list):
            _fail()
        for entry in pending:
            if not isinstance(entry, dict) or entry.get("mode") not in ("overdub", "replace"):
                _fail()
            clip = entry.get("clip")
            if not isinstance(clip, dict) or not isinstance(clip.get("track_id"), str):
                _fail()
            _check_opt_str(clip, "id")
            _check_opt_str(clip, "name")
            _check_opt_bool(clip, "muted")
            start_bar = 0 if clip.get("start_bar") is None else json_int(clip["start_bar"], 0, 2304)
            bars = 4 if clip.get("bars") is None else json_int(clip["bars"], 1, 64)
            if start_bar is None or bars is None:
                _fail()
            if clip.get("loop_bars") is None:
                eff_loop = bars
            else:
                lb = json_int(clip["loop_bars"], -(2**63), 2**63 - 1)
                if lb is None:
                    _fail()
                eff_loop = min(bars, max(1, lb))
            notes = clip.get("notes")
            if not isinstance(notes, list) or not notes:
                _fail()
            max_note_step = float(eff_loop * 16)
            usable_notes = 0
            for note in notes:
                if (not isinstance(note, dict)
                        or json_int(note.get("pitch"), -(2**63), 2**63 - 1) is None
                        or not _is_finite_num(note.get("step"))
                        or not _is_finite_num(note.get("len"))):
                    _fail()
                _check_opt_str(note, "id")
                _check_opt_num(note, "vel")
                if max(0.0, float(note["step"])) < max_note_step:
                    usable_notes += 1
            if usable_notes == 0:
                _fail()


def _archive_replace_journal(root: Path, dir_name: str) -> Path:
    return root / f".archive-replace-{dir_name}.json"


def _recover_archive_replace_journal(root: Path, dir_name: str, log) -> None:
    """Finish or roll back any interrupted archive replacement under `.archive-import.lock`."""
    journal = _archive_replace_journal(root, dir_name)
    j_kind = _os.probe_path(journal)
    if j_kind == "missing":
        return
    if j_kind != "file":
        raise ProjectError(tr("이전 프로젝트 교체 기록을 읽을 수 없어요({path}). 안전을 위해 가져오기를 멈췄어요.", path=journal))
    data = _read_bounded_json(journal, 64 * 1024)
    if not isinstance(data, dict):
        raise ProjectError(tr("이전 프로젝트 교체 기록을 읽을 수 없어요({path}). 안전을 위해 가져오기를 멈췄어요.", path=journal))
    state = data.get("state")
    bak_name = data.get("backup")
    replace_id = data.get("replace_id")
    if (state not in ("replacing", "cleanup_pending")
            or not isinstance(bak_name, str)
            or not bak_name.startswith(".archive-bak-")
            or "/" in bak_name or "\\" in bak_name or ".." in bak_name
            or (replace_id is not None and not isinstance(replace_id, str))):
        raise ProjectError(tr("이전 프로젝트 교체 기록을 읽을 수 없어요({path}). 안전을 위해 가져오기를 멈췄어요.", path=journal))
    dst = safe_project_path(root, dir_name)
    bak = root / bak_name
    dst_kind = _os.probe_path(dst)
    bak_kind = _os.probe_path(bak)
    if dst_kind not in ("dir", "missing") or bak_kind not in ("dir", "missing"):
        raise ProjectError(tr(
            "이전 프로젝트 교체가 완전히 끝나지 않았어요. 원본 백업({backup})과 교체 기록({journal})을 확인해 주세요.",
            backup=bak, journal=journal,
        ))
    dst_present = dst_kind == "dir"
    bak_present = bak_kind == "dir"
    pub_marker = dst / ".archive-publish-id"

    def _cleanup_bak() -> None:
        try:
            _os.remove_tree(bak)
        except OSError as exc:
            raise ProjectError(tr(
                "이전 백업({backup})이 아직 정리되지 않아 같은 이름의 프로젝트 작업을 진행할 수 없어요: {error}",
                backup=bak, error=exc,
            )) from exc
        with suppress(OSError):
            _os.unlink(pub_marker)
        with suppress(OSError):
            _os.unlink(journal)

    if state == "cleanup_pending" and dst_present:
        if bak_present:
            _cleanup_bak()
            return
        with suppress(OSError):
            _os.unlink(pub_marker)
        with suppress(OSError):
            _os.unlink(journal)
        return
    if state == "replacing" and not dst_present and bak_present:
        try:
            _os.rename(bak, dst)
        except OSError as exc:
            raise ProjectError(tr("이전 프로젝트 교체 복구에 실패했어요. 원본 백업은 {backup}에 남아 있어요: {error}",
                                  backup=bak, error=exc)) from exc
        with suppress(OSError):
            _os.unlink(journal)
        return
    if state == "replacing" and dst_present and bak_present:
        matched_publish = False
        if isinstance(replace_id, str) and replace_id and _os.probe_path(pub_marker) == "file":
            with suppress(OSError, UnicodeDecodeError):
                matched_publish = pub_marker.read_text(encoding="utf-8").strip() == replace_id
        if matched_publish:
            _cleanup_bak()
            return
        raise ProjectError(tr(
            "이전 프로젝트 교체가 완전히 끝나지 않았어요. 원본 백업({backup})과 교체 기록({journal})을 확인해 주세요.",
            backup=bak, journal=journal,
        ))
    if dst_present and not bak_present:
        with suppress(OSError):
            _os.unlink(pub_marker)
        with suppress(OSError):
            _os.unlink(journal)
        return
    raise ProjectError(tr(
        "이전 프로젝트 교체가 완전히 끝나지 않았어요. 원본 백업({backup})과 교체 기록({journal})을 확인해 주세요.",
        backup=bak, journal=journal,
    ))


def _snapshot_archive_meta_stamps(root: Path, names: tuple[str, ...]) -> dict[str, tuple[int, int] | None]:
    snaps: dict[str, tuple[int, int] | None] = {}
    for name in names:
        p = root / name
        kind = _os.probe_path(p)
        if kind == "missing":
            snaps[name] = None
        elif kind == "file":
            try:
                st = p.stat()
            except OSError as exc:
                raise ProjectError(tr("프로젝트 파일을 읽지 못했어요: {path}", path=p)) from exc
            snaps[name] = (st.st_size, st.st_mtime_ns)
        else:
            raise ProjectError(tr("프로젝트 파일을 읽지 못했어요: {path}", path=p))
    return snaps


def attach_lyrics(project: Project, lyrics_path: str | Path, *, log=print, report: dict | None = None) -> dict:
    """Attach or replace a song project's `lyrics.json` (and sync `suno-alignment.json`)."""
    pre_meta = project.meta
    if not isinstance(pre_meta, dict):
        raise ProjectError(tr("프로젝트 파일을 읽지 못했어요: {path}", path=project.root / "project.json"))
    if pre_meta.get("kind") == "beat":
        raise ProjectError(tr("비트 프로젝트에는 가사를 넣을 수 없어요: {slug}", slug=project.root.name))
    src = Path(lyrics_path).expanduser().absolute()
    if _os.is_link(src):
        raise ProjectError(tr("심볼릭 링크는 다룰 수 없어요: {path}", path=src))
    if _os.probe_path(src) != "file":
        raise ProjectError(tr("가사 파일을 찾지 못했어요: {path}", path=src))
    with file_lock(project.root / ".import.lock"), project.lock():
        meta = project.meta
        if not isinstance(meta, dict):
            raise ProjectError(tr("프로젝트 파일을 읽지 못했어요: {path}", path=project.root / "project.json"))
        if meta.get("kind") == "beat":
            raise ProjectError(tr("비트 프로젝트에는 가사를 넣을 수 없어요: {slug}", slug=project.root.name))
        duration = float(meta.get("duration") or 0.0)
        try:
            doc, raw_suno_text = L._parse_lyrics_file_detail(src, duration)
        except L.LyricsError as exc:
            raise ProjectError(str(exc)) from exc
        target = project.root / "lyrics.json"
        suno_path = project.root / "suno-alignment.json"
        for check_p in (target, suno_path):
            if _os.is_link(check_p):
                raise ProjectError(tr("심볼릭 링크는 다룰 수 없어요: {path}", path=check_p))
        with _rollback_on_failure(project.root, [target, suno_path]):
            write_json(target, doc)
            if raw_suno_text is not None:
                _write_text_atomic(suno_path, raw_suno_text)
            elif _probe_checked(suno_path, "file"):
                suno_path.unlink()
    line_count = len(doc["lines"])
    word_count = sum(len(ln["words"]) for ln in doc["lines"])
    log(tr("가사 {lines}줄을 불러왔어요 (단어 {words}개, 출처 {source})",
           lines=line_count, words=word_count, source=doc["source"]))
    out = {
        "folder": str(project.root),
        "attached": True,
        "lyrics": src.name,
        "lines": line_count,
        "words": word_count,
        "source": doc["source"],
        "stems": [],
        "midi": [],
        "skipped": [],
    }
    if report is not None:
        report.update(out)
    return out


def export_project_archive(project: Project, out_path: str | Path, *, log=print) -> dict:
    """Export an allowlisted Song or Beat project as a single `.aftertake` ZIP archive."""
    from .project import json_int

    root = project.root
    if _os.is_link(root):
        raise ProjectError(tr("심볼릭 링크는 다룰 수 없어요: {path}", path=root))
    out = Path(out_path).expanduser().absolute()
    if _os.is_link(out):
        raise ProjectError(tr("심볼릭 링크는 다룰 수 없어요: {path}", path=out))
    if _os.probe_path(out) == "dir":
        out = out / f"{root.name}{ARCHIVE_EXTENSION}"
    elif out.suffix.casefold() != ARCHIVE_EXTENSION:
        out = out.with_name(out.name + ARCHIVE_EXTENSION)
    if _os.is_link(out) or _os.is_link(out.parent):
        raise ProjectError(tr("심볼릭 링크는 다룰 수 없어요: {path}", path=out))
    out.parent.mkdir(parents=True, exist_ok=True)
    root_res = _os.resolve(root)
    if _os.resolve(out).is_relative_to(root_res):
        raise ProjectError(tr("프로젝트 폴더 안에는 프로젝트 파일을 저장할 수 없어요: {path}", path=out))

    watched_meta = (
        "project.json", "master.json", "stems.json", "candidates.json",
        "lyrics.json", "suno-alignment.json", "marks.json", "beat.json",
    )
    for attempt in range(3):
        # Phase 1 (short lock): read/validate every JSON into memory and snapshot asset stamps.
        with (file_lock(root / ".import.lock"),
              file_lock(root / ".master.lock"),
              project.lock(),
              file_lock(root / ".app-write.lock")):
            proj_path = root / "project.json"
            raw_meta = _strip_utf8_bom(_read_bounded_bytes(proj_path, ARCHIVE_CORE_JSON_LIMIT))
            try:
                meta = L._strict_json_loads(raw_meta.decode("utf-8"))
            except (UnicodeDecodeError, ValueError) as exc:
                raise ProjectError(tr("프로젝트 파일을 읽지 못했어요: {path}", path=proj_path)) from exc
            if not isinstance(meta, dict) or ("schema_version" in meta and json_int(meta["schema_version"], SCHEMA_VERSION, SCHEMA_VERSION) != SCHEMA_VERSION):
                raise ProjectError(tr("프로젝트 파일을 읽지 못했어요: {path}", path=proj_path))
            kind = "beat" if meta.get("kind") == "beat" else "song"
            root_audio: str | None = None
            if kind == "beat":
                if not _probe_checked(root / "beat.json", "file"):
                    raise ProjectError(tr("beat.json이 아직 없어요: {slug}", slug=root.name))
            else:
                audio_name = _is_single_portable_filename(meta.get("audio"))
                if audio_name is None or Path(audio_name).suffix.casefold() not in AUDIO_EXTENSIONS:
                    raise ProjectError(tr("프로젝트 파일을 읽지 못했어요: {path}", path=proj_path))
                audio_file = safe_project_path(root, audio_name)
                if not _probe_checked(audio_file, "file"):
                    raise ProjectError(tr("오디오가 아직 없어요: {path}", path=audio_file))
                root_audio = audio_name

            stamps_before = _snapshot_archive_meta_stamps(root, watched_meta)
            memory_payloads: dict[str, bytes] = {}
            master_wav: str | None = None
            for name in sorted(ARCHIVE_ROOT_JSONS | {"midi/manifest.json"}):
                if name == "project.json":
                    continue
                p = root / name
                if not _probe_checked(p, "file") or not all(_os.portable_name(part) for part in PurePosixPath(name).parts):
                    continue
                limit = ARCHIVE_CORE_JSON_LIMIT if name == "master.json" else MAX_ARCHIVE_JSON_BYTES
                raw_doc = _strip_utf8_bom(_read_bounded_bytes(p, limit))
                if name == "suno-alignment.json":
                    if raw_doc.startswith(_UTF8_BOM):
                        raise ProjectError(tr("프로젝트 파일을 읽지 못했어요: {path}", path=p))
                    try:
                        L.suno_words(raw_doc.decode("utf-8"))
                    except (UnicodeDecodeError, L.LyricsError, ValueError) as exc:
                        raise ProjectError(tr("프로젝트 파일을 읽지 못했어요: {path}", path=p)) from exc
                    memory_payloads[name] = raw_doc
                    continue
                try:
                    jdoc = L._strict_json_loads(raw_doc.decode("utf-8"))
                except (UnicodeDecodeError, ValueError) as exc:
                    raise ProjectError(tr("프로젝트 파일을 읽지 못했어요: {path}", path=p)) from exc
                if not isinstance(jdoc, dict):
                    raise ProjectError(tr("프로젝트 파일을 읽지 못했어요: {path}", path=p))
                if "schema_version" in jdoc and json_int(jdoc["schema_version"], SCHEMA_VERSION, SCHEMA_VERSION) != SCHEMA_VERSION:
                    raise ProjectError(tr("지원하지 않는 프로젝트 파일 버전이에요: {path}", path=p))
                if name == "beat.json" and kind == "beat":
                    _validate_beat_archive_doc(jdoc, p)
                if name == "master.json" and kind == "song":
                    mf = _is_single_portable_filename(jdoc.get("file"))
                    if mf and Path(mf).suffix.casefold() in AUDIO_EXTENSIONS and _probe_checked(root / mf, "file"):
                        master_wav = mf
                if name == "stems.json" and "backup" in jdoc:
                    # stems/.backup is not exported, so strip its stale pointer from the archived stems.json.
                    jdoc_clean = dict(jdoc)
                    jdoc_clean.pop("backup", None)
                    memory_payloads[name] = _serialize_bounded_json(jdoc_clean, name, MAX_ARCHIVE_JSON_BYTES)
                else:
                    # Preserve original bytes so compact JSONs never balloon past import limits.
                    memory_payloads[name] = raw_doc

            seen_rel: set[str] = {"project.json", ARCHIVE_MANIFEST}
            entries: list[tuple[str, Path | bytes]] = []
            for name in sorted(memory_payloads):
                if name in seen_rel:
                    continue
                entries.append((name, memory_payloads[name]))
                seen_rel.add(name)
            asset_stamps_before: dict[str, tuple[int, int]] = {}
            for single in (root_audio, master_wav):
                if single is not None and single not in seen_rel:
                    p = root / single
                    if _probe_checked(p, "file", required=(single == root_audio)):
                        entries.append((single, p))
                        seen_rel.add(single)
                        try:
                            st = p.stat()
                        except OSError as exc:
                            raise ProjectError(tr("프로젝트 파일을 읽지 못했어요: {path}", path=p)) from exc
                        asset_stamps_before[single] = (st.st_size, st.st_mtime_ns)

            for sub_name in sorted(ARCHIVE_SUBDIRS):
                sub_dir = root / sub_name
                if not _probe_checked(sub_dir, "dir"):
                    continue

                def _raise_walk_error(err: OSError, _sub: Path = sub_dir) -> None:
                    raise ProjectError(tr("프로젝트 폴더를 읽지 못했어요: {path}", path=err.filename or _sub)) from err

                for dirpath, dirnames, filenames in os.walk(sub_dir, followlinks=False, onerror=_raise_walk_error):
                    dp = Path(dirpath)
                    kept_dirs: list[str] = []
                    for d in sorted(dirnames):
                        if d.startswith(".") or not _os.portable_name(d):
                            continue
                        dk = _os.probe_path(dp / d)
                        if dk == "error":
                            raise ProjectError(tr("프로젝트 폴더를 읽지 못했어요: {path}", path=dp / d))
                        if dk == "dir":
                            kept_dirs.append(d)
                    dirnames[:] = kept_dirs
                    for fname in sorted(filenames):
                        if fname.startswith(".") or not _os.portable_name(fname):
                            continue
                        low = fname.casefold()
                        if low.endswith((".tmp", ".part")):
                            continue
                        fp = dp / fname
                        fk = _os.probe_path(fp)
                        if fk == "error":
                            raise ProjectError(tr("프로젝트 파일을 읽지 못했어요: {path}", path=fp))
                        if fk != "file":
                            continue
                        rel_posix = fp.relative_to(root).as_posix()
                        if rel_posix in seen_rel:
                            continue
                        entries.append((rel_posix, fp))
                        seen_rel.add(rel_posix)
                        try:
                            st = fp.stat()
                        except OSError as exc:
                            raise ProjectError(tr("프로젝트 파일을 읽지 못했어요: {path}", path=fp)) from exc
                        asset_stamps_before[rel_posix] = (st.st_size, st.st_mtime_ns)

            if len(entries) + 2 > MAX_ARCHIVE_FILES:
                raise ProjectError(tr("ZIP 안의 파일이 너무 많아요(최대 {n}개): {path}", n=MAX_ARCHIVE_FILES, path=root))
            total_bytes = 0
            for _, src_item in entries:
                if isinstance(src_item, bytes):
                    total_bytes += len(src_item)
                else:
                    try:
                        total_bytes += src_item.stat().st_size
                    except OSError as exc:
                        raise ProjectError(tr("프로젝트 파일을 읽지 못했어요: {path}", path=src_item)) from exc
                if total_bytes > MAX_ZIP_BYTES:
                    raise ProjectError(tr("ZIP 압축 해제 크기가 너무 커요(최대 4 GiB): {path}", path=root))

            if isinstance(meta.get("source"), dict) and "song_dir" in meta["source"] and meta["source"]["song_dir"] != "aftertake-archive":
                exported_meta = json.loads(json.dumps(meta))
                exported_meta["source"]["song_dir"] = "aftertake-archive"
                meta_bytes = _serialize_bounded_json(exported_meta, "project.json", ARCHIVE_CORE_JSON_LIMIT)
            else:
                meta_bytes = raw_meta
            title = str(meta.get("title") or root.name)
            manifest = {
                "schema_version": SCHEMA_VERSION,
                "format": ARCHIVE_FORMAT,
                "kind": kind,
                "title": title,
                "slug": root.name,
                "created": now_iso(),
                "files": len(entries) + 1,
            }
            manifest_bytes = _serialize_bounded_json(manifest, ARCHIVE_MANIFEST, ARCHIVE_CORE_JSON_LIMIT)
            total_bytes += len(manifest_bytes) + len(meta_bytes)
            if total_bytes > MAX_ZIP_BYTES:
                raise ProjectError(tr("ZIP 압축 해제 크기가 너무 커요(최대 4 GiB): {path}", path=root))

        # Phase 2 (unlocked): stream binary/audio files into the temp ZIP without blocking app writes.
        fd, tmp_name = tempfile.mkstemp(prefix=f".{out.stem}.", suffix=".tmp.aftertake", dir=out.parent)
        os.close(fd)
        tmp_path = Path(tmp_name)
        changed = False
        try:
            written: set[str] = set()
            with zipfile.ZipFile(tmp_path, "w", allowZip64=True) as zf:
                zf.writestr(ARCHIVE_MANIFEST, manifest_bytes, compress_type=zipfile.ZIP_DEFLATED)
                written.add(ARCHIVE_MANIFEST)
                zf.writestr("project.json", meta_bytes, compress_type=zipfile.ZIP_DEFLATED)
                written.add("project.json")
                for rel_posix, src_item in entries:
                    ctype = zipfile.ZIP_STORED if Path(rel_posix).suffix.casefold() in ARCHIVE_STORED_EXTS else zipfile.ZIP_DEFLATED
                    if isinstance(src_item, bytes):
                        zf.writestr(rel_posix, src_item, compress_type=ctype)
                    else:
                        zf.write(src_item, rel_posix, compress_type=ctype)
                    written.add(rel_posix)
            required_name = "beat.json" if kind == "beat" else root_audio
            if "project.json" not in written or not required_name or required_name not in written:
                raise ProjectError(tr("프로젝트 파일을 읽지 못했어요: {path}", path=root / (required_name or "project.json")))

            # Phase 3 (short lock): verify nothing changed while streaming before publishing.
            with (file_lock(root / ".import.lock"),
                  file_lock(root / ".master.lock"),
                  project.lock(),
                  file_lock(root / ".app-write.lock")):
                stamps_after = _snapshot_archive_meta_stamps(root, watched_meta)
                if stamps_after != stamps_before:
                    changed = True
                else:
                    for rel_posix, prev_stamp in asset_stamps_before.items():
                        ap = root / rel_posix
                        if _os.probe_path(ap) != "file":
                            changed = True
                            break
                        try:
                            cur = ap.stat()
                        except OSError:
                            changed = True
                            break
                        if (cur.st_size, cur.st_mtime_ns) != prev_stamp:
                            changed = True
                            break
                if not changed:
                    _os.publish_mode(tmp_path)
                    _os.replace(tmp_path, out)
                    break
            _os.unlink(tmp_path)
            if attempt < 2:
                continue
            raise ProjectError(tr("내보내는 동안 프로젝트 파일이 바뀌었어요. 작업이 끝난 뒤 다시 시도해 주세요."))
        except FileNotFoundError:
            _os.unlink(tmp_path)
            if attempt < 2:
                continue
            raise ProjectError(tr("내보내는 동안 프로젝트 파일이 바뀌었어요. 작업이 끝난 뒤 다시 시도해 주세요.")) from None
        except BaseException:
            _os.unlink(tmp_path)
            raise

    file_count = len(entries) + 1
    log(tr("프로젝트 파일을 저장했어요: {name} ({n}개 파일)", name=out.name, n=file_count))
    return {"archive": str(out), "kind": kind, "title": title, "slug": root.name, "files": file_count}


def import_project_archive(archive_path: str | Path, *, slug: str | None = None, replace_existing: bool = False,
                           log=print, report: dict | None = None) -> Path:
    """Validate and atomically import a single-file `.aftertake` ZIP project archive."""
    from .project import json_int

    archive = Path(archive_path).expanduser().absolute()
    if _os.is_link(archive):
        raise ProjectError(tr("심볼릭 링크에는 가져올 수 없어요: {path}", path=archive))
    if _os.probe_path(archive) != "file":
        raise ProjectError(tr("파일이나 폴더를 찾지 못했어요: {path}", path=archive))

    stage: Path | None = None
    try:
        with zipfile.ZipFile(archive, "r") as zf:
            infos = zf.infolist()
            if len(infos) > MAX_ARCHIVE_FILES:
                raise ProjectError(tr("ZIP 안의 파일이 너무 많아요(최대 {n}개): {path}", n=MAX_ARCHIVE_FILES, path=archive))

            file_infos: dict[str, zipfile.ZipInfo] = {}
            seen_norm: set[str] = set()
            declared_total = 0
            for info in infos:
                name = info.orig_filename
                if info.flag_bits & 0x1:
                    raise ProjectError(tr("암호화된 ZIP 파일은 가져올 수 없어요: {path}", path=archive))
                posix = PurePosixPath(name)
                mode = info.external_attr >> 16
                mode_fmt = stat.S_IFMT(mode)
                if (not name or "\x00" in name or "\\" in name or posix.is_absolute()
                        or PureWindowsPath(name).drive or ".." in posix.parts
                        or stat.S_ISLNK(mode)
                        or (mode_fmt != 0 and mode_fmt not in (stat.S_IFREG, stat.S_IFDIR))):
                    raise ProjectError(tr("ZIP에서 안전하지 않은 경로를 찾았어요: {path}", path=repr(name)))
                if not posix.parts or any(part.startswith(".") or not _os.portable_name(part) for part in posix.parts):
                    raise ProjectError(tr("ZIP에서 안전하지 않은 경로를 찾았어요: {path}", path=repr(name)))
                if info.is_dir():
                    continue
                rel = posix.as_posix()
                norm = _os.nfc(rel).casefold()
                if norm in seen_norm:
                    raise ProjectError(tr("ZIP 안에 대소문자만 다른 중복 경로가 있어요: {path}", path=rel))
                seen_norm.add(norm)
                declared_total += max(0, info.file_size)
                if declared_total > MAX_ZIP_BYTES:
                    raise ProjectError(tr("ZIP 압축 해제 크기가 너무 커요(최대 4 GiB): {path}", path=archive))
                if info.file_size > 4 * 1024 * 1024 and (
                    info.compress_size <= 0 or info.file_size / info.compress_size > MAX_ZIP_RATIO
                ):
                    raise ProjectError(tr("ZIP 압축률이 너무 높아 풀 수 없어요: {path}", path=rel))
                file_infos[rel] = info

            if ARCHIVE_MANIFEST not in file_infos or "project.json" not in file_infos:
                raise ProjectError(tr("AfterTake 프로젝트 파일(.aftertake)이 아니에요: {path}", path=archive))

            manifest = _read_archive_json(zf, file_infos[ARCHIVE_MANIFEST], max_bytes=ARCHIVE_CORE_JSON_LIMIT)
            if json_int(manifest.get("schema_version"), SCHEMA_VERSION, SCHEMA_VERSION) != SCHEMA_VERSION:
                raise ProjectError(tr("지원하지 않는 프로젝트 파일 버전이에요: {path}", path=archive))
            if manifest.get("format") != ARCHIVE_FORMAT:
                raise ProjectError(tr("AfterTake 프로젝트 파일(.aftertake)이 아니에요: {path}", path=archive))
            kind = manifest.get("kind")
            if kind not in ("song", "beat"):
                raise ProjectError(tr("AfterTake 프로젝트 파일(.aftertake)이 아니에요: {path}", path=archive))

            meta = _read_archive_json(zf, file_infos["project.json"], max_bytes=ARCHIVE_CORE_JSON_LIMIT)
            if "schema_version" in meta and json_int(meta["schema_version"], SCHEMA_VERSION, SCHEMA_VERSION) != SCHEMA_VERSION:
                raise ProjectError(tr("지원하지 않는 프로젝트 파일 버전이에요: {path}", path=archive))
            meta_kind = "beat" if meta.get("kind") == "beat" else "song"
            if meta_kind != kind:
                raise ProjectError(tr("프로젝트 파일의 종류가 일치하지 않아요: {path}", path=archive))

            audio_name: str | None = None
            master_name: str | None = None
            if kind == "beat":
                if "beat.json" not in file_infos:
                    raise ProjectError(tr("AfterTake 프로젝트 파일(.aftertake)에 beat.json이 없어요: {path}", path=archive))
                beat_doc = _read_archive_json(zf, file_infos["beat.json"])
                _validate_beat_archive_doc(beat_doc, archive)
            else:
                audio_name = _is_single_portable_filename(meta.get("audio"))
                if (audio_name is None or Path(audio_name).suffix.casefold() not in AUDIO_EXTENSIONS
                        or audio_name not in file_infos):
                    raise ProjectError(tr("프로젝트 파일에 원곡 오디오가 없어요: {path}", path=archive))
                if "master.json" in file_infos:
                    master_doc = _read_archive_json(zf, file_infos["master.json"], max_bytes=ARCHIVE_CORE_JSON_LIMIT)
                    mf = _is_single_portable_filename(master_doc.get("file"))
                    if mf and Path(mf).suffix.casefold() in AUDIO_EXTENSIONS:
                        master_name = mf

            # Allowlist check across every non-directory entry BEFORE writing any byte.
            for rel, info in file_infos.items():
                parts = PurePosixPath(rel).parts
                allowed = (
                    rel == ARCHIVE_MANIFEST
                    or rel in ARCHIVE_ROOT_JSONS
                    or (audio_name is not None and rel == audio_name)
                    or (master_name is not None and rel == master_name)
                    or (len(parts) >= 2 and parts[0] in ARCHIVE_SUBDIRS)
                )
                if not allowed:
                    raise ProjectError(tr("프로젝트 파일에 허용되지 않은 항목이 있어요: {name}", name=rel))
                if rel == "suno-alignment.json":
                    if info.file_size > MAX_ARCHIVE_JSON_BYTES:
                        raise ProjectError(tr("프로젝트 파일 안의 JSON이 너무 커요: {name}", name=rel))
                    with zf.open(info, "r") as sf:
                        raw_suno = sf.read(MAX_ARCHIVE_JSON_BYTES + 1)
                    if len(raw_suno) > MAX_ARCHIVE_JSON_BYTES:
                        raise ProjectError(tr("프로젝트 파일 안의 JSON이 너무 커요: {name}", name=rel))
                    raw_suno = _strip_utf8_bom(raw_suno)
                    if raw_suno.startswith(_UTF8_BOM):
                        raise ProjectError(tr("프로젝트 파일 안의 JSON을 읽지 못했어요: {name}", name=rel))
                    try:
                        L.suno_words(raw_suno.decode("utf-8"))
                    except (UnicodeDecodeError, L.LyricsError, ValueError) as exc:
                        raise ProjectError(tr("프로젝트 파일 안의 JSON을 읽지 못했어요: {name}", name=rel)) from exc
                elif rel in ARCHIVE_ROOT_JSONS or rel == "midi/manifest.json":
                    jdoc = _read_archive_json(zf, info)
                    if "schema_version" in jdoc and json_int(jdoc["schema_version"], SCHEMA_VERSION, SCHEMA_VERSION) != SCHEMA_VERSION:
                        raise ProjectError(tr("지원하지 않는 프로젝트 파일 버전이에요: {path}", path=rel))

            if slug is not None:
                dir_name = _is_valid_portable_slug(slug)
                if dir_name is None:
                    raise ProjectError(tr("올바른 프로젝트 이름이 아니에요: {slug}", slug=slug))
            else:
                raw_name = manifest.get("slug") or meta.get("slug") or archive.stem
                dir_name = _slug(Path(str(raw_name)))

            root = projects_root()
            root.mkdir(parents=True, exist_ok=True)
            dst = safe_project_path(root, dir_name)
            dup_msg = tr(
                "이미 있는 프로젝트예요: {path} (새 이름으로 가져오려면 --slug를 지정하세요. 기존 프로젝트를 통째로 교체하려면 import-project --replace-existing을 쓰세요; 기존 마커·수정본·녹음이 모두 덮어써져요)",
                path=dst,
            )
            if _os.is_link(dst) or _os.is_link(dst / "project.json"):
                raise ProjectError(tr("심볼릭 링크에는 가져올 수 없어요: {path}", path=dst))
            with file_lock(root / ".archive-import.lock"):
                _recover_archive_replace_journal(root, dir_name, log)
                if _os.is_link(dst) or _os.is_link(dst / "project.json"):
                    raise ProjectError(tr("심볼릭 링크에는 가져올 수 없어요: {path}", path=dst))
                dst_kind = _os.probe_path(dst)
                if dst_kind not in ("dir", "missing"):
                    raise ProjectError(tr("프로젝트가 아니에요: {path}", path=dst))
                if dst_kind == "dir":
                    if not replace_existing:
                        raise ProjectError(dup_msg)
                    old_meta = _read_bounded_json(dst / "project.json", MAX_ARCHIVE_JSON_BYTES)
                    if old_meta is None:
                        raise ProjectError(tr("프로젝트가 아니에요: {path}", path=dst))
                    old_kind = "beat" if old_meta.get("kind") == "beat" else "song"
                    if old_kind != kind:
                        raise ProjectError(tr("기존 프로젝트와 종류가 달라 덮어쓸 수 없어요: {path}", path=dst))

            stage = Path(tempfile.mkdtemp(prefix=".archive-stage-", dir=root))
            extracted_count = 0
            actual_total = 0
            for rel, info in file_infos.items():
                if rel == ARCHIVE_MANIFEST:
                    continue
                out_file = safe_project_path(stage, rel)
                out_file.parent.mkdir(parents=True, exist_ok=True)
                strip_bom = rel in ARCHIVE_ROOT_JSONS or rel == "midi/manifest.json"
                with zf.open(info, "r") as src_f, out_file.open("wb") as dst_f:
                    if strip_bom:
                        prefix = _read_exact_prefix(src_f, len(_UTF8_BOM))
                        actual_total += len(prefix)
                        if actual_total > MAX_ZIP_BYTES:
                            raise ProjectError(tr("ZIP 압축 해제 크기가 너무 커요(최대 4 GiB): {path}", path=archive))
                        if prefix and prefix != _UTF8_BOM:
                            dst_f.write(prefix)
                    while chunk := src_f.read(1024 * 1024):
                        actual_total += len(chunk)
                        if actual_total > MAX_ZIP_BYTES:
                            raise ProjectError(tr("ZIP 압축 해제 크기가 너무 커요(최대 4 GiB): {path}", path=archive))
                        dst_f.write(chunk)
                _os.publish_mode(out_file)
                extracted_count += 1

            if kind == "song":
                assert audio_name is not None
                probe(stage / audio_name)
                (stage / "candidates").mkdir(exist_ok=True)
                if not (stage / "marks.json").exists():
                    write_json(stage / "marks.json", {"schema_version": SCHEMA_VERSION, "marks": []})
                if not (stage / "candidates.json").exists():
                    write_json(stage / "candidates.json", {"schema_version": SCHEMA_VERSION, "candidates": []})

            meta["slug"] = dir_name
            meta_bytes = _serialize_bounded_json(meta, "project.json", ARCHIVE_CORE_JSON_LIMIT)
            _write_bytes_atomic(stage / "project.json", meta_bytes)
    except (zipfile.BadZipFile, OSError, RuntimeError, NotImplementedError) as exc:
        if stage is not None and stage.exists():
            with suppress(OSError):
                _os.remove_tree(stage)
        if isinstance(exc, ProjectError):
            raise
        raise ProjectError(tr("ZIP 파일을 읽지 못했어요: {path}", path=archive)) from exc
    except BaseException:
        if stage is not None and stage.exists():
            with suppress(OSError):
                _os.remove_tree(stage)
        raise

    pending_backup: str | None = None
    assert stage is not None
    try:
        with file_lock(root / ".archive-import.lock"):
            _recover_archive_replace_journal(root, dir_name, log)
            if _os.is_link(dst) or _os.is_link(dst / "project.json"):
                raise ProjectError(tr("심볼릭 링크에는 가져올 수 없어요: {path}", path=dst))
            dst_kind = _os.probe_path(dst)
            if dst_kind not in ("dir", "missing"):
                raise ProjectError(tr("프로젝트가 아니에요: {path}", path=dst))
            if dst_kind == "dir":
                if not replace_existing:
                    raise ProjectError(dup_msg)
                old_meta = _read_bounded_json(dst / "project.json", MAX_ARCHIVE_JSON_BYTES)
                if old_meta is None:
                    raise ProjectError(tr("프로젝트가 아니에요: {path}", path=dst))
                old_kind = "beat" if old_meta.get("kind") == "beat" else "song"
                if old_kind != kind:
                    raise ProjectError(tr("기존 프로젝트와 종류가 달라 덮어쓸 수 없어요: {path}", path=dst))
                bak = root / f".archive-bak-{os.urandom(8).hex()}"
                replace_id = os.urandom(8).hex()
                pub_marker = dst / ".archive-publish-id"
                journal = _archive_replace_journal(root, dir_name)
                _write_text_atomic(stage / ".archive-publish-id", replace_id + "\n")
                _write_text_atomic(
                    journal,
                    json.dumps(
                        {"state": "replacing", "target": dir_name, "backup": bak.name, "replace_id": replace_id, "at": now_iso()},
                        ensure_ascii=False,
                        indent=2,
                    ) + "\n",
                )
                _os.rename(dst, bak)
                try:
                    _os.rename(stage, dst)
                except BaseException as pub_err:
                    try:
                        _os.rename(bak, dst)
                    except OSError as res_err:
                        raise ProjectError(tr(
                            "프로젝트 교체와 원복이 모두 실패했어요. 원래 프로젝트 백업은 {backup}에 남아 있어요: {error}",
                            backup=bak, error=res_err,
                        )) from res_err
                    with suppress(OSError):
                        _os.unlink(journal)
                    raise ProjectError(tr(
                        "프로젝트를 교체하지 못해 원래 프로젝트를 되돌렸어요: {path} ({error})",
                        path=dst, error=pub_err,
                    )) from pub_err
                try:
                    _write_text_atomic(
                        journal,
                        json.dumps(
                            {"state": "cleanup_pending", "target": dir_name, "backup": bak.name, "replace_id": replace_id, "at": now_iso()},
                            ensure_ascii=False,
                            indent=2,
                        ) + "\n",
                    )
                    _os.remove_tree(bak)
                except OSError:
                    pending_backup = str(bak)
                    log(tr("프로젝트를 가져왔지만 이전 백업 정리가 보류됐어요({backup}). 다음 가져오기 때 다시 정리해요.", backup=bak))
                else:
                    with suppress(OSError):
                        _os.unlink(pub_marker)
                    with suppress(OSError):
                        _os.unlink(journal)
            else:
                try:
                    _os.rename(stage, dst)
                except OSError as pub_err:
                    raise ProjectError(tr(
                        "프로젝트를 게시하지 못했어요: {path} ({error})",
                        path=dst, error=pub_err,
                    )) from pub_err
    finally:
        if stage.exists():
            with suppress(OSError):
                _os.remove_tree(stage)

    title = str(meta.get("title") or dir_name)
    log(tr("프로젝트 파일을 가져왔어요: {title} ({n}개 파일)", title=title, n=extracted_count))
    if report is not None:
        report.update(
            folder=str(dst),
            attached=False,
            archive=True,
            kind=kind,
            title=title,
            files=extracted_count,
            stems=[],
            midi=[],
            skipped=[],
            **({"pending_backup": pending_backup} if pending_backup else {}),
        )
    return dst


def _extract_zip(archive: Path, destination: Path) -> None:
    try:
        with zipfile.ZipFile(archive) as z:
            infos = z.infolist()
            if len(infos) > MAX_ZIP_FILES:
                raise ProjectError(tr("ZIP 안의 파일이 너무 많아요(최대 {n}개): {path}", n=MAX_ZIP_FILES, path=archive))
            total_bytes = 0
            seen: set[str] = set()
            for info in infos:
                name = info.orig_filename      # ZipInfo.filename may already have been truncated at a NUL
                path = PurePosixPath(name)
                if (not name or "\x00" in name or "\\" in name or path.is_absolute() or PureWindowsPath(name).drive
                        or ".." in path.parts or stat.S_ISLNK(info.external_attr >> 16)):
                    raise ProjectError(tr("ZIP에서 안전하지 않은 경로를 찾았어요: {path}", path=repr(name)))
                if not info.is_dir():
                    norm = path.as_posix().casefold()
                    if norm in seen:
                        raise ProjectError(tr("ZIP 안에 대소문자만 다른 중복 경로가 있어요: {path}", path=name))
                    seen.add(norm)
                    total_bytes += info.file_size
                    if total_bytes > MAX_ZIP_BYTES:
                        raise ProjectError(tr("ZIP 압축 해제 크기가 너무 커요(최대 4 GiB): {path}", path=archive))
                    if info.file_size > 4 * 1024 * 1024 and (
                        info.compress_size <= 0 or info.file_size / info.compress_size > MAX_ZIP_RATIO
                    ):
                        raise ProjectError(tr("ZIP 압축률이 너무 높아 풀 수 없어요: {path}", path=name))
            z.extractall(destination)
    except (zipfile.BadZipFile, OSError, RuntimeError, NotImplementedError) as e:
        if isinstance(e, ProjectError):
            raise
        raise ProjectError(tr("ZIP 파일을 읽지 못했어요: {path}", path=archive)) from e


def _bundle_files(inputs: list[Path], scratch: Path) -> list[Path]:
    """Only use the selected files. Never scan the siblings of a loose file or follow folder links."""
    files = []
    for i, src in enumerate(inputs):
        if _os.is_link(src) or not src.exists():
            raise ProjectError(tr("파일이나 폴더를 찾지 못했어요: {path}", path=src))
        if src.is_file() and src.suffix.casefold() == ".zip":
            root = scratch / str(i)
            _extract_zip(src, root)
            items = root.rglob("*")
        elif src.is_dir():
            root = src
            # song.md folders often have large build trees unrelated to the song.
            items = list(root.iterdir())
            for sub in list(items):
                if (not _os.is_link(sub) and sub.is_dir()
                        and re.search(r"(?:^|[\s_-])(stems?|midi|midis|tracks|audio)$", sub.name, re.I)):
                    items.extend(sub.rglob("*"))
        else:
            files.append(src)
            continue
        files.extend(p for p in sorted(items) if not _os.is_link(p) and p.is_file()
                     and not any(s.startswith(".") or s == "__MACOSX" for s in p.relative_to(root).parts))
    return list(dict.fromkeys(files))


def _select_mix(audio: list[Path], parts: dict[Path, tuple[str, str, int]], inputs: list[Path]) -> Path | None:
    """Prefer positive mix evidence. Never promote an unidentified part because of its duration."""
    def key(s: str) -> str:          # a Mac ZIP or folder often carries names decomposed (NFD): compare composed
        return _os.nfc(s).casefold()

    titles = {key(v[0]) for v in parts.values() if v[0]}
    names = titles | {key(p.stem) for p in inputs if p.is_dir() or p.suffix.casefold() == ".zip"}
    candidates = [p for p in audio if p not in parts]
    if not parts and len(candidates) == 1 and candidates[0] in inputs:
        return candidates[0]
    for p in candidates:
        if key(p.stem) == "audio":
            return p
    for p in candidates:
        if key(p.stem) in names or re.search(
            r"(?:^|[\s_-]|\()(?:full[\s_-]*(?:mix|song)|mix(?:down)?|master|original|song|title)\)?$", p.stem, re.I
        ):
            return p
    candidates = [p for p in candidates if not re.search(r"(?:^|[\s_-])stems?$", p.parent.name, re.I)]
    if not parts and len(candidates) == 1:
        return candidates[0]
    # Wrapped exports sometimes have the titled song and a short alternate above a stems subfolder.
    # Unlabelled siblings of the stems remain ambiguous, even if there's only one.
    top = [p for p in candidates if parts and all(p.parent in f.parents[1:] for f in parts)
           and not re.search(r"\s[-–—]\s|_|\([^)]+\)$|(?:^|[- ])(?:stem|take|unknown|other|alternate)\b|-\d+$",
                             p.stem, re.I)]
    return top[0] if len(top) == 1 and not titles else None


def _bundle_text(files: list[Path], audio: Path, suffix: str) -> Path | None:
    texts = [p for p in files if p.suffix.casefold() == suffix]
    for name in ("lyrics", audio.stem.casefold()):
        if match := next((p for p in texts if p.stem.casefold() == name), None):
            return match
    return texts[0] if texts else None


def _external_stem_source(
    provider: str | None = None,
    tool: str | None = None,
    terms_url: str | None = None,
    commercial_cleared: bool = False,
) -> dict | None:
    """Build an optional `stems.import_stems` source dictionary from CLI/import provenance flags."""
    src: dict = {}
    for key, value in (("provider", provider), ("tool", tool), ("terms_url", terms_url)):
        if isinstance(value, str):
            trimmed = value.strip()
            if trimmed:
                src[key] = trimmed
    if commercial_cleared:
        src["commercial_safe"] = True
    return src or None


def import_song(song_dir: str | Path | list[str | Path], suno_words: str | Path | None = None,
                slug: str | None = None, force: bool = False, log=print, *, attach_to: Project | None = None,
                stems_only: bool = False, midi_only: bool = False, lyrics_only: bool = False,
                report: dict | None = None,
                provider: str | None = None, tool: str | None = None, terms_url: str | None = None,
                commercial_cleared: bool = False, sample_locked: bool = False) -> Path:
    """Import a bundle, or attach its stems, MIDI, or lyrics to an open song. Keep the Path API for callers."""
    from . import melody

    inputs = [Path(p).expanduser().absolute() for p in (song_dir if isinstance(song_dir, list) else [song_dir])]
    if not inputs:
        raise ProjectError(tr("오디오가 아직 없어요: {path}", path=""))
    first = inputs[0]

    # Single-file .aftertake (or manifest-carrying .zip) archive import.
    if (attach_to is None and len(inputs) == 1 and not stems_only and not midi_only and not lyrics_only
            and _os.probe_path(first) == "file"
            and (first.suffix.casefold() == ARCHIVE_EXTENSION
                 or (first.suffix.casefold() == ".zip" and _is_project_archive_zip(first)))):
        return import_project_archive(first, slug=slug, replace_existing=False, log=log, report=report)

    with tempfile.TemporaryDirectory(prefix="aftertake-import-", ignore_cleanup_errors=True) as tmp:
        files = _bundle_files(inputs, Path(tmp))
        if lyrics_only:
            lyrics_files = [p for p in files if p.suffix.casefold() in LYRICS_EXTENSIONS]
            if attach_to is None:
                raise ProjectError(tr("가사를 넣을 곡을 먼저 열어 주세요."))
            if len(lyrics_files) != 1:
                raise ProjectError(tr("가사 파일을 하나만 골라 주세요: {path}", path=first))
            attach_lyrics(attach_to, lyrics_files[0], log=log, report=report)
            return attach_to.root
        if midi_only:
            files = [p for p in files if p.suffix.casefold() in (".mid", ".midi")]
            if not files:
                raise ProjectError(tr("MIDI 파일이 없습니다: {path}", path=first))
        audio = [p for p in files if p.suffix.casefold() in AUDIO_EXTENSIONS]
        parts = {p: parsed for p in audio if (parsed := stems._split_stem_part(p.name))}
        midis = [p for p in files if p.suffix.casefold() in (".mid", ".midi")]
        mix = None if stems_only else _select_mix(audio, parts, inputs)
        if (attach_to is not None and mix is None and not parts and not midis and not stems_only
                and len(files) == 1 and files[0].suffix.casefold() in LYRICS_EXTENSIONS):
            attach_lyrics(attach_to, files[0], log=log, report=report)
            return attach_to.root
        attach = attach_to is not None and mix is None and bool(stems_only or parts or midis)
        if stems_only and (not attach or not parts):
            raise ProjectError(tr("이름을 알아볼 수 있는 스템이 없어요: {names}", names=", ".join(p.name for p in files)))
        matched = set(parts) | set(midis)
        prebuilt_lyrics: dict | None = None
        prebuilt_lyrics_check_duration = False
        srt_text: str | None = None
        if attach:
            dst = attach_to.root
            if attach_to.meta.get("kind") == "beat":
                raise ProjectError(tr("비트 프로젝트예요. get_beat으로 읽어 주세요: {slug}", slug=dst.name))
        else:
            if mix is None:
                if audio or midis:
                    raise ProjectError(tr("스템이나 MIDI만 있고 전체 믹스 오디오를 찾지 못했어요. 전체 곡을 audio.wav로 추가하거나 열린 곡에 스템을 넣고, MIDI는 비트 프로젝트로 가져오세요. 확인할 파일: {names}",
                                          names=", ".join(p.name for p in files)))
                if first.is_file() and first.suffix.casefold() != ".zip":
                    raise ProjectError(tr("지원하지 않는 파일 형식이에요: {path}", path=first))
                raise ProjectError(tr("오디오가 아직 없어요: {path}", path=first))
            matched.add(mix)
            log(tr("전체 믹스로 선택한 파일: {name}", name=mix.name))
            single_loose_audio = len(inputs) == 1 and first.is_file() and first.suffix.casefold() in AUDIO_EXTENSIONS
            meta = next((p for p in files if p.name == "song.md"), None)
            bundle_proj_path, bundle_proj = (None, None) if single_loose_audio else _bundle_project_json(files, mix)
            if bundle_proj_path is not None:
                matched.add(bundle_proj_path)

            bundle_lyrics_path = None if (single_loose_audio or suno_words) else _bundle_lyrics_json(files, mix)
            if bundle_lyrics_path is not None:
                raw_lyr = _read_bounded_json(bundle_lyrics_path, L.MAX_LYRICS_BYTES)
                if raw_lyr is not None:
                    try:
                        prebuilt_lyrics = L.validate_lyrics_json(raw_lyr, require_non_empty=True)
                        matched.add(bundle_lyrics_path)
                    except L.LyricsError:
                        log(tr("가사 JSON을 건너뛰었어요(형식 오류): {name}", name=bundle_lyrics_path.name))

            lrc_file = None if prebuilt_lyrics is not None else _bundle_text(files, mix, ".lrc")
            lrc = ""
            lrc_title: str | None = None
            if lrc_file is not None:
                try:
                    raw_lrc = lrc_file.read_text(encoding="utf-8-sig")
                    ti_match = re.search(r"^\s*\[ti:([^\]]+)\]", raw_lrc, re.IGNORECASE | re.MULTILINE)
                    if ti_match and ti_match.group(1).strip():
                        lrc_title = ti_match.group(1).strip()
                    if any(c.text for c in L.parse_lrc(raw_lrc)):
                        lrc = raw_lrc
                        matched.add(lrc_file)
                    elif not lrc_title:
                        log(tr("LRC 가사를 건너뛰었어요(형식 오류): {name}", name=lrc_file.name))
                except (OSError, UnicodeDecodeError):
                    log(tr("LRC 가사를 건너뛰었어요(형식 오류): {name}", name=lrc_file.name))
            srt_file = None if (lrc or prebuilt_lyrics is not None) else _bundle_text(files, mix, ".srt")
            if srt_file is not None:
                try:
                    srt_text = srt_file.read_text(encoding="utf-8-sig")
                except (OSError, UnicodeDecodeError):
                    srt_text = None
                    log(tr("SRT 가사를 건너뛰었어요(형식 오류): {name}", name=srt_file.name))

            if meta:
                matched.add(meta)
                song = parse_song(meta.read_text(encoding="utf-8-sig"))
            elif bundle_proj is not None and isinstance(bundle_proj.get("title"), str) and bundle_proj["title"].strip():
                song = Song(_os.nfc(bundle_proj["title"].strip()), "")
                if slug is None and mix.stem.casefold() == "audio":
                    slug = _is_valid_portable_slug(bundle_proj.get("slug"))
            else:
                name = first.stem if len(inputs) == 1 and mix.stem.casefold() == "audio" else mix.stem
                song = Song(lrc_title or _os.nfc(name), "")

            if single_loose_audio:
                sib_proj_p = mix.parent / "project.json"
                sib_proj_kind = _os.probe_path(sib_proj_p)
                if sib_proj_kind == "file":
                    sib_proj = _read_bounded_json(sib_proj_p, MAX_SIBLING_META_BYTES)
                    from .project import json_int

                    if (sib_proj is not None
                            and sib_proj.get("kind") != "beat"
                            and ("schema_version" not in sib_proj
                                 or json_int(sib_proj["schema_version"], SCHEMA_VERSION, SCHEMA_VERSION) == SCHEMA_VERSION)):
                        sib_audio = _is_single_portable_filename(sib_proj.get("audio"))
                        if sib_audio is not None and sib_audio.casefold() == _os.nfc(mix.name).casefold():
                            if isinstance(sib_proj.get("title"), str) and sib_proj["title"].strip():
                                song.title = _os.nfc(sib_proj["title"].strip())
                            if slug is None:
                                cand_slug = _is_valid_portable_slug(sib_proj.get("slug"))
                                if cand_slug is not None:
                                    slug = cand_slug
                                elif mix.stem.casefold() == "audio":
                                    slug = _slug(Path(song.title))
                            log(tr("같은 폴더의 project.json을 함께 읽었어요: {name}", name=sib_proj_p.name))
                            if not suno_words:
                                sib_lyr_p = mix.parent / "lyrics.json"
                                if _os.probe_path(sib_lyr_p) == "file":
                                    raw_sib_lyr = _read_bounded_json(sib_lyr_p, L.MAX_LYRICS_BYTES)
                                    if raw_sib_lyr is not None:
                                        try:
                                            prebuilt_lyrics = L.validate_lyrics_json(raw_sib_lyr, require_non_empty=True)
                                            log(tr("같은 폴더의 lyrics.json을 함께 읽었어요: {name}", name=sib_lyr_p.name))
                                        except L.LyricsError:
                                            log(tr("가사 JSON을 건너뛰었어요(형식 오류): {name}", name=sib_lyr_p.name))
                                    else:
                                        log(tr("가사 JSON을 건너뛰었어요(형식 오류): {name}", name=sib_lyr_p.name))
                elif sib_proj_kind == "missing" and not suno_words:
                    for cand_name in (f"{mix.stem}.lyrics.json", "lyrics.json"):
                        sib_lyr_p = mix.parent / cand_name
                        cand_kind = _os.probe_path(sib_lyr_p)
                        if cand_kind == "missing":
                            continue
                        if cand_kind != "file":
                            log(tr("가사 JSON을 건너뛰었어요(형식 오류): {name}", name=cand_name))
                            continue
                        raw_sib_lyr = _read_bounded_json(sib_lyr_p, L.MAX_LYRICS_BYTES)
                        if raw_sib_lyr is None:
                            log(tr("가사 JSON을 건너뛰었어요(형식 오류): {name}", name=cand_name))
                            continue
                        try:
                            prebuilt_lyrics = L.validate_lyrics_json(raw_sib_lyr, require_non_empty=True)
                            prebuilt_lyrics_check_duration = True
                            break
                        except L.LyricsError:
                            log(tr("가사 JSON을 건너뛰었어요(형식 오류): {name}", name=cand_name))

            if prebuilt_lyrics is None and srt_text is not None and not lrc and not suno_words and not song.instrumental:
                try:
                    srt_entries = L._parse_srt_entries(srt_text)
                    if srt_entries:
                        srt_lines = [
                            {
                                "text": t,
                                "start": s,
                                "end": e,
                                "words": L._synthesize_words(t, s, e, est=True),
                                **({"section": sec} if sec else {}),
                            }
                            for t, s, e, sec in srt_entries
                        ]
                        if meta and song.lyrics:
                            md_lines = L.lyric_lines(song)
                            if len(md_lines) == len(srt_lines):
                                md_secs = line_sections(song.lyrics)
                                for item, sec in zip(srt_lines, md_secs):
                                    if sec and not item.get("section"):
                                        item["section"] = sec
                        prebuilt_lyrics = {
                            "schema_version": SCHEMA_VERSION,
                            "source": "srt",
                            "lines": srt_lines,
                        }
                        if srt_file is not None:
                            matched.add(srt_file)
                    else:
                        log(tr("SRT 가사를 건너뛰었어요(형식 오류): {name}", name=srt_file.name if srt_file else "lyrics.srt"))
                except L.LyricsError:
                    log(tr("SRT 가사를 건너뛰었어요(형식 오류): {name}", name=srt_file.name if srt_file else "lyrics.srt"))

            if prebuilt_lyrics is None and not song.lyrics and not song.instrumental:
                if lrc:
                    lyrics = _bundle_text(files, mix, ".txt")
                    if lyrics:
                        matched.add(lyrics)
                        song.lyrics = lyrics.read_text(encoding="utf-8-sig")
                    else:
                        song.lyrics = "\n".join(c.text for c in L.parse_lrc(lrc))
                else:
                    lyrics = _bundle_text(files, mix, ".txt")
                    if lyrics:
                        matched.add(lyrics)
                        song.lyrics = lyrics.read_text(encoding="utf-8-sig")

        stem_source = _external_stem_source(
            provider=provider,
            tool=tool,
            terms_url=terms_url,
            commercial_cleared=commercial_cleared,
        )
        skipped = [p.name for p in files if p not in matched]
        if skipped:
            log(tr("건너뛴 파일: {names}", names=", ".join(skipped)))
        if attach:
            if parts:
                stems.import_stems(
                    attach_to,
                    list(parts),
                    source=stem_source,
                    sample_locked=True if sample_locked else None,
                    log=log,
                )
            if midis:
                melody.import_midi(attach_to, midis, log=log, skipped=skipped)
        else:
            if mix.is_relative_to(tmp):
                origin = inputs[int(mix.relative_to(tmp).parts[0])]
            else:
                origin = next(p for p in inputs if p == mix or p in mix.parents)
            origin = origin.resolve()
            dst = _import_project(origin if origin.is_dir() else origin.parent, mix, song, suno_words, slug, force, log,
                                  archive=None if origin.is_dir() else origin, lrc_text=lrc or None,
                                  stem_files=list(parts), midis=midis, skipped=skipped, allow_untimed=not meta,
                                  stem_source=stem_source, sample_locked=sample_locked,
                                  prebuilt_lyrics=prebuilt_lyrics,
                                  prebuilt_lyrics_check_duration=prebuilt_lyrics_check_duration)
        if report is not None:
            report.update(folder=str(dst), attached=bool(attach), mix=mix.name if mix else None,
                          stems=[p.name for p in parts], midi=[p.name for p in midis], skipped=skipped)
        return dst


@contextmanager
def _rollback_on_failure(dst: Path, paths: list[Path]):
    """Snapshot only the files this import can replace. Keep recovery copies if restoration itself fails."""
    backup = Path(tempfile.mkdtemp(prefix=".import-backup-", dir=dst))
    snapshots = []
    try:
        for index, path in enumerate(dict.fromkeys(paths)):
            saved = backup / str(index)
            if _os.is_link(path):
                raise ProjectError(tr("심볼릭 링크에는 가져올 수 없어요: {path}", path=path))
            if path.is_dir():
                shutil.copytree(path, saved, symlinks=True)
            elif path.exists():
                shutil.copy2(path, saved)
            snapshots.append((path, saved))
    except BaseException:
        shutil.rmtree(backup, ignore_errors=True)
        raise

    try:
        yield
    except BaseException as failure:
        errors = []
        for path, saved in snapshots:
            try:
                if path.is_dir() and not _os.is_link(path):
                    _os.rename(path, backup / f"partial-{saved.name}")
                if saved.exists():
                    _os.replace(saved, path)
                else:
                    path.unlink(missing_ok=True)
            except OSError as error:
                errors.append(error)
        if errors:
            failure.add_note(f"Import rollback incomplete. Recovery files in {backup}: {errors}")
        else:
            shutil.rmtree(backup, ignore_errors=True)
        raise
    else:
        shutil.rmtree(backup, ignore_errors=True)


def _create_json_exclusive(path: Path, data) -> bool:
    """Create a complete JSON file only if absent, publishing atomically without following links."""
    if _os.is_link(path):
        raise ProjectError(tr("심볼릭 링크에는 가져올 수 없어요: {path}", path=path))
    payload = (json.dumps(data, ensure_ascii=False, indent=2) + "\n").encode("utf-8")
    fd, tmp = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=path.parent)
    try:
        try:
            f = os.fdopen(fd, "wb")
        except BaseException:
            os.close(fd)
            raise
        with f:
            f.write(payload)
        _os.publish_mode(tmp)
        try:
            return _os.publish_exclusive(tmp, path)
        except _os.AtomicExclusiveUnsupported:
            return False
        except _os.LinkRefused as exc:
            raise ProjectError(tr("심볼릭 링크에는 가져올 수 없어요: {path}", path=path)) from exc
    finally:
        try:
            _os.unlink(tmp)
        except OSError:
            pass


@contextmanager
def _import_destination(dst: Path, force: bool, target: Path, with_stems: bool, with_midi: bool):
    try:
        dst.mkdir(parents=True, exist_ok=False)
    except FileExistsError:
        if _os.is_link(dst) or _os.is_link(dst / "project.json"):
            raise ProjectError(tr("심볼릭 링크에는 가져올 수 없어요: {path}", path=dst)) from None
        if not force or not (dst / "project.json").is_file():
            raise ProjectError(tr("이미 있는 프로젝트예요: {path} (다시 가져오려면 --force. 마커와 수정본은 남겨요)", path=dst)) from None
        created_dir = False
    else:
        created_dir = True

    try:
        # Separate from .engine.lock, which stems and MIDI acquire themselves.
        with file_lock(dst / ".import.lock"):
            if created_dir:
                yield None, True
                return
            for check_p in (target, dst / "project.json", dst / "lyrics.json", dst / "suno-alignment.json",
                            dst / "marks.json", dst / "candidates.json", dst / "candidates"):
                if _os.is_link(check_p):
                    raise ProjectError(tr("심볼릭 링크에는 가져올 수 없어요: {path}", path=check_p))
            # marks.json and candidates.json are never snapshotted or unlinked on rollback: other writers
            # (such as the Mac app) update marks.json without holding .app-write.lock, so empty seeds are
            # published exclusively only at the very end after all other import steps succeed.
            paths = [target, dst / "lyrics.json", dst / "suno-alignment.json"]
            old_meta = read_json(dst / "project.json")
            if not isinstance(old_meta, dict):
                raise ProjectError(tr("프로젝트가 아니에요: {path}", path=dst))
            if old_meta.get("kind") == "beat":
                raise ProjectError(tr("이 이름은 비트 프로젝트가 쓰고 있어요: {path} (다른 이름으로 가져오세요)", path=dst))
            old_audio_sha = None
            if isinstance(old_meta.get("audio"), str):
                old_audio = safe_project_path(dst, old_meta["audio"])
                if old_audio.is_file() and not _os.is_link(old_audio):
                    old_audio_sha = stems._audio_sha256(old_audio)
            # Publishing a stem generation retires its predecessor, and either importer
            # can rebuild melody.json. Restore those payloads before their manifests.
            if with_stems:
                paths.append(dst / "stems")
            if with_midi:
                paths.append(dst / "midi")
            if with_stems or with_midi:
                paths.append(dst / "melody.json")
            paths.extend([dst / "stems.json", dst / "project.json"])
            with _rollback_on_failure(dst, paths):
                yield old_audio_sha, False
    except BaseException:
        if created_dir:
            shutil.rmtree(dst, ignore_errors=True)
        raise


def _import_project(src: Path, audio: Path, song: Song, suno_words: str | Path | None, slug: str | None,
                    force: bool, log, *, archive: Path | None = None, lrc_text: str | None = None,
                    stem_files: list[Path], midis: list[Path], skipped: list[str], allow_untimed: bool = False,
                    stem_source: dict | None = None, sample_locked: bool = False,
                    prebuilt_lyrics: dict | None = None, prebuilt_lyrics_check_duration: bool = False,
                    allow_folder_lrc: bool = False) -> Path:
    if slug is not None:
        slug_s = _os.nfc(slug.strip()) if isinstance(slug, str) else ""
        # one folder name, and one Windows can hold too (no `:` or `?`, no trailing dot, not a device name):
        # a project made on a Mac has to open there
        if (not slug_s or slug_s in (".", "..") or Path(slug_s).name != slug_s or "/" in slug_s or "\\" in slug_s
                or "\x00" in slug_s or not _os.portable_name(slug_s)):
            raise ProjectError(tr("올바른 프로젝트 이름이 아니에요: {slug}", slug=slug))
        dir_name = slug_s
    else:
        dir_name = _slug(archive.with_suffix("") if archive else src)

    root = projects_root()
    root.mkdir(parents=True, exist_ok=True)
    dst = safe_project_path(root, dir_name)
    if (dst / "project.json").is_symlink():
        raise ProjectError(tr("심볼릭 링크에는 가져올 수 없어요: {path}", path=dst / "project.json"))
    # Report a beat name collision before probing audio, including on --force.
    old_meta = read_json(dst / "project.json") or {}
    if isinstance(old_meta, dict) and old_meta.get("kind") == "beat":
        raise ProjectError(tr("이 이름은 비트 프로젝트가 쓰고 있어요: {path} (다른 이름으로 가져오세요)", path=dst))
    if (dst / "project.json").exists() and not force:
        raise ProjectError(tr("이미 있는 프로젝트예요: {path} (다시 가져오려면 --force. 마커와 수정본은 남겨요)", path=dst))

    lines = L.lyric_lines(song)
    if allow_folder_lrc and prebuilt_lyrics is None and archive is None and lrc_text is None and lines and (src / "lyrics.lrc").exists():
        lrc_text = (src / "lyrics.lrc").read_text(encoding="utf-8")
    suno_text: str | None = None
    transcript: list[dict] = []
    source, cap = "lrc", False
    if lines:
        if suno_words:
            try:
                suno_text = Path(suno_words).expanduser().read_text(encoding="utf-8")
                transcript = L.suno_words(suno_text)
            except (OSError, L.LyricsError) as e:
                raise ProjectError(str(e)) from e
            source, cap = "suno", False
        elif prebuilt_lyrics is None and archive is None and (src / "build" / "transcript.json").exists():
            try:
                raw_tr = json.loads((src / "build" / "transcript.json").read_text(encoding="utf-8"))
                transcript = raw_tr["words"]
                if not isinstance(transcript, list):
                    raise ValueError("words is not a list")
            except (OSError, ValueError, KeyError, TypeError) as e:
                raise ProjectError(tr("whisper 전사 파일을 읽지 못했어요: {error}", error=e)) from e
            source, cap = "whisper", True

    sr, ch = probe(audio)
    target = safe_project_path(dst, "audio" + audio.suffix.lower())
    for check_p in (target, dst / "project.json", dst / "lyrics.json", dst / "suno-alignment.json",
                    dst / "marks.json", dst / "candidates.json", dst / "candidates"):
        if check_p.is_symlink():
            raise ProjectError(tr("심볼릭 링크에는 가져올 수 없어요: {path}", path=check_p))

    with _import_destination(dst, force, target, bool(stem_files), bool(midis)) as (old_audio_sha, created_dir):
        fd, tmp_audio = tempfile.mkstemp(prefix=".audio.", suffix=".part", dir=dst)
        os.close(fd)
        try:
            shutil.copy2(audio, tmp_audio)
            _os.publish_mode(tmp_audio)
            duration = audio_duration(Path(tmp_audio), sr, ch)
            _os.replace(tmp_audio, target)
        except BaseException:
            Path(tmp_audio).unlink(missing_ok=True)
            raise
        new_audio_sha = stems._audio_sha256(target)
        log(f"오디오 사본: {target.name} ({sr} Hz, {ch}ch, {duration:.2f}초)")

        lyrics = {"schema_version": SCHEMA_VERSION, "source": "none", "lines": []}
        if prebuilt_lyrics is not None and suno_text is None:
            max_end = max(
                (
                    max([float(ln["end"])] + [float(w["e"]) for w in ln.get("words", [])])
                    for ln in prebuilt_lyrics.get("lines", [])
                ),
                default=0.0,
            )
            if prebuilt_lyrics_check_duration and max_end > duration + 5.0:
                log(tr("같은 폴더의 가사 시간이 오디오 길이와 맞지 않아 건너뛰었어요."))
            else:
                lyrics = prebuilt_lyrics
                n = sum(len(ln["words"]) for ln in lyrics["lines"])
                log(tr("가사 {lines}줄을 불러왔어요 (단어 {words}개, 출처 {source})",
                       lines=len(lyrics["lines"]), words=n, source=lyrics["source"]))
        elif lines:
            spans = _lrc_spans(lrc_text, lines, duration) if (lrc_text is not None and suno_text is None) else None
            if suno_text is not None:
                _write_text_atomic(dst / "suno-alignment.json", suno_text)
            if not transcript and spans is None and archive is None and not allow_untimed:
                log("가사 시각 정보가 없어 가사 없이 가져옵니다.")
            else:
                lyrics["lines"] = word_timings(lines, transcript, spans, duration, cap)
                secs = line_sections(song.lyrics)
                if len(secs) == len(lyrics["lines"]):
                    for ln, sec in zip(lyrics["lines"], secs):
                        if sec:
                            ln["section"] = sec
                st = line_stanzas(song.lyrics)
                if len(st) == len(lyrics["lines"]):
                    for ln, k in zip(lyrics["lines"], st):
                        ln["stanza"] = k
                lyrics["source"] = "text" if not transcript and spans is None else source + ("+lrc" if spans else "")
                est = sum(w["est"] for ln in lyrics["lines"] for w in ln["words"])
                n = sum(len(ln["words"]) for ln in lyrics["lines"])
                log(f"가사: {len(lines)}줄, 단어 {n}개 (추정 {est}개, 출처 {lyrics['source']})")

        write_json(dst / "lyrics.json", lyrics)
        suno_path = dst / "suno-alignment.json"
        if suno_text is None and _probe_checked(suno_path, "file"):
            suno_path.unlink()
        if created_dir:
            # Brand-new project directory: atomic temp+replace works on every volume (including exFAT)
            # and failure removes the entire newly created directory.
            write_json(dst / "marks.json", {"schema_version": SCHEMA_VERSION, "marks": []})
            write_json(dst / "candidates.json", {"schema_version": SCHEMA_VERSION, "candidates": []})
        write_json(dst / "project.json", {
            "schema_version": SCHEMA_VERSION, "title": song.title, "slug": dst.name, "audio": target.name,
            "sample_rate": sr, "channels": ch, "duration": round(duration, 4), "audio_sha256": new_audio_sha,
            "source": {"song_dir": str(archive or src), "audio": audio.name, "imported_at": now_iso()},
        })
        (dst / "candidates").mkdir(exist_ok=True)
        if stem_files:
            stems.import_stems(
                Project(dst),
                stem_files,
                source=stem_source,
                sample_locked=True if sample_locked else None,
                log=log,
            )
        elif (dst / "stems.json").is_file() and not (dst / "stems.json").is_symlink() and old_audio_sha != new_audio_sha:
            proj = Project(dst)
            with proj.lock():
                sdata = read_json(dst / "stems.json", None)
                if isinstance(sdata, dict):
                    for part in sdata.get("parts") or []:
                        if isinstance(part, dict):
                            part["fix"] = False
                            part["pitch_ok"] = False
                            part["stale"] = True
                    if isinstance(sdata.get("source"), dict):
                        sdata["source"]["sample_locked"] = False
                    write_json(dst / "stems.json", sdata)
        if midis:
            from . import melody
            melody.import_midi(Project(dst), midis, log=log, skipped=skipped)
        if not created_dir:
            for name in ("marks.json", "candidates.json"):
                if _os.is_link(dst / name):
                    raise ProjectError(tr("심볼릭 링크에는 가져올 수 없어요: {path}", path=dst / name))
            for name, lock_name, empty in (
                ("marks.json", ".app-write.lock", {"schema_version": SCHEMA_VERSION, "marks": []}),
                ("candidates.json", ".engine.lock", {"schema_version": SCHEMA_VERSION, "candidates": []}),
            ):
                with file_lock(dst / lock_name):
                    _create_json_exclusive(dst / name, empty)
        log(f"프로젝트: {dst}")
    return dst


def retime_lyrics(project, suno_words: str, log=print) -> dict:
    """Replace a project's word timings with Suno's own lyric alignment, keeping the lyric text.

    `suno_words` is a path to the saved `audio-lyrics-alignment` result (or `start end word` lines), or that
    text itself. Whisper word times on a full mix run early by up to a second; Suno's are where the words are
    sung. Refuses an alignment that matches less than 60% of the words: that is most likely another take.
    """
    src = str(suno_words).strip()
    text = src if src[:1] in "{[" or "\n" in src else Path(src).expanduser().read_text(encoding="utf-8")
    try:
        transcript = L.suno_words(text)
    except L.LyricsError as e:
        raise ProjectError(str(e)) from None
    lyr_path = project.root / "lyrics.json"
    suno_path = project.root / "suno-alignment.json"
    with file_lock(project.root / ".import.lock"), project.lock():
        for check_p in (lyr_path, suno_path):
            if _os.is_link(check_p):
                raise ProjectError(tr("심볼릭 링크는 다룰 수 없어요: {path}", path=check_p))
        old = read_json(lyr_path, {"lines": []})
        lines = [ln["text"] for ln in old.get("lines", [])]
        if not lines:
            raise ProjectError("이 프로젝트에는 가사가 없습니다.")
        new = word_timings(lines, transcript, None, float(project.meta["duration"]), False)
        secs = _sections_for(project, lines) or [ln.get("section") for ln in old["lines"]]
        for ln, sec in zip(new, secs):
            if sec:
                ln["section"] = sec
        for ln, k in zip(new, stanzas_for(project, lines) or [ln.get("stanza") for ln in old["lines"]]):
            if k is not None:
                ln["stanza"] = k
        n = sum(len(ln["words"]) for ln in new)
        est = sum(w["est"] for ln in new for w in ln["words"])
        if n and (n - est) / n < 0.6:
            raise ProjectError(f"가사와 맞는 단어가 {n - est}/{n}개뿐입니다. 다른 테이크의 정렬 같습니다(곡 ID를 확인하세요).")
        shifts = [w2["s"] - w1["s"] for l1, l2 in zip(old.get("lines", []), new) if len(l1.get("words", [])) == len(l2["words"])
                  for w1, w2 in zip(l1["words"], l2["words"])]
        with _rollback_on_failure(project.root, [lyr_path, suno_path]):
            _write_text_atomic(suno_path, text)
            write_json(lyr_path, {"schema_version": SCHEMA_VERSION, "source": "suno", "lines": new})
    out = {"words": n, "estimated": est,
           "median_shift": round(sorted(shifts)[len(shifts) // 2], 3) if shifts else None}
    log(f"가사 시각을 Suno 정렬로 바꿨습니다: 단어 {n}개(추정 {est}개)"
        + (f", 예전보다 가운데값 {out['median_shift']:+.2f}초" if shifts else ""))
    if project.lyrics_offset:
        log(f"앱의 가사 오프셋이 {project.lyrics_offset:+.2f}초로 남아 있습니다. 필요 없으면 앱에서 0으로 돌리세요.")
    return out
