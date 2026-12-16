"""Beat limits, sounds, drum and fill templates, progressions and moods."""
from __future__ import annotations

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
