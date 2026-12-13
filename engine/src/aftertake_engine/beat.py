"""Beats (2026-11-25) & AI beat collaboration (2026-12-04): laid down in the app or by the AI.

A beat project's project.json has `kind: "beat"`. `new_beat` (CLI) writes only project.json; `create_beat` validates
and creates a full starter beat (`beat.json` + `project.json` in order so the app never sees an incomplete folder).
Once `project.json` exists, `beat.json` is strictly app-owned: to propose edits on an existing beat, `propose_beat`
writes `beat_proposals.json` (engine-owned), and the app auditions/applies/dismisses proposals while recording
receipts in `app.json` (`handled_proposals`). The app renders `bases/beat-<hash>.wav`.
"""
from __future__ import annotations

import base64
import binascii
import copy
import math
import random
import re
import shutil
import unicodedata
import uuid
from collections import defaultdict, deque
from datetime import datetime
from pathlib import Path

from .messages import t as tr
from .project import SCHEMA_VERSION, Project, ProjectError, json_int, now_iso, projects_root, read_json, safe_project_path, write_json

SAMPLE_RATE = 48000
NO_CHORD = "N.C."
MAX_PENDING_PROPOSALS = 12
TEMPO_RANGE = (50.0, 200.0)
SWING_RANGE = (0.5, 0.75)
GAIN_RANGE = (-24.0, 12.0)
ROOM_RANGE = (0.0, 1.0)
DEFAULT_ROOM = 0.22
_RESERVED_ROW_IDS = frozenset(("keys", "bass", "master"))

DEFAULT_TRACKS = [
    {"id": "kick", "name": "킥", "sound": "kick", "gain_db": 0.0, "pan": 0.0},
    {"id": "snare", "name": "스네어", "sound": "snare", "gain_db": 0.0, "pan": 0.0},
    {"id": "hat", "name": "하이햇", "sound": "hat", "gain_db": 0.0, "pan": 0.25},
    {"id": "openhat", "name": "오픈 햇", "sound": "openhat", "gain_db": 0.0, "pan": 0.25},
    {"id": "shaker", "name": "셰이커", "sound": "shaker", "gain_db": 0.0, "pan": -0.4},
    {"id": "clap", "name": "클랩", "sound": "clap", "gain_db": 0.0, "pan": 0.0},
    {"id": "rim", "name": "림", "sound": "rim", "gain_db": 0.0, "pan": -0.15},
]
DRUM_SOUNDS = (
    "kick", "808-kick", "snare", "clap", "rim", "tom-hi", "tom-lo",
    "hat", "openhat", "crash", "shaker", "perc",
)
KEYS_RHYTHMS = ("hold", "comp", "stabs", "half")
BASS_RHYTHMS = ("kick", "root", "half", "eighth")
KEYS_SOUNDS = ("ep", "piano", "rhodes", "pad", "acoustic-guitar")
BASS_SOUNDS = ("808", "sub-bass", "finger-bass", "synth-bass", "upright-bass")
INSTRUMENT_SOUNDS = (
    "lead", "pluck", "pad-synth", "bell", "ep", "808", "sub-bass",
    "piano", "rhodes", "pad", "acoustic-guitar", "electric-guitar",
    "strings", "flute", "brass", "organ", "marimba", "synth-lead", "synth-pad",
    "finger-bass", "synth-bass", "upright-bass",
)
VALID_RATCHETS = (2, 3, 4, 6, 8)
INSTRUMENT_PALETTE = ("indigo", "amber", "emerald", "rose", "cyan", "violet")
_SAMPLE_EXTS = (".wav", ".aif", ".aiff", ".mp3", ".m4a", ".flac", ".caf")
MAX_TRACKS = 24
MAX_INSTRUMENTS = 16
MAX_CLIPS = 128
MAX_AUDIO_TRACKS = 16
MAX_AUDIO_CLIPS = 128
MAX_TAKES = 32
MAX_COMP_SEGMENTS = 256
MAX_AUDIO_SECONDS = 256 * 240 / TEMPO_RANGE[0] + 1
MAX_AU_INSERTS = 4
MAX_AU_STATE_BYTES = 2 * 1024 * 1024
MAX_AU_BASE64_BYTES = ((MAX_AU_STATE_BYTES + 2) // 3) * 4
MAX_MIDI_MAPPINGS = 64
_AU_INSTRUMENT_TYPES = {int.from_bytes(b"aumu", "big")}
_AU_EFFECT_TYPES = {int.from_bytes(code, "big") for code in (b"aufx", b"aumf")}
CHORD_QUALITIES = (
    "", "m", "7", "maj7", "m7", "m7b5", "dim", "sus4", "sus2", "6", "m6", "add9", "9", "maj9", "m9", "13",
)
SHARP_NAMES = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
FLAT_NAMES = ["C", "D♭", "D", "E♭", "E", "F", "G♭", "G", "A♭", "A", "B♭", "B"]
_NOTE_LETTERS = {"C": 0, "D": 2, "E": 4, "F": 5, "G": 7, "A": 9, "B": 11}


def _hits(steps: dict[int, float]) -> list[dict]:
    return [{"step": s, "vel": steps[s]} for s in sorted(steps)]


def _two_bars(bar: dict[int, float], extra: dict[int, float] | None = None) -> list[dict]:
    m: dict[int, float] = {}
    for s, v in bar.items():
        m[s] = v
        m[s + 16] = v
    if extra:
        m.update(extra)
    return _hits(m)


def _build_drum_presets() -> dict[str, dict]:
    eighth_hats = {s: (0.7 if s % 4 == 0 else 0.45) for s in range(0, 16, 2)}
    boom_bap_hats = {**eighth_hats, 13: 0.3}
    boom_bap_kick = {0: 1.0, 7: 0.72, 10: 0.9}
    shaker = {s: (1.0 if s % 2 == 0 else 0.6) for s in range(16)}
    hook_hats = {k: v for k, v in boom_bap_hats.items() if k not in (6, 14)}
    lofi_hats = {**eighth_hats, 15: 0.25}
    lofi_full_hats = {k: v for k, v in lofi_hats.items() if k != 14}
    sixteenths = {s: (0.6 if s % 4 == 0 else (0.45 if s % 2 == 0 else 0.3)) for s in range(16)}
    soft_hats = {k: v * 0.6 for k, v in eighth_hats.items()}
    return {
        "boombap": {
            "bars": 2,
            "hits": {
                "kick": _two_bars(boom_bap_kick),
                "snare": _two_bars({4: 1.0, 12: 1.0}, extra={31: 0.23}),
                "hat": _two_bars(boom_bap_hats),
            },
        },
        "boombap-full": {
            "bars": 2,
            "hits": {
                "kick": _two_bars(boom_bap_kick),
                "snare": _two_bars({4: 1.0, 12: 1.0}, extra={31: 0.23}),
                "hat": _two_bars(hook_hats),
                "openhat": _two_bars({6: 0.75, 14: 0.75}),
                "shaker": _two_bars(shaker),
            },
        },
        "lofi": {
            "bars": 1,
            "hits": {
                "kick": _hits({0: 1.0, 9: 0.8}),
                "snare": _hits({4: 0.9, 12: 0.9}),
                "hat": _hits(lofi_hats),
                "rim": _hits({14: 0.35}),
            },
        },
        "halftime": {
            "bars": 1,
            "hits": {
                "kick": _hits({0: 1.0, 11: 0.75}),
                "snare": _hits({8: 1.0}),
                "hat": _hits(eighth_hats),
            },
        },
        "trap": {
            "bars": 2,
            "hits": {
                "kick": _hits({0: 1.0, 10: 0.85, 16: 1.0, 23: 0.8, 26: 0.85}),
                "snare": _two_bars({8: 1.0}),
                "clap": _two_bars({8: 0.7}),
                "hat": _two_bars(sixteenths),
            },
        },
        "four": {
            "bars": 1,
            "hits": {
                "kick": _hits({0: 1.0, 4: 0.95, 8: 1.0, 12: 0.95}),
                "clap": _hits({4: 0.9, 12: 0.9}),
                "openhat": _hits({2: 0.6, 6: 0.6, 10: 0.6, 14: 0.6}),
            },
        },
        "ballad": {
            "bars": 1,
            "hits": {
                "kick": _hits({0: 0.85, 10: 0.6}),
                "rim": _hits({4: 0.6, 12: 0.6}),
                "hat": _hits(soft_hats),
            },
        },
        "kick-hat": {
            "bars": 1,
            "hits": {"kick": _hits({0: 1.0, 8: 0.85}), "hat": _hits(eighth_hats)},
        },
        "hats": {"bars": 1, "hits": {"hat": _hits(boom_bap_hats)}},
        "none": {"bars": 1, "hits": {}},
        "pop": {
            "bars": 1,
            "hits": {
                "kick": _hits({0: 0.95, 8: 0.9, 10: 0.7}),
                "snare": _hits({4: 0.9, 12: 0.9}),
                "hat": _hits(eighth_hats),
            },
        },
        "ballad-full": {
            "bars": 1,
            "hits": {
                "kick": _hits({0: 0.9, 6: 0.55, 10: 0.75}),
                "snare": _hits({4: 0.78, 12: 0.82}),
                "hat": _hits(eighth_hats),
                "openhat": _hits({14: 0.55}),
                "shaker": _hits({s: v * 0.6 for s, v in shaker.items()}),
            },
        },
        "lofi-full": {
            "bars": 1,
            "hits": {
                "kick": _hits({0: 1.0, 9: 0.8}),
                "snare": _hits({4: 0.9, 12: 0.9}),
                "hat": _hits(lofi_full_hats),
                "openhat": _hits({14: 0.6}),
                "rim": _hits({14: 0.35}),
                "shaker": _hits({s: v * 0.7 for s, v in shaker.items()}),
            },
        },
        "trap-full": {
            "bars": 2,
            "hits": {
                "kick": _hits({0: 1.0, 10: 0.85, 16: 1.0, 23: 0.8, 26: 0.85}),
                "snare": _two_bars({8: 1.0}),
                "clap": _two_bars({8: 0.7}),
                "hat": _two_bars(sixteenths),
                "openhat": _two_bars({4: 0.65}),
                "rim": _two_bars({14: 0.4}),
            },
        },
    }


FILL_PRESETS = {
    "snare-roll": {
        "name": "스네어 롤", "bars": 1, "replace": True,
        "hits": {
            "kick": [{"step": 0, "vel": 1.0}],
            "snare": [
                {"step": 4, "vel": 0.8}, {"step": 8, "vel": 0.72}, {"step": 10, "vel": 0.78},
                {"step": 12, "vel": 0.85, "ratchet": 2}, {"step": 13, "vel": 0.88, "ratchet": 2},
                {"step": 14, "vel": 0.94, "ratchet": 3}, {"step": 15, "vel": 1.0, "ratchet": 4},
            ],
            "hat": [{"step": 0, "vel": 0.6}, {"step": 2, "vel": 0.45}, {"step": 6, "vel": 0.45}],
        },
    },
    "trap-roll": {
        "name": "트랩 하이햇 롤", "bars": 1, "replace": True,
        "hits": {
            "kick": [{"step": 0, "vel": 1.0}, {"step": 10, "vel": 0.85}],
            "snare": [{"step": 8, "vel": 1.0}, {"step": 14, "vel": 0.78}, {"step": 15, "vel": 0.9}],
            "clap": [{"step": 8, "vel": 0.7}],
            "hat": [
                {"step": 0, "vel": 0.65}, {"step": 2, "vel": 0.55},
                {"step": 4, "vel": 0.75, "ratchet": 3}, {"step": 6, "vel": 0.6},
                {"step": 8, "vel": 0.65}, {"step": 10, "vel": 0.8, "ratchet": 4},
                {"step": 12, "vel": 0.75, "ratchet": 3}, {"step": 14, "vel": 0.85, "ratchet": 4},
            ],
        },
    },
    "tom-fill": {
        "name": "탐 필인", "bars": 1, "replace": True,
        "hits": {
            "kick": [{"step": 0, "vel": 0.95}, {"step": 14, "vel": 0.8}],
            "snare": [{"step": 4, "vel": 0.85}, {"step": 8, "vel": 0.9}],
            "tom-hi": [{"step": 9, "vel": 0.85}, {"step": 10, "vel": 0.9}, {"step": 11, "vel": 0.8}],
            "tom-lo": [{"step": 12, "vel": 0.92}, {"step": 14, "vel": 0.96}, {"step": 15, "vel": 1.0}],
        },
    },
    "buildup": {
        "name": "빌드업", "bars": 1, "replace": True,
        "hits": {
            "kick": [{"step": 0, "vel": 0.7}, {"step": 4, "vel": 0.8}, {"step": 8, "vel": 0.9}, {"step": 12, "vel": 1.0}],
            "snare": [
                {"step": 0, "vel": 0.45}, {"step": 2, "vel": 0.5}, {"step": 4, "vel": 0.58}, {"step": 6, "vel": 0.65},
                {"step": 8, "vel": 0.75}, {"step": 10, "vel": 0.82},
                {"step": 12, "vel": 0.9, "ratchet": 2}, {"step": 14, "vel": 1.0, "ratchet": 3},
            ],
            "clap": [{"step": 12, "vel": 0.75}, {"step": 14, "vel": 0.9}],
        },
    },
    "dropout": {
        "name": "드롭아웃 (브레이크)", "bars": 1, "replace": True,
        "hits": {
            "kick": [{"step": 0, "vel": 1.0}],
            "crash": [{"step": 0, "vel": 0.85}],
            "snare": [{"step": 14, "vel": 0.8}, {"step": 15, "vel": 0.95}],
        },
    },
    "crash-in": {
        "name": "크래시 악센트", "bars": 1, "replace": False,
        "hits": {"crash": [{"step": 0, "vel": 0.82}]},
    },
}


DRUM_PRESETS = _build_drum_presets()

PROGRESSIONS = {
    "jazzy": [(2, "m9"), (7, "13"), (0, "maj9"), (9, "m9")],
    "royal": [(5, "maj7"), (7, "7"), (4, "m7"), (9, "m7")],
    "pop": [(0, ""), (7, ""), (9, "m"), (5, "")],
    "sad": [(9, "m"), (5, ""), (0, ""), (7, "")],
    "lofi": [(5, "maj9"), (4, "m7"), (2, "m9"), (0, "maj9")],
    "two": [(5, "maj7"), (0, "maj7")],
    "epic": [(0, "m7"), (8, "maj7"), (3, "maj7"), (10, "7")],
    "drill": [(0, "m9"), (8, "maj7")],
    "andalusian": [(0, "m"), (10, ""), (8, ""), (7, "7")],
    "soul": [(0, "m9"), (5, "m7"), (7, "m7"), (0, "m9")],
}

MOODS = {
    "warm": (False, "jazzy"),
    "wistful": (False, "royal"),
    "bright": (False, "pop"),
    "dark": (True, "epic"),
    "tender": (False, "sad"),
    "chill": (False, "lofi"),
    "calm": (False, "two"),
    "cool": (True, "drill"),
    "lonely": (True, "andalusian"),
    "deep": (True, "soul"),
}

VIBES = {
    "hiphop": {
        "tempo": 90.0, "swing": 0.57, "keys_rhythm": "comp", "bass_rhythm": "kick", "default_mood": "warm",
        "recipes": {"quiet": ("hats", ["bass"]), "normal": ("boombap", []), "full": ("boombap-full", [])},
    },
    "ballad": {
        "tempo": 72.0, "swing": 0.5, "keys_rhythm": "hold", "bass_rhythm": "root", "default_mood": "wistful",
        "recipes": {"quiet": ("none", ["bass"]), "normal": ("ballad", []), "full": ("ballad-full", [])},
    },
    "lofi": {
        "tempo": 80.0, "swing": 0.62, "keys_rhythm": "hold", "bass_rhythm": "root", "default_mood": "chill",
        "recipes": {"quiet": ("hats", ["bass"]), "normal": ("lofi", []), "full": ("lofi-full", [])},
    },
    "pop": {
        "tempo": 112.0, "swing": 0.5, "keys_rhythm": "half", "bass_rhythm": "half", "default_mood": "bright",
        "recipes": {"quiet": ("kick-hat", ["bass"]), "normal": ("pop", []), "full": ("four", [])},
    },
    "dance": {
        "tempo": 124.0, "swing": 0.5, "keys_rhythm": "stabs", "bass_rhythm": "eighth", "default_mood": "tender",
        "recipes": {"quiet": ("kick-hat", ["bass"]), "normal": ("pop", []), "full": ("four", [])},
    },
    "dark": {
        "tempo": 92.0, "swing": 0.5, "keys_rhythm": "comp", "bass_rhythm": "kick", "default_mood": "dark",
        "recipes": {"quiet": ("hats", ["bass"]), "normal": ("halftime", []), "full": ("trap-full", [])},
    },
    "empty": {
        "tempo": 90.0, "swing": 0.5, "keys_rhythm": "comp", "bass_rhythm": "kick", "default_mood": "bright",
        "recipes": {"quiet": ("none", ["bass"]), "normal": ("none", []), "full": ("kick-hat", [])},
    },
}


def _new_id() -> str:
    return uuid.uuid4().hex[:8]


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


def _prefers_flats(root: int, mode: str) -> bool:
    major = (root + 3) % 12 if mode == "minor" else root
    return major in (5, 10, 3, 8, 1, 6)


def _format_chord(root: int, quality: str, flats: bool) -> str:
    names = FLAT_NAMES if flats else SHARP_NAMES
    return names[((root % 12) + 12) % 12] + quality


def _parse_chord(symbol: str) -> tuple[int, str] | None:
    s = symbol.strip()
    if not s or s[0] not in _NOTE_LETTERS:
        return None
    pc = _NOTE_LETTERS[s[0]]
    i = 1
    if i < len(s) and s[i] in "#♯":
        pc += 1
        i += 1
    elif i < len(s) and s[i] in "b♭":
        pc -= 1
        i += 1
    q = s[i:]
    if q not in CHORD_QUALITIES:
        return None
    return ((pc % 12) + 12) % 12, q


def _parse_key(raw) -> dict:
    if isinstance(raw, dict):
        r = json_int(raw.get("root"), 0, 11)
        m = raw.get("mode", "major")
        if r is None or m not in ("major", "minor"):
            raise ProjectError("키(key)는 {'root': 0..11, 'mode': 'major'|'minor'} 또는 'C', 'Dm' 형태로 주세요")
        return {"root": r, "mode": m}
    if isinstance(raw, str):
        s = raw.strip()
        mode: str | None = None
        for suffix, m in ((" 단조", "minor"), (" minor", "minor"), (" min", "minor"),
                          (" 장조", "major"), (" major", "major"), (" maj", "major")):
            if s.lower().endswith(suffix):
                s = s[:-len(suffix)].strip()
                mode = m
                break
        if s and s[0].upper() in _NOTE_LETTERS:
            pc = _NOTE_LETTERS[s[0].upper()]
            i = 1
            if i < len(s) and s[i] in "#♯":
                pc += 1
                i += 1
            elif i < len(s) and s[i] in "b♭":
                pc -= 1
                i += 1
            tail = s[i:].strip()
            if mode is None:
                if tail == "":
                    mode = "major"
                elif tail == "m":
                    mode = "minor"
            elif tail not in ("", "m") or (tail == "m" and mode == "major"):
                mode = None
            if mode is not None:
                return {"root": ((pc % 12) + 12) % 12, "mode": mode}
    raise ProjectError("키(key)는 'C', 'Dm', 'F#m', 'B♭' 또는 {'root': 0..11, 'mode': 'major'|'minor'}로 주세요")


def _mood_symbols(mood_id: str, root: int) -> tuple[bool, list[str]]:
    if mood_id not in MOODS:
        raise ProjectError(f"분위기(mood)는 {', '.join(MOODS)} 중 하나예요: {mood_id}")
    is_minor, prog_id = MOODS[mood_id]
    mode = "minor" if is_minor else "major"
    flats = _prefers_flats(root, mode)
    return is_minor, [_format_chord(root + off, q, flats) for off, q in PROGRESSIONS[prog_id]]


def _num_in_range(v, lo: float, hi: float, name: str) -> float:
    if type(v) not in (int, float):
        raise ProjectError(f"{name}는 숫자로 주세요")
    try:
        f = float(v)
    except OverflowError:
        f = math.inf
    if not math.isfinite(f) or not (lo <= f <= hi):
        raise ProjectError(f"{name}는 {lo:g}–{hi:g} 사이로 주세요 (받은 값: {v})")
    return f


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


def _clamp_finite(v, lo: float, hi: float, default: float) -> float:
    if isinstance(v, (int, float)) and not isinstance(v, bool):
        try:
            f = float(v)
        except OverflowError:
            return default
        if math.isfinite(f):
            return min(hi, max(lo, f))
    return default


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


def _normalize_chords(raw, *, flats: bool | None = None) -> list[str | None]:
    if not isinstance(raw, list) or not (1 <= len(raw) <= 8):
        raise ProjectError("구간 chords는 1–8마디 목록으로 주세요")
    out: list[str | None] = []
    for c in raw:
        if c is None or c == NO_CHORD:
            out.append(c)
        elif isinstance(c, str):
            parsed = _parse_chord(c)
            if parsed is None:
                raise ProjectError(f"알 수 없는 코드예요: {c} (예: Dm9, G13, Cmaj7, N.C.)")
            root, quality = parsed
            s = c.strip()
            if len(s) > 1 and s[1] in "b♭":
                use_flats = True
            elif len(s) > 1 and s[1] in "#♯":
                use_flats = False
            else:
                use_flats = bool(flats)
            out.append(_format_chord(root, quality, use_flats))
        else:
            raise ProjectError("코드는 'Dm9', 'N.C.', 또는 null로 주세요")
    return out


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


def _transpose_chords(chords: list, delta: int, flats: bool) -> list:
    out = []
    for c in chords:
        if c is None or c == NO_CHORD:
            out.append(c)
        elif isinstance(c, str) and (parsed := _parse_chord(c)) is not None:
            out.append(_format_chord(parsed[0] + delta, parsed[1], flats))
        else:
            out.append(c)
    return out


def _section_energy(section: dict, vibe_cfg: dict) -> str | None:
    pat = section.get("pattern")
    mute = set(section.get("mute") or [])
    for energy, (drum_id, recipe_mute) in vibe_cfg["recipes"].items():
        if pat == DRUM_PRESETS[drum_id] and mute == set(recipe_mute):
            return energy
    return None


def _match_vibe(doc: dict) -> str:
    sections = doc.get("sections", [])
    keys_r = (doc.get("keys") or {}).get("rhythm")
    bass_r = (doc.get("bass") or {}).get("rhythm")
    swing = float(doc.get("swing", 0.5))
    tempo = float(doc.get("tempo", 90.0))
    best: tuple[int, float, str] | None = None
    for vid, v in VIBES.items():
        if vid == "empty":
            continue
        matches = sum(1 for s in sections if _section_energy(s, v) is not None)
        if matches == 0:
            continue
        score = matches * 10
        if keys_r == v["keys_rhythm"]:
            score += 3
        if bass_r == v["bass_rhythm"]:
            score += 3
        if abs(swing - v["swing"]) < 0.03:
            score += 2
        diff = abs(tempo - v["tempo"])
        cand = (score, -diff, vid)
        if best is None or cand > best:
            best = cand
    return best[2] if best else "hiphop"


def _inferred_energy(section: dict, preferred_vid: str) -> str:
    if (e := _section_energy(section, VIBES[preferred_vid])) is not None:
        return e
    for vid, v in VIBES.items():
        if vid != "empty" and (e := _section_energy(section, v)) is not None:
            return e
    return "normal"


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


def import_midi_to_beat(path: str | Path | list, *, title: str | None = None, project: Project | None = None,
                        preview: bool = False, root: Path | None = None, song_clock: dict | None = None) -> dict:
    """One converter for the app (read-only preview), new beats, and proposals on existing beats."""
    from .midi import MidiError, midi_to_beat_spec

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
    from . import midi as midi_mod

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
