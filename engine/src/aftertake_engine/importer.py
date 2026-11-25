"""Turn a song folder (song.md + audio) into a AfterTake project (a copy; the song folder is only read)."""
from __future__ import annotations

import json
import re
import shutil
import unicodedata
from pathlib import Path

from . import lyrics as L
from .messages import t as tr
from .project import SCHEMA_VERSION, ProjectError, decode, now_iso, probe, projects_root, read_json, write_json
from .songfile import parse_song

AUDIO_NAMES = ("audio.wav", "audio.flac", "audio.mp3", "audio.m4a")

# Suno section tags -> the names the app shows. Style tags like [Soft, Intimate] are not sections.
_SECTIONS = [("final chorus", "마지막 후렴"), ("pre-chorus", "프리코러스"), ("prechorus", "프리코러스"),
             ("post-chorus", "후렴 뒤"), ("chorus", "후렴"), ("hook", "후렴"), ("refrain", "후렴"),
             ("verse", "절"), ("bridge", "브릿지"), ("intro", "전주"), ("outro", "후주"), ("interlude", "간주"),
             ("solo", "간주"), ("break", "간주")]


def _section_name(tag: str) -> str | None:
    t = tag.strip().strip("[]").strip().casefold()
    for key, name in _SECTIONS:
        if t.startswith(key) or (key == "solo" and t.endswith("solo")):
            if name == "절":
                num = re.search(r"\d+", t)
                return f"{num.group()}절" if num else "절"
            return name
    return None


def line_sections(lyrics_text: str) -> list[str | None]:
    """The section of each display line (same order as lyrics.lyric_lines): the last section tag above it."""
    out, current = [], None
    for ln in lyrics_text.splitlines():
        if not ln.strip():
            continue
        if L._TAG_LINE.match(ln):
            current = _section_name(ln) or current
            continue
        out.append(current)
    return out


def line_stanzas(lyrics_text: str) -> list[int]:
    """The stanza of each display line (same order as lyrics.lyric_lines): a new one after a blank line or a
    tag line. The export's lyric files keep the song's own stanzas this way (a section can hold two)."""
    out: list[int] = []
    k, fresh = 0, False
    for ln in lyrics_text.splitlines():
        if not ln.strip() or L._TAG_LINE.match(ln):
            fresh = True
            continue
        if fresh and out:
            k += 1
        fresh = False
        out.append(k)
    return out


def stanzas_for(project, lines: list[str]) -> list[int] | None:
    """Stanzas from the project's song.md when its lyric lines are the project's lines, else None."""
    try:
        song = parse_song((Path(project.meta["source"]["song_dir"]) / "song.md").read_text(encoding="utf-8"))
    except (OSError, KeyError, ValueError):
        return None
    st = line_stanzas(song.lyrics)
    return st if L.lyric_lines(song) == lines and len(st) == len(lines) else None


def _sections_for(project, lines: list[str]) -> list[str | None] | None:
    """Sections from the project's song.md when its lyric lines are the project's lines, else None."""
    try:
        song = parse_song((Path(project.meta["source"]["song_dir"]) / "song.md").read_text(encoding="utf-8"))
    except (OSError, KeyError, ValueError):
        return None
    secs = line_sections(song.lyrics)
    return secs if L.lyric_lines(song) == lines and len(secs) == len(lines) else None


def _transcript_units(words: list[dict], cap_onsets: bool) -> tuple[list[str], list[float], list[float]]:
    """Jamo units with per-unit times, as in lyrics.align_lines."""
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
        raise ProjectError(tr("곡 폴더가 아니에요(song.md 없음): {path}", path=src))
    audio = next((src / n for n in AUDIO_NAMES if (src / n).exists()), None)
    if audio is None:
        raise ProjectError(tr("오디오가 아직 없어요: {path}", path=src))
    song = parse_song((src / "song.md").read_text(encoding="utf-8"))

    dst = projects_root() / (slug or _slug(src))
    if (read_json(dst / "project.json") or {}).get("kind") == "beat":
        raise ProjectError(tr("이 이름은 비트 프로젝트가 쓰고 있어요: {path} (다른 이름으로 가져오세요)", path=dst))
    if (dst / "project.json").exists() and not force:
        raise ProjectError(tr("이미 있는 프로젝트예요: {path} (다시 가져오려면 --force. 마커와 수정본은 남겨요)", path=dst))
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
            spans = None   # Suno knows where its own words are; lyrics.lrc lines came from Whisper and run early

        elif (src / "build" / "transcript.json").exists():
            transcript = json.loads((src / "build" / "transcript.json").read_text(encoding="utf-8"))["words"]
            source, cap = "whisper", True
        else:
            transcript, source, cap = [], "lrc", False
        if not transcript and spans is None:
            log("가사 시각 정보가 없어 가사 없이 가져옵니다.")
        else:
            lyrics["lines"] = word_timings(lines, transcript, spans, duration, cap)
            secs = line_sections(song.lyrics)
            if len(secs) == len(lyrics["lines"]):
                for ln, sec in zip(lyrics["lines"], secs):
                    if sec:
                        ln["section"] = sec
            st = line_stanzas(song.lyrics)
            if len(st) == len(lyrics["lines"]):
                for ln, k in zip(lyrics["lines"], st):
                    ln["stanza"] = k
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


def retime_lyrics(project, suno_words: str, log=print) -> dict:
    """Replace a project's word timings with Suno's own lyric alignment, keeping the lyric text.

    `suno_words` is a path to the saved `audio-lyrics-alignment` result (or `start end word` lines), or that
    text itself. Whisper word times on a full mix run early by up to a second; Suno's are where the words are
    sung. Refuses an alignment that matches less than 60% of the words: that is most likely another take.
    """
    lines = [ln["text"] for ln in project.lyrics.get("lines", [])]
    if not lines:
        raise ProjectError("이 프로젝트에는 가사가 없습니다.")
    src = str(suno_words).strip()
    text = src if src[:1] in "{[" or "\n" in src else Path(src).expanduser().read_text(encoding="utf-8")
    try:
        transcript = L.suno_words(text)
    except L.LyricsError as e:
        raise ProjectError(str(e)) from None
    new = word_timings(lines, transcript, None, float(project.meta["duration"]), False)
    secs = _sections_for(project, lines) or [ln.get("section") for ln in project.lyrics["lines"]]
    for ln, sec in zip(new, secs):
        if sec:
            ln["section"] = sec
    for ln, k in zip(new, stanzas_for(project, lines) or [ln.get("stanza") for ln in project.lyrics["lines"]]):
        if k is not None:
            ln["stanza"] = k
    n = sum(len(ln["words"]) for ln in new)
    est = sum(w["est"] for ln in new for w in ln["words"])
    if n and (n - est) / n < 0.6:
        raise ProjectError(f"가사와 맞는 단어가 {n - est}/{n}개뿐입니다. 다른 테이크의 정렬 같습니다(곡 ID를 확인하세요).")
    old = read_json(project.root / "lyrics.json", {"lines": []})
    shifts = [w2["s"] - w1["s"] for l1, l2 in zip(old.get("lines", []), new) if len(l1.get("words", [])) == len(l2["words"])
              for w1, w2 in zip(l1["words"], l2["words"])]
    (project.root / "suno-alignment.json").write_text(text, encoding="utf-8")
    write_json(project.root / "lyrics.json", {"schema_version": SCHEMA_VERSION, "source": "suno", "lines": new})
    out = {"words": n, "estimated": est,
           "median_shift": round(sorted(shifts)[len(shifts) // 2], 3) if shifts else None}
    log(f"가사 시각을 Suno 정렬로 바꿨습니다: 단어 {n}개(추정 {est}개)"
        + (f", 예전보다 가운데값 {out['median_shift']:+.2f}초" if shifts else ""))
    if project.lyrics_offset:
        log(f"앱의 가사 오프셋이 {project.lyrics_offset:+.2f}초로 남아 있습니다. 필요 없으면 앱에서 0으로 돌리세요.")
    return out
