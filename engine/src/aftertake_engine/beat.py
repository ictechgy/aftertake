"""Beats (2026-11-25): a beat laid down first in the app, to make songs from.

A beat project's project.json has `kind: "beat"` (written here, by `new-beat`); its music is beat.json, written
by the app only. The app renders it (bases/beat-<hash>.wav, with the beat it was made from as beat-<hash>.json);
the engine only reads. See DESIGN.md "비트부터".
"""
from __future__ import annotations

import re
import unicodedata
from datetime import datetime
from pathlib import Path

from .messages import t as tr
from .project import Project, ProjectError, projects_root, read_json, write_json

SAMPLE_RATE = 48000
NO_CHORD = "N.C."


def _slug(title: str) -> str:
    name = unicodedata.normalize("NFC", title.strip())
    return re.sub(r"[^\w\-]+", "-", name).strip("-") or "beat"


def new_beat(title: str, root: Path | None = None) -> Path:
    """A new beat folder with its project.json. The app writes beat.json into it (the starting beat it chose)."""
    title = title.strip() or "beat"
    base = root or projects_root()
    base.mkdir(parents=True, exist_ok=True)
    slug = _slug(title)
    dst, n = base / slug, 2
    while dst.exists():
        dst, n = base / f"{slug}-{n}", n + 1
    dst.mkdir()
    write_json(dst / "project.json", {
        "schema_version": 1, "kind": "beat", "title": title, "slug": dst.name,
        "sample_rate": SAMPLE_RATE, "channels": 2, "created": datetime.now().astimezone().isoformat(timespec="seconds"),
    })
    return dst


def is_beat(p: Project) -> bool:
    return (p.meta or {}).get("kind") == "beat"


def _read_doc(path: Path, slug: str) -> dict | None:
    try:
        return read_json(path)
    except (ValueError, OSError) as e:
        raise ProjectError(tr("beat.json을 읽지 못했어요: {slug}", slug=slug)) from e


def _frame(doc: dict) -> tuple[float, int, list[dict]]:
    """Tempo, bars and the sections of a beat document: times, one chord per bar (holds filled in) and what
    actually plays (the pattern bars the section reaches, chords that aren't rests, the mutes)."""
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
        sections.append({
            "name": s["name"], "bars": bars, "start_bar": bar + 1,
            "start": round(bar * bar_s, 3), "end": round((bar + bars) * bar_s, 3),
            "chords": chords, "drums": drums,
            "keys": sounding and "keys" not in muted, "bass": sounding and "bass" not in muted,
        })
        bar += bars
    return tempo, bar, sections


def _same(a: dict | None, b: dict | None) -> bool:
    """The same music (when each was saved doesn't count)."""
    if a is None or b is None:
        return False
    return {k: v for k, v in a.items() if k != "updated"} == {k: v for k, v in b.items() if k != "updated"}


def summary(p: Project) -> dict:
    """What the AI needs to write for a beat and make a song from it: tempo, key, the sections in order with
    their bars, times and chords (one per bar, holds filled in), and the saved beat files, newest first. Only
    files saved with the beat they came from are listed; one made from an earlier version of the beat says so
    (`current: false`) and carries that version's own tempo and sections."""
    if not is_beat(p):
        raise ProjectError(tr("비트 프로젝트가 아니에요: {slug}", slug=p.root.name))
    doc = _read_doc(p.root / "beat.json", p.root.name)
    if not doc:
        raise ProjectError(tr("beat.json이 아직 없어요: {slug}", slug=p.root.name))
    tempo, bars, sections = _frame(doc)
    bar_s = 4 * 60 / tempo
    key = doc.get("key", {})
    bases = []
    folder = p.root / "bases"
    for wav in sorted(folder.glob("beat-*.wav"), key=lambda f: f.stat().st_mtime, reverse=True) if folder.exists() else []:
        side = wav.with_suffix(".json")
        try:
            made_from = read_json(side) if side.exists() else None
        except ValueError:
            made_from = None
        if made_from is None:
            continue   # a WAV without the beat it was made from: an export that didn't finish
        entry = {"file": str(wav), "hash": wav.stem.removeprefix("beat-"), "beat": str(side),
                 "saved": datetime.fromtimestamp(wav.stat().st_mtime).astimezone().isoformat(timespec="seconds"),
                 "current": _same(made_from, doc)}
        if not entry["current"]:
            t, b, secs = _frame(made_from)
            entry.update({"tempo": t, "bars": b, "sections": secs})
        bases.append(entry)
    return {
        "kind": "beat", "slug": p.root.name, "title": p.meta.get("title"), "folder": str(p.root),
        "tempo": tempo, "swing": doc.get("swing"), "bar_seconds": round(bar_s, 4),
        "key": {"root": key.get("root"), "mode": key.get("mode")},
        "bars": bars, "duration": round(bars * bar_s, 3),
        "sections": sections,
        "bases": bases,
        "lyrics_hint": "Section bars and times are the song's frame. A rap line usually fills one bar; a sung "
                       "line often two. A hint, not a rule: the cover may come out shorter than the beat. "
                       "Upload a base with current: true; if none is, ask the user to save the beat file again "
                       "(비트 파일 저장), or use that base's own sections.",
    }
