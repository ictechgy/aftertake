"""Checks run on every candidate, so the app can warn before the user picks something that broke the song."""
from __future__ import annotations

import numpy as np

# Pitch classes from 200 Hz up: low enough for the voice, high enough that cutting bass or rumble does not
# move the picture. Measured on 「네가 불행했음 좋겠어」: denoise, declick, a 4 kHz low-pass and a 300 Hz
# low cut all stay >= 0.92 per frame; shifting a phrase by half a semitone drops most frames below 0.65.
LO_HZ, HI_HZ = 200.0, 2000.0
N_FFT, HOP = 4096, 1024
DIFF_BELOW = 0.85      # a frame whose pitch picture is less similar than this has changed notes
FLOOR = 0.03           # band level, relative to the song's loud level, below which a frame is hiss or silence
ADDED = 0.1            # a candidate frame this much louder than the original (10x) added a sound
# Taking a sound out (a stray guitar note, a bass coming in) adds nothing: at fine frequency resolution the
# candidate is nowhere clearly louder than the original. Moved notes put partials where the original has none,
# even when turned down. Measured (share of the candidate's 200-2000 Hz spectrum above twice the original):
# notes mixed into 「미완의 궤도」 and taken out again <= 0.007 (90th percentile of frames); synthetic chords with
# notes taken out <= 0.012 (their partials beat, so the original dips where the candidate does not); the same
# notes a semitone off mostly >= 0.023, also with the whole passage 10 dB down; chords moved a semitone at
# 0.1-0.5x gain 0.30-0.49.
NEW_TOL = 2.0          # a bin counts as new where the candidate is more than this times the original (+6 dB)
NEW_SHARE = 0.02       # a frame with at least this share of new spectrum moved notes; below it, a sound went
MOVED_SHARE = 0.2      # a run broken into pieces too short to judge alone counts as moved from this share up
MIN_RUN = 0.06         # seconds of consecutive changed frames before it counts (one odd frame does not)
PAD = 0.10             # seconds compared on each side of a changed range


def _compare(a: np.ndarray, b: np.ndarray, sr: int) -> tuple[np.ndarray, np.ndarray, np.ndarray, np.ndarray]:
    """Per frame of two equally long pieces: pitch-class similarity, each one's band energy, and the share of b's
    200-2000 Hz spectrum that is clearly louder (NEW_TOL) than a's in the same bins.

    Pitch classes are the 12 notes with octaves folded. `a` and `b` are (n,) or (n, channels); channel
    magnitudes are added, not the samples, so a part that sits only in the stereo sides (left and right in
    opposite phase) still counts."""
    xa, xb = a.reshape(len(a), -1), b.reshape(len(b), -1)
    if len(xa) < N_FFT:
        xa = np.pad(xa, ((0, N_FFT - len(xa)), (0, 0)))
        xb = np.pad(xb, ((0, N_FFT - len(xb)), (0, 0)))
    frames = 1 + (len(xa) - N_FFT) // HOP
    f = np.fft.rfftfreq(N_FFT, 1 / sr)
    sel = (f >= LO_HZ) & (f <= HI_HZ)
    pc = (np.round(12 * np.log2(f[sel] / 440.0)) % 12).astype(int)
    fold = np.zeros((len(pc), 12))
    fold[np.arange(len(pc)), pc] = 1
    win = np.hanning(N_FFT).astype(np.float32)
    sim, ea, eb, new = (np.zeros(frames) for _ in range(4))
    step = 512                                    # frames per FFT batch, to bound memory on long songs
    for i in range(0, frames, step):
        j = min(frames, i + step)
        idx = np.arange(N_FFT)[None, :] + HOP * np.arange(i, j)[:, None]
        ma = sum(np.abs(np.fft.rfft(xa[idx, c] * win, axis=1))[:, sel] for c in range(xa.shape[1]))
        mb = sum(np.abs(np.fft.rfft(xb[idx, c] * win, axis=1))[:, sel] for c in range(xb.shape[1]))
        ca, cb = ma @ fold, mb @ fold
        ca /= np.linalg.norm(ca, axis=1, keepdims=True) + 1e-12
        cb /= np.linalg.norm(cb, axis=1, keepdims=True) + 1e-12
        sim[i:j] = (ca * cb).sum(axis=1)
        ea[i:j], eb[i:j] = ma.sum(axis=1), mb.sum(axis=1)
        new[i:j] = np.maximum(mb - NEW_TOL * ma, 0).sum(axis=1) / (eb[i:j] + 1e-12)
    return sim, ea, eb, new


def _runs(mask: np.ndarray) -> list[tuple[int, int]]:
    """[start, end) of each stretch of True."""
    edges = np.flatnonzero(np.diff(np.concatenate([[0], mask.astype(np.int8), [0]])))
    return list(zip(edges[::2].tolist(), edges[1::2].tolist()))


def song_level(mono: np.ndarray, sr: int, frames: int = 1500) -> float:
    """The song's loud level in the band: 90th percentile of up to `frames` evenly spread frames.
    `mono` may also be (n, channels): channel magnitudes are added, as in _compare()."""
    n = max(1, (len(mono) - N_FFT) // HOP)
    picks = np.unique(np.linspace(0, n - 1, min(n, frames)).astype(int))
    f = np.fft.rfftfreq(N_FFT, 1 / sr)
    sel = (f >= LO_HZ) & (f <= HI_HZ)
    x = mono.reshape(len(mono), -1)
    if len(x) < N_FFT:
        x = np.pad(x, ((0, N_FFT - len(x)), (0, 0)))
    idx = np.arange(N_FFT)[None, :] + HOP * picks[:, None]
    win = np.hanning(N_FFT)
    e = sum(np.abs(np.fft.rfft(x[idx, c] * win, axis=1))[:, sel].sum(axis=1) for c in range(x.shape[1]))
    return float(np.percentile(e, 90))


def _spans(changed: list[list[float]], limit: float) -> list[tuple[float, float]]:
    out: list[list[float]] = []
    for s, e in sorted((max(0.0, float(s) - PAD), min(limit, float(e) + PAD)) for s, e in changed):
        if e <= s:
            continue
        if out and s <= out[-1][1]:
            out[-1][1] = max(out[-1][1], e)
        else:
            out.append([s, e])
    return [(s, e) for s, e in out]


def melody_check(orig: np.ndarray, cand: np.ndarray, sr: int, changed: list[list[float]]) -> dict:
    """Did the candidate keep the notes where it changed the sound?

    Compares pitch-class pictures of the original and the candidate inside the changed ranges (only where
    the original exists: a new ending has nothing to compare against), on frames where both clearly sound
    (above FLOOR of the song's loud level, so cleaning hiss in a gap does not count). A candidate that is
    loud where the original was near silent added a sound, which also counts. One that falls below FLOOR,
    and to under a tenth of the original, where the original clearly sounded took the sound out (a solo note
    cut to silence has no pitch picture left to compare; a decay that only dips under FLOOR is not that): that
    goes to `removed` below. A candidate still above FLOOR keeps the note comparison
    (a chord moved a semitone and turned down to 0.05x still counts as moved). Pitch classes fold octaves, so
    a phrase moved by exactly an octave also passes.

    Where the candidate is nowhere clearly louder than the original (fine frequency bins), it took a pitched
    sound out (a stray guitar note, a bass coming in) rather than moving notes. Those stretches go to
    `removed` and do not make kept false: removing that sound may be the whole point of the fix (the user
    listens to what went with 차이 듣기). Within one changed run, a stretch that moved notes still counts.
    Returns {"kept": True/False/None, "similarity": low end of the per-frame similarity (0-1) outside the
    removed runs, "differs": [[s, e]] where notes moved or a sound was added, "removed": [[s, e]]}.
    kept is None when there was nothing loud enough to compare.
    """
    limit = min(len(orig), len(cand)) / sr
    sims: list[np.ndarray] = []
    differs: list[list[float]] = []
    removed: list[list[float]] = []
    run_frames = max(1, int(round(MIN_RUN * sr / HOP)))
    spans = _spans(changed, limit)
    floor = FLOOR * song_level(orig, sr) if spans else 0.0
    compared = False

    def put(out: list[list[float]], s: float, e: float, k: int, m: int) -> None:
        t0 = s + k * HOP / sr
        t1 = min(e, s + ((m - 1) * HOP + N_FFT) / sr)
        if out and t0 - out[-1][1] <= MIN_RUN:
            out[-1][1] = round(max(out[-1][1], t1), 3)
        else:
            out.append([round(t0, 3), round(t1, 3)])

    for s, e in spans:
        i, j = int(s * sr), int(e * sr)
        sim, ea, eb, new = _compare(orig[i:j], cand[i:j], sr)
        both = (ea > floor) & (eb > floor)
        added = (eb > floor) & (ea < ADDED * eb)
        gone = (ea > floor) & (eb <= floor) & (eb < ADDED * ea)   # fell away, not a decay dipping under it
        if not (both | added | gone).any():
            continue
        compared = True
        bad = ((sim < DIFF_BELOW) & both) | added | gone
        # something is there that the original did not have (a near-silent frame's bins say nothing about that)
        moved = bad & ~gone & (added | (new >= NEW_SHARE))
        in_removed = np.zeros(len(bad), bool)
        for k, m in _runs(bad):
            if m - k < run_frames:
                continue
            went = [(k + p, k + q) for p, q in _runs(~moved[k:m]) if q - p >= run_frames]
            came = [(k + p, k + q) for p, q in _runs(moved[k:m]) if q - p >= run_frames]
            if not came and moved[k:m].mean() >= MOVED_SHARE:   # moved in pieces too short to judge alone
                came, went = [(k, m)], []
            elif not came and not went:
                went = [(k, m)]
            for p, q in came:
                put(differs, s, e, p, q)
            for p, q in went:
                put(removed, s, e, p, q)
                in_removed[p:q] = True
        sims.append(np.where(added, 0.0, sim)[(both | added) & ~in_removed & ~gone])
    if not compared:
        return {"kept": None, "similarity": None, "differs": [], "removed": []}
    allsim = np.concatenate(sims)
    similarity = round(float(np.percentile(allsim, 10)), 3) if len(allsim) else None
    return {"kept": not differs, "similarity": similarity, "differs": differs, "removed": removed}


# Seams: a change that starts or stops abruptly (no crossfade, a splice handing back into a tail that already
# holds another sound) is a sudden jump in level the original does not have there. Per 5 ms frame, the mean
# rise over 40 bands (dB) is compared with the original's own rise within ±10 ms. Calibrated on
# 「미완의 궤도」: the bridged ending whose hand-back was heard as 뚜두둥 rises 1.7 dB past the original at
# 201.46 s; the accepted fixes and the clean endings stay at 1.4 or below; a song-wide denoise peaks at 1.56.
# A 6 dB step with no crossfade is 2.5-8.5 dB (the denser the music, the less it stands out), the same step
# with 50 ms fades 0.4-0.5. Drops are noisier (a removed 「칙」 itself drops 2.1), so they need more.
SEAM_RISE = 1.6        # dB: a jump at least this much past the original's own rise
SEAM_DROP = 3.0        # dB: a sudden drop at least this much past the original's
SEAM_TOL = 2           # frames each way in which the original's own rise or drop counts
SEAM_MERGE = 0.03      # seconds: flagged frames this close are one seam
SEAM_MAX = 5


def seam_check(orig: np.ndarray, cand: np.ndarray, sr: int, changed: list[list[float]]) -> list[dict]:
    """Places in the changed ranges where the candidate jumps or drops suddenly and the original does not:
    [{"at": seconds, "kind": "jump" | "drop", "db": how far past the original}], strongest SEAM_MAX, in time
    order. A hint for listening there (or a longer crossfade), not a verdict."""
    from .similar import _grid, band_db
    nfft, hop = _grid(sr)
    n = max(len(orig), len(cand))
    ch = orig.reshape(len(orig), -1).shape[1]
    o = np.zeros((n, ch), np.float32)
    c = np.zeros((n, ch), np.float32)
    o[:len(orig)] = orig.reshape(len(orig), -1)
    c[:len(cand)] = cand.reshape(len(cand), -1)
    found: list[dict] = []
    for s, e in _spans(changed, n / sr):
        a, b = max(0, int((s - 0.05) * sr)), min(n, int((e + 0.05) * sr))
        lo, lc = band_db(o[a:b], sr), band_db(c[a:b], sr)
        if len(lo) < 3:
            continue
        floor = np.percentile(lo, 95) - 60       # below this a band is silence: its ups and downs do not count
        lo, lc = np.maximum(lo, floor), np.maximum(lc, floor)
        do, dc = np.diff(lo, axis=0), np.diff(lc, axis=0)

        def near(x: np.ndarray) -> np.ndarray:  # the original's largest value within ±SEAM_TOL frames
            p = np.pad(x, SEAM_TOL, mode="edge")
            return np.max([p[k:k + len(x)] for k in range(2 * SEAM_TOL + 1)], axis=0)

        rise = np.maximum(dc, 0).mean(axis=1) - near(np.maximum(do, 0).mean(axis=1))
        drop = np.maximum(-dc, 0).mean(axis=1) - near(np.maximum(-do, 0).mean(axis=1))
        t = (a + (np.arange(len(rise)) + 1) * hop + nfft // 2) / sr
        inside = (t >= s) & (t <= e)
        for kind, x, limit in (("jump", rise, SEAM_RISE), ("drop", drop, SEAM_DROP)):
            for k in np.flatnonzero(inside & (x >= limit)):
                at, db = round(float(t[k]), 3), round(float(x[k]), 2)
                same = next((f for f in found if f["kind"] == kind and abs(f["at"] - at) <= SEAM_MERGE), None)
                if same is None:
                    found.append({"at": at, "kind": kind, "db": db})
                elif db > same["db"]:
                    same.update(at=at, db=db)
    found.sort(key=lambda f: -f["db"])
    return sorted(found[:SEAM_MAX], key=lambda f: f["at"])
