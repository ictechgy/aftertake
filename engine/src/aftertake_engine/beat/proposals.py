"""Create a beat, suggest edits and describe the current project and pending proposals."""
from __future__ import annotations

import copy
import random
import shutil
import uuid
from datetime import datetime
from pathlib import Path

from ..messages import t as tr
from ..project import SCHEMA_VERSION, Project, ProjectError, json_int, now_iso, read_json, write_json
from ._values import _num_in_range
from .chords import (
    _prefers_flats, _format_chord, _parse_key, _mood_symbols, _transpose_chords, _match_vibe, _inferred_energy,
)
from .io import _reserve_and_create_dir, _project_meta, is_beat, _read_doc, _handled_proposals
from .mix import (
    _DELAY_NUMBERS, _DIVISIONS, _MIX_FIELDS, _normalize_au, _apply_midi_mapping_edits, _apply_au_bypass_edits,
    _preserve_au_state, _preserve_au_inserts, _au_metadata, _mix_summary, _mix_object, _mix_fields, _mix_bus,
    _mix_rows, _normalize_mix, _sanitize_mix, _merge_mix_patch, _apply_mixer_edits, _apply_automation_edits,
)
from .normalize import (
    _normalize_sound, _sanitize_doc, _build_section, _validate_row_ids, _AUDIO_FIELDS, _set_audio,
    _apply_audio_edits, _normalize_instruments, _normalize_clips, _apply_instrument_edits, _apply_clip_edits,
    _validate_sections, _default_sections_for_vibe,
)
from .presets import (
    NO_CHORD, MAX_PENDING_PROPOSALS, TEMPO_RANGE, SWING_RANGE, GAIN_RANGE, ROOM_RANGE, DEFAULT_ROOM,
    DEFAULT_TRACKS, KEYS_RHYTHMS, BASS_RHYTHMS, KEYS_SOUNDS, BASS_SOUNDS, MAX_AUDIO_TRACKS, MAX_AUDIO_CLIPS,
    DRUM_PRESETS, MOODS, VIBES,
)


def create_beat(
    title: str,
    *,
    vibe: str = "hiphop",
    tempo: float | None = None,
    swing: float | None = None,
    key: str | dict | None = None,
    mood: str | None = None,
    sections: list[dict] | None = None,
    keys_rhythm: str | None = None,
    bass_rhythm: str | None = None,
    keys_sound: str | None = None,
    bass_sound: str | None = None,
    humanize: bool = True,
    room: float | None = None,
    seed: int | None = None,
    instruments: list[dict] | None = None,
    clips: list[dict] | None = None,
    mixer: dict | None = None,
    delay: dict | None = None,
    master: dict | None = None,
    automation: list[dict] | None = None,
    audio_tracks: list[dict] | None = None,
    audio_clips: list[dict] | None = None,
    linked_song: str | None = None,
    midi_mappings: list[dict] | None = None,
    root: Path | None = None,
) -> dict:
    """Create a complete starter beat project cleanly validated before creating the folder on disk."""
    if vibe not in VIBES:
        raise ProjectError(f"vibe는 {', '.join(VIBES)} 중 하나예요: {vibe}")
    cfg = VIBES[vibe]
    parsed_key = _parse_key(key) if key is not None else {"root": 0, "mode": "minor" if MOODS[cfg["default_mood"]][0] else "major"}
    if mood is not None:
        is_minor, default_chords = _mood_symbols(mood, parsed_key["root"])
        parsed_key["mode"] = "minor" if is_minor else "major"
    elif vibe == "empty" and key is None:
        default_chords = ["C", "Am", "F", "G"]
    else:
        _, default_chords = _mood_symbols(cfg["default_mood"], parsed_key["root"])
        if key is not None:
            if parsed_key["mode"] == "minor" and not MOODS[cfg["default_mood"]][0]:
                _, default_chords = _mood_symbols("dark", parsed_key["root"])
            elif parsed_key["mode"] == "major" and MOODS[cfg["default_mood"]][0]:
                _, default_chords = _mood_symbols("warm", parsed_key["root"])

    tempo_val = _num_in_range(cfg["tempo"] if tempo is None else tempo, *TEMPO_RANGE, "tempo")
    swing_val = _num_in_range(cfg["swing"] if swing is None else swing, *SWING_RANGE, "swing")
    kr = cfg["keys_rhythm"] if keys_rhythm is None else keys_rhythm
    br = cfg["bass_rhythm"] if bass_rhythm is None else bass_rhythm
    if kr not in KEYS_RHYTHMS:
        raise ProjectError(f"keys_rhythm은 {', '.join(KEYS_RHYTHMS)} 중 하나예요: {kr}")
    if br not in BASS_RHYTHMS:
        raise ProjectError(f"bass_rhythm은 {', '.join(BASS_RHYTHMS)} 중 하나예요: {br}")
    ks = _normalize_sound(keys_sound, KEYS_SOUNDS, "keys_sound") if keys_sound is not None else "ep"
    bs = _normalize_sound(bass_sound, BASS_SOUNDS, "bass_sound") if bass_sound is not None else "808"
    if type(humanize) is not bool:
        raise ProjectError("humanize는 true/false로 주세요")
    room_val = DEFAULT_ROOM if room is None else _num_in_range(room, *ROOM_RANGE, "room")
    seed_val = random.randint(1, 999_999) if seed is None else json_int(seed, 1, 999_999_999)
    if seed_val is None:
        raise ProjectError("seed는 1 이상의 정수로 주세요")

    tracks = copy.deepcopy(DEFAULT_TRACKS)
    valid_tracks = {t["id"] for t in tracks}
    if sections is None:
        built_sections = _default_sections_for_vibe(vibe, parsed_key["root"], default_chords, valid_tracks)
    else:
        if not isinstance(sections, list):
            raise ProjectError("sections는 구간 목록으로 주세요")
        built_sections = [
            _build_section(spec, vibe_cfg=cfg, key_root=parsed_key["root"],
                           default_chords=default_chords, valid_tracks=valid_tracks)
            for spec in sections
        ]
    _validate_sections(built_sections)

    doc: dict = {
        "schema_version": SCHEMA_VERSION,
        "tempo": tempo_val,
        "swing": swing_val,
        "key": parsed_key,
        "tracks": tracks,
        "sections": built_sections,
        "keys": {"sound": ks, "rhythm": kr, "gain_db": 0.0},
        "bass": {"sound": bs, "rhythm": br, "gain_db": 0.0},
        "humanize": humanize,
        "room": room_val,
        "seed": seed_val,
        "updated": now_iso(),
    }
    clean_inst = _normalize_instruments(instruments, valid_tracks) if instruments is not None else []
    if clean_inst:
        doc["instruments"] = clean_inst
    valid_clip_targets = {"keys", "bass"} | {i["id"] for i in clean_inst}
    clean_clips = _normalize_clips(clips, valid_clip_targets) if clips is not None else []
    if clean_clips:
        doc["clips"] = clean_clips
    _set_audio(doc, dict(audio_tracks=audio_tracks, audio_clips=audio_clips, linked_song=linked_song), strict=True)
    doc.update(_normalize_mix(doc, dict(mixer=mixer, delay=delay, master=master, automation=automation,
                                        midi_mappings=midi_mappings), strict=True))

    return _save_new_beat(doc, title, root)


def _save_new_beat(doc: dict, title: str, root: Path | None) -> dict:
    dst, clean = _reserve_and_create_dir(title, root)
    try:
        write_json(dst / "beat.json", doc)
        write_json(dst / "project.json", _project_meta(clean, dst.name))
    except BaseException:
        shutil.rmtree(dst, ignore_errors=True)
        raise
    out = summary(Project(dst))
    out["created"] = True
    out["open_hint"] = "AfterTake 앱이 열려 있으면 상단 알림의 [열기] 또는 파일 → 프로젝트 메뉴에서 바로 열 수 있어요."
    return out


def _find_section_index(sections: list[dict], target: dict) -> int:
    if "id" in target and target["id"] is not None:
        tid = target["id"]
        idx = next((i for i, s in enumerate(sections) if s.get("id") == tid), None)
        if idx is None:
            raise ProjectError(f"구간 id를 찾지 못했어요: {tid}")
        return idx
    if "index" in target and target["index"] is not None:
        idx = json_int(target["index"], 0, len(sections) - 1)
        if idx is None:
            raise ProjectError(f"구간 index는 0–{len(sections) - 1} 정수여야 해요: {target['index']}")
        return idx
    if "name" in target and target["name"] is not None:
        tname = target["name"]
        hits = [i for i, s in enumerate(sections) if s.get("name") == tname]
        if not hits:
            raise ProjectError(f"'{tname}' 구간을 찾지 못했어요")
        if len(hits) > 1:
            raise ProjectError(f"같은 이름의 구간이 여러 개 있어요({tname}). id나 index로 지정해 주세요")
        return hits[0]
    raise ProjectError("고칠 구간을 id, index, 또는 name으로 지정해 주세요")


def _apply_section_edits(
    sections: list[dict],
    edits: list[dict],
    *,
    vibe_cfg: dict,
    key_root: int,
    default_chords: list[str | None],
    valid_tracks: set[str],
) -> list[dict]:
    if not isinstance(edits, list) or not edits:
        raise ProjectError("section_edits는 비어 있지 않은 목록으로 주세요")
    out = copy.deepcopy(sections)
    for edit in edits:
        if not isinstance(edit, dict):
            raise ProjectError("section_edits의 각 항목은 딕셔너리로 주세요")
        action = edit.get("action", "update")
        if action not in ("update", "add", "remove", "move"):
            raise ProjectError(f"section_edits action은 update, add, remove, move 중 하나예요: {action}")
        if action == "update":
            idx = _find_section_index(out, edit)
            out[idx] = _build_section(edit, vibe_cfg=vibe_cfg, key_root=key_root,
                                      default_chords=default_chords, valid_tracks=valid_tracks, base_section=out[idx])
        elif action == "add":
            new_sec = _build_section(edit, vibe_cfg=vibe_cfg, key_root=key_root,
                                     default_chords=default_chords, valid_tracks=valid_tracks)
            if "after" in edit and edit["after"] is not None:
                ref = edit["after"]
                if isinstance(ref, dict):
                    pos = _find_section_index(out, ref) + 1
                elif type(ref) is int:
                    pos = 0 if ref == -1 else (_find_section_index(out, {"index": ref}) + 1)
                elif isinstance(ref, str):
                    if any(s.get("id") == ref for s in out):
                        pos = _find_section_index(out, {"id": ref}) + 1
                    else:
                        pos = _find_section_index(out, {"name": ref}) + 1
                else:
                    raise ProjectError("after는 구간 id, 이름, 또는 위치로 주세요")
            elif "at" in edit and edit["at"] is not None:
                pos = json_int(edit["at"], 0, len(out))
                if pos is None:
                    raise ProjectError(f"at 위치는 0–{len(out)} 정수여야 해요")
            else:
                pos = len(out)
            out.insert(pos, new_sec)
        elif action == "remove":
            if len(out) <= 1:
                raise ProjectError("구간은 적어도 하나 남겨야 해요")
            idx = _find_section_index(out, edit)
            out.pop(idx)
        elif action == "move":
            idx = _find_section_index(out, edit)
            to = json_int(edit.get("to"), 0, len(out) - 1)
            if to is None:
                raise ProjectError(f"move의 to는 0–{len(out) - 1} 정수여야 해요")
            item = out.pop(idx)
            out.insert(to, item)
    return out


def _describe_changes(old: dict, new: dict) -> list[str]:
    changes: list[str] = []
    if old.get("tempo") != new.get("tempo"):
        changes.append(f"빠르기 {old['tempo']:g}→{new['tempo']:g} BPM")
    if old.get("key") != new.get("key"):
        ok = old.get("key", {})
        nk = new.get("key", {})
        on = _format_chord(ok.get("root", 0), "m" if ok.get("mode") == "minor" else "", _prefers_flats(ok.get("root", 0), ok.get("mode", "major")))
        nn = _format_chord(nk.get("root", 0), "m" if nk.get("mode") == "minor" else "", _prefers_flats(nk.get("root", 0), nk.get("mode", "major")))
        changes.append(f"키 {on}→{nn}")
    if old.get("swing") != new.get("swing"):
        changes.append(f"스윙 {old['swing']:g}→{new['swing']:g}")
    if (old.get("keys") or {}) != (new.get("keys") or {}):
        changes.append("건반 설정")
    if (old.get("bass") or {}) != (new.get("bass") or {}):
        changes.append("베이스 설정")
    if old.get("humanize") != new.get("humanize"):
        changes.append("사람 손맛")
    old_room = float(old["room"]) if old.get("room") is not None else 0.0
    new_room = float(new["room"]) if new.get("room") is not None else 0.0
    if abs(old_room - new_room) > 1e-6:
        changes.append(f"공간감 {int(round(old_room * 100))}%→{int(round(new_room * 100))}%")
    old_by_id = {s.get("id"): s for s in old.get("sections", [])}
    new_by_id = {s.get("id"): s for s in new.get("sections", [])}
    added = [s["name"] for s in new.get("sections", []) if s.get("id") not in old_by_id]
    removed = [s["name"] for s in old.get("sections", []) if s.get("id") not in new_by_id]
    if added:
        changes.append(f"구간 추가: {', '.join(added)}")
    if removed:
        changes.append(f"구간 삭제: {', '.join(removed)}")
    modified = [
        s["name"] for s in new.get("sections", [])
        if s.get("id") in old_by_id and s != old_by_id[s["id"]]
    ]
    if modified:
        changes.append(f"구간 수정: {', '.join(modified)}")
    elif [s.get("id") for s in old.get("sections", [])] != [s.get("id") for s in new.get("sections", [])] and not added and not removed:
        changes.append("구간 순서")
    if (old.get("instruments") or []) != (new.get("instruments") or []):
        changes.append("악기 트랙")
    if (old.get("clips") or []) != (new.get("clips") or []):
        changes.append("MIDI 클립")
    for field, name in zip(_AUDIO_FIELDS, ("오디오 트랙", "오디오 클립", "연결된 곡")):
        if old.get(field) != new.get(field):
            changes.append(name)
    for field, name in zip(_MIX_FIELDS, ("믹서", "딜레이", "마스터", "오토메이션", "MIDI 매핑")):
        if old.get(field) != new.get(field):
            changes.append(name)
    return changes[:6]


def propose_beat(
    project: Project,
    *,
    label: str,
    note: str = "",
    vibe: str | None = None,
    tempo: float | None = None,
    swing: float | None = None,
    key: str | dict | None = None,
    mood: str | None = None,
    sections: list[dict] | None = None,
    section_edits: list[dict] | None = None,
    keys_rhythm: str | None = None,
    bass_rhythm: str | None = None,
    keys_sound: str | None = None,
    bass_sound: str | None = None,
    keys_gain_db: float | None = None,
    bass_gain_db: float | None = None,
    keys_pan: float | None = None,
    bass_pan: float | None = None,
    keys_room_send: float | None = None,
    bass_room_send: float | None = None,
    humanize: bool | None = None,
    room: float | None = None,
    instruments: list[dict] | None = None,
    instrument_edits: list[dict] | None = None,
    clips: list[dict] | None = None,
    clip_edits: list[dict] | None = None,
    mixer: dict | None = None,
    mixer_edits: dict | None = None,
    delay: dict | None = None,
    master: dict | None = None,
    automation: list[dict] | None = None,
    automation_edits: list[dict] | None = None,
    audio_track_edits: list[dict] | None = None,
    audio_clip_edits: list[dict] | None = None,
    midi_mapping_edits: list[dict] | None = None,
    au_bypass_edits: list[dict] | None = None,
) -> dict:
    """Propose an AI beat revision in `beat_proposals.json` without overwriting the app's `beat.json`."""
    if not is_beat(project):
        raise ProjectError(tr("비트 프로젝트가 아니에요: {slug}", slug=project.root.name))
    clean_label = label.strip() if isinstance(label, str) else ""
    if not clean_label:
        raise ProjectError("제안 이름(label)을 써 주세요")
    if sections is not None and section_edits is not None:
        raise ProjectError("sections와 section_edits 중 하나만 주세요")
    if instruments is not None and instrument_edits is not None:
        raise ProjectError("instruments와 instrument_edits 중 하나만 주세요")
    if clips is not None and clip_edits is not None:
        raise ProjectError("clips와 clip_edits 중 하나만 주세요")
    if mixer is not None and mixer_edits is not None:
        raise ProjectError("mixer와 mixer_edits 중 하나만 주세요")
    if automation is not None and automation_edits is not None:
        raise ProjectError("automation과 automation_edits 중 하나만 주세요")

    current = _read_doc(project.root / "beat.json", project.root.name)
    if not current:
        raise ProjectError(tr("beat.json이 아직 없어요: {slug}", slug=project.root.name))
    _validate_row_ids(current)
    current = _sanitize_doc(current)

    cand = copy.deepcopy(current)
    old_vibe_id = _match_vibe(current)
    parsed_key = _parse_key(key) if key is not None else None
    if vibe is not None:
        if vibe not in VIBES or vibe == "empty":
            raise ProjectError(f"vibe는 {', '.join(k for k in VIBES if k != 'empty')} 중 하나예요: {vibe}")
        vcfg = VIBES[vibe]
        for s in cand.get("sections", []):
            e = _inferred_energy(s, old_vibe_id)
            drum_id, r_mute = vcfg["recipes"][e]
            s["pattern"] = copy.deepcopy(DRUM_PRESETS[drum_id])
            s["mute"] = list(r_mute)
        cand["tempo"] = vcfg["tempo"]
        cand["swing"] = vcfg["swing"]
        cand["keys"]["rhythm"] = vcfg["keys_rhythm"]
        cand["bass"]["rhythm"] = vcfg["bass_rhythm"]
        if parsed_key is not None:
            cand["key"] = dict(parsed_key)
            mood_id = vcfg["default_mood"]
            if parsed_key["mode"] == "minor" and not MOODS[mood_id][0]:
                mood_id = "dark"
            elif parsed_key["mode"] == "major" and MOODS[mood_id][0]:
                mood_id = "warm"
            _, syms = _mood_symbols(mood_id, parsed_key["root"])
        else:
            is_minor, syms = _mood_symbols(vcfg["default_mood"], cand["key"]["root"])
            cand["key"]["mode"] = "minor" if is_minor else "major"
        for s in cand.get("sections", []):
            s["chords"] = list(syms)
        active_vibe_id = vibe
    else:
        active_vibe_id = old_vibe_id

    vcfg = VIBES[active_vibe_id]
    if tempo is not None:
        cand["tempo"] = _num_in_range(tempo, *TEMPO_RANGE, "tempo")
    if swing is not None:
        cand["swing"] = _num_in_range(swing, *SWING_RANGE, "swing")
    if keys_rhythm is not None:
        if keys_rhythm not in KEYS_RHYTHMS:
            raise ProjectError(f"keys_rhythm은 {', '.join(KEYS_RHYTHMS)} 중 하나예요: {keys_rhythm}")
        cand["keys"]["rhythm"] = keys_rhythm
    if keys_sound is not None:
        cand["keys"]["sound"] = _normalize_sound(keys_sound, KEYS_SOUNDS, "keys_sound")
    if bass_rhythm is not None:
        if bass_rhythm not in BASS_RHYTHMS:
            raise ProjectError(f"bass_rhythm은 {', '.join(BASS_RHYTHMS)} 중 하나예요: {bass_rhythm}")
        cand["bass"]["rhythm"] = bass_rhythm
    if bass_sound is not None:
        cand["bass"]["sound"] = _normalize_sound(bass_sound, BASS_SOUNDS, "bass_sound")
    if keys_gain_db is not None:
        cand["keys"]["gain_db"] = _num_in_range(keys_gain_db, *GAIN_RANGE, "keys_gain_db")
    if bass_gain_db is not None:
        cand["bass"]["gain_db"] = _num_in_range(bass_gain_db, *GAIN_RANGE, "bass_gain_db")
    for part, pan, send in (("keys", keys_pan, keys_room_send), ("bass", bass_pan, bass_room_send)):
        if pan is not None:
            cand[part]["pan"] = _num_in_range(pan, -1.0, 1.0, f"{part}_pan")
        if send is not None:
            cand[part]["room_send"] = _num_in_range(send, *ROOM_RANGE, f"{part}_room_send")
    if humanize is not None:
        if type(humanize) is not bool:
            raise ProjectError("humanize는 true/false로 주세요")
        cand["humanize"] = humanize
    if room is not None:
        rv = _num_in_range(room, *ROOM_RANGE, "room")
        if not (current.get("room") is None and rv == 0.0):
            cand["room"] = rv

    if parsed_key is not None and vibe is None:
        old_root = int(cand["key"]["root"])
        cand["key"] = dict(parsed_key)
        delta = parsed_key["root"] - old_root
        flats = _prefers_flats(parsed_key["root"], parsed_key["mode"])
        if mood is None and sections is None:
            for s in cand.get("sections", []):
                s["chords"] = _transpose_chords(s.get("chords") or [], delta, flats)

    voiced = next(
        (s.get("chords") for s in cand.get("sections", []) if any(c not in (None, NO_CHORD) for c in (s.get("chords") or []))),
        None,
    )
    default_chords = list(voiced) if voiced else _mood_symbols(vcfg["default_mood"], cand["key"]["root"])[1]
    if mood is not None:
        is_minor, syms = _mood_symbols(mood, cand["key"]["root"])
        cand["key"]["mode"] = "minor" if is_minor else "major"
        default_chords = syms
        if sections is None:
            for s in cand.get("sections", []):
                s["chords"] = list(syms)

    valid_tracks = {t["id"] for t in cand.get("tracks", []) if isinstance(t, dict) and "id" in t}
    if sections is not None:
        if not isinstance(sections, list):
            raise ProjectError("sections는 구간 목록으로 주세요")
        cand["sections"] = [
            _build_section(spec, vibe_cfg=vcfg, key_root=cand["key"]["root"],
                           default_chords=default_chords, valid_tracks=valid_tracks)
            for spec in sections
        ]
    elif section_edits is not None:
        cand["sections"] = _apply_section_edits(
            cand.get("sections", []), section_edits, vibe_cfg=vcfg, key_root=cand["key"]["root"],
            default_chords=default_chords, valid_tracks=valid_tracks,
        )
    _validate_sections(cand["sections"])

    if instruments is not None:
        if isinstance(instruments, list):
            previous = {inst["id"]: inst["au_instrument"] for inst in cand.get("instruments", []) if "au_instrument" in inst}
            replacement = []
            for inst in instruments:
                row = inst.get("id") if isinstance(inst, dict) else None
                if isinstance(row, str) and row.strip() in previous:
                    before = previous[row.strip()]
                    plugin = inst.get("au_instrument", before)
                    if isinstance(plugin, dict):
                        inst = {**inst, "au_instrument": _preserve_au_state(before, plugin)}
                replacement.append(inst)
            instruments = replacement
        next_inst = _normalize_instruments(instruments, valid_tracks)
        if next_inst:
            cand["instruments"] = next_inst
        else:
            cand.pop("instruments", None)
    elif instrument_edits is not None:
        next_inst = _apply_instrument_edits(cand.get("instruments") or [], instrument_edits, valid_tracks)
        if next_inst:
            cand["instruments"] = next_inst
        else:
            cand.pop("instruments", None)

    valid_clip_targets = {"keys", "bass"} | {i["id"] for i in cand.get("instruments", [])}
    if clips is not None:
        next_clips = _normalize_clips(clips, valid_clip_targets)
        if next_clips:
            cand["clips"] = next_clips
        else:
            cand.pop("clips", None)
    elif clip_edits is not None:
        kept_existing = [c for c in (cand.get("clips") or []) if c.get("track_id") in valid_clip_targets]
        next_clips = _apply_clip_edits(kept_existing, clip_edits, valid_clip_targets)
        if next_clips:
            cand["clips"] = next_clips
        else:
            cand.pop("clips", None)
    elif cand.get("clips"):
        kept_clips = [c for c in cand["clips"] if c.get("track_id") in valid_clip_targets]
        if kept_clips:
            cand["clips"] = kept_clips
        else:
            cand.pop("clips", None)

    audio_base = None
    if audio_track_edits is not None or audio_clip_edits is not None:
        audio_base = {key: current[key] for key in ("audio_tracks", "audio_clips") if key in current}
        tracks = cand.get("audio_tracks", [])
        clips = cand.get("audio_clips", [])
        if audio_track_edits is not None:
            tracks = _apply_audio_edits(tracks, audio_track_edits, "audio_track_edits", MAX_AUDIO_TRACKS)
        if audio_clip_edits is not None:
            clips = _apply_audio_edits(clips, audio_clip_edits, "audio_clip_edits", MAX_AUDIO_CLIPS)
        _set_audio(cand, dict(audio_tracks=tracks, audio_clips=clips, linked_song=cand.get("linked_song")), strict=True)
    _validate_row_ids(cand)

    # Remove routes and lanes for tracks dropped by this proposal before validating new edits.
    _sanitize_mix(cand)
    rows = _mix_rows(cand)
    if mixer is None and mixer_edits is not None:
        mixer = _apply_mixer_edits(cand.get("mixer", {}), mixer_edits, rows)
    elif mixer is not None:
        mixer = dict(_mix_object(mixer, "mixer", True))
        for row, strip in cand.get("mixer", {}).items():
            if "au_inserts" in strip:
                patch = _mix_object(mixer.get(row), f"mixer.{row}", True)
                mixer[row] = _preserve_au_inserts(strip, patch)
    if automation is None and automation_edits is not None:
        automation = _apply_automation_edits(cand.get("automation", []), automation_edits, rows)
    if delay is not None:
        _mix_fields(delay, "delay", True, numbers=_DELAY_NUMBERS, flags=("enabled", "ping_pong"),
                    choices={"division": _DIVISIONS})
        delay = _merge_mix_patch(cand.get("delay", {}), delay) if delay else {}
    if master is not None:
        _mix_bus(master, "master", rows, "master", True, master=True)
        previous = cand.get("master", {})
        master = _merge_mix_patch(previous if master else {}, _preserve_au_inserts(previous, master))
    mappings = cand.get("midi_mappings", [])
    if midi_mapping_edits is not None:
        mappings = _apply_midi_mapping_edits(mappings, midi_mapping_edits, rows)
    new_mix = dict(mixer=mixer, delay=delay, master=master, automation=automation, midi_mappings=mappings)
    for name, value in new_mix.items():
        if value is None:
            new_mix[name] = cand.get(name)
        cand.pop(name, None)
    cand.update(_normalize_mix(cand, new_mix, strict=True))
    if au_bypass_edits is not None:
        _apply_au_bypass_edits(cand, au_bypass_edits)

    if _same(cand, current):
        raise ProjectError("지금 비트와 바뀐 내용이 없어요")

    return _save_proposal(project, current, cand, clean_label, note, audio_base)


def _save_proposal(project: Project, current: dict, cand: dict, clean_label: str, note: str, audio_base: dict | None) -> dict:
    cand["updated"] = now_iso()
    t, b, secs = _frame(cand)
    changes = _describe_changes(current, cand)
    prop_path = project.root / "beat_proposals.json"
    with project.lock():
        existing = read_json(prop_path, {}) or {}
        raw_props = existing.get("proposals") if isinstance(existing, dict) else None
        handled = _handled_proposals(project)
        kept = [pr for pr in (raw_props if isinstance(raw_props, list) else [])
                if isinstance(pr, dict) and isinstance(pr.get("id"), str) and pr["id"] not in handled
                and isinstance(pr.get("beat"), dict)]
        kept = kept[-(MAX_PENDING_PROPOSALS - 1):]
        used_ids = {pr["id"] for pr in kept} | set(handled)
        while (pid := "p" + uuid.uuid4().hex[:8]) in used_ids:
            pass
        entry = {
            "id": pid,
            "label": clean_label,
            "note": note.strip() if isinstance(note, str) else "",
            "created": now_iso(),
            "base_updated": current.get("updated", ""),
            "beat": cand,
        }
        if audio_base is not None:
            entry["audio_base"] = audio_base
        kept.append(entry)
        write_json(prop_path, {"schema_version": SCHEMA_VERSION, "proposals": kept})

    return {
        "id": pid,
        "label": entry["label"],
        "note": entry["note"],
        "status": "pending",
        "changes": changes,
        "tempo": t,
        "key": cand["key"],
        "bars": b,
        "duration": round(b * 4 * 60 / t, 3),
        "sections": secs,
        **_mix_summary(cand),
    }


def _frame(doc: dict) -> tuple[float, int, list[dict]]:
    """Tempo, bars and the sections of a beat document: times, one chord per bar (holds filled in) and what
    actually plays (the pattern bars the section reaches, chords that aren't rests, the mutes)."""
    doc = _sanitize_doc(doc)
    tempo = float(doc["tempo"])
    bar_s = 4 * 60 / tempo
    names = {t["id"]: t.get("name", t["id"]) for t in doc.get("tracks", [])}
    sections, bar, held = [], 0, None
    for s in doc.get("sections", []):
        bars = int(s["bars"])
        cycle = s.get("chords") or [None]
        chords = []
        for j in range(bars):
            c = cycle[j % len(cycle)]
            if c == NO_CHORD:
                held = None
                chords.append(NO_CHORD)
            else:
                held = c if c is not None else held
                chords.append(held or NO_CHORD)
        pattern = s.get("pattern", {})
        played_bars = set(range(min(bars, max(1, int(pattern.get("bars", 1))))))
        hits = pattern.get("hits", {})
        muted = set(s.get("mute", []))
        drums = [names[t] for t in names
                 if t not in muted and any(h["step"] // 16 in played_bars for h in hits.get(t, []))]
        sounding = any(c != NO_CHORD for c in chords)
        sec_summary: dict = {
            "id": s.get("id"), "name": s["name"], "bars": bars, "start_bar": bar + 1,
            "start": round(bar * bar_s, 3), "end": round((bar + bars) * bar_s, 3),
            "chords": chords, "chord_cycle": list(cycle), "drums": drums,
            "keys": sounding and "keys" not in muted, "bass": sounding and "bass" not in muted,
            "mute": list(s.get("mute", [])), "pattern": pattern,
        }
        if s.get("fills"):
            sec_summary["fills"] = s["fills"]
        sections.append(sec_summary)
        bar += bars
    return tempo, bar, sections


def _same(a: dict | None, b: dict | None) -> bool:
    """The same music (when each was saved doesn't count)."""
    if a is None or b is None:
        return False
    metadata = {"updated", "linked_song"}
    return {k: v for k, v in a.items() if k not in metadata} == {k: v for k, v in b.items() if k not in metadata}


def _proposals_summary(p: Project, doc: dict) -> list[dict]:
    data = read_json(p.root / "beat_proposals.json", {}) or {}
    raw = data.get("proposals") if isinstance(data, dict) else None
    handled = _handled_proposals(p)
    out = []
    for pr in reversed(raw if isinstance(raw, list) else []):
        if not isinstance(pr, dict) or not isinstance(pr.get("id"), str):
            continue
        pid = pr["id"]
        out.append({
            "id": pid,
            "label": pr.get("label", ""),
            "note": pr.get("note", ""),
            "created": pr.get("created"),
            "status": handled.get(pid, "pending"),
            "current_base": pr.get("base_updated", "") == doc.get("updated", ""),
        })
    return out


def summary(p: Project) -> dict:
    """What the AI needs to read or refine a beat and make a song from it: tempo, key, sections in order with
    their ids, bars, times, patterns and chords, pending AI proposals, and the saved beat files, newest first. Only
    files saved with the beat they came from are listed; one made from an earlier version of the beat says so
    (`current: false`) and carries that version's own tempo and sections."""
    if not is_beat(p):
        raise ProjectError(tr("비트 프로젝트가 아니에요: {slug}", slug=p.root.name))
    doc = _read_doc(p.root / "beat.json", p.root.name)
    if not doc:
        raise ProjectError(tr("beat.json이 아직 없어요: {slug}", slug=p.root.name))
    if doc.get("audio_tracks"):
        _validate_row_ids(doc)
    _set_audio(doc, doc, strict=False)
    tempo, bars, sections = _frame(doc)
    bar_s = 4 * 60 / tempo
    key = doc.get("key", {})
    bases = []
    folder = p.root / "bases"
    for wav in sorted(folder.glob("beat-*.wav"), key=lambda f: f.stat().st_mtime, reverse=True) if folder.exists() else []:
        side = wav.with_suffix(".json")
        try:
            made_from = read_json(side) if side.exists() else None
        except (ValueError, OSError, TypeError):
            made_from = None
        if not isinstance(made_from, dict):
            continue   # a WAV without the beat it was made from: an export that didn't finish
        try:
            same_doc = _same(made_from, doc)
            entry = {"file": str(wav), "hash": wav.stem.removeprefix("beat-"), "beat": str(side),
                     "saved": datetime.fromtimestamp(wav.stat().st_mtime).astimezone().isoformat(timespec="seconds"),
                     "current": same_doc}
            if not entry["current"]:
                t, b, secs = _frame(made_from)
                entry.update({"tempo": t, "bars": b, "sections": secs})
            bases.append(entry)
        except (ProjectError, ValueError, KeyError, TypeError, ZeroDivisionError):
            continue
    proposals = _proposals_summary(p, doc)
    instruments = []
    for instrument in doc.get("instruments") or []:
        if not isinstance(instrument, dict):
            continue
        clean = {key: value for key, value in instrument.items() if key != "au_instrument"}
        au = _normalize_au(instrument.get("au_instrument"), "au_instrument", False, instrument=True)
        if au:
            clean["au_instrument"] = _au_metadata(au)
        instruments.append(clean)
    return {
        "kind": "beat", "slug": p.root.name, "title": p.meta.get("title"), "folder": str(p.root),
        "tempo": tempo, "swing": doc.get("swing"), "bar_seconds": round(bar_s, 4),
        "key": {"root": key.get("root"), "mode": key.get("mode")},
        "tracks": doc.get("tracks", []),
        "keys": doc.get("keys"), "bass": doc.get("bass"), "humanize": doc.get("humanize"),
        "room": doc.get("room") if doc.get("room") is not None else 0.0,
        "instruments": instruments,
        "clips": doc.get("clips", []),
        "audio_tracks": doc.get("audio_tracks", []),
        "audio_clips": doc.get("audio_clips", []),
        "linked_song": doc.get("linked_song"),
        **_mix_summary(_normalize_mix(doc, doc, strict=False)),
        "updated": doc.get("updated"),
        "bars": bars, "duration": round(bars * bar_s, 3),
        "sections": sections,
        "proposals": proposals,
        "pending_proposals": sum(1 for pr in proposals if pr["status"] == "pending"),
        "bases": bases,
        "lyrics_hint": "Section bars and times are the song's frame. A rap line usually fills one bar; a sung "
                       "line often two. A hint, not a rule: the cover may come out shorter than the beat. "
                       "Upload a base with current: true; if none is, ask the user to save the beat file again "
                       "(비트 저장), or use that base's own sections.",
    }
