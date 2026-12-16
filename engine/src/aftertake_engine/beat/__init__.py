"""Beats (2026-11-25) & AI beat collaboration (2026-12-04): laid down in the app or by the AI.

A beat project's project.json has `kind: "beat"`. `new_beat` (CLI) writes only project.json; `create_beat` validates
and creates a full starter beat (`beat.json` + `project.json` in order so the app never sees an incomplete folder).
Once `project.json` exists, `beat.json` is strictly app-owned: to propose edits on an existing beat, `propose_beat`
writes `beat_proposals.json` (engine-owned), and the app auditions/applies/dismisses proposals while recording
receipts in `app.json` (`handled_proposals`). The app renders `bases/beat-<hash>.wav`.
"""
from __future__ import annotations

# Preserve the original beat module’s import surface, including its private helpers.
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

from ..messages import t as tr
from ..project import (
    SCHEMA_VERSION, Project, ProjectError, json_int, now_iso, projects_root, read_json, safe_project_path,
    write_json,
)
from ._values import _new_id, _num_in_range, _clamp_finite
from .chords import (
    _prefers_flats, _format_chord, _parse_chord, _parse_key, _mood_symbols, _normalize_chords,
    _transpose_chords, _section_energy, _match_vibe, _inferred_energy,
)
from .io import (
    _slug, _reserve_and_create_dir, _project_meta, new_beat, is_beat, _read_doc, _read_app_state,
    _handled_proposals, import_midi_to_beat, export_beat_midi,
)
from .mix import (
    _EQ_NUMBERS, _COMP_NUMBERS, _DELAY_NUMBERS, _MASTER_NUMBERS, _DIVISIONS, _CURVES, _AUTOMATION_RANGES,
    _MIX_FIELDS, _valid_au_state, _normalize_au, _normalize_au_inserts, _midi_conflicts,
    _normalize_midi_mappings, _apply_midi_mapping_edits, _apply_au_bypass_edits, _preserve_au_state,
    _preserve_au_inserts, _au_metadata, _mix_summary, _mix_object, _mix_fields, _mix_bus, _mix_rows,
    _normalize_mixer, _mix_id, _normalize_automation, _normalize_mix, _sanitize_mix, _merge_mix_patch,
    _apply_mixer_edits, _apply_automation_edits,
)
from .normalize import (
    _default_vel, _normalize_sound, _hits_from_shorthand, _build_hit_entry, _normalize_pattern,
    _normalize_hits_dict, _sanitize_sample_path, _parse_pitch, _sanitize_hits_dict, _sanitize_doc,
    _normalize_mute, _build_section, _normalize_fill, _check_row_id, _validate_row_ids, _safe_slug, _audio_path,
    _AUDIO_GAIN, _AUDIO_FIELDS, _TRACK_NUMBERS, _CLIP_NUMBERS, _TAKE_NUMBERS, _SEGMENT_NUMBERS, _audio_text,
    _audio_items, _audio_id, _audio_takes, _audio_comp, _set_audio, _apply_audio_edits, _build_instrument,
    _normalize_instruments, _normalize_note, _build_clip, _normalize_clips, _apply_instrument_edits,
    _apply_clip_edits, _validate_sections, _default_sections_for_vibe,
)
from .presets import (
    SAMPLE_RATE, NO_CHORD, MAX_PENDING_PROPOSALS, TEMPO_RANGE, SWING_RANGE, GAIN_RANGE, ROOM_RANGE,
    DEFAULT_ROOM, _RESERVED_ROW_IDS, DEFAULT_TRACKS, DRUM_SOUNDS, KEYS_RHYTHMS, BASS_RHYTHMS, KEYS_SOUNDS,
    BASS_SOUNDS, INSTRUMENT_SOUNDS, VALID_RATCHETS, INSTRUMENT_PALETTE, _SAMPLE_EXTS, MAX_TRACKS,
    MAX_INSTRUMENTS, MAX_CLIPS, MAX_AUDIO_TRACKS, MAX_AUDIO_CLIPS, MAX_TAKES, MAX_COMP_SEGMENTS,
    MAX_AUDIO_SECONDS, MAX_AU_INSERTS, MAX_AU_STATE_BYTES, MAX_AU_BASE64_BYTES, MAX_MIDI_MAPPINGS,
    _AU_INSTRUMENT_TYPES, _AU_EFFECT_TYPES, CHORD_QUALITIES, SHARP_NAMES, FLAT_NAMES, _NOTE_LETTERS, _hits,
    _two_bars, _build_drum_presets, FILL_PRESETS, DRUM_PRESETS, PROGRESSIONS, MOODS, VIBES,
)
from .proposals import (
    create_beat, _save_new_beat, _find_section_index, _apply_section_edits, _describe_changes, propose_beat,
    _save_proposal, _frame, _same, _proposals_summary, summary,
)

# Keep star imports limited to the names the single-file module exposed.
__all__ = [
    "base64", "binascii", "copy", "math", "random", "re", "shutil", "unicodedata", "uuid", "defaultdict",
    "deque", "datetime", "Path", "tr", "SCHEMA_VERSION", "Project", "ProjectError", "json_int", "now_iso",
    "projects_root", "read_json", "safe_project_path", "write_json", "SAMPLE_RATE", "NO_CHORD",
    "MAX_PENDING_PROPOSALS", "TEMPO_RANGE", "SWING_RANGE", "GAIN_RANGE", "ROOM_RANGE", "DEFAULT_ROOM",
    "DEFAULT_TRACKS", "DRUM_SOUNDS", "KEYS_RHYTHMS", "BASS_RHYTHMS", "KEYS_SOUNDS", "BASS_SOUNDS",
    "INSTRUMENT_SOUNDS", "VALID_RATCHETS", "INSTRUMENT_PALETTE", "MAX_TRACKS", "MAX_INSTRUMENTS",
    "MAX_CLIPS", "MAX_AUDIO_TRACKS", "MAX_AUDIO_CLIPS", "MAX_TAKES", "MAX_COMP_SEGMENTS",
    "MAX_AUDIO_SECONDS", "MAX_AU_INSERTS", "MAX_AU_STATE_BYTES", "MAX_AU_BASE64_BYTES", "MAX_MIDI_MAPPINGS",
    "CHORD_QUALITIES", "SHARP_NAMES", "FLAT_NAMES", "FILL_PRESETS", "DRUM_PRESETS", "PROGRESSIONS", "MOODS",
    "VIBES", "new_beat", "is_beat", "create_beat", "propose_beat", "summary", "import_midi_to_beat",
    "export_beat_midi", "annotations",
]
