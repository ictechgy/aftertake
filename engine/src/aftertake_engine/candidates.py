"""Candidates: processed versions the app plays in sync with the original for A/B."""
from __future__ import annotations

import contextlib
import math
import re
import uuid
from pathlib import Path

import numpy as np

from . import _os
from .ai_marks import find_mark, taken_as
from .bands import check_band, mark_band, split_band
from .checks import clean_intended, melody_check, seam_check
from .messages import t as tr
from .project import (
    INT_MAX, Project, ProjectError, clean_numbering, decode, encode, file_lock, json_int, now_iso, read_json,
    safe_project_path,
)

MAX_LAG = 0.060  # seconds searched each way when lining a candidate up with the original
STRENGTHS = ("soft", "normal", "hard")


def _splice(orig: np.ndarray, region: np.ndarray, at: int, sr: int, xfade_ms: float) -> np.ndarray:
    """The original with `region` laid in from sample `at`. A region running past the end extends the file."""
    end = at + len(region)
    out = np.zeros((max(len(orig), end), orig.shape[1]), np.float32)
    out[:len(orig)] = orig
    k = min(int(xfade_ms / 1000 * sr), len(region) // 2)
    seg = region.astype(np.float32).copy()
    if k > 0:
        ramp = (np.sin(np.linspace(0, np.pi / 2, k)) ** 2).astype(np.float32)
        seg[:k] = out[at:at + k] * (1 - ramp)[:, None] + seg[:k] * ramp[:, None]
        if end <= len(orig):
            seg[-k:] = seg[-k:] * (1 - ramp)[:, None] + out[end - k:end] * ramp[:, None]
    out[at:end] = seg
    return out


def measure_lag(orig: np.ndarray, cand: np.ndarray, at: int, sr: int, span: float = 3.0) -> int:
    """Samples by which `cand` (placed at `at`) runs late against the original: positive = late.

    Cross-correlates a mono window from the start of the candidate (where processing usually leaves the
    signal close to the original). Returns 0 when the match is weak.
    """
    max_lag = int(MAX_LAG * sr)
    n = min(len(cand) - max_lag, len(orig) - at - 2 * max_lag, int(span * sr))
    if n < sr // 4:
        return 0
    c = cand[max_lag:max_lag + n].mean(axis=1).astype(np.float64)
    lo = at
    o = orig[lo:lo + n + 2 * max_lag].mean(axis=1).astype(np.float64)
    if len(o) < n + 2 * max_lag:
        return 0
    # corr[k] compares cand[max_lag:] with orig[at + k:], so a late candidate peaks at k = max_lag + lag
    corr = np.correlate(o, c, mode="valid")
    k = int(np.argmax(corr))
    norm = np.sqrt(np.sum(c * c) * np.sum(o[k:k + n] ** 2)) + 1e-12
    if corr[k] / norm < 0.5:
        return 0
    return max_lag - k


def _safe_id(label: str) -> str:
    stem = re.sub(r"[^\w\-]+", "-", label).strip("-")[:24] or "cand"
    return f"{stem}-{uuid.uuid4().hex[:6]}"


def changed_ranges(orig: np.ndarray, cand: np.ndarray, sr: int, block: float = 0.05,
                   floor_db: float = -60.0, merge: float = 0.3) -> list[list[float]]:
    """Where `cand` differs audibly from `orig`, as [start, end] seconds (for the timeline)."""
    n = int(block * sr)
    length = max(len(orig), len(cand))
    a = np.zeros((length, orig.shape[1]), np.float32)
    b = np.zeros_like(a)
    a[:len(orig)] = orig
    b[:len(cand)] = cand
    blocks = length // n + 1
    pad = blocks * n - length
    err = np.mean((a - b).astype(np.float64) ** 2, axis=1)   # per-channel first: side changes count too
    d = np.pad(err, (0, pad)).reshape(blocks, n)
    db = 10 * np.log10(np.mean(d, axis=1) + 1e-20)
    out: list[list[float]] = []
    for i in np.flatnonzero(db > floor_db):
        s0, s1 = i * block, min((i + 1) * block, length / sr)
        if out and s0 - out[-1][1] <= merge:
            out[-1][1] = round(s1, 3)
        else:
            out.append([round(s0, 3), round(s1, 3)])
    return out


# -- fix numbers ------------------------------------------------------------------------------------
# A candidate's `number` is what the user says ("3번 수정본"), counted per marker: the group is its mark_id,
# "" for fixes without one. A number never changes and is never given again in its group, even after removal:
# candidates.json `numbering` keeps the highest number each group was ever given. The app numbers a file the
# engine has not rewritten yet the same way (shared cases: tests/fixtures/numbering_cases.json). Numbers stop at
# the app's Int (INT_MAX): a fix past it has none, on both sides, since the app could not hold the number.

def group_of(c: dict) -> str:
    """A candidate's numbering group: its mark id, or "" for a fix without one."""
    return c.get("mark_id") or ""


def backfill_numbers(items: list[dict], numbering: dict[str, int] | None) -> dict[str, int]:
    """Number every candidate that has no number yet (in place) and return the high-water marks, raised to
    cover every stored number. Numbers, slots and high-water marks are read as the app reads an Int (json_int:
    3.0 is 3; a number below 1 is none), and a stored number is kept as the int. Per group, the unnumbered ones
    go in legacy slot order (an integer 1-9; anything else counts as none and goes last), then list order,
    after the larger of the group's highest stored number and its high-water mark. The ones that would go past
    INT_MAX get None, as the app numbers them."""
    numbering = {} if numbering is None else numbering
    top: dict[str, int] = {}
    todo: dict[str, list[int]] = {}
    for i, c in enumerate(items):
        g, n = group_of(c), json_int(c.get("number"), 1)
        if n is None:
            todo.setdefault(g, []).append(i)
        else:
            c["number"] = n                  # 3.0 is stored as 3
        top[g] = max(top.get(g, 0), n or 0)
    for g, idx in todo.items():
        n = max(top[g], json_int(numbering.get(g), 1) or 0)
        for i in sorted(idx, key=lambda i: (json_int(items[i].get("slot"), 1, 9) or math.inf, i)):
            if n >= INT_MAX:                 # one more would not fit the app's Int: no number, there as here
                items[i]["number"] = None
                continue
            n += 1
            items[i]["number"] = n
        top[g] = n
    for g, n in top.items():
        if n > (json_int(numbering.get(g), 1) or 0):
            numbering[g] = n
    return numbering


def next_number(items: list[dict], numbering: dict[str, int], group: str) -> int | None:
    """A new number for `group`: one past every number it was ever given. Raises its high-water mark. None once
    the group has reached INT_MAX (the high-water mark stays): the app would read a larger number as none."""
    n = 1 + max([json_int(numbering.get(group), 1) or 0]
                + [json_int(c.get("number"), 1) or 0 for c in items if group_of(c) == group])
    if n > INT_MAX:
        return None
    numbering[group] = n
    return n


def numbered(project: Project) -> list[dict]:
    """The candidates with the numbers the next write will store, worked out on a copy: reading never writes."""
    data = read_json(project.root / "candidates.json", {}) or {}   # one read: items and high-water from one write
    items = [dict(c) for c in data.get("candidates", [])]
    backfill_numbers(items, clean_numbering(data.get("numbering")))
    return items


def _merged_intended(own: list[dict] | None, base_id: str | None, items: list[dict],
                     changed: list[list[float]]) -> list[dict] | None:
    """Combine a candidate's own intended moves with still-active ancestor moves overlapped by `changed`."""
    own_clean = clean_intended(own)
    by_id = {c["id"]: c for c in items if isinstance(c, dict) and "id" in c}
    inherited: list[dict] = []
    seen_ids: set[str] = set()
    cur = by_id.get(base_id) if base_id else None
    while cur is not None and cur["id"] not in seen_ids:
        seen_ids.add(cur["id"])
        for it in clean_intended(cur.get("intended")):
            overlaps_changed = any(
                min(float(b), it["end"] + 0.05) > max(float(a), it["start"] - 0.05)
                for a, b in (changed or ())
            )
            overridden = any(min(o["end"], it["end"]) > max(o["start"], it["start"]) for o in own_clean)
            if overlaps_changed and not overridden:
                inherited.append(it)
        cur = by_id.get(cur.get("base") or "")
    deduped: list[dict] = []
    seen_keys: set[tuple] = set()
    for it in own_clean + inherited:
        key = (round(it["start"], 3), round(it["end"], 3), round(it["cents"], 2), round(it["shift_ms"], 2))
        if key not in seen_keys:
            seen_keys.add(key)
            deduped.append(it)
    return deduped or None


def _check_retake(project: Project, mark_id: str, bounds: tuple[float, float]) -> None:
    # A recorded phrase cannot follow an AI duplicate receipt or a moved/deleted marker.
    if not any(isinstance(m, dict) and m.get("id") == mark_id and (m.get("start"), m.get("end")) == bounds
               for m in project.marks):
        raise ProjectError(tr("녹음한 마커가 바뀌었어요. 구간을 다시 확인해 주세요."))


def add_candidate(project: Project, file: str | Path, label: str, mark_id: str | None = None,
                  note: str = "", offset: float | None = None, align: bool = True,
                  xfade_ms: float = 10.0, base_candidate_id: str | None = None,
                  group: str | None = None, strength: str | None = None, band_only: bool = False,
                  extra: dict | None = None, replace: str | None = None,
                  candidate_id: str | None = None, intended: list[dict] | None = None,
                  retake_range: tuple[float, float] | None = None,
                  stem_generation: str | None = None,
                  guard=None,
                  lock_app_write: bool = False) -> dict:
    """Register a processed take. A full-length file (offset None) must share the original's timeline. With
    `offset` (seconds), the file is a region whose first sample sits at that time in the original, and it is
    laid into a copy of the base (the original, or `base_candidate_id` to stack fixes). `align` measures and
    removes a small constant delay (e.g. afftdn adds 1200 samples) by cross-correlation, up to 60 ms.
    A `retake_range` is a marker's exact start/end in song seconds: an already aligned, padded vocal mix
    may replace only that interval, on that same marker, without changing the original handles.
    `group` + `strength` (soft/normal/hard) mark one recipe made at three strengths: the app shows the group
    as one row with a 약하게 | 보통 | 세게 switch.
    `band_only`: the file is only the mark's frequency band (fmin..fmax), processed, as cut by extract_region's
    `band_path`. Only the change inside the band is kept (the difference from the base's band, put through the
    band again), so nothing outside the band moves; the delay is measured against the base's own band.
    `intended`: notes this candidate moved on purpose, [{start, end, cents, shift_ms}] in song seconds (the
    음정/박자 card; also read from extra["intended"]): the melody check measures those moves instead of calling
    them moved notes, and the list is stored on the candidate so every later check (check_candidates, the
    완성본) does the same."""
    if not math.isfinite(xfade_ms) or xfade_ms < 0 or (offset is not None and not math.isfinite(offset)):
        raise ProjectError("Invalid offset or crossfade.")
    if retake_range is not None:
        if (not mark_id or offset is None or align or not 0 <= offset <= retake_range[0] < retake_range[1]
                or replace or candidate_id or base_candidate_id or band_only):
            raise ProjectError("Expected an unaligned retake window covering the marker.")
        _check_retake(project, mark_id, retake_range)
    if stem_generation is not None:
        from . import stems
        stems.provenance_snapshot(project, expected_generation=stem_generation, part="vocals")
    if strength is not None and strength not in STRENGTHS:
        raise ProjectError(f"strength는 {', '.join(STRENGTHS)} 중 하나여야 합니다: {strength}")
    if strength is not None and not group:
        raise ProjectError("strength를 줄 때는 같은 처리의 세 가지 세기를 묶을 group 이름도 주세요.")
    src = Path(file).expanduser()
    if not src.exists():
        raise ProjectError(f"파일이 없습니다: {src}")
    meta = project.meta
    sr, ch = meta["sample_rate"], meta["channels"]
    mark = find_mark(project, mark_id) if mark_id else None
    if mark is not None and retake_range is None:
        mark_id = mark["id"]               # an AI mark the app took as a duplicate: the fix goes to that mark
    band = mark_band(mark)
    if band_only and band is None:
        raise ProjectError("band_only는 주파수 대역(fmin, fmax)이 있는 마커(mark_id)에만 쓸 수 있어요.")
    if band is not None:
        band = check_band(*band, sr)
    items = project.candidates
    base_path = project.audio_path
    if base_candidate_id:
        base = next((c for c in items if c["id"] == base_candidate_id), None)
        if base is None:
            raise ProjectError(f"기준 후보가 없습니다: {base_candidate_id}")
        base_path = safe_project_path(project.root, base["file"], allowed_subdirs=("candidates",))
    cand = decode(src, sr, ch)
    orig = decode(project.audio_path, sr, ch)
    base_audio = orig if base_path == project.audio_path else decode(base_path, sr, ch)
    at = 0 if offset is None else int(round(offset * sr))
    if offset is not None and not 0 <= offset <= meta["duration"]:
        raise ProjectError(f"offset {offset}초가 곡 길이({meta['duration']}초) 밖입니다.")

    if band_only:
        # shift in the band domain, then add the base's audio outside the band back
        cand, at, lag = _band_to_full(base_audio, cand, at, sr, band, align)
        if offset is not None:
            offset = at / sr
        else:
            full = base_audio.copy()
            if at + len(cand) > len(full):
                full = np.concatenate([full, np.zeros((at + len(cand) - len(full), full.shape[1]), np.float32)])
            full[at:at + len(cand)] = cand
            cand = full
    else:
        lag = measure_lag(base_audio, cand, at, sr) if align else 0
        if lag > 0:
            cand = cand[lag:]
            if offset is None and len(cand) < len(base_audio):
                # the delay pushed the last `lag` samples out of the file: the base still has them
                cand = np.concatenate([cand, base_audio[len(cand):len(cand) + lag]])
        elif lag < 0:
            if offset is not None:
                at -= lag                      # the region starts later in the song than `offset` said
                offset = at / sr
            else:
                cand = np.concatenate([base_audio[:-lag], cand])

    region = None
    if offset is not None:
        region = [round(offset, 3), round(offset + len(cand) / sr, 3)]
        if retake_range is not None:
            # Keep the window as provenance, but never round-trip its handles through 48 kHz SRC.
            start, end = (round(t * sr) for t in retake_range)
            end = min(end, len(orig))
            if start < at or end <= start or at + len(cand) < end - 1:
                raise ProjectError("Incomplete retake window.")
            cand = _splice(orig, cand[start - at:end - at], start, sr, xfade_ms)
        else:
            cand = _splice(base_audio, cand, at, sr, xfade_ms)
    elif len(cand) / sr < meta["duration"] - 0.5:
        raise ProjectError(
            f"후보가 원본보다 {meta['duration'] - len(cand) / sr:.2f}초 짧습니다. 구간 파일이면 offset(시작 초)을 주세요.")

    cid = candidate_id or _safe_id(label)
    # a fixed id (the user's card render) still gets a new file each time, so the app reloads the audio
    rel = f"candidates/{cid}.wav" if candidate_id is None else f"candidates/{cid}-{uuid.uuid4().hex[:6]}.wav"
    if intended is None and extra:
        intended = extra.get("intended")
    if intended is not None:
        moves = clean_intended(intended)
        if len(moves) != len(intended):
            raise ProjectError("intended는 [{start, end, cents, shift_ms}] 목록이어야 해요 (start < end, 숫자).")
        intended = [{k: round(v, 3 if k in ("start", "end") else 2) for k, v in it.items()} for it in moves] or None
    changed = changed_ranges(orig, cand, sr)
    checked_intended = _merged_intended(intended, base_candidate_id, items, changed)
    melody = melody_check(orig, cand, sr, changed, intended=checked_intended)
    seams = seam_check(orig, cand, sr, changed)
    target = safe_project_path(project.root, rel, allowed_subdirs=("candidates",))
    if target.exists():
        raise ProjectError("Candidate filename already exists.")
    encode(cand, target, sr)  # audio first, then the JSON that points at it
    gone = None
    replace = replace or candidate_id     # a fixed id always replaces its previous version
    try:
        with project.lock():
            with (file_lock(project.root / ".app-write.lock") if lock_app_write else contextlib.nullcontext()):
                if guard is not None:
                    guard()
                items = project.candidates        # re-read: another call may have added one meanwhile
                if retake_range is not None:
                    _check_retake(project, mark_id, retake_range)
                    if project.meta != meta:
                        raise ProjectError(tr("녹음한 마커가 바뀌었어요. 구간을 다시 확인해 주세요."))
                elif mark_id:
                    # the app may have taken a pending AI mark as another mark's duplicate while this rendered: the fix
                    # goes to that mark, numbered there (taken_as never raises: the audio is written already)
                    mark_id = taken_as(project, mark_id)
                # numbers first, on the whole list: a legacy group is numbered with the replaced one still in it
                numbering = backfill_numbers(items, project.numbering)
                if replace:
                    # a new version of a candidate (the user's card render): it takes over the old one's number
                    gone = next((c for c in items if c["id"] == replace), None)
                    items = [c for c in items if c["id"] != replace]
                item = _item(cid, label, rel, mark_id, note, base_candidate_id, region, changed, lag,
                             len(cand) / sr, group, strength, melody, seams)
                if gone is not None and group_of(gone) == group_of(item):
                    item["number"] = gone["number"]
                else:
                    item["number"] = next_number(items, numbering, group_of(item))
                if band_only:
                    item["band"] = [band[0], band[1]]
                if base_candidate_id:
                    item["base_file"] = base["file"]   # the base's audio it was built on (a card render gets new files)
                if extra:
                    item.update(extra)
                if stem_generation is not None or (retake_range is not None and "stem_provenance" not in item):
                    from . import stems
                    if stem_generation is not None:
                        prov = stems.provenance_snapshot(project, expected_generation=stem_generation, part="vocals")
                        item.setdefault("stem", {"part": "vocals", "name": stems.PARTS["vocals"], "generation": stem_generation, "pitch_ok": True})
                        item["stem_provenance"] = prov
                    else:
                        sdata = stems.read(project)
                        if isinstance(sdata, dict) and sdata.get("parts") and stems.stems_match_audio(project, sdata):
                            item["stem_provenance"] = stems.provenance_snapshot(project, data=sdata, part="vocals")
                            if "stem" not in item:
                                gen = stems.stem_generation(sdata)
                                item["stem"] = {"part": "vocals", "name": stems.PARTS["vocals"], "pitch_ok": True,
                                                **({"generation": gen} if gen else {})}
                if intended:
                    item["intended"] = intended    # stored: every recheck measures the same moves
                else:
                    item.pop("intended", None)
                project.save_candidates(items + [item], numbering)
    except BaseException:
        if not any(c.get("file") == rel for c in project.candidates):
            (project.root / rel).unlink(missing_ok=True)
        raise
    if gone is not None:
        try:
            old_path = safe_project_path(project.root, gone["file"], allowed_subdirs=("candidates",))
            old_path.unlink(missing_ok=True)
        except (ProjectError, OSError):
            pass
    return item


def _band_to_full(base: np.ndarray, cand: np.ndarray, at: int, sr: int, band: tuple[float, float],
                  align: bool) -> tuple[np.ndarray, int, int]:
    """A processed band file placed at `at` in `base` -> the full-band audio for that span: the processed band
    plus the base's audio outside the band. Returns (audio, at, lag). The delay is measured on the band."""
    max_lag = int(MAX_LAG * sr)
    lag = 0
    if align:
        a = max(0, at - max_lag)
        seg = base[a:at + len(cand) + max_lag]
        seg_band, _ = split_band(seg, sr, *band)
        lag = measure_lag(seg_band, cand, at - a, sr)
    if lag > 0:
        cand = cand[lag:]
    elif lag < 0:
        at -= lag
    end = min(len(base), at + len(cand))
    if end <= at:
        raise ProjectError("대역 파일이 곡 밖에 있습니다.")
    # Only the change is put through the band: y = x + band(processed - band(x)). A no-op gives back x, and
    # anything the processing made outside the band (harmonics, a fade's splatter) is filtered out.
    # Past the song's end the base is silence, so a tail is filtered the same way.
    span = np.zeros((len(cand), base.shape[1]), np.float32)
    span[:end - at] = base[at:end]
    orig_band, _ = split_band(span, sr, *band)
    delta, _ = split_band(cand.astype(np.float32) - orig_band, sr, *band)
    return (span + delta).astype(np.float32), at, lag


def _item(cid, label, rel, mark_id, note, base, region, changed, lag, duration, group, strength,
          melody, seams) -> dict:
    return {"id": cid, "number": None, "label": label, "file": rel, "mark_id": mark_id, "note": note,
            "base": base, "region": region, "changed": changed, "group": group, "strength": strength,
            "melody": melody, "seams": seams, "aligned_by_samples": lag, "duration": round(duration, 4),
            "created": now_iso()}


def check_candidates(project: Project, force: bool = False) -> list[dict]:
    """Run the melody and seam checks on candidates that do not have them yet, or were checked before the
    melody check told removed sounds apart (all of them with `force`). A candidate's stored `intended` moves
    are measured, not called moved notes (an intended move checked before that is checked again)."""
    sr, ch = project.meta["sample_rate"], project.meta["channels"]
    orig = decode(project.audio_path, sr, ch)
    results: dict[tuple[str, str], dict] = {}
    all_items = project.candidates
    for c in all_items:
        merged_intended = _merged_intended(c.get("intended"), c.get("base"), all_items, c.get("changed") or [])
        pf = c.get("melody", {}).get("pitch_fix") if isinstance(c.get("melody"), dict) else None
        current = c.get("melody") is not None and "removed" in c["melody"] and "seams" in c and \
            (not merged_intended or (isinstance(pf, dict) and "measured_shift_ms" in pf))
        if current and not force:
            continue
        f = safe_project_path(project.root, c["file"], allowed_subdirs=("candidates",))
        if not f.exists():
            continue
        cand = decode(f, sr, ch)
        changed = c.get("changed")
        if changed is None:
            changed = changed_ranges(orig, cand, sr)
        check_intended = _merged_intended(c.get("intended"), c.get("base"), all_items, changed)
        results[(c["id"], c["file"])] = {"changed": changed,
                                         "melody": melody_check(orig, cand, sr, changed, intended=check_intended),
                                         "seams": seam_check(orig, cand, sr, changed)}
    with project.lock():
        items = project.candidates
        numbering = backfill_numbers(items, project.numbering)
        for c in items:
            # by id and file: a card render that replaced the file meanwhile (same id) keeps its own checks
            if (r := results.get((c["id"], c.get("file")))) is not None:
                c.update(r)
        project.save_candidates(items, numbering)
    return [{"id": c["id"], "number": c["number"], "mark_id": c.get("mark_id"), "label": c["label"],
             "melody": c.get("melody"), "seams": c.get("seams")} for c in items]


def extract_region(project: Project, start: float, end: float, pad: float = 0.5,
                   candidate_id: str | None = None, band: tuple[float, float] | None = None) -> dict:
    """Cut [start - pad, end + pad] from the original (or a candidate) to a WAV in the project's work/ folder.
    Returns the path and the exact `offset` (seconds, on a sample boundary) to pass back to add_candidate."""
    meta = project.meta
    sr, ch = meta["sample_rate"], meta["channels"]
    src = project.audio_path
    if candidate_id:
        c = next((c for c in project.candidates if c["id"] == candidate_id), None)
        if c is None:
            raise ProjectError(f"후보가 없습니다: {candidate_id}")
        src = safe_project_path(project.root, c["file"], allowed_subdirs=("candidates",))
    audio = decode(src, sr, ch)
    a = max(0, int(round((start - pad) * sr)))
    b = min(len(audio), int(round((end + pad) * sr)))
    if b <= a:
        raise ProjectError("구간이 비었습니다.")
    out = project.root / "work" / f"region-{a}-{b}{'-' + candidate_id if candidate_id else ''}.wav"
    encode(audio[a:b], out, sr)
    res = {"path": str(out), "offset": a / sr, "offset_samples": a, "frames": b - a, "sample_rate": sr,
           "source": candidate_id or "original"}
    if band is not None:
        lo, hi = check_band(*band, sr)
        part, _ = split_band(audio[a:b], sr, lo, hi)
        bout = out.with_name(out.stem + f"-band-{round(lo)}-{round(hi)}.wav")
        encode(part, bout, sr, float32=True)     # a band alone can peak above the full mix: no clipping
        res.update({"band": [lo, hi], "band_path": str(bout)})
    return res


def remove_candidate(project: Project, cid: str, guard=None, lock_app_write: bool = False) -> bool:
    """Delete a candidate and its audio. The others keep their numbers, and its number is not given again."""
    with project.lock():
        with (file_lock(project.root / ".app-write.lock") if lock_app_write else contextlib.nullcontext()):
            if guard is not None:
                guard()
            items = project.candidates
            gone = next((c for c in items if c["id"] == cid), None)
            if gone is None:
                return False
            target = safe_project_path(project.root, gone["file"], allowed_subdirs=("candidates",))
            # numbered with the removed one still in the list, so a legacy group's numbers do not shift
            numbering = backfill_numbers(items, project.numbering)
            project.save_candidates([c for c in items if c["id"] != cid], numbering)
    _os.unlink(target)
    return True
