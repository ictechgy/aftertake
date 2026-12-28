"""Lyric text and timing helpers: place known lyric lines on the audio timeline.

The lyric lines are aligned to word timestamps (Suno's lyric alignment, or a Whisper transcript) with a
monotonic edit-distance alignment on Hangul jamo, so repeated choruses keep their order and particle or
받침 errors still anchor.
"""

from __future__ import annotations

import json
import math
import re
import unicodedata
from dataclasses import dataclass
from pathlib import Path

from . import _os
from .messages import t as tr
from .songfile import Song, parse_song

MIN_SCORE = 0.35  # share of a line's jamo that must match exactly for the line to count as anchored
WORD_SLACK, WORD_PER_SYLLABLE = 0.35, 0.55  # longest plausible sung word: 0.35 s + 0.55 s per syllable
MAX_LYRIC_LINES = 5000
MAX_LYRICS_BYTES = 10 * 1024 * 1024

_TAG_LINE = re.compile(r"^\s*\[[^\]]*\]\s*$")
_PAREN = re.compile(r"\([^)]*\)|（[^）]*）")
_LRC_TIME = re.compile(r"\[(\d{1,3}):(\d{1,2}(?:[.:]\d{1,3})?)\]")
_LRC_META = re.compile(r"^\s*\[[a-zA-Z]+:.*\]\s*$")
_SRT_TIME = re.compile(
    r"^\s*(\d{1,3}):(\d{2}):(\d{2})[,.](\d{1,3})\s*-->\s*(\d{1,3}):(\d{2}):(\d{2})[,.](\d{1,3})(?:\s+.*)?$"
)
_SRT_TAG = re.compile(r"</?(?:i|b|u|font|c)\b[^>]*>", re.IGNORECASE)


class LyricsError(RuntimeError):
    pass


# -- text --------------------------------------------------------------------
def lyric_lines(song: Song) -> list[str]:
    """Display lines: the song's lyrics without [Section] tags and blank lines."""
    if song.instrumental:
        return []
    out = []
    for ln in song.lyrics.splitlines():
        if not ln.strip() or _TAG_LINE.match(ln):
            continue
        out.append(unicodedata.normalize("NFC", " ".join(ln.split())))
    return out


def match_units(text: str) -> list[str]:
    """Matching key: no (ad-libs), no spaces/punctuation, casefolded, Hangul split into jamo."""
    text = _PAREN.sub(" ", unicodedata.normalize("NFC", text)).casefold()
    kept = "".join(ch for ch in text if ch.isalnum())
    return list(unicodedata.normalize("NFD", kept))


# -- alignment ---------------------------------------------------------------
def _align(a: list[str], b: list[str]) -> list[int | None]:
    """Order-preserving alignment of `a` (lyrics) inside `b` (transcript).

    Edit distance with free leading/trailing transcript (intro hallucinations, extra outro).
    Returns, for every element of `a`, the index in `b` it matched exactly, or None.
    """
    import numpy as np

    n, m = len(a), len(b)
    if not n or not m:
        return [None] * n
    vocab: dict[str, int] = {}
    A = np.array([vocab.setdefault(x, len(vocab)) for x in a], dtype=np.int32)
    B = np.array([vocab.setdefault(x, len(vocab)) for x in b], dtype=np.int32)
    D = np.empty((n + 1, m + 1), dtype=np.int32)
    D[0, :] = 0
    idx = np.arange(m + 1, dtype=np.int32)
    tmp = np.empty(m + 1, dtype=np.int32)
    for i in range(1, n + 1):
        prev = D[i - 1]
        cost = (B != A[i - 1]).astype(np.int32)
        tmp[0] = prev[0] + 1
        np.minimum(prev[:-1] + cost, prev[1:] + 1, out=tmp[1:])
        # Horizontal moves (transcript insertions): D[i][j] = min over k<=j of tmp[k] + (j - k).
        D[i] = np.minimum.accumulate(tmp - idx) + idx

    out: list[int | None] = [None] * n
    i, j = n, int(np.argmin(D[n]))
    while i > 0 and j > 0:
        same = A[i - 1] == B[j - 1]
        if D[i, j] == D[i - 1, j - 1] + (0 if same else 1):
            if same:
                out[i - 1] = j - 1
            i, j = i - 1, j - 1
        elif D[i, j] == D[i - 1, j] + 1:
            i -= 1
        else:
            j -= 1
    return out


@dataclass
class Timed:
    text: str
    start: float
    end: float
    anchored: bool  # False: position was interpolated, worth checking by ear


def _syllables(text: str) -> int:
    return max(1, sum(1 for ch in text if ch.isalnum()))


_TAG_SPAN = re.compile(r"\[[^\]]*\]")


def suno_words(text: str) -> list[dict]:
    """Word timings from Suno's lyric alignment, as {"w","s","e"} dicts for `align_lines`.

    Accepts the `audio-lyrics-alignment` result (an object with `words`, or the list itself) or
    tab/space-separated `start end word` lines. Section tags inside words are dropped, and so are
    words Suno could not place (`success: false`): their lines are then estimated and flagged.
    """
    text = text.strip()
    try:
        data = json.loads(text)
    except ValueError:
        data = None
    out: list[dict] = []
    if data is not None:
        items = data.get("words", []) if isinstance(data, dict) else data
        if not isinstance(items, list):
            raise LyricsError("Suno 정렬 결과에 words 목록이 없습니다.")
        for it in items:
            if not isinstance(it, dict) or it.get("success") is False:
                continue
            w = _TAG_SPAN.sub(" ", str(it.get("word", ""))).strip()
            if w and it.get("start_s") is not None and it.get("end_s") is not None:
                out.append({"w": w, "s": float(it["start_s"]), "e": float(it["end_s"])})
    else:
        for n, raw in enumerate(text.splitlines(), 1):
            if not raw.strip() or raw.lstrip().startswith("#"):
                continue
            parts = raw.split(None, 2)
            try:
                s, e = float(parts[0]), float(parts[1])
            except (IndexError, ValueError):
                raise LyricsError(f"{n}번째 줄 형식 오류 ('시작 끝 단어'): {raw.strip()}") from None
            w = _TAG_SPAN.sub(" ", parts[2] if len(parts) > 2 else "").strip()
            if w:
                out.append({"w": w, "s": s, "e": e})
    if not out:
        raise LyricsError("Suno 정렬 결과에 단어 타이밍이 없습니다.")
    return out


def align_lines(lines: list[str], words: list[dict], duration: float, cap_onsets: bool = True) -> list[Timed]:
    """Give every lyric line a start/end from word timestamps ({"w","s","e"} dicts).

    `cap_onsets` corrects Whisper's habit of stretching a word back over the intro; Suno's own
    alignment does not need it.
    """
    # Transcript units with per-unit times (a word's span split evenly over its jamo).
    units, t0s, t1s = [], [], []
    for w in words:
        u = match_units(w["w"])
        if not u:
            continue
        s, e = float(w["s"]), float(w["e"])
        # Whisper stretches the first word after music back over the instrumental (e.g. 0.0-1.7 s for
        # one syllable). Sung notes are held at the end, so cap the onset side of long words.
        if cap_onsets:
            s = max(s, e - (WORD_SLACK + WORD_PER_SYLLABLE * _syllables(w["w"])))
        step = max(e - s, 0.0) / len(u)
        for q, ch in enumerate(u):
            units.append(ch)
            t0s.append(s + step * q)
            t1s.append(s + step * (q + 1))

    keys = [match_units(ln) for ln in lines]
    flat, owner = [], []
    for li, k in enumerate(keys):
        flat.extend(k)
        owner.extend([li] * len(k))
    matched = _align(flat, units)

    hits: list[list[int]] = [[] for _ in lines]
    for pos, j in enumerate(matched):
        if j is not None:
            hits[owner[pos]].append(j)

    spans: list[tuple[float, float] | None] = []
    for li, h in enumerate(hits):
        if keys[li] and len(h) / len(keys[li]) >= MIN_SCORE:
            spans.append((t0s[h[0]], t1s[h[-1]]))
        else:
            spans.append(None)

    est = [0.32 * _syllables(ln) + 0.4 for ln in lines]  # rough sung length of a line
    result: list[Timed] = []
    i = 0
    while i < len(lines):
        if spans[i] is not None:
            s, e = spans[i]
            result.append(Timed(lines[i], s, max(e, s + 0.4), True))
            i += 1
            continue
        k = i
        while k < len(lines) and spans[k] is None:
            k += 1
        need = sum(est[i:k])
        lo = result[-1].end if result else None
        hi = spans[k][0] if k < len(lines) else None
        if lo is None and hi is None:
            lo, hi = 0.0, duration
        elif lo is None:
            lo = max(0.0, hi - need)
        elif hi is None:
            hi = min(duration, lo + need)
        scale = (hi - lo) / need if need > 0 else 0
        t = lo
        for q in range(i, k):
            d = est[q] * scale
            result.append(Timed(lines[q], t, t + d, False))
            t += d
        i = k

    # Monotonic starts, ends never past the next start.
    for q in range(1, len(result)):
        if result[q].start < result[q - 1].start + 0.2:
            result[q].start = result[q - 1].start + 0.2
    for q, r in enumerate(result):
        nxt = result[q + 1].start if q + 1 < len(result) else duration
        r.end = min(max(r.end, r.start + 0.4), nxt)
    return result


# -- LRC -----------------------------------------------------------------------
@dataclass
class Cue:
    start: float
    text: str  # "" clears the screen


def parse_lrc(text: str) -> list[Cue]:
    cues = []
    for raw in text.splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or (_LRC_META.match(line) and not _LRC_TIME.match(line)):
            continue
        stamps, pos = [], 0
        while m := _LRC_TIME.match(line, pos):
            mm, ss = m.groups()
            stamps.append(int(mm) * 60 + float(ss.replace(":", ".")))
            pos = m.end()
        if not stamps:
            continue
        lyric = " ".join(line[pos:].split())
        cues.extend(Cue(t, lyric) for t in stamps)
    cues.sort(key=lambda c: c.start)
    return cues


# -- SRT / validated lyrics.json / separate file import ----------------------
def _clean_text(text: str) -> str:
    return unicodedata.normalize("NFC", " ".join(text.split()))


def _strict_json_loads(text: str):
    def _no_const(val: str):
        raise ValueError(f"non-finite JSON constant: {val}")

    return json.loads(text, parse_constant=_no_const)


def _finite_nonneg(value: object) -> float | None:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    f = float(value)
    if not math.isfinite(f) or f < 0.0:
        return None
    return f


def _synthesize_words(text: str, start: float, end: float, *, est: bool = True) -> list[dict]:
    tokens = [t for t in _clean_text(text).split(" ") if t]
    if not tokens:
        return []
    lo = max(0.0, float(start))
    hi = max(lo, float(end))
    weights = [max(1, sum(ch.isalnum() for ch in tok)) for tok in tokens]
    total = sum(weights)
    step = (hi - lo) / total if total > 0 else 0.0
    out: list[dict] = []
    t = lo
    for tok, wt in zip(tokens, weights):
        s = round(t, 3)
        e = round(max(s, t + wt * step), 3)
        out.append({"w": tok, "s": s, "e": e, "est": est})
        t += wt * step
    return out


def _srt_seconds(h: str, m: str, s: str, ms: str) -> float:
    mm, ss = int(m), int(s)
    if not (0 <= mm < 60 and 0 <= ss < 60):
        raise LyricsError(tr("SRT 타임스탬프가 올바르지 않아요."))
    frac = int(ms.ljust(3, "0")) / 1000.0
    return int(h) * 3600 + mm * 60 + ss + frac


def _parse_srt_entries(text: str) -> list[tuple[str, float, float, str | None]]:
    from .importer import _section_name

    normalized = text.lstrip("\ufeff").replace("\r\n", "\n").replace("\r", "\n")
    blocks = re.split(r"\n{2,}", normalized)
    raw_entries: list[tuple[float, int, float, list[str]]] = []
    idx = 0
    for block in blocks:
        rows = [ln.strip() for ln in block.split("\n") if ln.strip()]
        if not rows:
            continue
        time_pos = 0
        if rows[0].isdigit() and len(rows) > 1:
            time_pos = 1
        m = _SRT_TIME.match(rows[time_pos])
        if not m:
            continue
        start = _srt_seconds(*m.groups()[:4])
        end = _srt_seconds(*m.groups()[4:])
        if not (math.isfinite(start) and math.isfinite(end) and 0.0 <= start <= end):
            raise LyricsError(tr("SRT 타임스탬프가 올바르지 않아요."))
        body_rows = [cleaned for body in rows[time_pos + 1:] if (cleaned := _clean_text(_SRT_TAG.sub("", body)))]
        if not body_rows:
            continue
        raw_entries.append((start, idx, end, body_rows))
        idx += 1

    # Track [Section] tags per line after sorting cues chronologically, then stably sort split lines.
    raw_entries.sort(key=lambda item: (item[0], item[1]))
    current_section: str | None = None
    emitted: list[tuple[float, int, str, float, str | None]] = []
    order = 0
    for start, _, end, body_rows in raw_entries:
        tagged_lines: list[tuple[str, str | None]] = []
        for cleaned in body_rows:
            if _TAG_LINE.match(cleaned):
                current_section = _section_name(cleaned) or current_section
                continue
            tagged_lines.append((cleaned, current_section))
        if not tagged_lines:
            continue
        if len(tagged_lines) == 1:
            ln_text, ln_sec = tagged_lines[0]
            emitted.append((round(start, 3), order, ln_text, round(end, 3), ln_sec))
            order += 1
            continue
        weights = [max(1, sum(ch.isalnum() for ch in ln)) for ln, _ in tagged_lines]
        step = (end - start) / sum(weights)
        t = start
        for (ln_text, ln_sec), wt in zip(tagged_lines, weights):
            s = round(t, 3)
            e = round(max(s, t + wt * step), 3)
            emitted.append((s, order, ln_text, e, ln_sec))
            order += 1
            t += wt * step
    emitted.sort(key=lambda item: (item[0], item[1]))
    return [(ln_text, s, e, ln_sec) for s, _, ln_text, e, ln_sec in emitted]


def parse_srt(text: str) -> list[tuple[str, float, float]]:
    """Parse SRT subtitle cues into ordered `(text, start_s, end_s)` lyric tuples."""
    return [(t, s, e) for t, s, e, _ in _parse_srt_entries(text)]


def validate_lyrics_json(data: object, *, require_non_empty: bool = True) -> dict:
    """Validate and normalize an AfterTake `lyrics.json` v1 document."""
    from .project import SCHEMA_VERSION, json_int

    if not isinstance(data, dict):
        raise LyricsError(tr("lyrics.json 형식이 올바르지 않아요."))
    if "schema_version" in data and json_int(data["schema_version"], SCHEMA_VERSION, SCHEMA_VERSION) != SCHEMA_VERSION:
        raise LyricsError(tr("지원하지 않는 lyrics.json 버전이에요."))
    raw_lines = data.get("lines")
    if not isinstance(raw_lines, list):
        raise LyricsError(tr("lyrics.json에 lines 목록이 없어요."))
    if len(raw_lines) > MAX_LYRIC_LINES:
        raise LyricsError(tr("가사 줄 수가 너무 많아요(최대 {n}줄).", n=MAX_LYRIC_LINES))
    if require_non_empty and not raw_lines:
        raise LyricsError(tr("불러올 가사 줄이 없어요."))

    raw_source = data.get("source")
    source = raw_source.strip() if isinstance(raw_source, str) and raw_source.strip() else "import"
    clean_lines: list[dict] = []
    prev_line_start = -1.0
    for item in raw_lines:
        if not isinstance(item, dict):
            raise LyricsError(tr("lyrics.json 형식이 올바르지 않아요."))
        raw_text = item.get("text")
        if not isinstance(raw_text, str):
            raise LyricsError(tr("lyrics.json 형식이 올바르지 않아요."))
        text = _clean_text(raw_text)
        if not text:
            raise LyricsError(tr("lyrics.json 형식이 올바르지 않아요."))
        start = _finite_nonneg(item.get("start"))
        end = _finite_nonneg(item.get("end"))
        if start is None or end is None or end < start:
            raise LyricsError(tr("lyrics.json 형식이 올바르지 않아요."))
        if prev_line_start >= 0.0 and start < prev_line_start - 1e-3:
            raise LyricsError(tr("lyrics.json 형식이 올바르지 않아요."))
        prev_line_start = start
        if "words" not in item or item["words"] is None:
            words = _synthesize_words(text, start, end, est=True)
        elif isinstance(item["words"], list):
            words = []
            prev_ws = -1.0
            for w in item["words"]:
                if not isinstance(w, dict) or not isinstance(w.get("w"), str):
                    raise LyricsError(tr("lyrics.json 형식이 올바르지 않아요."))
                w_text = _clean_text(w["w"])
                ws = _finite_nonneg(w.get("s"))
                we = _finite_nonneg(w.get("e"))
                if not w_text or ws is None or we is None or we < ws:
                    raise LyricsError(tr("lyrics.json 형식이 올바르지 않아요."))
                if ws < start - 0.6 or we > end + 0.6 or (prev_ws >= 0.0 and ws < prev_ws - 1e-3):
                    raise LyricsError(tr("lyrics.json 형식이 올바르지 않아요."))
                if "est" in w and not isinstance(w["est"], bool):
                    raise LyricsError(tr("lyrics.json 형식이 올바르지 않아요."))
                prev_ws = ws
                words.append({"w": w_text, "s": round(ws, 3), "e": round(we, 3), "est": w.get("est", False)})
        else:
            raise LyricsError(tr("lyrics.json 형식이 올바르지 않아요."))
        entry: dict = {
            "text": text,
            "start": round(start, 3),
            "end": round(end, 3),
            "words": words,
        }
        sec = item.get("section")
        if sec is not None:
            if not isinstance(sec, str):
                raise LyricsError(tr("lyrics.json 형식이 올바르지 않아요."))
            sec_clean = sec.strip()
            if sec_clean:
                entry["section"] = sec_clean
        stanza = item.get("stanza")
        if stanza is not None:
            st_int = json_int(stanza, 0)
            if st_int is None:
                raise LyricsError(tr("lyrics.json 형식이 올바르지 않아요."))
            entry["stanza"] = st_int
        clean_lines.append(entry)
    return {"schema_version": SCHEMA_VERSION, "source": source, "lines": clean_lines}


def _suno_words_to_lines_detail(text: str, duration: float) -> tuple[dict, str]:
    """Convert Suno alignment input into `(lyrics_doc, canonical_suno_json)`."""
    from .project import SCHEMA_VERSION

    raw = text.strip()
    try:
        data = _strict_json_loads(raw)
    except ValueError:
        data = None

    tokens: list[tuple[str, float, float, bool]] = []  # (word, s, e, starts_new_line)
    saw_internal_newline = False
    pending_break = False
    if data is not None:
        items = data.get("words", []) if isinstance(data, dict) else data
        if not isinstance(items, list):
            raise LyricsError(tr("Suno 정렬 결과에 words 목록이 없습니다."))
        for it in items:
            if not isinstance(it, dict):
                continue
            raw_w = it.get("word")
            if not isinstance(raw_w, str):
                continue
            has_nl = "\n" in raw_w or "\r" in raw_w
            if it.get("success") is False:
                if has_nl:
                    pending_break = True
                continue
            lead_break = pending_break or raw_w.lstrip(" \t").startswith(("\n", "\r"))
            trail_break = raw_w.rstrip(" \t").endswith(("\n", "\r"))
            ws = _finite_nonneg(it.get("start_s"))
            we = _finite_nonneg(it.get("end_s"))
            if ws is None or we is None or we < ws:
                pending_break = pending_break or has_nl
                continue
            parts = [_clean_text(_TAG_SPAN.sub(" ", seg)) for seg in re.split(r"[\r\n]+", raw_w)]
            parts = [p for p in parts if p]
            if not parts:
                pending_break = pending_break or has_nl
                continue
            if len(parts) == 1:
                if tokens and lead_break:
                    saw_internal_newline = True
                tokens.append((parts[0], ws, we, lead_break))
            else:
                weights = [max(1, sum(ch.isalnum() for ch in p)) for p in parts]
                step = (we - ws) / sum(weights)
                t = ws
                for pi, (p, wt) in enumerate(zip(parts, weights)):
                    br = lead_break if pi == 0 else True
                    if tokens and br:
                        saw_internal_newline = True
                    tokens.append((p, t, max(t, t + wt * step), br))
                    t += wt * step
            pending_break = trail_break
    else:
        parsed = suno_words(raw)
        for item in parsed:
            ws = _finite_nonneg(item.get("s"))
            we = _finite_nonneg(item.get("e"))
            w_text = _clean_text(str(item.get("w", "")))
            if w_text and ws is not None and we is not None and we >= ws:
                tokens.append((w_text, ws, we, False))

    if not tokens:
        raise LyricsError(tr("Suno 정렬 결과에 단어 타이밍이 없습니다."))

    grouped: list[list[tuple[str, float, float]]] = []
    for w_text, ws, we, break_before in tokens:
        start_new = not grouped
        if not start_new:
            prev_end = grouped[-1][-1][2]
            if saw_internal_newline:
                start_new = break_before
            else:
                start_new = (ws - prev_end >= 1.2) or (len(grouped[-1]) >= 8)
        if start_new:
            grouped.append([(w_text, ws, we)])
        else:
            grouped[-1].append((w_text, ws, we))

    lines: list[dict] = []
    for grp in grouped:
        words = [{"w": w, "s": round(s, 3), "e": round(e, 3), "est": False} for w, s, e in grp]
        ls = words[0]["s"]
        le = max(ls, words[-1]["e"])
        lines.append({
            "text": _clean_text(" ".join(w["w"] for w in words)),
            "start": ls,
            "end": le,
            "words": words,
        })
    if len(lines) > MAX_LYRIC_LINES:
        raise LyricsError(tr("가사 줄 수가 너무 많아요(최대 {n}줄).", n=MAX_LYRIC_LINES))
    canonical_suno = json.dumps(
        {
            "words": [
                {"word": w["w"], "start_s": w["s"], "end_s": w["e"], "success": True}
                for ln in lines
                for w in ln["words"]
            ]
        },
        ensure_ascii=False,
        indent=2,
    ) + "\n"
    suno_words(canonical_suno)
    return {"schema_version": SCHEMA_VERSION, "source": "suno", "lines": lines}, canonical_suno


def suno_words_to_lines(text: str, duration: float) -> dict:
    """Convert Suno lyric alignment JSON or `start end word` lines into a `lyrics.json` v1 document."""
    return _suno_words_to_lines_detail(text, duration)[0]


def _parse_lyrics_file_detail(path: Path, duration: float, *, max_bytes: int = MAX_LYRICS_BYTES) -> tuple[dict, str | None]:
    """Read and parse a standalone lyrics file, also returning raw Suno alignment text when applicable."""
    from .importer import line_sections, line_stanzas
    from .project import SCHEMA_VERSION
    from .songfile import SongFormatError, _lyrics_section

    if _os.is_link(path):
        raise LyricsError(tr("심볼릭 링크는 다룰 수 없어요: {path}", path=path))
    if _os.probe_path(path) != "file":
        raise LyricsError(tr("가사 파일을 찾지 못했어요: {path}", path=path))
    try:
        with path.open("rb") as f:
            raw = f.read(max_bytes + 1)
    except OSError as exc:
        raise LyricsError(tr("가사 파일을 읽지 못했어요: {path}", path=path)) from exc
    if len(raw) > max_bytes:
        raise LyricsError(tr("가사 파일이 너무 커요(최대 10 MB): {path}", path=path))
    try:
        text = raw.decode("utf-8-sig")
    except UnicodeDecodeError as exc:
        raise LyricsError(tr("가사 파일은 UTF-8 텍스트여야 해요: {path}", path=path)) from exc

    dur = float(duration) if isinstance(duration, (int, float)) and not isinstance(duration, bool) and math.isfinite(duration) and duration > 0 else 0.0
    suffix = path.suffix.casefold()

    if suffix == ".json":
        try:
            data = _strict_json_loads(text)
        except ValueError as exc:
            raise LyricsError(tr("가사 JSON을 읽지 못했어요: {path}", path=path)) from exc
        if isinstance(data, dict) and "lines" in data:
            return validate_lyrics_json(data, require_non_empty=True), None
        if (isinstance(data, dict) and "words" in data) or isinstance(data, list):
            return _suno_words_to_lines_detail(text, dur)
        raise LyricsError(tr("지원하지 않는 가사 JSON 형식이에요: {path}", path=path))

    if suffix == ".lrc":
        cues = parse_lrc(text)
        lyric_cues = [(i, c) for i, c in enumerate(cues) if _clean_text(c.text)]
        if not lyric_cues:
            raise LyricsError(tr("불러올 가사 줄이 없어요."))
        lines: list[dict] = []
        for i, cue in lyric_cues:
            cleaned = _clean_text(cue.text)
            s = max(0.0, float(cue.start))
            if i + 1 < len(cues):
                e = max(s, float(cues[i + 1].start))
            else:
                e = max(s + 0.4, dur) if dur > s else (s + 2.0)
            lines.append({
                "text": cleaned,
                "start": round(s, 3),
                "end": round(e, 3),
                "words": _synthesize_words(cleaned, s, e, est=True),
            })
        if len(lines) > MAX_LYRIC_LINES:
            raise LyricsError(tr("가사 줄 수가 너무 많아요(최대 {n}줄).", n=MAX_LYRIC_LINES))
        return {"schema_version": SCHEMA_VERSION, "source": "lrc", "lines": lines}, None

    if suffix == ".srt":
        entries = _parse_srt_entries(text)
        if not entries:
            raise LyricsError(tr("불러올 가사 줄이 없어요."))
        if len(entries) > MAX_LYRIC_LINES:
            raise LyricsError(tr("가사 줄 수가 너무 많아요(최대 {n}줄).", n=MAX_LYRIC_LINES))
        lines = []
        for line_text, s, e, sec in entries:
            item: dict = {
                "text": line_text,
                "start": s,
                "end": e,
                "words": _synthesize_words(line_text, s, e, est=True),
            }
            if sec:
                item["section"] = sec
            lines.append(item)
        return {"schema_version": SCHEMA_VERSION, "source": "srt", "lines": lines}, None

    if suffix in (".txt", ".md"):
        if suffix == ".md":
            from .songfile import _FENCE_RE, _lyrics_section

            norm_md = unicodedata.normalize("NFC", text).lstrip("\ufeff").replace("\r\n", "\n").replace("\r", "\n")
            trimmed_md = norm_md.strip()
            has_front_matter = bool(re.match(r"^---[ \t]*(?:\n|$)", trimmed_md))
            if not has_front_matter and trimmed_md.startswith("```"):
                m_fence = _FENCE_RE.match(trimmed_md)
                if m_fence and re.match(r"^---[ \t]*(?:\n|$)", m_fence.group(1).lstrip()):
                    has_front_matter = True
            if has_front_matter:
                try:
                    song = parse_song(text)
                except SongFormatError as exc:
                    raise LyricsError(tr("Markdown 앞머리(---) 형식이 올바르지 않아요: {path}", path=path)) from exc
            else:
                sec_body = _lyrics_section(norm_md)
                if sec_body:
                    song = Song("", sec_body)
                else:
                    body_lines = [
                        ln for ln in norm_md.splitlines()
                        if not re.match(r"^\s*#{1,6}\s+", ln)
                        and not re.match(r"^\s*(?:---+|\*\*\*+|___+)\s*$", ln)
                    ]
                    song = Song("", "\n".join(body_lines))
        else:
            song = Song("", text)
        raw_lines = lyric_lines(song)
        if not raw_lines:
            raise LyricsError(tr("불러올 가사 줄이 없어요."))
        if len(raw_lines) > MAX_LYRIC_LINES:
            raise LyricsError(tr("가사 줄 수가 너무 많아요(최대 {n}줄).", n=MAX_LYRIC_LINES))
        secs = line_sections(song.lyrics)
        stanzas = line_stanzas(song.lyrics)
        span_dur = max(dur, 1.0)
        weights = [0.32 * _syllables(ln) + 0.4 for ln in raw_lines]
        scale = span_dur / sum(weights)
        t = 0.0
        lines = []
        for idx, (ln, wt) in enumerate(zip(raw_lines, weights)):
            d = wt * scale
            s, e = round(t, 3), round(max(t, t + d), 3)
            item = {
                "text": ln,
                "start": s,
                "end": e,
                "words": _synthesize_words(ln, s, e, est=True),
            }
            if idx < len(secs) and secs[idx]:
                item["section"] = secs[idx]
            if idx < len(stanzas):
                item["stanza"] = stanzas[idx]
            lines.append(item)
            t += d
        return {"schema_version": SCHEMA_VERSION, "source": "text", "lines": lines}, None

    raise LyricsError(tr("지원하지 않는 가사 파일 형식이에요: {path}", path=path))


def parse_lyrics_file(path: Path, duration: float, *, max_bytes: int = MAX_LYRICS_BYTES) -> dict:
    """Read and parse a standalone lyrics file (`.json`, `.lrc`, `.srt`, `.txt`, `.md`) safely."""
    return _parse_lyrics_file_detail(path, duration, max_bytes=max_bytes)[0]
