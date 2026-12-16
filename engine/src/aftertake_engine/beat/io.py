"""Beat project files and MIDI import and export."""
from __future__ import annotations

import copy
import random
import re
import shutil
import unicodedata
from datetime import datetime
from pathlib import Path

from ..messages import t as tr
from ..project import (
    SCHEMA_VERSION, Project, ProjectError, now_iso, projects_root, read_json, safe_project_path, write_json,
)
from ._values import _new_id
from .mix import _mix_rows
from .normalize import (
    _sanitize_doc, _build_section, _validate_row_ids, _normalize_instruments, _normalize_clips,
    _validate_sections,
)
from .presets import (
    SAMPLE_RATE, NO_CHORD, DEFAULT_ROOM, DEFAULT_TRACKS, MAX_TRACKS, MAX_INSTRUMENTS, MAX_CLIPS, VIBES,
)


def _slug(title: str) -> str:
    name = unicodedata.normalize("NFC", title.strip())
    return re.sub(r"[^\w\-]+", "-", name).strip("-") or "beat"


def _reserve_and_create_dir(title: str, root: Path | None = None) -> tuple[Path, str]:
    clean = title.strip() or "beat"
    base = root or projects_root()
    base.mkdir(parents=True, exist_ok=True)
    slug = _slug(clean)
    n = 1
    while True:
        name = slug if n == 1 else f"{slug}-{n}"
        dst = base / name
        try:
            dst.mkdir()
            return dst, clean
        except FileExistsError:
            n += 1


def _project_meta(title: str, slug: str) -> dict:
    return {
        "schema_version": SCHEMA_VERSION, "kind": "beat", "title": title, "slug": slug,
        "sample_rate": SAMPLE_RATE, "channels": 2, "created": datetime.now().astimezone().isoformat(timespec="seconds"),
    }


def new_beat(title: str, root: Path | None = None) -> Path:
    """A new beat folder with its project.json. The app writes beat.json into it (the starting beat it chose)."""
    dst, clean = _reserve_and_create_dir(title, root)
    try:
        write_json(dst / "project.json", _project_meta(clean, dst.name))
    except BaseException:
        shutil.rmtree(dst, ignore_errors=True)
        raise
    return dst


def is_beat(p: Project) -> bool:
    return (p.meta or {}).get("kind") == "beat"


def _read_doc(path: Path, slug: str) -> dict | None:
    try:
        return read_json(path)
    except (ValueError, OSError) as e:
        raise ProjectError(tr("beat.json을 읽지 못했어요: {slug}", slug=slug)) from e


def _read_app_state(p: Project) -> dict:
    try:
        data = read_json(p.root / "app.json", {}) or {}
        return data if isinstance(data, dict) else {}
    except (ValueError, OSError):
        return {}


def _handled_proposals(p: Project) -> dict[str, str]:
    raw = _read_app_state(p).get("handled_proposals")
    return {k: v for k, v in raw.items() if isinstance(k, str) and isinstance(v, str)} if isinstance(raw, dict) else {}


def import_midi_to_beat(path: str | Path | list, *, title: str | None = None, project: Project | None = None,
                        preview: bool = False, root: Path | None = None, song_clock: dict | None = None) -> dict:
    """One converter for the app (read-only preview), new beats, and proposals on existing beats."""
    from ..midi import MidiError, midi_to_beat_spec
    from .proposals import _save_new_beat, _save_proposal

    if song_clock is not None and (not preview or project is not None):
        raise ProjectError("A song clock requires a standalone MIDI preview.")
    if (title is not None and (project is not None or preview or not title.strip())) or (
            not preview and project is None and title is None):
        raise ProjectError("Specify either a new title or an existing beat project.")
    current = None
    if project is not None:
        if not is_beat(project):
            raise ProjectError(tr("비트 프로젝트가 아니에요: {slug}", slug=project.root.name))
        current = _read_doc(project.root / "beat.json", project.root.name)
        if not current:
            raise ProjectError(tr("beat.json이 아직 없어요: {slug}", slug=project.root.name))
        _validate_row_ids(current)
        if not preview:
            current = _sanitize_doc(current)
    doc = copy.deepcopy(current) if current else {
        "schema_version": SCHEMA_VERSION, "key": {"root": 0, "mode": "major"}, "sections": [],
        "tracks": copy.deepcopy(DEFAULT_TRACKS), "room": DEFAULT_ROOM, "seed": random.randint(1, 999_999),
        "keys": {"sound": "ep", "rhythm": "hold", "gain_db": 0.0},
        "bass": {"sound": "808", "rhythm": "kick", "gain_db": 0.0},
    }

    # Only replace the empty starter. Append to real arrangements without changing their sounds or timing.
    sections = doc["sections"]
    if len(sections) == 1 and not any(doc.get(k) for k in ("clips", "instruments", "audio_tracks", "automation")):
        s = sections[0]
        if (not s.get("fills") and not s.get("mute") and not s["pattern"]["hits"]
                and (s.get("chords") in ([None], [NO_CHORD], [])
                     or (s["bars"] == 8 and s["chords"] == ["C", "Am", "F", "G"] and doc["tempo"] == 90))):
            sections.clear()
    start = sum(s["bars"] for s in sections)
    try:
        spec = midi_to_beat_spec(path, section_slots=32 - len(sections), use_builtin=not sections,
                                 song_clock=song_clock)
    except MidiError as e:
        raise ProjectError(str(e)) from e
    report = spec["report"]
    if not sections:
        doc.update(tempo=spec["tempo"], swing=0.5, humanize=False)
        for target, sound in spec["builtins"].items():
            doc[target]["sound"] = sound
    else:
        if doc["tempo"] != spec["tempo"]:
            report["warnings"]["project_tempo"] = 1
        if doc["swing"] != 0.5 or doc["humanize"]:
            report["warnings"]["project_groove"] = 1

    # Remap custom/occupied drum IDs once, including every fill. Reuse unchanged factory rows.
    taken = _mix_rows(doc)
    remap = {}
    for row in spec["tracks"]:
        rid = row["id"]
        if any(t["id"] == rid and t["sound"] == row["sound"] and not t.get("sample")
               and not t.get("pitch_semi") and not doc.get("mixer", {}).get(rid, {}).get("mute")
               for t in doc["tracks"]):
            continue
        if rid in taken:
            remap[rid] = row["id"] = "drum-" + _new_id()
        doc["tracks"].append(row)
        taken.add(row["id"])
    for info in report["tracks"]:
        if info["drums"]:
            info["rows"] = [remap.get(k, k) for k in info["rows"]]
    for key, maximum in (("tracks", MAX_TRACKS), ("instruments", MAX_INSTRUMENTS), ("clips", MAX_CLIPS)):
        if len(doc.get(key, [])) + (0 if key == "tracks" else len(spec[key])) > maximum:
            raise ProjectError(tr("비트에 넣을 수 있는 한도를 넘었어요. 더 짧은 구간이나 적은 트랙을 선택하세요. ({limit})",
                                  limit=f"{maximum} {key}"))
    drum_ids = {t["id"] for t in doc["tracks"]}
    for sec in spec["sections"]:
        for grid in [sec["pattern"], *sec.get("fills", [])]:
            grid["hits"] = {remap.get(k, k): v for k, v in grid["hits"].items()}
        sections.append(_build_section(sec, vibe_cfg=VIBES["empty"], key_root=0, default_chords=[NO_CHORD],
                                       valid_tracks=drum_ids))
    _validate_sections(sections)
    if spec["instruments"]:
        doc.setdefault("instruments", []).extend(_normalize_instruments(spec["instruments"], taken))
    _validate_row_ids(doc)
    for clip in spec["clips"]:
        clip["start_bar"] += start
    if spec["clips"]:
        targets = {"keys", "bass"} | {t["id"] for t in doc.get("instruments", [])}
        doc.setdefault("clips", []).extend(_normalize_clips(spec["clips"], targets))
    report.update(start_bar=start, effective_tempo=doc["tempo"])
    doc["updated"] = now_iso()
    if preview:
        return {"beat": doc, "report": report, "base_updated": (current or {}).get("updated", "")}
    if current is None:
        result = _save_new_beat(doc, title, root)
    else:
        result = _save_proposal(project, current, doc, "MIDI", "", None)
    return {**result, "report": report}


def export_beat_midi(project: Project, out_path: str | Path | None = None, *, confine_to_project: bool = False) -> dict:
    """Export the project's current `beat.json` as a standard Type-1 `.mid` file."""
    from .. import midi as midi_mod
    from .proposals import _frame

    if not is_beat(project):
        raise ProjectError(tr("비트 프로젝트가 아니에요: {slug}", slug=project.root.name))
    doc = _read_doc(project.root / "beat.json", project.root.name)
    if not doc:
        raise ProjectError(tr("beat.json이 아직 없어요: {slug}", slug=project.root.name))
    clean = _sanitize_doc(doc)
    tempo, bars, _ = _frame(clean)
    slug = _slug(project.meta.get("title") or project.root.name)
    if confine_to_project:
        if out_path is None:
            rel = f"bases/beat-{slug}.mid"
        else:
            raw = str(out_path).strip()
            if not raw:
                raise ProjectError(tr("MIDI 파일 경로가 비어 있어요."))
            rel = raw if ("/" in raw or "\\" in raw) else f"bases/{raw}"
        dest = safe_project_path(project.root, rel, allowed_subdirs=("bases",))
    elif out_path is None:
        dest = safe_project_path(project.root, f"bases/beat-{slug}.mid", allowed_subdirs=("bases",))
    else:
        dest = Path(out_path).expanduser()
    if dest.suffix.lower() not in (".mid", ".midi"):
        raise ProjectError(tr("MIDI 파일 경로는 .mid 확장자여야 해요: {path}", path=dest))
    if dest.is_symlink():
        raise ProjectError(tr("심볼릭 링크에는 저장할 수 없어요: {path}", path=dest))
    if dest.exists() and not dest.is_file():
        raise ProjectError(tr("MIDI 파일로 쓸 수 없는 경로예요: {path}", path=dest))
    written = midi_mod.write_beat_midi(clean, dest)
    tracks = midi_mod.read(written)
    return {
        "file": str(written),
        "tempo": tempo,
        "bars": bars,
        "duration": round(bars * 4 * 60 / tempo, 3),
        "tracks": [{"name": t["name"], "is_drum": t["is_drum"], "notes": len(t["notes"])} for t in tracks],
    }
