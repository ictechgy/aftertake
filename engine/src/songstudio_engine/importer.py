"""Turn a songpipe song folder into a SongStudio project (a copy; the song folder is only read)."""
from __future__ import annotations

import json
import re
import shutil
import unicodedata
from pathlib import Path

from songpipe import lyrics as L
from songpipe.song import parse_song

from .project import SCHEMA_VERSION, ProjectError, decode, now_iso, probe, projects_root, write_json

AUDIO_NAMES = ("audio.wav", "audio.flac", "audio.mp3", "audio.m4a")


def _transcript_units(words: list[dict], cap_onsets: bool) -> tuple[list[str], list[float], list[float]]:
    """Jamo units with per-unit times, as in songpipe.lyrics.align_lines."""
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


def _slug(song_dir: Path) -> str:
    name = unicodedata.normalize("NFC", song_dir.name)
    return re.sub(r"[^\w\-]+", "-", name).strip("-") or "song"


def import_song(song_dir: str | Path, suno_words: str | Path | None = None, slug: str | None = None,
                force: bool = False, log=print) -> Path:
    src = Path(song_dir).expanduser().resolve()
    if not (src / "song.md").exists():
        raise ProjectError(f"songpipe 곡 폴더가 아닙니다(song.md 없음): {src}")
    audio = next((src / n for n in AUDIO_NAMES if (src / n).exists()), None)
    if audio is None:
        raise ProjectError(f"오디오가 아직 없습니다: {src}")
    song = parse_song((src / "song.md").read_text(encoding="utf-8"))

    dst = projects_root() / (slug or _slug(src))
    if (dst / "project.json").exists() and not force:
        raise ProjectError(f"이미 있는 프로젝트입니다: {dst} (다시 가져오려면 --force. 짚은 표시와 후보는 남깁니다)")
    dst.mkdir(parents=True, exist_ok=True)

    sr, ch = probe(audio)
    target = dst / ("audio" + audio.suffix.lower())
    shutil.copy2(audio, target)
    samples = decode(target, sr, ch)
    duration = len(samples) / sr
    log(f"오디오 사본: {target.name} ({sr} Hz, {ch}ch, {duration:.2f}초)")

    lines = L.lyric_lines(song)
    lyrics = {"schema_version": SCHEMA_VERSION, "source": "none", "lines": []}
    if lines:
        lrc = src / "lyrics.lrc"
        spans = _lrc_spans(lrc.read_text(encoding="utf-8"), lines, duration) if lrc.exists() else None
        if suno_words:
            transcript = L.suno_words(Path(suno_words).expanduser().read_text(encoding="utf-8"))
            source, cap = "suno", False
            shutil.copy2(Path(suno_words).expanduser(), dst / "suno-alignment.json")
        elif (src / "build" / "transcript.json").exists():
            transcript = json.loads((src / "build" / "transcript.json").read_text(encoding="utf-8"))["words"]
            source, cap = "whisper", True
        else:
            transcript, source, cap = [], "lrc", False
        if not transcript and spans is None:
            log("가사 시각 정보가 없어 가사 없이 가져옵니다.")
        else:
            lyrics["lines"] = word_timings(lines, transcript, spans, duration, cap)
            lyrics["source"] = source + ("+lrc" if spans else "")
            est = sum(w["est"] for ln in lyrics["lines"] for w in ln["words"])
            n = sum(len(ln["words"]) for ln in lyrics["lines"])
            log(f"가사: {len(lines)}줄, 단어 {n}개 (추정 {est}개, 출처 {lyrics['source']})")

    write_json(dst / "lyrics.json", lyrics)
    write_json(dst / "project.json", {
        "schema_version": SCHEMA_VERSION, "title": song.title, "slug": dst.name, "audio": target.name,
        "sample_rate": sr, "channels": ch, "duration": round(duration, 4),
        "source": {"song_dir": str(src), "audio": audio.name, "imported_at": now_iso()},
    })
    for name, empty in (("marks.json", {"schema_version": SCHEMA_VERSION, "marks": []}),
                        ("candidates.json", {"schema_version": SCHEMA_VERSION, "candidates": []})):
        if not (dst / name).exists():
            write_json(dst / name, empty)
    (dst / "candidates").mkdir(exist_ok=True)
    log(f"프로젝트: {dst}")
    return dst
