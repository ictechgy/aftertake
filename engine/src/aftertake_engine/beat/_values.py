"""IDs and numeric validation shared by the editor and mixer."""
from __future__ import annotations

import math
import uuid

from ..project import ProjectError


def _new_id() -> str:
    return uuid.uuid4().hex[:8]


def _num_in_range(v, lo: float, hi: float, name: str) -> float:
    if type(v) not in (int, float):
        raise ProjectError(f"{name}는 숫자로 주세요")
    try:
        f = float(v)
    except OverflowError:
        f = math.inf
    if not math.isfinite(f) or not (lo <= f <= hi):
        raise ProjectError(f"{name}는 {lo:g}–{hi:g} 사이로 주세요 (받은 값: {v})")
    return f


def _clamp_finite(v, lo: float, hi: float, default: float) -> float:
    if isinstance(v, (int, float)) and not isinstance(v, bool):
        try:
            f = float(v)
        except OverflowError:
            return default
        if math.isfinite(f):
            return min(hi, max(lo, f))
    return default
