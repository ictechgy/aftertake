"""Project folder layout and the file contract shared with the app (see DESIGN.md)."""
from __future__ import annotations

import contextlib
import fcntl
import json
import math
import os
import re
import subprocess
import tempfile
from datetime import datetime
from pathlib import Path

import numpy as np

from .messages import t as tr

SCHEMA_VERSION = 1
MARK_KINDS = ("noise", "beat", "melody", "ending", "other")


class ProjectError(RuntimeError):
    pass


def projects_root() -> Path:
    """`AFTERTAKE_PROJECTS`, else `<repo>/projects` next to `engine/`."""
    env = os.environ.get("AFTERTAKE_PROJECTS")
    if env:
        return Path(env).expanduser()
    return Path(__file__).resolve().parents[3] / "projects"


def ffmpeg() -> str:
    """The ffmpeg bundled with imageio-ffmpeg, else one on PATH."""
    try:
        import imageio_ffmpeg

        return imageio_ffmpeg.get_ffmpeg_exe()
    except Exception:  # noqa: BLE001 - any failure here means "use PATH"
        import shutil

        if exe := shutil.which("ffmpeg"):
            return exe
        raise


# -- JSON -------------------------------------------------------------------------------------------
def read_json(path: Path, default=None):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return default


def write_json(path: Path, data) -> None:
    """Atomic replace: write a temp file in the same folder, then rename over the target."""
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(data, f, ensure_ascii=False, indent=2)
            f.write("\n")
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except BaseException:
        Path(tmp).unlink(missing_ok=True)
        raise


def now_iso() -> str:
    """Local time with milliseconds and offset, e.g. 2026-11-12T10:00:00.123+09:00 (same shape as the app)."""
    return datetime.now().astimezone().isoformat(timespec="milliseconds")


INT_MAX = 2 ** 63 - 1     # the app's Int (64-bit Swift)


def json_int(v, lo: int, hi: float = math.inf) -> int | None:
    """v as an int when it is a JSON integer in [lo, hi], read the way the app's JSONDecoder reads an Int: a
    whole number, however written (3, 3.0, 2e0), that fits in 64 bits. A bool, 3.5, "3" or 1e19 is not one."""
    if type(v) is float and v.is_integer():
        v = int(v)
    return v if type(v) is int and lo <= v <= min(hi, INT_MAX) else None


def clean_numbering(raw) -> dict[str, int]:
    """candidates.json `numbering` with only whole numbers >= 1, as ints (2.0 is 2, as the app reads it): one
    stray value must not fail the app's decode of the whole file on our next write."""
    if not isinstance(raw, dict):
        return {}
    return {k: n for k, v in raw.items() if isinstance(k, str) and (n := json_int(v, 1)) is not None}


# -- audio ------------------------------------------------------------------------------------------
def decode(path: Path, sr: int, channels: int = 2) -> np.ndarray:
    """Float32 samples, shape (n, channels), resampled to `sr`."""
    raw = subprocess.run(
        [ffmpeg(), "-v", "error", "-i", str(path), "-f", "f32le", "-ac", str(channels), "-ar", str(sr), "-"],
        capture_output=True, check=True,
    ).stdout
    return np.frombuffer(raw, np.float32).reshape(-1, channels).copy()


def encode(samples: np.ndarray, path: Path, sr: int, float32: bool = False) -> None:
    """24-bit PCM WAV (32-bit float with `float32`, for intermediate files that may go past ±1), written to a
    temp name first so readers never see a half file."""
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, name = tempfile.mkstemp(prefix=f".{path.stem}.", suffix=".tmp.wav", dir=path.parent)
    os.close(fd)
    tmp = Path(name)
    ch = samples.shape[1]
    try:
        subprocess.run(
            [ffmpeg(), "-v", "error", "-y", "-f", "f32le", "-ac", str(ch), "-ar", str(sr), "-i", "-",
             "-c:a", "pcm_f32le" if float32 else "pcm_s24le", str(tmp)],
            input=np.ascontiguousarray(samples, dtype=np.float32).tobytes(), check=True,
        )
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except BaseException:
        tmp.unlink(missing_ok=True)
        raise


def probe(path: Path) -> tuple[int, int]:
    """(sample_rate, channels) from ffmpeg's stream line."""
    err = subprocess.run([ffmpeg(), "-hide_banner", "-i", str(path)], capture_output=True, text=True).stderr
    m = re.search(r"Audio:.*?(\d+) Hz, (mono|stereo|(\d+) channels)", err)
    if not m:
        raise ProjectError(tr("오디오 정보를 읽지 못했어요: {path}", path=path))
    ch = 1 if m.group(2) == "mono" else 2 if m.group(2) == "stereo" else int(m.group(3))
    return int(m.group(1)), ch


# -- project ----------------------------------------------------------------------------------------
class Project:
    def __init__(self, root: Path):
        self.root = Path(root)
        if not (self.root / "project.json").exists():
            raise ProjectError(tr("프로젝트가 아니에요: {path}", path=self.root))

    @classmethod
    def open(cls, name_or_path: str) -> "Project":
        p = Path(name_or_path).expanduser()
        if p.is_absolute() or p.exists():
            return cls(p)
        base = projects_root()
        if (base / name_or_path / "project.json").exists():
            return cls(base / name_or_path)
        hits = [d for d in list_projects() if name_or_path in d.name]
        if len(hits) == 1:
            return cls(hits[0])
        if not hits:
            raise ProjectError(tr("프로젝트를 찾지 못했어요: {name}", name=name_or_path))
        raise ProjectError(tr("여러 프로젝트가 해당돼요: {names}", names=", ".join(h.name for h in hits)))

    # files
    @property
    def meta(self) -> dict:
        return read_json(self.root / "project.json")

    @property
    def audio_path(self) -> Path:
        return self.root / self.meta["audio"]

    @property
    def lyrics(self) -> dict:
        return read_json(self.root / "lyrics.json", {"lines": []})

    @property
    def marks(self) -> list[dict]:
        return read_json(self.root / "marks.json", {"marks": []}).get("marks", [])

    @property
    def app_settings(self) -> dict:
        """app.json, written by the app: {lyrics_offset} (seconds added to every lyric time)."""
        return read_json(self.root / "app.json", {}) or {}

    @property
    def lyrics_offset(self) -> float:
        return float(self.app_settings.get("lyrics_offset", 0.0))

    @property
    def session(self) -> dict | None:
        """session.json plus `app_running`: whether the app that wrote it is still alive."""
        s = read_json(self.root / "session.json")
        if s is None:
            return None
        pid = s.get("pid")
        alive = False
        if isinstance(pid, int) and pid > 0:
            try:
                os.kill(pid, 0)
                alive = True
            except ProcessLookupError:
                alive = False
            except PermissionError:
                alive = True
        return {**s, "app_running": alive}

    @property
    def candidates(self) -> list[dict]:
        return read_json(self.root / "candidates.json", {"candidates": []}).get("candidates", [])

    @property
    def numbering(self) -> dict[str, int]:
        """candidates.json `numbering`: per fix group (mark id, "" for fixes without one) the highest fix number
        ever given, so a removed number is not given again. An old engine may have dropped it."""
        return clean_numbering((read_json(self.root / "candidates.json", {}) or {}).get("numbering"))

    @contextlib.contextmanager
    def lock(self):
        """Exclusive lock for read-modify-write of engine-owned JSON (parallel MCP calls run in threads)."""
        with open(self.root / ".engine.lock", "w") as f:
            fcntl.flock(f, fcntl.LOCK_EX)
            try:
                yield
            finally:
                fcntl.flock(f, fcntl.LOCK_UN)

    def save_candidates(self, items: list[dict], numbering: dict[str, int] | None = None) -> None:
        """Write candidates.json with every candidate numbered (candidates.backfill_numbers, in place). Pass the
        high-water marks the items were numbered with; without them the file's own are kept."""
        from .candidates import backfill_numbers   # candidates imports this module

        numbering = backfill_numbers(items, self.numbering if numbering is None else numbering)
        write_json(self.root / "candidates.json",
                   {"schema_version": SCHEMA_VERSION, "numbering": numbering, "candidates": items})

    def words(self) -> list[dict]:
        """Every lyric word with its line (1-based) and word index (0-based), app lyric offset applied."""
        off = self.lyrics_offset
        out = []
        for li, line in enumerate(self.lyrics.get("lines", []), 1):
            for wi, w in enumerate(line.get("words", [])):
                out.append({**w, "s": round(w["s"] + off, 3), "e": round(w["e"] + off, 3), "line": li, "word": wi})
        return out

    def words_between(self, start: float, end: float, pad: float = 0.0) -> list[dict]:
        return [w for w in self.words() if w["e"] >= start - pad and w["s"] <= end + pad]


def list_projects() -> list[Path]:
    base = projects_root()
    if not base.exists():
        return []
    return sorted(d for d in base.iterdir() if (d / "project.json").exists())
