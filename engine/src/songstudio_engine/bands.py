"""Frequency bands on marks (주파수 대역 짚기): a mark may say the problem lives between fmin and fmax (Hz).

split_band() cuts audio into the band and everything else with a zero-phase FFT mask, so band + rest is the
input exactly: a fix made on the band alone can be added back to the untouched rest. The mask's edges are
raised-cosine ramps 1/6 octave wide on each side, which keeps time smearing short (a hard brick-wall edge
rings for a long time around transients).
"""
from __future__ import annotations

import numpy as np

from .project import ProjectError

EDGE_OCT = 1 / 6
MIN_HZ = 20.0


def mark_band(mark: dict | None) -> tuple[float, float] | None:
    """(fmin, fmax) of a mark, or None when it has no band."""
    if not mark:
        return None
    lo, hi = mark.get("fmin"), mark.get("fmax")
    if lo is None or hi is None:
        return None
    return float(lo), float(hi)


def check_band(lo: float, hi: float, sr: int) -> tuple[float, float]:
    lo, hi = float(lo), float(hi)
    if not (MIN_HZ <= lo < hi <= sr / 2):
        raise ProjectError(f"주파수 대역이 이상합니다: {lo:g}–{hi:g}Hz (20Hz 이상, {sr // 2}Hz 이하, 아래가 위보다 작게)")
    return lo, hi


def band_mask(n: int, sr: int, lo: float, hi: float) -> np.ndarray:
    """Gain per rfft bin: 1 inside [lo, hi], 0 outside, raised-cosine over EDGE_OCT beyond each edge."""
    f = np.fft.rfftfreq(n, 1 / sr)
    with np.errstate(divide="ignore"):
        octs = np.log2(np.maximum(f, 1e-9))
    g = np.zeros(len(f))
    inside = (f >= lo) & (f <= hi)
    g[inside] = 1.0
    below = (f < lo) & (octs > np.log2(lo) - EDGE_OCT)
    g[below] = 0.5 + 0.5 * np.cos(np.pi * (np.log2(lo) - octs[below]) / EDGE_OCT)
    above = (f > hi) & (octs < np.log2(hi) + EDGE_OCT)
    g[above] = 0.5 + 0.5 * np.cos(np.pi * (octs[above] - np.log2(hi)) / EDGE_OCT)
    return g


def split_band(x: np.ndarray, sr: int, lo: float, hi: float) -> tuple[np.ndarray, np.ndarray]:
    """(band, rest) of `x` ((n,) or (n, channels)); band + rest == x."""
    x = np.asarray(x, dtype=np.float64)
    n = len(x)
    if n == 0:
        return x.astype(np.float32), x.astype(np.float32)
    g = band_mask(n, sr, lo, hi)
    spec = np.fft.rfft(x, axis=0)
    band = np.fft.irfft(spec * (g[:, None] if x.ndim == 2 else g), n, axis=0)
    return band.astype(np.float32), (x - band).astype(np.float32)
