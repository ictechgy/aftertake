"""Key and chord spelling, transposition and vibe inference."""
from __future__ import annotations

from ..project import ProjectError, json_int
from .presets import (
    NO_CHORD, CHORD_QUALITIES, SHARP_NAMES, FLAT_NAMES, _NOTE_LETTERS, DRUM_PRESETS, PROGRESSIONS, MOODS, VIBES,
)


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
