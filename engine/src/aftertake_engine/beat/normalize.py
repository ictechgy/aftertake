"""Validate beat edits and sanitize patterns, sections, instruments, clips and audio."""
from __future__ import annotations

import copy
import re
from pathlib import Path

from ..project import ProjectError, json_int
from ._values import _new_id, _num_in_range, _clamp_finite
from .chords import _mood_symbols, _normalize_chords
from .mix import _normalize_au, _preserve_au_state, _mix_fields, _sanitize_mix
from .presets import (
    TEMPO_RANGE, SWING_RANGE, GAIN_RANGE, _RESERVED_ROW_IDS, DEFAULT_TRACKS, KEYS_RHYTHMS, BASS_RHYTHMS,
    INSTRUMENT_SOUNDS, VALID_RATCHETS, INSTRUMENT_PALETTE, _SAMPLE_EXTS, MAX_TRACKS, MAX_INSTRUMENTS, MAX_CLIPS,
    MAX_AUDIO_TRACKS, MAX_AUDIO_CLIPS, MAX_TAKES, MAX_COMP_SEGMENTS, MAX_AUDIO_SECONDS, _NOTE_LETTERS,
    FILL_PRESETS, DRUM_PRESETS, VIBES,
)


def _default_vel(step: int) -> float:
    return 0.9 if step % 4 == 0 else (0.7 if step % 2 == 0 else 0.5)


def _normalize_sound(raw: str, builtins: tuple[str, ...], kind: str) -> str:
    if not isinstance(raw, str) or not raw.strip():
        raise ProjectError(f"{kind} 음색은 문자열로 주세요")
    s = raw.strip()
    if s in builtins:
        return s
    if ".." not in s and re.fullmatch(r"sf2:[^/\\:\x00]+\.sf2(?::\d{1,5})?", s, re.IGNORECASE):
        preset = s.split(":")[2] if s.count(":") == 2 else "0"
        if int(preset) <= 65535:
            return s
    raise ProjectError(f"{kind}은 {', '.join(builtins)} 또는 'sf2:<파일.sf2[:프리셋]>' 중 하나여야 해요: {raw}")


def _hits_from_shorthand(track: str, pat: str, max_step: int) -> dict[int, float]:
    chars = re.sub(r"\s+", "", pat)
    if not chars or len(chars) > max_step + 1:
        raise ProjectError(f"{track} 리듬 문자열 길이는 1–{max_step + 1}자여야 해요: {len(chars)}")
    by_step: dict[int, float] = {}
    for step, ch in enumerate(chars):
        if ch in ".-~_":
            continue
        if ch == "x":
            by_step[step] = _default_vel(step)
        elif ch == "X":
            by_step[step] = 1.0
        elif ch in "og":
            by_step[step] = 0.4
        elif "1" <= ch <= "9":
            by_step[step] = round(min(1.0, max(0.1, int(ch) / 9.0)), 2)
        else:
            raise ProjectError(f"{track} 리듬 문자열에 알 수 없는 기호가 있어요: '{ch}' (x, X, o, 1-9, . 만 사용)")
    return by_step


def _build_hit_entry(step: int, vel: float, offset=None, ratchet=None, prob=None) -> dict:
    h: dict = {"step": step, "vel": round(vel, 4)}
    if offset is not None:
        h["offset"] = round(offset, 3)
    if ratchet is not None:
        h["ratchet"] = ratchet
    if prob is not None:
        h["prob"] = round(prob, 2)
    return h


def _normalize_pattern(raw, valid_tracks: set[str]) -> dict:
    if not isinstance(raw, dict):
        raise ProjectError("드럼 pattern은 {'bars': 1|2|4, 'hits': {...}} 꼴로 주세요")
    bars = json_int(raw.get("bars", 1), 1, 4)
    if bars not in (1, 2, 4):
        raise ProjectError("드럼 pattern.bars는 1, 2, 4 중 하나예요")
    raw_hits = raw.get("hits", {})
    if not isinstance(raw_hits, dict):
        raise ProjectError("드럼 pattern.hits는 트랙별 히트 목록({트랙: [...]})으로 주세요")
    return {"bars": bars, "hits": _normalize_hits_dict(raw_hits, bars * 16 - 1, valid_tracks)}


def _normalize_hits_dict(raw_hits: dict, max_step: int, valid_tracks: set[str]) -> dict[str, list[dict]]:
    out_hits: dict[str, list[dict]] = {}
    for track, items in raw_hits.items():
        if track not in valid_tracks:
            raise ProjectError(f"알 수 없는 드럼 트랙이에요: {track} (사용 가능: {', '.join(sorted(valid_tracks))})")
        if isinstance(items, str):
            by_step = {s: _build_hit_entry(s, v) for s, v in _hits_from_shorthand(track, items, max_step).items()}
        elif isinstance(items, list):
            by_step = {}
            for item in items:
                if type(item) is int:
                    step = json_int(item, 0, max_step)
                    if step is None:
                        raise ProjectError(f"{track}의 step은 0–{max_step} 정수여야 해요: {item}")
                    by_step[step] = _build_hit_entry(step, _default_vel(step))
                elif isinstance(item, dict):
                    step = json_int(item.get("step"), 0, max_step)
                    if step is None:
                        raise ProjectError(f"{track}의 step은 0–{max_step} 정수여야 해요: {item.get('step')}")
                    raw_vel = item.get("vel", _default_vel(step))
                    vel = _num_in_range(raw_vel, 0.05, 1.0, f"{track} vel")
                    off = None
                    if item.get("offset") is not None:
                        v = _num_in_range(item["offset"], -0.45, 0.45, f"{track} offset")
                        if abs(v) >= 0.005:
                            off = v
                    rat = None
                    if item.get("ratchet") is not None:
                        rv = json_int(item["ratchet"], 1, 8)
                        if rv is None or (rv > 1 and rv not in VALID_RATCHETS):
                            raise ProjectError(f"{track}의 ratchet은 {', '.join(map(str, VALID_RATCHETS))} 중 하나여야 해요")
                        if rv > 1:
                            rat = rv
                    prb = None
                    if item.get("prob") is not None:
                        pv = _num_in_range(item["prob"], 0.1, 1.0, f"{track} prob")
                        if pv < 0.999:
                            prb = pv
                    by_step[step] = _build_hit_entry(step, vel, off, rat, prb)
                else:
                    raise ProjectError(f"{track}의 히트는 정수(step), {{'step', 'vel', ...}}, 또는 리듬 문자열로 주세요")
        else:
            raise ProjectError(f"{track} 트랙의 hits는 목록 또는 리듬 문자열('x...x...')로 주세요")
        if by_step:
            out_hits[track] = [by_step[s] for s in sorted(by_step)]
    return out_hits


def _sanitize_sample_path(raw) -> str | None:
    if not isinstance(raw, str):
        return None
    s = raw.strip()
    if not s.startswith("samples/") or "\\" in s or ".." in s or "\x00" in s:
        return None
    name = s[len("samples/"):]
    if not name or "/" in name:
        return None
    if not any(name.lower().endswith(ext) for ext in _SAMPLE_EXTS):
        return None
    return s


def _parse_pitch(raw) -> int:
    if type(raw) is int:
        if 21 <= raw <= 108:
            return raw
        raise ProjectError(f"음높이(pitch)는 21–108 MIDI 숫자 또는 'C4' 형태여야 해요: {raw}")
    if isinstance(raw, str):
        s = raw.strip()
        m = re.fullmatch(r"([A-Ga-g])([#♯b♭]?)(-?\d)", s)
        if m:
            pc = _NOTE_LETTERS[m.group(1).upper()]
            acc = m.group(2)
            if acc in ("#", "♯"):
                pc += 1
            elif acc in ("b", "♭"):
                pc -= 1
            octave = int(m.group(3))
            midi = (octave + 1) * 12 + pc
            if 21 <= midi <= 108:
                return midi
    raise ProjectError(f"음높이(pitch)는 21–108 MIDI 숫자 또는 'C4', 'F#5' 형태여야 해요: {raw}")


def _sanitize_hits_dict(raw_hits: dict, max_steps: int) -> dict[str, list[dict]]:
    hits: dict[str, list[dict]] = {}
    for tr_id, items in raw_hits.items():
        if not isinstance(tr_id, str) or not isinstance(items, list):
            continue
        by_step: dict[int, dict] = {}
        for item in items:
            if isinstance(item, int) and not isinstance(item, bool):
                if 0 <= item < max_steps:
                    by_step[item] = _build_hit_entry(item, _default_vel(item))
            elif isinstance(item, dict):
                st = json_int(item.get("step"), 0, max_steps - 1)
                if st is None:
                    continue
                vl = _clamp_finite(item.get("vel"), 0.05, 1.0, 0.8)
                off = None
                if item.get("offset") is not None:
                    v = _clamp_finite(item.get("offset"), -0.45, 0.45, 0.0)
                    if abs(v) >= 0.005:
                        off = v
                rat = None
                if item.get("ratchet") is not None:
                    rv = json_int(item.get("ratchet"), 1, 8)
                    if rv is not None and rv > 1:
                        rat = min(VALID_RATCHETS, key=lambda x: abs(x - rv))
                prb = None
                if item.get("prob") is not None:
                    pv = _clamp_finite(item.get("prob"), 0.1, 1.0, 1.0)
                    if pv < 0.999:
                        prb = pv
                by_step[st] = _build_hit_entry(st, vl, off, rat, prb)
        if by_step:
            hits[tr_id] = [by_step[st] for st in sorted(by_step)]
    return hits


def _sanitize_doc(doc: dict) -> dict:
    """Clamp/normalize beat.json like Swift BeatDocument.sanitized() so corrupt/zero fields cannot crash."""
    if not isinstance(doc, dict):
        raise ProjectError("beat.json 형식이 올바르지 않아요")
    if doc.get("audio_tracks"):
        _validate_row_ids(doc)
    d = copy.deepcopy(doc)
    d["tempo"] = _clamp_finite(d.get("tempo"), *TEMPO_RANGE, 90.0)
    d["swing"] = _clamp_finite(d.get("swing"), *SWING_RANGE, 0.5)
    raw_key = d.get("key") if isinstance(d.get("key"), dict) else {}
    raw_root = json_int(raw_key.get("root"), -1000, 1000)
    root = ((raw_root % 12) + 12) % 12 if raw_root is not None else 0
    mode = "minor" if raw_key.get("mode") == "minor" else "major"
    d["key"] = {"root": root, "mode": mode}

    raw_tracks = d.get("tracks") if isinstance(d.get("tracks"), list) else copy.deepcopy(DEFAULT_TRACKS)
    seen_tracks = set(_RESERVED_ROW_IDS)
    clean_tracks: list[dict] = []
    for t in raw_tracks:
        if len(clean_tracks) >= MAX_TRACKS:
            break
        if not isinstance(t, dict) or not isinstance(t.get("id"), str) or not t["id"] or t["id"] in seen_tracks:
            continue
        seen_tracks.add(t["id"])
        entry: dict = {
            "id": t["id"],
            "name": str(t.get("name") or t["id"]),
            "sound": str(t.get("sound") or t["id"]),
            "gain_db": _clamp_finite(t.get("gain_db"), *GAIN_RANGE, 0.0),
            "pan": _clamp_finite(t.get("pan"), -1.0, 1.0, 0.0),
        }
        if t.get("pitch_semi") is not None:
            ps = round(_clamp_finite(t.get("pitch_semi"), -24.0, 24.0, 0.0), 2)
            if abs(ps) >= 0.01:
                entry["pitch_semi"] = ps
        smp = _sanitize_sample_path(t.get("sample"))
        if smp is not None:
            entry["sample"] = smp
        if isinstance(t.get("color"), str) and t["color"].strip():
            entry["color"] = t["color"].strip()
        if t.get("room_send") is not None:
            entry["room_send"] = _clamp_finite(t.get("room_send"), 0.0, 1.0, 0.18)
        clean_tracks.append(entry)
    d["tracks"] = clean_tracks or copy.deepcopy(DEFAULT_TRACKS)

    keys = d.get("keys") if isinstance(d.get("keys"), dict) else {}
    d["keys"] = {
        "sound": str(keys.get("sound") or "ep"),
        "rhythm": keys.get("rhythm") if keys.get("rhythm") in KEYS_RHYTHMS else "hold",
        "gain_db": _clamp_finite(keys.get("gain_db"), *GAIN_RANGE, 0.0),
    }
    bass = d.get("bass") if isinstance(d.get("bass"), dict) else {}
    d["bass"] = {
        "sound": str(bass.get("sound") or "808"),
        "rhythm": bass.get("rhythm") if bass.get("rhythm") in BASS_RHYTHMS else "kick",
        "gain_db": _clamp_finite(bass.get("gain_db"), *GAIN_RANGE, 0.0),
    }
    for name, part, default_send in (("keys", keys, 0.35), ("bass", bass, 0.0)):
        if part.get("pan") is not None:
            d[name]["pan"] = _clamp_finite(part["pan"], -1, 1, 0)
        if part.get("room_send") is not None:
            d[name]["room_send"] = _clamp_finite(part["room_send"], 0, 1, default_send)
    d["humanize"] = bool(d.get("humanize", True))
    if d.get("room") is not None:
        d["room"] = _clamp_finite(d.get("room"), 0.0, 1.0, 0.22)
    seed = json_int(d.get("seed"), 1, 999_999_999)
    d["seed"] = seed if seed is not None else 1
    if not isinstance(d.get("updated"), str):
        d["updated"] = ""

    raw_secs = d.get("sections") if isinstance(d.get("sections"), list) else []
    if not raw_secs:
        raw_secs = [{"id": _new_id(), "name": "1절", "bars": 8, "pattern": {"bars": 1, "hits": {}}, "chords": [None], "mute": []}]
    seen_secs: set[str] = set()
    clean_secs: list[dict] = []
    for s in raw_secs:
        if not isinstance(s, dict):
            continue
        sid = s.get("id") if isinstance(s.get("id"), str) and s.get("id").strip() else _new_id()
        while sid in seen_secs:
            sid = _new_id()
        seen_secs.add(sid)
        name = str(s.get("name") or "1절").strip() or "1절"
        bars = json_int(s.get("bars"), 1, 64) or max(1, min(64, int(_clamp_finite(s.get("bars"), 1, 64, 8))))
        pat = s.get("pattern") if isinstance(s.get("pattern"), dict) else {}
        pb = min((1, 2, 4), key=lambda x: abs(x - (json_int(pat.get("bars"), 1, 4) or 1)))
        raw_hits = pat.get("hits") if isinstance(pat.get("hits"), dict) else {}
        hits = _sanitize_hits_dict(raw_hits, pb * 16)
        chords = s.get("chords") if isinstance(s.get("chords"), list) and s.get("chords") else [None]
        chords = chords[:8]
        mute = [m for m in (s.get("mute") if isinstance(s.get("mute"), list) else []) if isinstance(m, str)]
        sec_out: dict = {"id": sid, "name": name, "bars": bars, "pattern": {"bars": pb, "hits": hits}, "chords": chords, "mute": mute}
        raw_fills = s.get("fills")
        if isinstance(raw_fills, list) and raw_fills:
            seen_fills: set[str] = set()
            clean_fills: list[dict] = []
            for f in raw_fills:
                if not isinstance(f, dict):
                    continue
                fid = f.get("id") if isinstance(f.get("id"), str) and f.get("id").strip() else f"fill-{_new_id()}"
                while fid in seen_fills:
                    fid = f"fill-{_new_id()}"
                seen_fills.add(fid)
                sb = max(0, min(bars - 1, json_int(f.get("start_bar"), 0, bars - 1) or 0))
                fb = max(1, min(min(4, bars - sb), json_int(f.get("bars"), 1, 4) or 1))
                fhits = _sanitize_hits_dict(f.get("hits") if isinstance(f.get("hits"), dict) else {}, fb * 16)
                clean_fills.append({
                    "id": fid, "name": str(f.get("name") or ""), "start_bar": sb, "bars": fb,
                    "hits": fhits, "replace": bool(f.get("replace", True)),
                })
            if clean_fills:
                sec_out["fills"] = clean_fills
        clean_secs.append(sec_out)
    if not clean_secs:
        clean_secs = [{"id": _new_id(), "name": "1절", "bars": 8, "pattern": {"bars": 1, "hits": {}}, "chords": [None], "mute": []}]
    d["sections"] = clean_secs

    raw_inst = d.get("instruments")
    clean_inst: list[dict] = []
    if isinstance(raw_inst, list) and raw_inst:
        seen_inst = seen_tracks | {t["id"] for t in d["tracks"]}
        for inst in raw_inst:
            if len(clean_inst) >= MAX_INSTRUMENTS or not isinstance(inst, dict):
                continue
            iid = inst["id"].strip() if isinstance(inst.get("id"), str) and inst["id"].strip() else f"inst-{_new_id()}"
            while iid in seen_inst:
                iid = f"inst-{_new_id()}"
            seen_inst.add(iid)
            snd = str(inst.get("sound") or "lead")
            entry = {
                "id": iid,
                "name": str(inst.get("name") or snd).strip() or snd,
                "sound": snd,
                "gain_db": _clamp_finite(inst.get("gain_db"), *GAIN_RANGE, 0.0),
                "pan": _clamp_finite(inst.get("pan"), -1.0, 1.0, 0.0),
                "room_send": _clamp_finite(inst.get("room_send"), 0.0, 1.0, 0.30),
            }
            if inst.get("octave") is not None:
                oct_v = max(-2, min(2, json_int(inst.get("octave"), -2, 2) or 0))
                if oct_v != 0:
                    entry["octave"] = oct_v
            if isinstance(inst.get("color"), str) and inst["color"].strip():
                entry["color"] = inst["color"].strip()
            if inst.get("muted") is True:
                entry["muted"] = True
            au = _normalize_au(inst.get("au_instrument"), "au_instrument", False, instrument=True)
            if au:
                entry["au_instrument"] = au
            clean_inst.append(entry)
        if clean_inst:
            d["instruments"] = clean_inst
        else:
            d.pop("instruments", None)
    else:
        d.pop("instruments", None)

    valid_targets = {"keys", "bass"} | {i["id"] for i in clean_inst}
    raw_clips = d.get("clips")
    if isinstance(raw_clips, list) and raw_clips:
        seen_clips: set[str] = set()
        clean_clips: list[dict] = []
        for c in raw_clips:
            if len(clean_clips) >= MAX_CLIPS or not isinstance(c, dict) or c.get("track_id") not in valid_targets:
                continue
            cid = c.get("id") if isinstance(c.get("id"), str) and c.get("id").strip() else f"clip-{_new_id()}"
            while cid in seen_clips:
                cid = f"clip-{_new_id()}"
            seen_clips.add(cid)
            cb = max(1, min(64, json_int(c.get("bars"), 1, 64) or 4))
            sb = max(0, json_int(c.get("start_bar"), 0, 2048) or 0)
            lb = None
            if c.get("loop_bars") is not None:
                lbv = json_int(c.get("loop_bars"), 1, cb)
                if lbv is not None and lbv < cb:
                    lb = lbv
            eff_lb = lb or cb
            max_step = float(eff_lb * 16)
            seen_notes: set[str] = set()
            notes_out: list[dict] = []
            for nt in (c.get("notes") if isinstance(c.get("notes"), list) else []):
                if not isinstance(nt, dict):
                    continue
                p_val = json_int(nt.get("pitch"), 21, 108)
                st_val = _clamp_finite(nt.get("step"), 0.0, max_step, -1.0)
                ln_val = _clamp_finite(nt.get("len"), 0.25, 64.0, 1.0)
                vl_val = _clamp_finite(nt.get("vel"), 0.05, 1.0, 0.85)
                if p_val is None or st_val < 0.0 or st_val >= max_step:
                    continue
                nid = nt.get("id") if isinstance(nt.get("id"), str) and nt.get("id").strip() else _new_id()
                while nid in seen_notes:
                    nid = _new_id()
                seen_notes.add(nid)
                notes_out.append({
                    "id": nid, "pitch": p_val,
                    "step": round(st_val, 3), "len": round(ln_val, 3), "vel": round(vl_val, 3),
                })
            notes_out.sort(key=lambda n: (n["step"], n["pitch"]))
            clip_out: dict = {
                "id": cid, "track_id": c["track_id"], "name": str(c.get("name") or ""),
                "start_bar": sb, "bars": cb, "notes": notes_out,
            }
            if lb is not None:
                clip_out["loop_bars"] = lb
            if c.get("muted") is True:
                clip_out["muted"] = True
            clean_clips.append(clip_out)
        if clean_clips:
            d["clips"] = clean_clips
        else:
            d.pop("clips", None)
    else:
        d.pop("clips", None)
    _set_audio(d, d, strict=False)
    _sanitize_mix(d)
    return d


def _normalize_mute(raw, valid_tracks: set[str]) -> list[str]:
    if not isinstance(raw, list):
        raise ProjectError("구간 mute는 트랙 id / 'keys' / 'bass' 목록으로 주세요")
    allowed = valid_tracks | {"keys", "bass"}
    out: list[str] = []
    for m in raw:
        if not isinstance(m, str) or m not in allowed:
            raise ProjectError(f"mute에 알 수 없는 항목이 있어요: {m}")
        if m not in out:
            out.append(m)
    return out


def _build_section(
    spec: dict,
    *,
    vibe_cfg: dict,
    key_root: int,
    default_chords: list[str | None],
    valid_tracks: set[str],
    base_section: dict | None = None,
) -> dict:
    if not isinstance(spec, dict):
        raise ProjectError("각 구간(section)은 딕셔너리 꼴로 주세요")
    if base_section is None:
        sec_id = spec.get("id")
        if sec_id is not None:
            if not isinstance(sec_id, str) or not sec_id.strip():
                raise ProjectError("구간 id는 비어 있지 않은 문자열이어야 해요")
            sec_id = sec_id.strip()
        else:
            sec_id = _new_id()
        raw_name = spec.get("name")
        if not isinstance(raw_name, str) or not raw_name.strip():
            raise ProjectError("새 구간에는 name(예: '1절', '후렴')을 써 주세요")
        name = raw_name.strip()
        bars = json_int(spec.get("bars", 8), 1, 64)
        if bars is None:
            raise ProjectError("구간 bars는 1–64 정수여야 해요")
    else:
        sec_id = base_section["id"]
        if "new_name" in spec and spec["new_name"] is not None:
            raw_name = spec["new_name"]
        elif "name" in spec and spec["name"] is not None and ("id" in spec or "index" in spec):
            raw_name = spec["name"]
        else:
            raw_name = base_section["name"]
        if not isinstance(raw_name, str) or not raw_name.strip():
            raise ProjectError("구간 이름은 비어 있을 수 없어요")
        name = raw_name.strip()
        bars = json_int(spec.get("bars", base_section["bars"]), 1, 64)
        if bars is None:
            raise ProjectError("구간 bars는 1–64 정수여야 해요")

    energy = spec.get("energy")
    if energy is not None and energy not in ("quiet", "normal", "full"):
        raise ProjectError(f"구간 energy는 quiet, normal, full 중 하나예요: {energy}")

    if "pattern" in spec and spec["pattern"] is not None:
        pattern = _normalize_pattern(spec["pattern"], valid_tracks)
    elif "drum_preset" in spec and spec["drum_preset"] is not None:
        pid = spec["drum_preset"]
        if pid not in DRUM_PRESETS:
            raise ProjectError(f"알 수 없는 drum_preset이에요: {pid} (사용 가능: {', '.join(DRUM_PRESETS)})")
        pattern = copy.deepcopy(DRUM_PRESETS[pid])
    elif energy is not None:
        drum_id, _ = vibe_cfg["recipes"][energy]
        pattern = copy.deepcopy(DRUM_PRESETS[drum_id])
    elif base_section is not None:
        pattern = copy.deepcopy(base_section["pattern"])
    else:
        drum_id, _ = vibe_cfg["recipes"]["normal"]
        pattern = copy.deepcopy(DRUM_PRESETS[drum_id])

    if "chords" in spec and spec["chords"] is not None:
        chords = _normalize_chords(spec["chords"])
    elif "mood" in spec and spec["mood"] is not None:
        _, chords = _mood_symbols(spec["mood"], key_root)
    elif base_section is not None:
        chords = list(base_section["chords"])
    else:
        chords = list(default_chords)

    if "mute" in spec and spec["mute"] is not None:
        mute = _normalize_mute(spec["mute"], valid_tracks)
    elif energy is not None:
        _, r_mute = vibe_cfg["recipes"][energy]
        mute = list(r_mute)
    elif base_section is not None:
        mute = list(base_section.get("mute") or [])
    else:
        mute = []

    if "mute_add" in spec and spec["mute_add"] is not None:
        for m in _normalize_mute(spec["mute_add"], valid_tracks):
            if m not in mute:
                mute.append(m)
    if "mute_remove" in spec and spec["mute_remove"] is not None:
        drop = set(_normalize_mute(spec["mute_remove"], valid_tracks))
        mute = [m for m in mute if m not in drop]

    fills: list[dict] | None = None
    if "fills" in spec:
        raw_fills = spec["fills"]
        if raw_fills is None or raw_fills == []:
            fills = None
        elif not isinstance(raw_fills, list):
            raise ProjectError("구간 fills는 필인 목록으로 주세요")
        else:
            seen_f: set[str] = set()
            fills = [_normalize_fill(f, bars, valid_tracks, seen_f) for f in raw_fills]
    elif "fill_preset" in spec:
        fp = spec["fill_preset"]
        if fp is None or fp == "none":
            fills = None
        else:
            fills = [_normalize_fill({"preset": fp, "start_bar": max(0, bars - 1)}, bars, valid_tracks, set())]
    elif base_section is not None and base_section.get("fills"):
        fills = [
            f for f in copy.deepcopy(base_section["fills"])
            if int(f.get("start_bar", 0)) < bars
        ]
        for f in fills:
            f["bars"] = min(int(f.get("bars", 1)), max(1, bars - int(f.get("start_bar", 0))))
        if not fills:
            fills = None

    sec = {
        "id": sec_id, "name": name, "bars": bars,
        "pattern": pattern, "chords": chords, "mute": mute,
    }
    if fills:
        sec["fills"] = fills
    return sec


def _normalize_fill(spec, sec_bars: int, valid_tracks: set[str], seen_ids: set[str]) -> dict:
    if not isinstance(spec, dict):
        raise ProjectError("각 필인(fill)은 딕셔너리 꼴로 주세요")
    fid = spec.get("id")
    if not isinstance(fid, str) or not fid.strip() or fid.strip() in seen_ids:
        fid = f"fill-{_new_id()}"
        while fid in seen_ids:
            fid = f"fill-{_new_id()}"
    else:
        fid = fid.strip()
    seen_ids.add(fid)

    start_bar = json_int(spec.get("start_bar", max(0, sec_bars - 1)), 0, sec_bars - 1)
    if start_bar is None:
        raise ProjectError(f"필인 start_bar는 0–{sec_bars - 1} 정수여야 해요")
    preset_id = spec.get("preset")
    if preset_id is not None:
        if preset_id not in FILL_PRESETS:
            raise ProjectError(f"알 수 없는 필인 preset이에요: {preset_id} ({', '.join(FILL_PRESETS)})")
        p = FILL_PRESETS[preset_id]
        fbars = min(p["bars"], sec_bars - start_bar)
        name = str(spec.get("name") or p["name"])
        replace = bool(spec.get("replace", p["replace"]))
        raw_hits = {k: [h for h in v if int(h["step"]) < fbars * 16] for k, v in p["hits"].items()}
        hits = _normalize_hits_dict({k: v for k, v in raw_hits.items() if k in valid_tracks and v}, fbars * 16 - 1, valid_tracks)
        return {"id": fid, "name": name, "start_bar": start_bar, "bars": fbars, "hits": hits, "replace": replace}

    max_fbars = min(4, sec_bars - start_bar)
    fbars = json_int(spec.get("bars", 1), 1, max_fbars)
    if fbars is None:
        raise ProjectError(f"필인 bars는 1–{max_fbars} 정수여야 해요")
    raw_hits = spec.get("hits", {})
    if not isinstance(raw_hits, dict):
        raise ProjectError("필인 hits는 딕셔너리로 주세요")
    hits = _normalize_hits_dict(raw_hits, fbars * 16 - 1, valid_tracks)
    return {
        "id": fid,
        "name": str(spec.get("name") or "필인"),
        "start_bar": start_bar,
        "bars": fbars,
        "hits": hits,
        "replace": bool(spec.get("replace", True)),
    }


def _check_row_id(row_id: str, used: set[str]) -> None:
    if row_id in used:
        raise ProjectError(f"트랙 id가 겹쳐요: {row_id} (keys, bass, master 및 다른 트랙과 달라야 해요)")
    used.add(row_id)


def _validate_row_ids(doc: dict) -> None:
    used = set(_RESERVED_ROW_IDS)
    for part in ("tracks", "instruments", "audio_tracks"):
        rows = doc.get(part)
        if not isinstance(rows, list):
            continue
        for row in rows:
            row_id = row.get("id") if isinstance(row, dict) else None
            if isinstance(row_id, str) and row_id.strip():
                _check_row_id(row_id if part == "tracks" else row_id.strip(), used)


def _safe_slug(value) -> bool:
    return (isinstance(value, str) and bool(value) and value == value.strip() and value != "."
            and not any(part in value for part in ("/", "\\", "..", "\0")))


def _audio_path(value, field: str, strict: bool) -> str | None:
    if value is not None and isinstance(value, str):
        parts = value.split("/")
        if (len(parts) == 2 and parts[0] in ("recordings", "samples") and _safe_slug(parts[1])
                and Path(parts[1]).suffix.lower() in _SAMPLE_EXTS):
            return value
    if strict and value is not None:
        raise ProjectError(f"{field}는 recordings/ 또는 samples/ 아래 오디오 파일이어야 해요")
    return None


_AUDIO_GAIN = (*GAIN_RANGE, 0.0)
_AUDIO_FIELDS = ("audio_tracks", "audio_clips", "linked_song")
_TRACK_NUMBERS = {"gain_db": _AUDIO_GAIN, "pan": (-1.0, 1.0, 0.0), "room_send": (0.0, 1.0, 0.0)}
_CLIP_NUMBERS = {"start_bar": (0.0, 2048.0, 0.0), "length_bars": (0.00001, 256.0, 1.0),
                 "offset_s": (0.0, MAX_AUDIO_SECONDS, 0.0), "gain_db": _AUDIO_GAIN,
                 "fade_in_ms": (0.0, 5000.0, 0.0), "fade_out_ms": (0.0, 5000.0, 0.0)}
_TAKE_NUMBERS = {"duration_s": (0.0, MAX_AUDIO_SECONDS, 0.0),
                 "latency_comp_ms": (-500.0, 500.0, 0.0), "gain_db": _AUDIO_GAIN}
_SEGMENT_NUMBERS = {"start_s": (0.0, MAX_AUDIO_SECONDS, 0.0),
                    "end_s": (0.0, MAX_AUDIO_SECONDS, 0.0), "fade_ms": (0.0, 200.0, 8.0)}


def _audio_text(raw: dict, key: str, strict: bool) -> str | None:
    value = raw.get(key)
    if value is None or isinstance(value, str):
        return value
    if strict:
        raise ProjectError(f"{key}는 문자열로 주세요")
    return None


def _audio_items(raw, field: str, limit: int, strict: bool) -> list[dict]:
    if raw is None:
        return []
    if not isinstance(raw, list):
        if strict:
            raise ProjectError(f"{field}는 목록으로 주세요")
        return []
    if strict and (len(raw) > limit or any(not isinstance(item, dict) for item in raw)):
        raise ProjectError(f"{field}는 최대 {limit}개까지의 객체 목록으로 주세요")
    return [item for item in raw[:limit] if isinstance(item, dict)]


def _audio_id(raw: dict, used: set[str], field: str, strict: bool, *, generate: bool = False) -> str | None:
    value = _audio_text(raw, "id", strict)
    value = value.strip() if value else None
    if not value and generate and raw.get("id") is None and strict:
        value = f"{field}-{_new_id()}"
        while value in used:
            value = f"{field}-{_new_id()}"
    if not value:
        if strict:
            raise ProjectError(f"{field} id가 비어 있어요")
        return None
    if value in used:
        if strict:
            raise ProjectError(f"{field} id가 겹쳐요: {value}")
        return None
    used.add(value)
    return value


def _audio_takes(raw, strict: bool) -> list[dict]:
    used: set[str] = set()
    takes = []
    for spec in _audio_items(raw, "takes", MAX_TAKES, strict):
        take = _mix_fields(spec, "take", strict, numbers=_TAKE_NUMBERS, nested=("id", "file", "name", "recorded_at"))
        tid = _audio_id(spec, used, "take", strict)
        path = _audio_path(spec.get("file"), "take.file", strict)
        if not tid or not path or take.get("duration_s", 0) <= 0:
            if strict:
                raise ProjectError("take에는 file과 0보다 큰 duration_s가 필요해요")
            continue
        take.update(id=tid, file=path)
        for key in ("name", "recorded_at"):
            if (value := _audio_text(spec, key, strict)) is not None:
                take[key] = value
        takes.append(take)
    return takes


def _audio_comp(raw, takes: list[dict], strict: bool) -> list[dict]:
    durations = {take["id"]: take["duration_s"] - take.get("latency_comp_ms", 0.0) / 1000 for take in takes}
    used: set[str] = set()
    segments = []
    for spec in _audio_items(raw, "comp", MAX_COMP_SEGMENTS, strict):
        part = _mix_fields(spec, "comp", strict, numbers=_SEGMENT_NUMBERS, nested=("id", "take_id"))
        sid = _audio_id(spec, used, "comp", strict)
        tid = _audio_text(spec, "take_id", strict)
        start, end = part.get("start_s", 0.0), part.get("end_s", 0.0)
        if not sid or tid not in durations or end <= start or (strict and end > durations[tid]):
            if strict:
                raise ProjectError("comp 범위는 지정한 테이크 안에서 시작보다 끝이 길어야 해요")
            continue
        segments.append(dict(part, id=sid, take_id=tid, start_s=start, end_s=min(end, durations[tid])))
    return [part for part in sorted(segments, key=lambda s: (s["start_s"], s["id"]))
            if part["end_s"] > part["start_s"]]


def _set_audio(doc: dict, values: dict, *, strict: bool) -> None:
    used_rows = set(_RESERVED_ROW_IDS)
    for name in ("tracks", "instruments"):
        if isinstance(doc.get(name), list):
            used_rows.update(r["id"] for r in doc[name] if isinstance(r, dict) and isinstance(r.get("id"), str))
    rows = []
    for spec in _audio_items(values.get("audio_tracks"), "audio_tracks", MAX_AUDIO_TRACKS, strict):
        row = _mix_fields(spec, "audio_track", strict, numbers=_TRACK_NUMBERS,
                          flags=("muted", "monitor"), nested=("id", "name", "color", "input_channel"))
        tid = _audio_id(spec, used_rows, "audio-track", strict, generate=True)
        if not tid:
            continue
        row.update(id=tid, name=_audio_text(spec, "name", strict) or "오디오 트랙",
                   gain_db=row.get("gain_db", 0.0), pan=row.get("pan", 0.0))
        if (color := _audio_text(spec, "color", strict)) is not None:
            row["color"] = color
        channel = spec.get("input_channel")
        if type(channel) is int and (channel >= 0 or not strict):
            row["input_channel"] = max(0, min(2**63 - 1, channel))
        elif channel is not None and strict:
            raise ProjectError("input_channel은 0 이상의 정수로 주세요")
        rows.append(row)
    targets = {row["id"] for row in rows}
    used_clips: set[str] = set()
    clips = []
    for spec in _audio_items(values.get("audio_clips"), "audio_clips", MAX_AUDIO_CLIPS, strict):
        clip = _mix_fields(spec, "audio_clip", strict, numbers=_CLIP_NUMBERS, flags=("muted",),
                           nested=("id", "track_id", "name", "file", "takes", "active_take_id", "comp"))
        cid = _audio_id(spec, used_clips, "audio-clip", strict, generate=True)
        target = _audio_text(spec, "track_id", strict)
        if not cid or target not in targets:
            if strict:
                raise ProjectError(f"오디오 클립이 가리키는 트랙이 없어요: {target}")
            continue
        clip.update(id=cid, track_id=target, start_bar=clip.get("start_bar", 0.0),
                    length_bars=clip.get("length_bars", 1.0))
        if (name := _audio_text(spec, "name", strict)) is not None:
            clip["name"] = name
        if (file := _audio_path(spec.get("file"), "audio_clip.file", strict)) is not None:
            clip["file"] = file
        takes = _audio_takes(spec.get("takes"), strict)
        if takes:
            clip["takes"] = takes
        if (active := _audio_text(spec, "active_take_id", strict)) is not None:
            if active in {take["id"] for take in takes}:
                clip["active_take_id"] = active
            elif strict:
                raise ProjectError(f"active_take_id 테이크가 없어요: {active}")
        if comp := _audio_comp(spec.get("comp"), takes, strict):
            clip["comp"] = comp
        clips.append(clip)
    link = values.get("linked_song")
    if strict and link is not None and not _safe_slug(link):
        raise ProjectError("linked_song에는 곡 폴더 이름만 써 주세요")
    for key, value in zip(_AUDIO_FIELDS, (rows, clips, link if _safe_slug(link) else None)):
        if value:
            doc[key] = value
        else:
            doc.pop(key, None)


def _apply_audio_edits(items: list[dict], edits, field: str, limit: int) -> list[dict]:
    if not isinstance(edits, list) or not edits:
        raise ProjectError(f"{field}는 비어 있지 않은 목록으로 주세요")
    result = list(items)
    for edit in _audio_items(edits, field, limit * 2, True):
        action = edit.get("action", "add")
        patch = {k: v for k, v in edit.items() if k != "action"}
        if action == "add":
            result.append(patch)
            continue
        index = next((i for i, item in enumerate(result) if item.get("id") == patch.get("id")), None)
        if action not in ("update", "remove") or index is None:
            raise ProjectError(f"{field}에는 기존 ID와 update/remove 또는 새 항목과 add를 써 주세요")
        if action == "remove":
            result.pop(index)
        else:
            result[index] = {**result[index], **patch}
    return result


def _build_instrument(spec: dict, *, existing_ids: set[str], base: dict | None = None, idx: int = 0) -> dict:
    if not isinstance(spec, dict):
        raise ProjectError("각 악기(instrument)는 딕셔너리로 주세요")
    if base is None:
        raw_id = spec.get("id")
        if raw_id is not None:
            if not isinstance(raw_id, str) or not raw_id.strip():
                raise ProjectError("악기 id는 비어 있지 않은 문자열이어야 해요")
            iid = raw_id.strip()
        else:
            iid = f"inst-{_new_id()}"
            while iid in existing_ids:
                iid = f"inst-{_new_id()}"
        _check_row_id(iid, existing_ids)
        sound = _normalize_sound(str(spec.get("sound") or "lead"), INSTRUMENT_SOUNDS, "instrument sound")
        name = str(spec.get("name") or sound).strip() or sound
        gain_db = _num_in_range(spec.get("gain_db", 0.0), *GAIN_RANGE, "gain_db")
        pan = _num_in_range(spec.get("pan", 0.0), -1.0, 1.0, "pan")
        room_send = _num_in_range(spec.get("room_send", 0.30), 0.0, 1.0, "room_send")
        oct_v = json_int(spec.get("octave", 0), -2, 2)
        if oct_v is None:
            raise ProjectError("악기 octave는 -2..2 정수여야 해요")
        color = spec.get("color") if isinstance(spec.get("color"), str) and spec["color"].strip() else INSTRUMENT_PALETTE[idx % len(INSTRUMENT_PALETTE)]
        muted = spec.get("muted") is True
    else:
        iid = base["id"]
        sound = _normalize_sound(str(spec["sound"]), INSTRUMENT_SOUNDS, "instrument sound") if spec.get("sound") is not None else base["sound"]
        raw_name = spec.get("new_name", spec.get("name"))
        name = str(raw_name).strip() if isinstance(raw_name, str) and raw_name.strip() else base["name"]
        gain_db = _num_in_range(spec["gain_db"], *GAIN_RANGE, "gain_db") if spec.get("gain_db") is not None else float(base.get("gain_db", 0.0))
        pan = _num_in_range(spec["pan"], -1.0, 1.0, "pan") if spec.get("pan") is not None else float(base.get("pan", 0.0))
        room_send = _num_in_range(spec["room_send"], 0.0, 1.0, "room_send") if spec.get("room_send") is not None else float(base.get("room_send", 0.30))
        if "octave" in spec:
            oct_v = json_int(spec["octave"] or 0, -2, 2)
            if oct_v is None:
                raise ProjectError("악기 octave는 -2..2 정수여야 해요")
        else:
            oct_v = int(base.get("octave") or 0)
        color = spec["color"].strip() if isinstance(spec.get("color"), str) and spec["color"].strip() else base.get("color")
        muted = bool(spec["muted"]) if "muted" in spec and spec["muted"] is not None else bool(base.get("muted", False))

    out: dict = {"id": iid, "name": name, "sound": sound, "gain_db": gain_db, "pan": pan, "room_send": room_send}
    if oct_v != 0:
        out["octave"] = oct_v
    if color:
        out["color"] = color
    if muted:
        out["muted"] = True
    previous = (base or {}).get("au_instrument")
    raw_au = spec.get("au_instrument", previous)
    if isinstance(raw_au, dict):
        raw_au = _preserve_au_state(previous or {}, raw_au)
    au = _normalize_au(raw_au, "au_instrument", True, instrument=True)
    if au:
        out["au_instrument"] = au
    return out


def _normalize_instruments(raw, drum_ids: set[str]) -> list[dict]:
    if not isinstance(raw, list):
        raise ProjectError("instruments는 악기 트랙 목록으로 주세요")
    if len(raw) > MAX_INSTRUMENTS:
        raise ProjectError(f"악기 트랙은 최대 {MAX_INSTRUMENTS}개까지 넣을 수 있어요")
    used = drum_ids | _RESERVED_ROW_IDS
    return [_build_instrument(item, existing_ids=used, idx=i) for i, item in enumerate(raw)]


def _normalize_note(spec, max_step: float) -> dict:
    if not isinstance(spec, dict):
        raise ProjectError("MIDI 음표는 {'pitch', 'step', 'len', 'vel'} 딕셔너리로 주세요")
    if "pitch" not in spec:
        raise ProjectError("음표에 pitch가 빠져 있어요")
    pitch = _parse_pitch(spec["pitch"])
    step = _num_in_range(spec.get("step", 0.0), 0.0, max_step - 0.001, "note step")
    length = _num_in_range(spec.get("len", 1.0), 0.25, 64.0, "note len")
    vel = _num_in_range(spec.get("vel", 0.85), 0.05, 1.0, "note vel")
    nid = spec.get("id") if isinstance(spec.get("id"), str) and spec["id"].strip() else _new_id()
    return {"id": nid, "pitch": pitch, "step": round(step, 3), "len": round(length, 3), "vel": round(vel, 3)}


def _build_clip(spec: dict, *, valid_targets: set[str], existing_ids: set[str], base: dict | None = None) -> dict:
    if not isinstance(spec, dict):
        raise ProjectError("각 MIDI 클립은 딕셔너리로 주세요")
    if base is None:
        raw_id = spec.get("id")
        if raw_id is not None:
            if not isinstance(raw_id, str) or not raw_id.strip():
                raise ProjectError("클립 id는 비어 있을 수 없어요")
            cid = raw_id.strip()
        else:
            cid = f"clip-{_new_id()}"
            while cid in existing_ids:
                cid = f"clip-{_new_id()}"
        existing_ids.add(cid)
        tid = spec.get("track_id")
        if tid not in valid_targets:
            raise ProjectError(f"알 수 없는 클립 track_id예요: {tid} (사용 가능: {', '.join(sorted(valid_targets))})")
        name = str(spec.get("name") or "")
        start_bar = json_int(spec.get("start_bar", 0), 0, 2048)
        if start_bar is None:
            raise ProjectError("클립 start_bar는 0 이상의 정수여야 해요")
        bars = json_int(spec.get("bars", 4), 1, 64)
        if bars is None:
            raise ProjectError("클립 bars는 1–64 정수여야 해요")
        loop_bars = None
        if spec.get("loop_bars") is not None:
            lb = json_int(spec["loop_bars"], 1, bars)
            if lb is None:
                raise ProjectError(f"클립 loop_bars는 1–{bars} 정수여야 해요")
            if lb < bars:
                loop_bars = lb
        muted = spec.get("muted") is True
        raw_notes = spec.get("notes", [])
    else:
        cid = base["id"]
        tid = spec.get("track_id", base["track_id"])
        if tid not in valid_targets:
            raise ProjectError(f"알 수 없는 클립 track_id예요: {tid}")
        name = str(spec["name"]) if "name" in spec and spec["name"] is not None else str(base.get("name") or "")
        start_bar = json_int(spec.get("start_bar", base["start_bar"]), 0, 2048)
        if start_bar is None:
            raise ProjectError("클립 start_bar는 0 이상의 정수여야 해요")
        bars = json_int(spec.get("bars", base["bars"]), 1, 64)
        if bars is None:
            raise ProjectError("클립 bars는 1–64 정수여야 해요")
        if "loop_bars" in spec:
            if spec["loop_bars"] is None:
                loop_bars = None
            else:
                lb = json_int(spec["loop_bars"], 1, bars)
                if lb is None:
                    raise ProjectError(f"클립 loop_bars는 1–{bars} 정수여야 해요")
                loop_bars = lb if lb < bars else None
        else:
            prev_lb = base.get("loop_bars")
            loop_bars = prev_lb if prev_lb is not None and int(prev_lb) < bars else None
        muted = bool(spec["muted"]) if "muted" in spec and spec["muted"] is not None else bool(base.get("muted", False))
        raw_notes = spec["notes"] if "notes" in spec and spec["notes"] is not None else base.get("notes", [])

    if not isinstance(raw_notes, list):
        raise ProjectError("클립 notes는 음표 목록으로 주세요")
    eff_lb = loop_bars or bars
    max_step = float(eff_lb * 16)
    seen_notes: set[str] = set()
    notes: list[dict] = []
    for raw_n in raw_notes:
        nt = _normalize_note(raw_n, max_step)
        while nt["id"] in seen_notes:
            nt["id"] = _new_id()
        seen_notes.add(nt["id"])
        notes.append(nt)
    notes.sort(key=lambda n: (n["step"], n["pitch"]))
    out: dict = {"id": cid, "track_id": tid, "name": name, "start_bar": start_bar, "bars": bars, "notes": notes}
    if loop_bars is not None:
        out["loop_bars"] = loop_bars
    if muted:
        out["muted"] = True
    return out


def _normalize_clips(raw, valid_targets: set[str]) -> list[dict]:
    if not isinstance(raw, list):
        raise ProjectError("clips는 MIDI 클립 목록으로 주세요")
    if len(raw) > MAX_CLIPS:
        raise ProjectError(f"MIDI 클립은 최대 {MAX_CLIPS}개까지 넣을 수 있어요")
    used: set[str] = set()
    return [_build_clip(c, valid_targets=valid_targets, existing_ids=used) for c in raw]


def _apply_instrument_edits(instruments: list[dict], edits: list[dict], drum_ids: set[str]) -> list[dict]:
    if not isinstance(edits, list) or not edits:
        raise ProjectError("instrument_edits는 비어 있지 않은 목록으로 주세요")
    out = copy.deepcopy(instruments)
    used = drum_ids | _RESERVED_ROW_IDS | {i["id"] for i in out}
    for edit in edits:
        if not isinstance(edit, dict):
            raise ProjectError("instrument_edits의 각 항목은 딕셔너리로 주세요")
        action = edit.get("action", "add")
        if action == "add":
            if len(out) >= MAX_INSTRUMENTS:
                raise ProjectError(f"악기 트랙은 최대 {MAX_INSTRUMENTS}개까지 넣을 수 있어요")
            out.append(_build_instrument(edit, existing_ids=used, idx=len(out)))
        elif action in ("update", "remove"):
            tid = edit.get("id")
            idx = next((k for k, inst in enumerate(out) if inst["id"] == tid), None)
            if idx is None and edit.get("name") is not None:
                hits = [k for k, inst in enumerate(out) if inst["name"] == edit["name"]]
                if len(hits) == 1:
                    idx = hits[0]
            if idx is None:
                raise ProjectError(f"수정/삭제할 악기 트랙을 찾지 못했어요: {tid or edit.get('name')}")
            if action == "remove":
                used.remove(out.pop(idx)["id"])
            else:
                out[idx] = _build_instrument(edit, existing_ids=used, base=out[idx], idx=idx)
        else:
            raise ProjectError(f"instrument_edits action은 add, update, remove 중 하나예요: {action}")
    return out


def _apply_clip_edits(clips: list[dict], edits: list[dict], valid_targets: set[str]) -> list[dict]:
    if not isinstance(edits, list) or not edits:
        raise ProjectError("clip_edits는 비어 있지 않은 목록으로 주세요")
    out = copy.deepcopy(clips)
    used = {c["id"] for c in out}
    for edit in edits:
        if not isinstance(edit, dict):
            raise ProjectError("clip_edits의 각 항목은 딕셔너리로 주세요")
        action = edit.get("action", "add")
        if action == "add":
            if len(out) >= MAX_CLIPS:
                raise ProjectError(f"MIDI 클립은 최대 {MAX_CLIPS}개까지 넣을 수 있어요")
            out.append(_build_clip(edit, valid_targets=valid_targets, existing_ids=used))
        elif action in ("update", "remove"):
            cid = edit.get("id")
            idx = next((k for k, c in enumerate(out) if c["id"] == cid), None)
            if idx is None:
                raise ProjectError(f"수정/삭제할 MIDI 클립을 찾지 못했어요: {cid}")
            if action == "remove":
                out.pop(idx)
            else:
                out[idx] = _build_clip(edit, valid_targets=valid_targets, existing_ids=used, base=out[idx])
        else:
            raise ProjectError(f"clip_edits action은 add, update, remove 중 하나예요: {action}")
    return out


def _validate_sections(sections: list[dict]) -> None:
    if not (1 <= len(sections) <= 32):
        raise ProjectError("구간은 1–32개 사이여야 해요")
    ids = [s["id"] for s in sections]
    if len(set(ids)) != len(ids):
        raise ProjectError("구간 id가 서로 겹치지 않게 주세요")


def _default_sections_for_vibe(vibe: str, key_root: int, default_chords: list[str | None], tracks: set[str]) -> list[dict]:
    cfg = VIBES[vibe]
    if vibe == "empty":
        chords = list(default_chords)
        return [_build_section({"name": "1절", "bars": 8, "drum_preset": "none", "chords": chords, "mute": []},
                               vibe_cfg=cfg, key_root=key_root, default_chords=chords, valid_tracks=tracks)]
    return [
        _build_section({"name": name, "bars": bars, "energy": energy},
                       vibe_cfg=cfg, key_root=key_root, default_chords=default_chords, valid_tracks=tracks)
        for name, bars, energy in (("전주", 4, "quiet"), ("1절", 16, "normal"), ("후렴", 8, "full"), ("후주", 4, "quiet"))
    ]
