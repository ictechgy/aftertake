"""곡 전체 점검: measure problems common in AI songs over the whole song and list them as *findings*.

A finding is a suggestion, never a mark: the user listens and accepts (the app makes a normal mark, with the
band and cards the finding proposes) or dismisses it. Nothing is processed here.

Every threshold compares the song with itself (its other sibilants, its other choruses), not with an ideal,
so a bright or loud mix is not a finding by itself. Checks (2026-11-13, after asking DeepSeek, Qwen, Grok,
Antigravity and GLM, and measuring 「네가 불행했음 좋겠어」):

    sibilance  ㅅ·ㅆ·ㅈ·ㅉ·ㅊ syllables whose 5-10 kHz stands >10 dB above the voice's 1-3 kHz body, more than
               this song's sibilants usually do, *and* whose 5-10 kHz is itself 3 dB louder than this song's usual
               sibilant (a quiet outro word has a quiet body, so the ratio alone would flag it: Grok).
               Syllable times from the Suno alignment; without it only each word's first syllable (its onset is
               known; an even split would invent the rest), and never estimated words.
    level      a section louder or quieter than the other sections of its kind (1절 vs 2절, 후렴 vs 후렴) by >3 dB.
               "마지막 후렴" is its own kind: a bigger last chorus is style.
    stereo     below 120 Hz, left and right cancel (correlation < -0.35) for 0.75 s or more while the lows are
               within 12 dB of this song's loud lows (90th percentile): a quiet reverb tail is not a phase problem.
    resonance  a narrow tone 1-6 kHz that stands >8 dB above its ±30 Hz neighbours in ≥90% of frames of a 10 s
               block, in blocks ≥20 s apart (a ring that runs through the song; notes move and drums stop).
               Measured 「네가 불행했음 좋겠어」: none. A 3.1 kHz ring 30 dB under the mix: found in 19 of 24 blocks.
    clipping   4 or more samples in a row at full scale (≥0.999). A limiter's ceiling sits below that. More
               than 20 places becomes one note instead of a list.
    top        (song note) the highs stop at a wall below 16 kHz, like a low-bitrate file. Report only.
    ending     the song stops while still sounding.
    pitch      (needs melody.json with the vocal's pitch line) a sung note that holds steady (the middle 30-90% of
               the note within 45 cents, quartile to quartile) 35-90 cents away from its note, after taking off
               the song's own tuning (the median of all notes). Slides and vibrato do not hold steady; more than
               90 cents is the note being read wrong, not sung wrong. 2026-11-14, 「네가 불행했음 좋겠어」: half the
               410 measured notes within 6 cents; 31 between 30 and 90 cents, of which 5 held steady.
               With the vocal as a sample-locked stem (a local split) a finding also proposes the 음정/박자 card
               (75% of the way back, the note's start kept: keep ["timing"]); on Suno's stems or none, only the
               suggestion (the card would be refused there).
               Without a vocal pitch line, the sung line is estimated from the mix with RMVPE (ONNX, [ml-onnx])
               when it can run here (onnxruntime installed and the model cached): those findings say so in
               `detail`, carry `from_mix: true` and never the card; the guess is not written to melody.json.

Every finding also carries `msg` {key, args}: the app shows it in the user's language (the Korean `title` and
`detail` are for the AI and older apps). Keys: sibilance, level.louder/quieter, stereo, clipping, clipping.song,
resonance, top, ending.word, ending.abrupt, pitch.high/low. Args are raw values (lyrics and section names as
written, numbers unformatted).

Left out on purpose: 2-4 kHz peaks judged per window (in this song the strongest were a guitar in the solo
and the outro), clicks without a marked example (every snare stands out), shimmer (on this song the repair's own
condition holds in 99.8% of frames: a list or a whole-song pass would be a constant small high cut that the
melody check cannot see; Grok, Antigravity, Qwen).
"""
from __future__ import annotations

import re

import numpy as np

from .messages import t as tr
from .project import Project, ProjectError, decode, now_iso, read_json, write_json

ALGORITHM = "checkup-v1"
SIBILANT = {9, 10, 12, 13, 14}           # Hangul initials ㅅ ㅆ ㅈ ㅉ ㅊ
PALATAL_INITIALS = {12, 13, 14}          # ㅈ ㅉ ㅊ (palatal affricates with 3.4-5.2 kHz centroid)
PALATAL_VOWELS = {2, 6, 12, 17, 20}      # ㅑ ㅕ ㅛ ㅠ ㅣ (palatalized ㅅ/ㅆ before high-front glides)
MAX_PLACES = {"sibilance": 3, "resonance": 2, "level": 3, "stereo": 3, "clipping": 5, "ending": 1, "pitch": 5}
CHECKS = {"sibilance": "ㅅ·ㅈ·ㅊ 소리", "resonance": "계속 울리는 소리", "level": "구간 크기", "stereo": "낮은 소리 좌우",
          "clipping": "소리 잘림", "top": "고음", "ending": "곡 끝", "pitch": "음정"}
PITCH_MIN, PITCH_MAX, PITCH_STEADY = 35, 90, 45   # cents
PITCH_NOTE = 0.2                                  # seconds: shorter notes are passing ones


def _initial(ch: str) -> int | None:
    c = ord(ch) - 0xAC00
    return c // 588 if 0 <= c < 11172 else None


def _medial(ch: str) -> int | None:
    c = ord(ch) - 0xAC00
    return (c % 588) // 28 if 0 <= c < 11172 else None


def _syllables(project: Project, lines: list[dict]) -> list[tuple[float, str, str]]:
    """(onset seconds, syllable, word) for every Hangul syllable: from the Suno alignment's own syllable
    tokens when the project has them, else spread evenly over each word."""
    out: list[tuple[float, str, str]] = []
    path = project.root / "suno-alignment.json"
    if path.exists():
        try:
            from . import lyrics as L

            for t in L.suno_words(path.read_text(encoding="utf-8")):
                syl = [c for c in t["w"] if _initial(c) is not None]
                step = (float(t["e"]) - float(t["s"])) / max(1, len(syl))
                out += [(float(t["s"]) + k * step, c, t["w"]) for k, c in enumerate(syl)]
        except Exception:   # an unreadable alignment: fall back to the words
            out = []
    if not out:
        for ln in lines:
            for w in ln.get("words", []):
                syl = [c for c in w["w"] if _initial(c) is not None]
                if syl and not w.get("est"):
                    out.append((float(w["s"]), syl[0], w["w"]))
    off = project.lyrics_offset
    return [(t + off, c, w) for t, c, w in out]


def _word_of(lines: list[dict], t: float, off: float) -> str | None:
    for ln in lines:
        for w in ln.get("words", []):
            if float(w["s"]) + off - 0.05 <= t <= float(w["e"]) + off + 0.05:
                return w["w"]
    return None


def _spectrogram(m: np.ndarray, sr: int, n: int = 2048, hop: int = 512):
    win = np.hanning(n)
    frames = np.lib.stride_tricks.sliding_window_view(m, n)[::hop] * win
    return np.abs(np.fft.rfft(frames, axis=1)) ** 2, np.fft.rfftfreq(n, 1 / sr), hop / sr


def check_sibilance(project, lines, P, f, ht) -> list[dict]:
    body_b = (f >= 1000) & (f < 3000)
    raw_dur = (getattr(project, "meta", None) or {}).get("duration") if project else None
    dur = float(raw_dur) if raw_dur else float(len(P) * ht)
    rows = []
    syl = sorted(_syllables(project, lines))
    for k, (t, ch, word) in enumerate(syl):
        init = _initial(ch)
        if init not in SIBILANT:
            continue
        palatal = init in PALATAL_INITIALS or _medial(ch) in PALATAL_VOWELS
        flo, fhi = (3400, 11000) if palatal else (5000, 10000)
        hi_b = (f >= flo) & (f < fhi)
        a, b = max(0, int((t - 0.03) / ht)), int((t + 0.12) / ht)
        if b >= len(P) or b <= a:
            continue
        hi = 10 * np.log10(P[a:b][:, hi_b].sum(axis=1).max() + 1e-12)
        # the vowel of this syllable only: up to 250 ms, but not into the next syllable (at least 60 ms)
        nxt = syl[k + 1][0] if k + 1 < len(syl) else t + 0.25
        body_end = int((t + max(0.06, min(0.25, nxt - t))) / ht)
        body = 10 * np.log10(P[a:max(a + 1, body_end)][:, body_b].sum(axis=1).max() + 1e-12)
        rows.append((hi - body, t, ch, _word_of(lines, t, project.lyrics_offset) or word, hi, flo, fhi))
    if len(rows) < 5:
        return []
    med = float(np.median([r[0] for r in rows]))
    med_hi = float(np.median([r[4] for r in rows]))
    out = []
    for v, t, ch, word, hi, flo, fhi in sorted(rows, reverse=True):
        over = v - med
        if over <= 10:
            break
        if hi < med_hi + 3:
            continue
        cs = round(max(0.0, t - 0.03), 3)
        ce = round(min(dur, t + 0.15), 3)
        if ce <= cs:
            continue
        out.append({"check": "sibilance", "start": cs, "end": ce,
                    "fmin": flo, "fmax": fhi, "score": round(over, 1), "kind": "noise",
                    "title": f"「{word}」의 '{ch}' 소리가 날카로운 것 같아요",
                    "detail": f"이 곡의 다른 ㅅ·ㅈ·ㅊ보다 {over:.0f}dB 세요",
                    "msg": {"key": "sibilance", "args": {"word": word, "syllable": ch, "db": round(over)}},
                    "chain": [{"kind": "deess", "on": True, "amount": 0.4}]})
    return out


def _sections(lines: list[dict], off: float) -> list[tuple[str, float, float]]:
    """Runs of lines with the same section name: (name, first sung start, last sung end)."""
    out: list[list] = []
    for ln in lines:
        name, ws = ln.get("section"), ln.get("words", [])
        if not name or not ws:
            continue
        s, e = float(ws[0]["s"]) + off, float(ws[-1]["e"]) + off
        if out and out[-1][0] == name:
            out[-1][2] = e
        else:
            out.append([name, s, e])
    return [tuple(x) for x in out]


def check_level(lines, m, sr, off) -> list[dict]:
    dur = len(m) / sr
    secs = _sections(lines, off)
    kinds: dict[str, list[tuple[str, float, float, float]]] = {}
    for name, s, e in secs:
        seg = m[int(max(0.0, s) * sr):int(max(0.0, e) * sr)]   # a negative lyrics offset must not wrap around
        if len(seg) < sr:
            continue
        db = 10 * np.log10((seg.astype(np.float64) ** 2).mean() + 1e-15)
        kinds.setdefault(re.sub(r"\d+", "", name).strip(), []).append((name, s, e, db))
    out = []
    for kind, items in kinds.items():
        if len(items) < 2:
            continue
        for i, (name, s, e, db) in enumerate(items):
            ref = float(np.median([it[3] for j, it in enumerate(items) if j != i]))
            d = db - ref
            if abs(d) > 4:
                cs, ce = max(0.0, min(dur, s)), max(0.0, min(dur, e))
                if ce <= cs:
                    continue
                out.append({"check": "level", "start": round(cs, 3), "end": round(ce, 3), "score": round(abs(d), 1),
                            "kind": "other",
                            "title": f"{name} 구간이 다른 {kind}보다 {'큰' if d > 0 else '작은'} 것 같아요",
                            "detail": f"같은 {kind}끼리 견주면 {abs(d):.1f}dB {'커요' if d > 0 else '작아요'}",
                            "msg": {"key": "level.louder" if d > 0 else "level.quieter",
                                    "args": {"section": name, "kind": kind, "db": round(abs(d), 1)}}})
    return out


def check_stereo(x, sr) -> list[dict]:
    spec = np.fft.rfft(x.astype(np.float64), axis=0)
    spec[np.fft.rfftfreq(len(x), 1 / sr) > 120] = 0
    lo = np.fft.irfft(spec, len(x), axis=0)
    win, hop = int(0.5 * sr), int(0.25 * sr)
    levels, corrs = [], []
    for a in range(0, len(lo) - win, hop):
        L, R = lo[a:a + win, 0], lo[a:a + win, 1]
        levels.append(10 * np.log10(((L ** 2 + R ** 2) / 2).mean() + 1e-15))
        den = np.sqrt((L ** 2).sum() * (R ** 2).sum())
        corrs.append((L * R).sum() / den if den > 1e-12 else 1.0)
    if not levels:
        return []
    loud = float(np.percentile(levels, 90)) - 12
    bad = [lv > loud and c < -0.35 for lv, c in zip(levels, corrs)]
    out, k = [], 0
    while k < len(bad):
        if not bad[k]:
            k += 1
            continue
        j = k
        while j < len(bad) and bad[j]:
            j += 1
        s, e = k * hop / sr, ((j - 1) * hop + win) / sr
        if e - s >= 0.5 + 0.25:   # at least two overlapping windows: 0.75 s
            out.append({"check": "stereo", "start": round(s, 3), "end": round(e, 3), "fmin": 20, "fmax": 120,
                        "score": round(e - s, 1), "kind": "other", "title": "낮은 소리가 좌우에서 서로 지우는 것 같아요",
                        "detail": f"{e - s:.1f}초 동안 베이스가 얇게 들릴 수 있어요(한쪽 스피커로 들으면 더)",
                        "msg": {"key": "stereo", "args": {"seconds": round(e - s, 1)}}})
        k = j
    return out


def check_clipping(x, sr) -> list[dict]:
    dur = len(x) / sr
    hit = (np.abs(x) >= 0.999).any(axis=1).astype(np.int8)
    d = np.diff(np.concatenate([[0], hit, [0]]))
    starts, ends = np.flatnonzero(d == 1), np.flatnonzero(d == -1)
    runs = [(s, e) for s, e in zip(starts, ends) if e - s >= 4]
    clusters: list[list] = []
    for s, e in runs:
        if clusters and s - clusters[-1][1] < 0.2 * sr:
            clusters[-1][1] = e
            clusters[-1][2] += 1
        else:
            clusters.append([s, e, 1])
    if len(clusters) > 20:
        return [{"check": "clipping", "scope": "song", "score": float(len(clusters)), "kind": "noise",
                 "title": f"소리가 천장에 닿아 잘린 곳이 {len(clusters)}군데예요",
                 "detail": "곡 전체가 세게 눌려 있어요. 처리로 되살리긴 어려워요",
                 "msg": {"key": "clipping.song", "args": {"count": len(clusters)}}}]
    return [{"check": "clipping", "start": round(max(0.0, s / sr - 0.02), 3), "end": round(min(dur, e / sr + 0.02), 3),
             "score": float(n), "kind": "noise", "title": "소리가 천장에 닿아 잘린 것 같아요", "detail": f"찌그러진 곳 {n}군데",
             "msg": {"key": "clipping", "args": {"count": n}}}
            for s, e, n in clusters]


def check_resonance(m, sr) -> list[dict]:
    from .chain import _smooth_freq

    n, hop = 8192, 2048
    frames = np.lib.stride_tricks.sliding_window_view(m, n)[::hop] * np.hanning(n)
    db = 20 * np.log10(np.abs(np.fft.rfft(frames, axis=1)) + 1e-9)
    f = np.fft.rfftfreq(n, 1 / sr)
    ex = db - _smooth_freq(db, max(5, int(round(60 / f[1])) | 1))
    sel = np.flatnonzero((f >= 1000) & (f <= 6000))
    blk = int(10 * sr / hop)
    seen: dict[int, list[tuple[int, float]]] = {}       # bin -> [(block start frame, mean excess)]
    for b0 in range(0, len(ex) - blk + 1, blk):
        e = ex[b0:b0 + blk][:, sel]
        for i in np.flatnonzero(((e > 6).mean(axis=0) >= 0.9) & (e.mean(axis=0) > 8)):
            seen.setdefault(int(sel[i]), []).append((b0, float(e[:, i].mean())))
    def strength(b):   # more blocks first, then the higher mean excess, then the lower bin (a total order)
        return (len(seen[b]), float(np.mean([v for _, v in seen[b]])), -b)

    out = []
    for b, blocks in seen.items():
        # neighbouring bins are the same ring: keep the strongest bin of each group
        if any(abs(b - o) <= 2 and strength(o) > strength(b) for o in seen if o != b):
            continue
        starts = [s for s, _ in blocks]
        if len(blocks) < 2 or (max(starts) - min(starts)) * hop / sr < 20:
            continue
        hz = float(f[b])
        s, e = min(starts) * hop / sr, (max(starts) + blk) * hop / sr + n / sr
        out.append({"check": "resonance", "start": round(s, 3), "end": round(min(e, len(m) / sr), 3),
                    "fmin": round(hz - 30), "fmax": round(hz + 30),
                    "score": round(float(np.mean([v for _, v in blocks])), 1), "kind": "noise",
                    "title": f"{hz / 1000:.1f}kHz에서 계속 울리는 소리가 있는 것 같아요",
                    "detail": f"10초 구간 {len(blocks)}곳에서 같은 높이로 울려요",
                    "msg": {"key": "resonance", "args": {"khz": round(hz / 1000, 1), "blocks": len(blocks)}},
                    "chain": [{"kind": "tonal", "on": True, "amount": 0.5}]})
    return out


def check_top(P, f) -> list[dict]:
    if len(f) == 0 or float(f[-1]) < 18000:
        return []
    ref_mask = (f >= 2000) & (f < 8000)
    if not ref_mask.any():
        return []
    lt = 10 * np.log10(P.mean(axis=0) + 1e-15)
    ref = lt[ref_mask].mean()
    above = np.flatnonzero((f > 8000) & (lt < ref - 35))
    if not len(above):
        return []
    edge = float(f[above[0]])
    lo, hi = np.argmin(abs(f - (edge - 1000))), np.argmin(abs(f - (edge + 1000)))
    if edge >= 16000 or lt[lo] - lt[hi] < 12:
        return []
    return [{"check": "top", "scope": "song", "score": round(16 - edge / 1000, 1), "kind": "other",
             "title": f"{edge / 1000:.0f}kHz 위 고음이 거의 없어요",
             "detail": "잘라낸 듯 막혀 있어요. 처리로 되살리긴 어려워요. 다른 테이크나 원본 파일을 확인해 보세요",
             "msg": {"key": "top", "args": {"khz": round(edge / 1000)}}}]


def check_ending(x, sr, lines=(), off=0.0) -> list[dict]:
    dur = len(x) / sr
    words = [w for ln in lines for w in ln.get("words", [])]
    if words and float(words[-1]["e"]) + off >= dur - 0.05:
        return [{"check": "ending", "start": round(max(0.0, dur - 1.5), 3), "end": round(dur, 3), "score": 10.0,
                 "kind": "ending", "title": "마지막 가사를 부르다 끊기는 것 같아요",
                 "detail": f"「{words[-1]['w']}」 부분이 곡 끝까지 이어져요",
                 "msg": {"key": "ending.word", "args": {"word": words[-1]["w"]}}}]
    last, prev = x[-int(0.05 * sr):], x[-int(1.05 * sr):-int(0.05 * sr)]
    lv = 10 * np.log10((last.astype(np.float64) ** 2).mean() + 1e-15)
    pv = 10 * np.log10((prev.astype(np.float64) ** 2).mean() + 1e-15)
    if lv > -45 and lv - pv > -3:
        return [{"check": "ending", "start": round(max(0.0, dur - 1.5), 3), "end": round(dur, 3), "score": round(lv + 45, 1),
                 "kind": "ending", "title": "소리가 남은 채 뚝 끝나는 것 같아요",
                 "detail": "일부러 끊은 끝이면 그대로 두세요",
                 "msg": {"key": "ending.abrupt", "args": {}}}]
    return []


MIX_NOTE = " (믹스에서 추정 — 스템을 나누면 더 정확해요)"


def _mix_vocal_track(project: Project, *, allow_download: bool, _session=None) -> dict | None:
    """The sung line guessed from the mix with RMVPE, as a melody track {notes, contour} in song time, or None
    when it cannot run here without asking (no onnxruntime, or the model not cached and no download allowed).
    Never written anywhere: melody.json's "vocals" stays the stem's own."""
    from . import melody
    if _session is None:
        if not melody.onnxruntime_importable():
            return None
        from . import models
        try:
            cached = bool(models.model_status("rmvpe-onnx")["cached"])
        except ProjectError:
            return None
        if not (cached or allow_download):
            return None
    try:
        x = decode(project.audio_path, melody.RMVPE_SR, 1)[:, 0]
        m, lvl = melody.rmvpe_vocal_contour(x, melody.RMVPE_SR, allow_download=allow_download, _session=_session)
    except (ProjectError, OSError, RuntimeError, ValueError):
        if _session is not None:
            raise
        return None             # an optional guess that could not run: the check is "not measured"
    return {"part": "vocals", "notes": melody.notes(m, lvl),
            "contour": [None if np.isnan(v) else round(float(v), 2) for v in m]}


def check_pitch(project: Project, lines: list[dict], off: float, *, allow_mix_fallback: bool = True,
                allow_download: bool = False, _rmvpe_session=None) -> list[dict] | None:
    """Notes sung steadily off their pitch (cents, against the song's own tuning). None: nothing to measure (no
    vocal pitch line, or no note long and clear enough). Notes and the pitch line are both in song time (the
    lyrics offset moves only the words). Each carries the 음정/박자 card (`chain`) only when the vocal is a stem a
    note may be moved on (chain.stem_pitchable); accepting it elsewhere would make a card that is refused.

    Without melody.json's vocal pitch line (and `allow_mix_fallback`), the line is guessed from the mix with
    RMVPE when it can run (see _mix_vocal_track): those findings carry `from_mix` and a note in `detail`, never
    the card."""
    from .melody import HOP, name

    mel = read_json(project.root / "melody.json", None) or {}
    hop = float(mel.get("hop") or 0.01)
    track = next((t for t in mel.get("tracks", []) if t.get("part") == "vocals" and t.get("contour")), None)
    from_mix = False
    if track is None and allow_mix_fallback:
        track = _mix_vocal_track(project, allow_download=allow_download, _session=_rmvpe_session)
        if track is not None:
            hop, from_mix = HOP, True
    if track is None or hop <= 0:
        return None
    end_of_song = float(project.meta.get("duration") or 1e9)
    c = track["contour"]
    measured = []
    for n in track["notes"]:
        d = n["e"] - n["s"]
        if d < PITCH_NOTE:
            continue
        i0 = max(0, int((n["s"] + 0.3 * d) / hop))
        i1 = max(i0, int((n["e"] - 0.1 * d) / hop))
        frames = [v for v in c[i0:i1] if v is not None]
        if len(frames) < 8:
            continue
        q1, med, q3 = np.percentile(frames, [25, 50, 75])
        dev = ((med - n["pitch"]) * 100 + 600) % 1200 - 600        # an octave slip is not a wrong note
        measured.append((n, dev, (q3 - q1) * 100))
    if not measured:
        return None
    tuning = float(np.median([dev for _, dev, _ in measured]))
    from .chain import stem_pitchable
    movable = not from_mix and stem_pitchable(project, "vocals")
    out = []
    for n, dev, spread in measured:
        cents = dev - tuning
        if spread > PITCH_STEADY or not PITCH_MIN <= abs(cents) <= PITCH_MAX:
            continue
        word = _word_of(lines, n["s"] + 0.03, off)
        where = f"「{word}」" if word else "이"
        start = max(0.0, n["s"] - 0.01)
        if start >= end_of_song:
            continue
        # the song tuned off A440 as a whole is not a wrong note: say what was taken off
        tuned = (f". 이 곡은 전체가 {abs(tuning):.0f}센트 {'높게' if tuning > 0 else '낮게'} 불려서 그만큼 빼고 쟀어요"
                 if abs(tuning) >= 10 else "")
        out.append({"check": "pitch", "start": round(start, 3), "end": round(min(n["e"] + 0.04, end_of_song), 3),
                    "score": round(abs(cents)), "kind": "melody", "pitch": int(n["pitch"]), "pitch_part": "vocals",
                    "title": f"{where} 음이 조금 {'높은' if cents > 0 else '낮은'} 것 같아요",
                    "detail": f"{name(int(n['pitch']))}보다 {abs(cents):.0f}센트 {'높게' if cents > 0 else '낮게'} 머물러요 "
                              f"(반음이 100센트){tuned}",
                    "msg": {"key": "pitch.high" if cents > 0 else "pitch.low",
                            "args": {"word": word, "note": name(int(n["pitch"])), "cents": round(abs(cents)),
                                     "tuning": round(tuning) if abs(tuning) >= 10 else 0}}})
        if from_mix:
            out[-1]["detail"] += MIX_NOTE
            out[-1]["from_mix"] = True
        if movable:
            # back toward the note (the song's own tuning stays), the start where it was sung
            out[-1]["chain"] = [{"kind": "pitch", "on": True, "amount": 0.75, "cents": round(-cents, 1), "shift_ms": 0.0}]
            out[-1]["keep"] = ["timing"]
    return out


def checkup(project: Project) -> dict:
    meta = project.meta
    sr = int(meta["sample_rate"])
    x = decode(project.audio_path, sr, int(meta.get("channels", 2)))
    if x.shape[1] == 1:
        x = np.repeat(x, 2, axis=1)
    if len(x) < sr * 2:
        raise ProjectError(tr("곡이 너무 짧아 점검할 수 없어요."))
    m = x.mean(axis=1).astype(np.float64)
    lines = project.lyrics.get("lines", [])
    off = project.lyrics_offset
    P, f, ht = _spectrogram(m, sr)
    found: dict[str, list[dict]] = {
        "sibilance": check_sibilance(project, lines, P, f, ht) if lines else [],
        "level": check_level(lines, m, sr, off) if lines else [],
        "stereo": check_stereo(x, sr),
        "clipping": check_clipping(x, sr),
        "resonance": check_resonance(m, sr),
        "top": check_top(P, f),
        "ending": check_ending(x, sr, lines, off),
    }
    pitch = check_pitch(project, lines, off)
    found["pitch"] = pitch or []
    findings = []
    ids: set[str] = set()
    for check, items in found.items():
        items = sorted(items, key=lambda d: -d["score"])[:MAX_PLACES.get(check, 1)]
        for d in items:
            d.setdefault("scope", "place")
            base = f"{check}-{d.get('start', 0):.1f}" if d["scope"] == "place" else check
            if "fmin" in d and check == "resonance":
                base += f"-{(d['fmin'] + d['fmax']) / 2:.0f}"     # two rings in the same stretch
            d["id"], n = base, 2
            while d["id"] in ids:                                 # ids must be unique: 아니에요 hides by id
                d["id"], n = f"{base}-{n}", n + 1
            ids.add(d["id"])
            if d["scope"] == "place" and (word := _word_of(lines, d["start"] + 0.03, off)) and check != "sibilance":
                d.setdefault("word", word)
            findings.append(d)
    findings.sort(key=lambda d: (d["scope"] != "place", -d["score"]))
    result = {"schema_version": 1, "algorithm": ALGORITHM, "at": now_iso(),
              "checks": [{"check": c, "name": CHECKS[c], "found": len(found[c]),
                          "ran": not (c in ("sibilance", "level") and not lines) and not (c == "pitch" and pitch is None)}
                         for c in CHECKS],
              "findings": findings}
    write_json(project.root / "checkup.json", result)
    return result


def read(project: Project) -> dict | None:
    return read_json(project.root / "checkup.json", None)

