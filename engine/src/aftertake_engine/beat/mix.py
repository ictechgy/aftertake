"""Mixer, automation, Audio Unit state and MIDI mappings."""
from __future__ import annotations

import base64
import binascii
import math
from collections import defaultdict, deque

from ..project import ProjectError
from ._values import _new_id, _num_in_range, _clamp_finite
from .presets import (
    GAIN_RANGE, MAX_AU_INSERTS, MAX_AU_STATE_BYTES, MAX_AU_BASE64_BYTES, MAX_MIDI_MAPPINGS,
    _AU_INSTRUMENT_TYPES, _AU_EFFECT_TYPES,
)

_EQ_NUMBERS = {
    "hp_hz": (20, 500, 20), "low_db": (-12, 12, 0), "low_hz": (40, 400, 100),
    "mid_db": (-12, 12, 0), "mid_hz": (250, 6000, 1000), "mid_q": (0.3, 8, 1),
    "high_db": (-12, 12, 0), "high_hz": (2000, 16000, 6000),
}
_COMP_NUMBERS = {
    "threshold_db": (-48, 0, -18), "ratio": (1, 20, 3), "attack_ms": (0.5, 100, 10),
    "release_ms": (20, 1000, 100), "makeup_db": (0, 24, 0),
}
_DELAY_NUMBERS = {"feedback": (0, 0.85, 0.35), "mix": (0, 1, 0.25),
                  "hp_hz": (40, 1000, 120), "lp_hz": (1000, 16000, 6000)}
_MASTER_NUMBERS = {"gain_db": (-12, 6, 0), "limiter_ceiling_db": (-3, 0, -1.0005),
                   "limiter_drive_db": (0, 12, 0), "pan": (-1, 1, 0), "delay_send": (0, 1, 1)}
_DIVISIONS = ("1/4", "1/8", "1/8d", "1/16", "1/4t")
_CURVES = ("linear", "step", "exp")
_AUTOMATION_RANGES = {"gain_db": GAIN_RANGE, "pan": (-1, 1), "room_send": (0, 1), "delay_send": (0, 1),
                      "eq_low_db": (-12, 12), "eq_mid_db": (-12, 12), "eq_high_db": (-12, 12), "hp_hz": (20, 500)}
_MIX_FIELDS = ("mixer", "delay", "master", "automation", "midi_mappings")


def _valid_au_state(value) -> bool:
    if not isinstance(value, str) or not 0 < len(value) <= MAX_AU_BASE64_BYTES:
        return False
    try:
        data = base64.b64decode(value, validate=True)
    except (ValueError, binascii.Error):
        return False
    return len(data) <= MAX_AU_STATE_BYTES and base64.b64encode(data).decode("ascii") == value


def _normalize_au(raw, path: str, strict: bool, *, instrument: bool) -> dict:
    if raw is None:
        return {}
    raw = _mix_object(raw, path, strict)
    types = _AU_INSTRUMENT_TYPES if instrument else _AU_EFFECT_TYPES
    codes = {key: raw.get(key) for key in ("type", "subtype", "manufacturer")}
    if (any(type(value) is not int or not 1 <= value <= 0xFFFFFFFF for value in codes.values())
            or codes["type"] not in types):
        if strict:
            raise ProjectError(f"{path} requires a valid Audio Unit type, subtype and manufacturer")
        return {}
    clean = {**codes, "name": "", "manufacturer_name": ""}
    clean.update(_mix_fields(raw, path, strict, flags=("bypass",),
                             nested=(*codes.keys(), "name", "manufacturer_name", "preset_name", "state_b64")))
    for key in ("name", "manufacturer_name", "preset_name"):
        value = raw.get(key)
        if isinstance(value, str) and value:
            clean[key] = value[:256]
        elif strict and value is not None and not isinstance(value, str):
            raise ProjectError(f"{path}.{key} must be a string")
    state = raw.get("state_b64")
    if state is not None and state != "":
        if _valid_au_state(state):
            clean["state_b64"] = state
        elif strict:
            raise ProjectError(f"{path}.state_b64 must be valid base64 with at most 2 MiB decoded")
    return clean


def _normalize_au_inserts(raw, path: str, strict: bool) -> list[dict]:
    if raw is None:
        return []
    if not isinstance(raw, list) or (strict and len(raw) > MAX_AU_INSERTS):
        if strict:
            raise ProjectError(f"{path} must contain at most {MAX_AU_INSERTS} insert slots")
        return []
    return [au for i, entry in enumerate(raw[:MAX_AU_INSERTS])
            if (au := _normalize_au(entry, f"{path}[{i}]", strict, instrument=False))]


def _midi_conflicts(a: dict, b: dict) -> bool:
    return (a["id"] == b["id"]
            or (a["cc"], a.get("channel")) == (b["cc"], b.get("channel"))
            or (a["target"], a["param"]) == (b["target"], b["param"]))


def _normalize_midi_mappings(raw, rows: set[str], strict: bool) -> list[dict]:
    if raw is None:
        return []
    if not isinstance(raw, list) or (strict and len(raw) > MAX_MIDI_MAPPINGS):
        if strict:
            raise ProjectError(f"midi_mappings must contain at most {MAX_MIDI_MAPPINGS} entries")
        return []
    clean = []
    for i, entry in enumerate(raw[:MAX_MIDI_MAPPINGS]):
        path = f"midi_mappings[{i}]"
        entry = _mix_object(entry, path, strict)
        mid, cc, channel, target, param = (entry.get(key) for key in ("id", "cc", "channel", "target", "param"))
        if (not isinstance(mid, str) or not mid.strip() or type(cc) is not int or not 0 <= cc <= 127
                or (channel is not None and (type(channel) is not int or not 0 <= channel <= 15))
                or not isinstance(target, str) or target not in rows | {"master"}
                or not isinstance(param, str) or param not in _AUTOMATION_RANGES):
            if strict:
                raise ProjectError(f"{path} requires id, cc (0..127), optional channel (0..15), target and param")
            continue
        lo, hi = _MASTER_NUMBERS["gain_db"][:2] if target == "master" and param == "gain_db" else _AUTOMATION_RANGES[param]
        values = _mix_fields(entry, path, strict, numbers={"min_val": (lo, hi, lo), "max_val": (lo, hi, hi)},
                             nested=("id", "cc", "channel", "target", "param"))
        mapping = {"id": mid, "cc": cc, "target": target, "param": param, **values}
        if channel is not None:
            mapping["channel"] = channel
        if not any(_midi_conflicts(mapping, previous) for previous in clean):
            clean.append(mapping)
    return clean


def _apply_midi_mapping_edits(mappings: list[dict], edits, rows: set[str]) -> list[dict]:
    if not isinstance(edits, list) or len(edits) > MAX_MIDI_MAPPINGS:
        raise ProjectError(f"midi_mapping_edits must contain at most {MAX_MIDI_MAPPINGS} edits")
    result = list(mappings)
    for edit in edits:
        edit = dict(_mix_object(edit, "midi_mapping_edits", True))
        action = edit.pop("action", None)
        existing = next((item for item in result if item["id"] == edit.get("id")), None)
        if action == "remove" and existing:
            result.remove(existing)
        elif action == "add" or (action == "update" and existing):
            raw = {**(existing or {}), **edit}
            raw.setdefault("id", f"midi-{_new_id()}")
            mapping, = _normalize_midi_mappings([raw], rows, True)
            result = [item for item in result if not _midi_conflicts(item, mapping)]
            result.append(mapping)
        else:
            raise ProjectError("midi_mapping_edits requires add, update or remove and an existing ID for updates and removals")
    return _normalize_midi_mappings(result, rows, True)


def _apply_au_bypass_edits(doc: dict, edits) -> None:
    if not isinstance(edits, list) or len(edits) > 256:
        raise ProjectError("au_bypass_edits must be a list of up to 256 bypass edits")
    for edit in edits:
        edit = _mix_object(edit, "au_bypass_edits", True)
        target, slot, bypass = edit.get("target"), edit.get("slot"), edit.get("bypass")
        if not isinstance(target, str) or type(bypass) is not bool or edit.keys() - {"target", "slot", "bypass"}:
            raise ProjectError("au_bypass_edits requires target, an optional slot, and a boolean bypass")
        if slot is None:
            instrument = next((item for item in doc.get("instruments", []) if item["id"] == target), {})
            plugin = instrument.get("au_instrument")
        else:
            bus = doc.get("master", {}) if target == "master" else doc.get("mixer", {}).get(target, {})
            slots = bus.get("au_inserts", [])
            plugin = slots[slot] if type(slot) is int and 0 <= slot < len(slots) else None
        if plugin is None:
            raise ProjectError("au_bypass_edits target has no Audio Unit in the specified slot")
        plugin["bypass"] = bypass


def _preserve_au_state(previous: dict, plugin: dict) -> dict:
    if (previous and plugin and "state_b64" not in plugin and "state_b64" in previous
            and all(previous.get(key) == plugin.get(key) for key in ("type", "subtype", "manufacturer"))):
        return {**plugin, "state_b64": previous["state_b64"]}
    return plugin


def _preserve_au_inserts(previous: dict, patch: dict) -> dict:
    if "au_inserts" not in previous:
        return patch
    if "au_inserts" not in patch:
        return {**patch, "au_inserts": previous["au_inserts"]}
    slots = patch["au_inserts"]
    if isinstance(slots, list):
        def identity(plugin):
            return tuple(plugin.get(key) for key in ("type", "subtype", "manufacturer"))

        prior = defaultdict(deque)
        for plugin in previous["au_inserts"]:
            prior[identity(plugin)].append(plugin)
        slots = list(slots)
        for index, plugin in enumerate(slots):
            if isinstance(plugin, dict):
                key = identity(plugin)
                if all(type(code) is int for code in key) and prior.get(key):
                    slots[index] = _preserve_au_state(prior[key].popleft(), plugin)
    return {**patch, "au_inserts": slots}


def _au_metadata(plugin: dict) -> dict:
    return {key: value for key, value in plugin.items() if key != "state_b64"}


def _mix_summary(mix: dict) -> dict:
    def bus(strip: dict) -> dict:
        if "au_inserts" not in strip:
            return strip
        return {**strip, "au_inserts": [_au_metadata(plugin) for plugin in strip["au_inserts"]]}

    result = {key: mix[key] for key in _MIX_FIELDS if key in mix}
    if "mixer" in result:
        result["mixer"] = {row: bus(strip) for row, strip in result["mixer"].items()}
    if "master" in result:
        result["master"] = bus(result["master"])
    return result


def _mix_object(raw, path: str, strict: bool) -> dict:
    if isinstance(raw, dict):
        return raw
    if strict and raw is not None:
        raise ProjectError(f"{path}는 객체로 주세요")
    return {}


def _mix_fields(raw, path: str, strict: bool, *, numbers=None, flags=(), choices=None, nested=(), defaults=()) -> dict:
    raw = _mix_object(raw, path, strict)
    if not raw:
        return {}
    numbers = numbers or {}
    choices = choices or {}
    if strict:
        allowed = numbers.keys() | set(flags) | choices.keys() | set(nested)
        extra = raw.keys() - allowed
        if extra:
            raise ProjectError(f"{path}에 알 수 없는 필드가 있어요: {', '.join(sorted(map(str, extra)))} "
                               f"(사용 가능: {', '.join(sorted(allowed))})")
    clean = {}
    for key, (lo, hi, default) in numbers.items():
        value = raw.get(key)
        if value is not None:
            clean[key] = (_num_in_range(value, lo, hi, f"{path}.{key}") if strict
                          else _clamp_finite(value, lo, hi, default))
    for key in flags:
        value = raw.get(key)
        if type(value) is bool:
            clean[key] = value
        elif strict and value is not None:
            raise ProjectError(f"{path}.{key}는 true/false로 주세요")
    for key, allowed in choices.items():
        value = raw.get(key)
        if isinstance(value, str) and value in allowed:
            clean[key] = value
        elif strict and value is not None:
            raise ProjectError(f"{path}.{key}는 {', '.join(sorted(allowed))} 중 하나로 주세요")
    if clean:
        for key in defaults:
            clean.setdefault(key, float(numbers[key][2]))
    return clean


def _mix_bus(raw, path: str, rows: set[str], target: str, strict: bool, *, master=False) -> dict:
    raw = _mix_object(raw, path, strict)
    main_numbers = _MASTER_NUMBERS if master else {"delay_send": (0, 1, 0)}
    clean = _mix_fields(raw, path, strict, numbers=main_numbers, flags=() if master else ("mute",),
                        nested=("eq", "comp", "au_inserts"))
    eq = _mix_fields(raw.get("eq"), f"{path}.eq", strict, numbers=_EQ_NUMBERS, flags=("bypass",),
                     defaults=("low_db", "mid_db", "high_db"))
    comp = _mix_fields(raw.get("comp"), f"{path}.comp", strict, numbers=_COMP_NUMBERS, flags=("bypass",),
                       choices={"sidechain_source": rows}, defaults=("threshold_db", "ratio", "attack_ms", "release_ms"))
    if comp.get("sidechain_source") == target:
        comp.pop("sidechain_source")
    if eq:
        clean["eq"] = eq
    if comp:
        clean["comp"] = comp
    inserts = _normalize_au_inserts(raw.get("au_inserts"), f"{path}.au_inserts", strict)
    if inserts:
        clean["au_inserts"] = inserts
    return clean


def _mix_rows(doc: dict) -> set[str]:
    rows = {"keys", "bass"}
    for name in ("tracks", "instruments", "audio_tracks"):
        items = doc.get(name)
        if isinstance(items, list):
            rows.update(t["id"] for t in items if isinstance(t, dict) and isinstance(t.get("id"), str))
    return rows


def _normalize_mixer(raw, rows: set[str], strict: bool) -> dict:
    clean = {}
    for row, strip in _mix_object(raw, "mixer", strict).items():
        if row not in rows:
            if strict:
                raise ProjectError(f"mixer에 없는 트랙 ID예요: {row}")
            continue
        item = _mix_bus(strip, f"mixer.{row}", rows, row, strict)
        if item:
            clean[row] = item
    return clean


def _mix_id(raw, seen: set[str], path: str, strict: bool) -> str | None:
    if isinstance(raw, str) and raw.strip() and raw not in seen:
        seen.add(raw)
        return raw
    if strict and raw is not None:
        raise ProjectError(f"{path}에 고유한 ID를 주세요")
    if not strict:
        return None
    while (key := _new_id()) in seen:
        pass
    seen.add(key)
    return key


def _normalize_automation(raw, rows: set[str], strict: bool) -> list[dict]:
    if raw is None:
        return []
    if not isinstance(raw, list):
        if strict:
            raise ProjectError("automation은 오토메이션 레인 목록으로 주세요")
        return []
    clean: dict[tuple[str, str], dict] = {}
    seen: set[str] = set()
    for i, lane in enumerate(raw):
        path = f"automation[{i}]"
        lane = _mix_object(lane, path, strict)
        target, param = lane.get("target"), lane.get("param")
        if not isinstance(target, str) or target not in rows | {"master"}:
            if strict:
                raise ProjectError(f"{path}.target에 트랙 ID 또는 master를 주세요")
            continue
        if not isinstance(param, str) or param not in _AUTOMATION_RANGES:
            if strict:
                raise ProjectError(f"{path}.param은 {', '.join(_AUTOMATION_RANGES)} 중 하나로 주세요")
            continue
        lane_id = _mix_id(lane.get("id"), seen, f"{path}.id", strict)
        if lane_id is None:
            continue
        flags = _mix_fields(lane, path, strict, flags=("muted",), nested=("id", "target", "param", "points"))
        points = lane.get("points", [])
        if not isinstance(points, list):
            if strict:
                raise ProjectError(f"{path}.points는 점 목록으로 주세요")
            points = []
        lo, hi = (-12, 6) if target == "master" and param == "gain_db" else _AUTOMATION_RANGES[param]
        point_ids: set[str] = set()
        clean_points = []
        for j, point in enumerate(points):
            point_path = f"{path}.points[{j}]"
            point = _mix_object(point, point_path, strict)
            if strict:
                _num_in_range(point.get("step"), 0, math.inf, f"{point_path}.step")
                _num_in_range(point.get("value"), lo, hi, f"{point_path}.value")
            values = _mix_fields(point, point_path, strict, numbers={"step": (0, math.inf, math.nan),
                                                                     "value": (lo, hi, math.nan)},
                                 choices={"curve": _CURVES}, nested=("id",))
            if not all(math.isfinite(values.get(key, math.nan)) for key in ("step", "value")):
                continue
            point_id = _mix_id(point.get("id"), point_ids, f"{point_path}.id", strict)
            if point_id is not None:
                clean_points.append({"id": point_id, **values})
        clean_points.sort(key=lambda p: (p["step"], p["id"]))
        route = (target, param)
        clean.pop(route, None)
        clean[route] = {"id": lane_id, "target": target, "param": param, "points": clean_points, **flags}
    return list(clean.values())


def _normalize_mix(doc: dict, fields: dict, *, strict: bool) -> dict:
    rows = _mix_rows(doc)
    clean = {
        "mixer": _normalize_mixer(fields.get("mixer"), rows, strict),
        "delay": _mix_fields(fields.get("delay"), "delay", strict, numbers=_DELAY_NUMBERS,
                             flags=("enabled", "ping_pong"), choices={"division": _DIVISIONS}),
        "master": _mix_bus(fields.get("master"), "master", rows, "master", strict, master=True),
        "automation": _normalize_automation(fields.get("automation"), rows, strict),
        "midi_mappings": _normalize_midi_mappings(fields.get("midi_mappings"), rows, strict),
    }
    return {k: v for k, v in clean.items() if v}


def _sanitize_mix(doc: dict) -> None:
    clean = _normalize_mix(doc, doc, strict=False)
    for name in _MIX_FIELDS:
        doc.pop(name, None)
    doc.update(clean)


def _merge_mix_patch(base: dict, patch: dict) -> dict:
    clean = dict(base)
    for key, value in patch.items():
        if value is None or value == {}:
            clean.pop(key, None)
        elif isinstance(value, dict):
            previous = clean.get(key)
            clean[key] = _merge_mix_patch(previous if isinstance(previous, dict) else {}, value)
        else:
            clean[key] = value
    return clean


def _apply_mixer_edits(mixer: dict, edits: dict, rows: set[str]) -> dict:
    result = dict(mixer)
    for row, patch in _mix_object(edits, "mixer_edits", True).items():
        if row not in rows:
            raise ProjectError(f"mixer_edits에 없는 트랙 ID예요: {row}")
        if patch is None:
            result[row] = _preserve_au_inserts(result.get(row, {}), {})
        else:
            patch = _mix_object(patch, f"mixer_edits.{row}", True)
            _mix_bus(patch, f"mixer_edits.{row}", rows, row, True)
            patch = _preserve_au_inserts(result.get(row, {}), patch)
            result[row] = _merge_mix_patch(result.get(row, {}), patch)
    return result


def _apply_automation_edits(lanes: list[dict], edits: list[dict], rows: set[str]) -> list[dict]:
    if not isinstance(edits, list):
        raise ProjectError("automation_edits는 편집 목록으로 주세요")
    result = {lane["id"]: lane for lane in lanes}
    for raw in edits:
        edit = dict(_mix_object(raw, "automation_edits 항목", True))
        action, lane_id = edit.pop("action", None), edit.get("id")
        if action == "add":
            if isinstance(lane_id, str) and lane_id in result:
                raise ProjectError(f"이미 있는 오토메이션 레인 ID예요: {lane_id}")
            lane, = _normalize_automation([edit], rows, True)
            while lane["id"] in result:
                lane["id"] = _new_id()
            result[lane["id"]] = lane
        elif action in ("update", "remove"):
            if not isinstance(lane_id, str) or lane_id not in result:
                raise ProjectError(f"없는 오토메이션 레인 ID예요: {lane_id}")
            if action == "remove":
                del result[lane_id]
            else:
                result[lane_id], = _normalize_automation([{**result[lane_id], **edit}], rows, True)
        else:
            raise ProjectError("automation_edits.action은 add, update, remove 중 하나로 주세요")
    return list(result.values())
