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
MIN_RUN = 0.06         # seconds of consecutive changed frames before it counts (one odd frame does not)
PAD = 0.10             # seconds compared on each side of a changed range


def chroma(audio: np.ndarray, sr: int) -> tuple[np.ndarray, np.ndarray]:
    """Unit-length 12-bin pitch-class vectors per frame, and each frame's energy in the band.

    `audio` is (n,) or (n, channels). Channel magnitudes are added, not the samples, so a part that sits
    only in the stereo sides (left and right in opposite phase) still counts."""
    x = audio.reshape(len(audio), -1)
    if len(x) < N_FFT:
        x = np.pad(x, ((0, N_FFT - len(x)), (0, 0)))
    frames = 1 + (len(x) - N_FFT) // HOP
    f = np.fft.rfftfreq(N_FFT, 1 / sr)
    sel = (f >= LO_HZ) & (f <= HI_HZ)
    pc = (np.round(12 * np.log2(f[sel] / 440.0)) % 12).astype(int)
    win = np.hanning(N_FFT).astype(np.float32)
    out = np.zeros((frames, 12))
    energy = np.zeros(frames)
    step = 512                                    # frames per FFT batch, to bound memory on long songs
    for a in range(0, frames, step):
        b = min(frames, a + step)
        idx = np.arange(N_FFT)[None, :] + HOP * np.arange(a, b)[:, None]
        mag = sum(np.abs(np.fft.rfft(x[idx, c] * win, axis=1))[:, sel] for c in range(x.shape[1]))
        for k in range(12):
            out[a:b, k] = mag[:, pc == k].sum(axis=1)
        energy[a:b] = mag.sum(axis=1)
    out /= np.linalg.norm(out, axis=1, keepdims=True) + 1e-12
    return out, energy


def song_level(mono: np.ndarray, sr: int, frames: int = 1500) -> float:
    """The song's loud level in the band: 90th percentile of up to `frames` evenly spread frames.
    `mono` may also be (n, channels): channel magnitudes are added, as in chroma()."""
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
    loud where the original was near silent added a sound, which also counts. A fix that takes a note out
    or fades it is not flagged here: the app's 뺀 소리 (original minus candidate) is for hearing that.
    Pitch classes fold octaves, so a phrase moved by exactly an octave also passes. Returns
    {"kept": True/False/None, "similarity": low end of the per-frame similarity (0-1), "differs": [[s, e]]}.
    kept is None when there was nothing loud enough to compare.
    """
    limit = min(len(orig), len(cand)) / sr
    sims: list[np.ndarray] = []
    differs: list[list[float]] = []
    run_frames = max(1, int(round(MIN_RUN * sr / HOP)))
    spans = _spans(changed, limit)
    floor = FLOOR * song_level(orig, sr) if spans else 0.0
    for s, e in spans:
        i, j = int(s * sr), int(e * sr)
        a, ea = chroma(orig[i:j], sr)
        b, eb = chroma(cand[i:j], sr)
        sim = (a * b).sum(axis=1)
        both = (ea > floor) & (eb > floor)
        added = (eb > floor) & (ea < ADDED * eb)
        if not (both | added).any():
            continue
        sims.append(np.where(added, 0.0, sim)[both | added])
        bad = ((sim < DIFF_BELOW) & both) | added
        k = 0
        while k < len(bad):
            if not bad[k]:
                k += 1
                continue
            m = k
            while m < len(bad) and bad[m]:
                m += 1
            if m - k >= run_frames:
                t0 = s + k * HOP / sr
                t1 = min(e, s + ((m - 1) * HOP + N_FFT) / sr)
                if differs and t0 - differs[-1][1] <= MIN_RUN:
                    differs[-1][1] = round(t1, 3)
                else:
                    differs.append([round(t0, 3), round(t1, 3)])
            k = m
    if not sims:
        return {"kept": None, "similarity": None, "differs": []}
    allsim = np.concatenate(sims)
    return {"kept": not differs, "similarity": round(float(np.percentile(allsim, 10)), 3), "differs": differs}
