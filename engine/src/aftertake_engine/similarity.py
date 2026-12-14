"""Read-only, explicitly scoped cross-song listening suggestions. Times are on the two original clocks."""
from __future__ import annotations

import json
import os
import stat
import subprocess
from dataclasses import dataclass
from pathlib import Path

import numpy as np

from . import _os, beats_map, melody
from .project import Project, ProjectError, ffmpeg, projects_root

NOTE = "후보 구간을 귀로 확인하는 도구예요. 표절·권리 판정을 대신하지 않아요."
SR = 8000
FPS = 50
FORMATS = {".wav": "wav", ".mp3": "mp3", ".flac": "flac", ".m4a": "mov", ".aiff": "aiff"}
SHIFTS = np.arange(-6, 6)


def _path(raw: str | Path) -> Path:
    if not raw or "\0" in str(raw) or ".." in Path(raw).parts:
        raise ProjectError(f"잘못된 경로예요: {raw}")
    try:
        p = Path(raw).expanduser().absolute()
    except RuntimeError as e:
        raise ProjectError(f"잘못된 경로예요: {raw}") from e
    # macOS' standard temporary directory aliases. Never resolve a user-controlled path.
    if _os.IS_MAC and p.parts[1:2] in (("tmp",), ("var",)):
        p = Path("/private", *p.parts[1:])
    return p


# POSIX walks the path with no-follow directory descriptors. Windows has neither `dir_fd` nor O_NOFOLLOW:
# there each part is checked by name and the open file itself pins what was checked
_BY_FD = os.open in os.supports_dir_fd and all(hasattr(os, f) for f in ("O_NOFOLLOW", "O_DIRECTORY", "O_NONBLOCK"))


def _regular(path: Path, *, optional=False):
    """A plain file opened for reading with no link anywhere on its path, or None when `optional` and it is
    not there."""
    return _regular_by_fd(path, optional=optional) if _BY_FD else _regular_by_name(path, optional=optional)


def _regular_by_name(path: Path, *, optional=False):
    """Windows: refuse a link (symlink or junction) at every part, then open the leaf and check the open
    file is the one that was looked at. An open file cannot be renamed or replaced there, nor a folder above
    it, so what ffmpeg later opens by this path is this file."""
    try:
        cur = Path(path.anchor)
        for name in path.parts[1:-1]:
            cur = cur / name
            if _os.is_link(cur) or not cur.is_dir():
                raise ProjectError(f"일반 파일을 열 수 없어요: {path}")
        try:
            info = os.lstat(path)
        except FileNotFoundError:
            if optional:
                return None
            raise
        if not stat.S_ISREG(info.st_mode) or _os.is_link(path):
            raise ProjectError(f"심볼릭 링크가 아닌 일반 파일을 골라 주세요: {path}")
        f = open(path, "rb")
        if not os.path.samestat(info, os.fstat(f.fileno())):
            f.close()
            raise ProjectError(f"파일이 바뀌었어요: {path}")
        return f
    except OSError as e:
        raise ProjectError(f"일반 파일을 열 수 없어요: {path}") from e


def _regular_by_fd(path: Path, *, optional=False):
    """Walk from / with no-follow directory descriptors. Reject FIFOs/devices before opening the leaf."""
    directory = os.open("/", os.O_RDONLY | os.O_DIRECTORY)
    try:
        for name in path.parts[1:-1]:
            child = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=directory)
            os.close(directory)
            directory = child
        try:
            info = os.stat(path.name, dir_fd=directory, follow_symlinks=False)
        except FileNotFoundError:
            if optional:
                return None
            raise
        if not stat.S_ISREG(info.st_mode):
            raise ProjectError(f"심볼릭 링크가 아닌 일반 파일을 골라 주세요: {path}")
        fd = os.open(path.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
        if not os.path.samestat(info, os.fstat(fd)):
            os.close(fd)
            raise ProjectError(f"파일이 바뀌었어요: {path}")
        return os.fdopen(fd, "rb")
    except OSError as e:
        raise ProjectError(f"일반 파일을 열 수 없어요: {path}") from e
    finally:
        os.close(directory)


def _json(root: Path, name: str, *, optional=True) -> dict:
    f = _regular(root / name, optional=optional)
    if f is None:
        return {}
    with f:
        data = json.load(f)
    if not isinstance(data, dict):
        raise ProjectError(f"{name} 형식을 확인해 주세요.")
    return data


@dataclass
class Source:
    path: Path
    audio: Path
    label: str
    kind: str


def _song(root: Path) -> Source:
    meta = _json(root, "project.json", optional=False)
    audio = meta.get("audio")
    if meta.get("kind", "song") != "song" or not isinstance(audio, str) or not audio:
        raise ProjectError(f"노래 프로젝트를 골라 주세요: {root.name}")
    if Path(audio).is_absolute() or "\\" in audio:
        raise ProjectError("프로젝트 안의 오디오만 비교할 수 있어요.")
    return Source(root, _path(root / audio), str(meta.get("title") or root.name), "project")


def _decode(source: Source) -> np.ndarray:
    ext = source.audio.suffix.lower()
    fmt = "aiff" if source.kind == "project" and ext == ".aif" else FORMATS.get(ext)
    if not fmt:
        raise ProjectError("WAV, MP3, M4A, FLAC, AIFF 파일을 골라 주세요.")
    # Give ffmpeg a seekable, already verified descriptor (M4A can keep its index at the end). Windows has
    # no /dev/fd: there the verified file stays open (so it cannot be swapped) while ffmpeg opens its path.
    # Pin the demuxer so an audio extension cannot disguise a playlist.
    with _regular(source.audio) as f:
        result = _os.run([ffmpeg(), "-v", "error", "-protocol_whitelist", "file", "-f", fmt,
                          "-i", "/dev/fd/0" if _BY_FD else str(source.audio), "-map", "0:a:0", "-ac", "1",
                          "-ar", str(SR), "-f", "f32le", "-"],
                         stdin=f if _BY_FD else subprocess.DEVNULL, capture_output=True)
    x = np.frombuffer(result.stdout, np.float32)
    if result.returncode or not len(x) or not np.isfinite(x).all():
        raise ProjectError(f"오디오를 읽을 수 없어요: {source.label}")
    return x


def _chroma(x: np.ndarray) -> np.ndarray:
    """Integrate tonal peak energy into 12 pitch classes. A flat noise floor is not a chord."""
    size = 1024
    frames = np.lib.stride_tricks.sliding_window_view(np.pad(x, size // 2), size)[::SR // FPS]
    window = np.hanning(size)
    out = np.zeros((len(frames), 12))
    for start in range(0, len(frames), 256):
        power = abs(np.fft.rfft(frames[start:start + 256] * window, 4096)) ** 2
        peaks = (power[:, 1:-1] > power[:, :-2]) & (power[:, 1:-1] >= power[:, 2:])
        row, k = np.nonzero(peaks & (power[:, 1:-1] > power.sum(1, keepdims=True) * .015))
        hz = (k + 1) * SR / 4096
        ok = (hz >= 55) & (hz <= 2400)
        pc = np.rint(69 + 12 * np.log2(hz[ok] / 440)).astype(int) % 12
        np.add.at(out, (start + row[ok], pc), power[row[ok], k[ok] + 1])
    return np.vstack([np.zeros(12), np.cumsum(out, axis=0)])


def _unit(x: np.ndarray) -> np.ndarray:
    return x / np.maximum(np.linalg.norm(x, axis=-1, keepdims=True), 1e-8)


@dataclass
class Features:
    duration: float
    notes: np.ndarray   # start, end, MIDI pitch
    chroma: np.ndarray  # prefix sum
    onset: np.ndarray
    beats: np.ndarray
    bars: list[tuple[float, float]]

    def chords(self, boundaries):
        indices = np.clip(np.rint(boundaries * FPS).astype(int), 0, len(self.chroma) - 1)
        return _unit(np.diff(self.chroma[indices], axis=-2))


def _features(source: Source) -> Features:
    x = _decode(source)
    duration = len(x) / SR
    tempo = _json(source.path, "tempo.json") if source.kind == "project" else {}
    score = _json(source.path, "melody.json") if source.kind == "project" else {}
    try:
        tracks = score.get("tracks", [])
        notes = next((t["notes"] for part in ("vocals", "vocal", "lead", "melody")
                      for t in tracks if t.get("part") == part and t.get("notes")), None)
        if not notes:
            notes = melody.track(x, SR, "vocals", backend="yin")["notes"]
        events = np.array(sorted((float(n["s"]), float(n["e"]), float(n["pitch"])) for n in notes)).reshape(-1, 3)
        bars = [(float(b["start"]), float(b["end"])) for b in tempo.get("bars", [])]
        beats = np.asarray(tempo.get("beats", []), dtype=float)
    except (KeyError, TypeError, ValueError, AttributeError, OverflowError) as e:
        raise ProjectError("melody.json 또는 tempo.json 형식을 확인해 주세요.") from e
    if (not np.isfinite(events).all() or not np.isfinite(bars).all() or not np.isfinite(beats).all()
            or beats.ndim != 1 or np.any(np.diff(beats) <= 0) or np.any(events[:, 1] <= events[:, 0])
            or any(s < 0 or s >= e for s, e in bars)
            or any(s >= t for (s, _), (t, _) in zip(bars, bars[1:]))):
        raise ProjectError("음표와 마디 시각을 확인해 주세요.")
    onset = np.zeros(len(x) // (SR // 100) + 1)
    if np.max(abs(x)) > beats_map.SILENCE and duration > 1:
        onset, _ = beats_map._onsets(x[:, None], SR, SR // 100)
        onset = np.convolve(onset, np.hanning(9), mode="same")
        if not len(beats) and not bars:
            beats, _ = beats_map._beat_track(x[:, None], SR)
    if not len(beats) and bars:
        beats = np.concatenate([np.linspace(s, e, 4, endpoint=False) for s, e in bars])
    return Features(duration, events, _chroma(x), onset, beats, bars)


def _windows(song: Features, bars: int, length: float, *, search=False) -> np.ndarray:
    if song.bars:
        spans = [(song.bars[i][0], min(song.duration, song.bars[i + bars - 1][1]))
                 for i in range(len(song.bars) - bars + 1)]
        return np.array([(s, e) for s, e in spans if 0 <= s < e], dtype=float).reshape(-1, 2)
    # Search the other clock at moderate speed changes. Include note attacks between grid points.
    spans = []
    for ratio in (np.arange(80, 125, 4) / 100 if search else [1.]):
        width = length / ratio
        last = song.duration - width
        if last < -.03:
            continue
        last = max(0., last)
        starts = np.unique(np.r_[np.arange(0, last, .25 if search else 1.), last, song.notes[:, 0]])
        starts = starts[(starts >= 0) & (starts <= last)]
        spans.extend(zip(starts, np.minimum(starts + width, song.duration)))
    return np.array(spans, dtype=float).reshape(-1, 2)


def _grid(spans, bins):
    return spans[:, :1] + np.diff(spans, axis=1) * np.linspace(0, 1, bins + 1)


def _coarse(song: Features, spans: np.ndarray):
    """Fast, independent retrieval keys. Only the shortlist needs full note alignment and beat DTW."""
    grid = _grid(spans, 32)[:, :-1] + np.diff(spans, axis=1) / 64
    contour = np.zeros_like(grid)
    if len(song.notes):
        idx = np.searchsorted(song.notes[:, 0], grid, side="right") - 1
        voiced = (idx >= 0) & (grid < song.notes[idx, 1])
        pitches = song.notes[idx, 2]
        avg = (pitches * voiced).sum(1) / np.maximum(1, voiced.sum(1))
        contour = (pitches - avg[:, None]) * voiced
    chords = song.chords(_grid(spans, 8))
    attack = song.onset[np.rint(_grid(spans, 64) * 100).astype(int).clip(0, len(song.onset) - 1)]
    return (_unit(contour).astype("f"), chords.astype("f"), _unit(attack - attack.mean(1, keepdims=True)).astype("f"))


def _shortlist(a, b, left, right, top_k):
    am, ah, ar = _coarse(a, left)
    query_chords = ah.reshape(len(left), -1)
    # Bound working memory even on long tracks. Retain each feature's best hit per query per tile.
    per_query = max(1, int(np.ceil(top_k / len(left))))
    best = [[] for _ in left]
    for start in range(0, len(right), 2048):
        chunk = right[start:start + 2048]
        bm, chords, br = _coarse(b, chunk)
        harmony = np.zeros((len(left), len(chunk)), dtype="f")
        for k in SHIFTS:
            rotated = np.roll(chords, k, axis=2).reshape(len(chunk), -1)
            np.maximum(harmony, query_chords @ rotated.T, out=harmony)
        # Keep separate leaders for contour, chord sequence and attacks. A short query can repeat
        # several times in a longer reference, even when there is just one query window.
        keep = min(per_query, len(chunk))
        for feature, score in enumerate((am @ bm.T, harmony / 8, ar @ br.T)):
            indices = np.argpartition(-score, keep - 1, axis=1)[:, :keep]
            for i, row in enumerate(indices):
                best[i].extend((feature, -score[i, j], start + int(j)) for j in row)
    pairs = set()
    for i, hits in enumerate(best):
        counts = [0, 0, 0]
        for feature, _, j in sorted(hits):
            if counts[feature] < per_query:
                pairs.add((i, j))
                counts[feature] += 1
    return sorted(pairs)


def _melody(a, b, left, right):
    """Pair attacks on the scaled clocks. Score signed pitch intervals and relative note lengths only."""
    def events(song, span):
        s, e = span
        n = song.notes
        i, j = np.searchsorted(n[:, 0], [s - .025, e - .025])
        out = n[i:j].copy()
        out[:, :2] = (out[:, :2] - s) / (e - s)
        return out

    x, y = events(a, left), events(b, right)
    if min(len(x), len(y)) < 3:
        return 0., None

    def nearest(times, choices):
        hi = np.searchsorted(choices, times).clip(0, len(choices) - 1)
        lo = np.maximum(hi - 1, 0)
        return np.where(abs(times - choices[lo]) <= abs(times - choices[hi]), lo, hi)

    j = nearest(x[:, 0], y[:, 0])
    mutual = nearest(y[:, 0], x[:, 0])[j] == np.arange(len(x))
    i = np.flatnonzero(mutual & (abs(x[:, 0] - y[j, 0]) < .12 / np.ptp(left)))
    if len(i) < 3:
        return 0., None
    u, v = x[i], y[j[i]]
    intervals = np.diff(u[:, 2]) - np.diff(v[:, 2])
    length_u, length_v = np.maximum(.001, u[:, 1] - u[:, 0]), np.maximum(.001, v[:, 1] - v[:, 0])
    duration = np.minimum(length_u, length_v) / np.maximum(length_u, length_v)
    score = np.exp(-abs(intervals) * .9).mean() * duration.mean() * 2 * len(i) / (len(x) + len(y))
    # Avoid preferring a handful of matching notes followed by seconds of silence.
    coverage = min(1., u[-1, 1] - u[0, 0], v[-1, 1] - v[0, 0])
    score *= np.sqrt(max(0., coverage))
    shift = (int(round(np.median(v[:, 2] - u[:, 2]))) + 6) % 12 - 6
    return float(score), shift


def _harmony(a, b, left, right):
    """Beat-synchronous subsequence DTW, in parallel over the 12 rotations. Allow a free pickup
    and tail in the reference, with a two-beat warp band and an insertion/deletion penalty."""
    def grid(song, span):
        s, e = span
        beats = song.beats[(song.beats > s + .12) & (song.beats < e - .12)]
        if len(beats) < 3:
            return None
        edges = np.r_[s, beats, e]
        # A tracker may stop at the last attack. Do not treat several seconds of silence as one beat.
        gap = np.diff(edges)
        if len(beats) > 4 * (e - s) or max(gap) > 2 * np.median(gap):
            return None
        return edges

    x, y = grid(a, left), grid(b, right)
    # If beat tracking fails or chooses half/double time, map the reliable beats to both clocks.
    if x is None and y is None:
        x = np.linspace(*left, max(5, round(np.ptp(left) * 2) + 1))
    if x is None:
        x = np.interp(y, right, left)
    if y is None or not .8 <= len(y) / len(x) <= 1.25:
        y = np.interp(x, left, right)
    u, v = a.chords(x), b.chords(y)
    rotated = u[:, (np.arange(12) - SHIFTS[:, None]) % 12].transpose(1, 0, 2)
    cost = 1 - rotated @ v.T
    n, m = len(u), len(v)
    dp = np.full((n + 1, m + 1, 12), np.inf)
    dp[0, :3] = 0
    for i in range(1, n + 1):
        center = round(i * m / n)
        for j in range(max(1, center - 2), min(m, center + 2) + 1):
            skip = np.minimum(dp[i - 1, j], dp[i, j - 1]) + .32
            dp[i, j] = cost[:, i - 1, j - 1] + np.minimum(dp[i - 1, j - 1], skip)
    scores = 1 - dp[n, -3:].min(axis=0) / n
    return float(np.clip(scores.max(), 0, 1)), int(SHIFTS[scores.argmax()]) if scores.max() > 0 else 0


def _rhythm(a, b, left, right):
    def envelope(song, span):
        t = np.linspace(*span, round(np.ptp(left) * 100), endpoint=False) * 100
        x = song.onset[np.rint(t).astype(int).clip(0, len(song.onset) - 1)]
        return _unit(x - x.mean())
    return float(np.clip(envelope(a, left) @ envelope(b, right), 0, 1))


def _match(a, b, left, right, target):
    m, pitch = _melody(a, b, left, right)
    h, shift = _harmony(a, b, left, right)
    r = _rhythm(a, b, left, right)
    if m >= .75:
        shift = pitch
        reason = "멜로디 윤곽 유사" + (f" ({shift:+d} 반음 전조)" if shift else "")
    elif h >= .75:
        reason = "코드 진행만 유사 (멜로디 다름)" if pitch is not None and m < .4 else "화성 진행 유사"
    elif r >= .7:
        reason = "리듬과 어택 패턴 유사"
    else:
        reason = "유사성이 낮거나 음표가 불분명해요"
    return dict(target_label=target.label, target_kind=target.kind, target_path=str(target.path),
                ref_audio_path=str(target.audio), self_start=round(float(left[0]), 4), self_end=round(float(left[1]), 4),
                ref_start=round(float(right[0]), 4), ref_end=round(float(right[1]), 4),
                duration=round(float(np.ptp(left)), 4), transpose_semitones=shift,
                tempo_ratio=round(float(np.ptp(left) / np.ptp(right)), 4),
                melody_available=pitch is not None, melody_score=round(m, 4), harmony_score=round(h, 4), rhythm_score=round(r, 4),
                overall_score=round(.5 * m + .35 * h + .15 * r, 4), reason=reason)


def compare_similarity(project: Project | str | Path, target_projects: list[str] | None = None,
                       ref_audio_paths: list[str] | None = None, top_k: int = 5) -> dict:
    """Exact slugs or explicit paths only. In particular, never use Project.open's partial-name search."""
    if type(top_k) is not int or top_k < 1:
        raise ProjectError("top은 1 이상이어야 해요.")
    if not str(project).strip():
        raise ProjectError("비교할 노래 프로젝트를 골라 주세요.")
    if not target_projects and not ref_audio_paths:
        raise ProjectError("비교할 프로젝트나 오디오 파일을 골라 주세요.")
    raw = project.root if isinstance(project, Project) else project
    root = _path(projects_root() / raw if isinstance(raw, str) and "/" not in raw else raw)
    src = _song(root)
    targets = {}
    for name in target_projects or []:
        p = _path(root.parent / name if "/" not in str(name) else name)
        if p.parent != root.parent or p == root:
            raise ProjectError("같은 폴더에 있는 다른 노래 프로젝트를 골라 주세요.")
        targets[p] = _song(p)
    for name in ref_audio_paths or []:
        p = _path(name)
        if p.suffix.lower() not in FORMATS or p == src.audio:
            raise ProjectError("다른 곡의 WAV, MP3, M4A, FLAC, AIFF 파일을 골라 주세요.")
        with _regular(p):
            pass
        targets[p] = Source(p, p, p.stem, "file")
    a = _features(src)
    matches = []
    for target in targets.values():
        b = _features(target)
        for bars in (4, 8):
            length = 2. * bars
            left = _windows(a, bars, length)
            if not len(left):
                continue
            right = _windows(b, bars, float(np.median(np.diff(left, axis=1))), search=True)
            if not len(right):
                continue
            for i, j in _shortlist(a, b, left, right, top_k):
                matches.append(_match(a, b, left[i], right[j], target))
    result = []
    for hit in sorted(matches, key=lambda h: -h["overall_score"]):
        if any(old["target_path"] == hit["target_path"]
               and all(abs(old[k] - hit[k]) < .6 * min(old["duration"], hit["duration"])
                       for k in ("self_start", "ref_start")) for old in result):
            continue
        result.append(hit)
        if len(result) == top_k:
            break
    return {"note": NOTE, "candidates": result}
