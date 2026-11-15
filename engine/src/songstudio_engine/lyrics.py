"""Lyric text and timing helpers: place known lyric lines on the audio timeline.

The lyric lines are aligned to word timestamps (Suno's lyric alignment, or a Whisper transcript) with a
monotonic edit-distance alignment on Hangul jamo, so repeated choruses keep their order and particle or
받침 errors still anchor.
"""

from __future__ import annotations

import json
import re
import unicodedata
from dataclasses import dataclass

from .songfile import Song

MIN_SCORE = 0.35  # share of a line's jamo that must match exactly for the line to count as anchored
WORD_SLACK, WORD_PER_SYLLABLE = 0.35, 0.55  # longest plausible sung word: 0.35 s + 0.55 s per syllable

_TAG_LINE = re.compile(r"^\s*\[[^\]]*\]\s*$")
_PAREN = re.compile(r"\([^)]*\)|（[^）]*）")
_LRC_TIME = re.compile(r"\[(\d{1,3}):(\d{1,2}(?:[.:]\d{1,3})?)\]")
_LRC_META = re.compile(r"^\s*\[[a-zA-Z]+:.*\]\s*$")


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
