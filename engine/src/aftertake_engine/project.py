"""Project folder layout and the file contract shared with the app (see DESIGN.md)."""
from __future__ import annotations

import contextlib
import json
import math
import os
import re
import subprocess
import sys
import tempfile
import threading
import wave
from datetime import datetime
from pathlib import Path, PurePosixPath

import numpy as np

from . import _os
from .messages import t as tr

SCHEMA_VERSION = 1
MARK_KINDS = ("noise", "beat", "melody", "ending", "other")


class ProjectError(RuntimeError):
    pass


def projects_root() -> Path:
    """`AFTERTAKE_PROJECTS`; else, run from the repo (`engine/src/aftertake_engine`), `<repo>/projects` next
    to `engine/`; else, installed as a package with no repo around it, `_os.default_projects_dir()`."""
    env = os.environ.get("AFTERTAKE_PROJECTS")
    if env:
        return Path(env).expanduser()
    here = Path(__file__).resolve()
    if here.parents[1].name == "src" and (here.parents[2] / "pyproject.toml").is_file():
        return here.parents[3] / "projects"
    return _os.default_projects_dir()


def bundled_ffmpeg(executable: str | None = None, windows: bool | None = None) -> Path | None:
    """The one ffmpeg of an app bundle, beside the folder of the Python that runs the engine:
    - Windows: `<app>/engine/python/python.exe` -> `<app>/engine/ffmpeg.exe`, the file the Rust core also plays
      from (scripts/bundle-win-engine.py moves imageio-ffmpeg's copy there);
    - macOS: `<engine>/python/bin/python3.12` -> `<engine>/ffmpeg` (python-build-standalone keeps its program
      in `bin/`; scripts/bundle-mac-engine.py moves the copy there), or a relocatable Python's own
      `<python>/ffmpeg` beside its `bin/`.
    None when there is no such file, as in a development `.venv`, where `<venv>/ffmpeg` is never made."""
    exe = sys.executable if executable is None else executable
    if not exe:
        return None
    windows = _os.IS_WINDOWS if windows is None else windows
    name = "ffmpeg.exe" if windows else "ffmpeg"
    folder = Path(exe).resolve().parent
    candidates = [folder.parent / name]
    if folder.name == "bin":                # <python>/bin/python3: the bundle's folder is one more level up
        candidates.append(folder.parent.parent / name)
    return next((p for p in candidates if p.is_file()), None)


def bundled_engine_root(prefix: str | None = None) -> Path | None:
    """The manifest is in the engine folder on macOS and at the ZIP root on Windows."""
    python = Path(sys.prefix if prefix is None else prefix).resolve()
    root = python.parent
    if python.name.lower() != "python":
        return None
    if (root / "bundle-manifest.json").is_file():
        return root
    if root.name.lower() == "engine" and (root.parent / "bundle-manifest.json").is_file():
        return root
    return None


def external_binaries_allowed() -> bool:
    """Whether a bundled engine may run an ffmpeg or a stretch library named by the environment
    (`IMAGEIO_FFMPEG_EXE`, `AFTERTAKE_FFMPEG`, `AFTERTAKE_STRETCH_LIB`): only with
    `AFTERTAKE_ALLOW_EXTERNAL_BINARIES=1`. A development engine always may."""
    return bundled_engine_root() is None or os.environ.get("AFTERTAKE_ALLOW_EXTERNAL_BINARIES") == "1"


def ffmpeg() -> str:
    """The ffmpeg to run: `IMAGEIO_FFMPEG_EXE`, then `AFTERTAKE_FFMPEG` (each when it names a file; in the app's
    bundled engine only with `AFTERTAKE_ALLOW_EXTERNAL_BINARIES=1`), then the bundle's own (`bundled_ffmpeg`),
    then the one imageio-ffmpeg brings, else one on PATH."""
    if external_binaries_allowed():
        for var in ("IMAGEIO_FFMPEG_EXE", "AFTERTAKE_FFMPEG"):
            named = os.environ.get(var)
            if named and Path(named).is_file():
                return named
    if (bundled := bundled_ffmpeg()) is not None:
        return str(bundled)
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
        return json.loads(_os.read_text(path, encoding="utf-8"))
    except FileNotFoundError:
        return default


def write_json(path: Path, data) -> None:
    """Atomic replace: write a temp file in the same folder, then rename over the target."""
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as f:      # LF on Windows too: same bytes
            json.dump(data, f, ensure_ascii=False, indent=2)
            f.write("\n")
        _os.publish_mode(tmp)
        _os.replace(tmp, path)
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
    raw = _os.run(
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
        _os.run(
            [ffmpeg(), "-v", "error", "-y", "-f", "f32le", "-ac", str(ch), "-ar", str(sr), "-i", "-",
             "-c:a", "pcm_f32le" if float32 else "pcm_s24le", str(tmp)],
            input=np.ascontiguousarray(samples, dtype=np.float32).tobytes(), check=True,
        )
        _os.publish_mode(tmp)
        _os.replace(tmp, path)
    except BaseException:
        tmp.unlink(missing_ok=True)
        raise


def probe(path: Path) -> tuple[int, int]:
    """(sample_rate, channels) from ffmpeg's stream line."""
    err = _os.run([ffmpeg(), "-hide_banner", "-i", str(path)], capture_output=True, text=True).stderr
    m = re.search(r"Audio:.*?(\d+) Hz, (mono|stereo|(\d+) channels)", err)
    if not m:
        raise ProjectError(tr("오디오 정보를 읽지 못했어요: {path}", path=path))
    ch = 1 if m.group(2) == "mono" else 2 if m.group(2) == "stereo" else int(m.group(3))
    return int(m.group(1)), ch


def audio_duration(path: Path, sr: int, channels: int = 2) -> float:
    """Exact duration in seconds matching `decode(path, sr, channels) / sr` without buffering full PCM."""
    if sr <= 0 or channels <= 0:
        raise ProjectError(tr("오디오 정보를 읽지 못했어요: {path}", path=path))
    if path.suffix.lower() == ".wav":
        try:
            with wave.open(str(path), "rb") as w:
                nframes = w.getnframes()
                if (
                    w.getframerate() == sr
                    and w.getnchannels() == channels
                    and nframes > 0
                    and w.getsampwidth() * channels * nframes + 36 <= path.stat().st_size
                ):
                    return nframes / sr
        except (wave.Error, OSError, EOFError):
            pass

    cmd = [ffmpeg(), "-v", "error", "-i", str(path), "-f", "f32le", "-ac", str(channels), "-ar", str(sr), "-"]
    proc = _os.popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    assert proc.stdout is not None and proc.stderr is not None
    err_chunks: list[bytes] = []

    def _drain_stderr() -> None:
        assert proc.stderr is not None
        while chunk := proc.stderr.read(65536):
            err_chunks.append(chunk)

    reader = threading.Thread(target=_drain_stderr, daemon=True)
    reader.start()
    total_bytes = 0
    try:
        while chunk := proc.stdout.read(262144):
            total_bytes += len(chunk)
        reader.join()
        rc = proc.wait()
        if rc != 0:
            raise subprocess.CalledProcessError(rc, cmd, output=b"", stderr=b"".join(err_chunks))
        frame_bytes = 4 * channels
        return (total_bytes // frame_bytes) / sr
    except BaseException:
        if proc.poll() is None:
            proc.kill()
        proc.wait()
        reader.join(timeout=1.0)
        raise


@contextlib.contextmanager
def file_lock(path: Path):
    """Exclusive lock on a regular file without following links or truncating existing data: `_os.file_lock`
    (flock on macOS, a byte-range lock on Windows), with a link refused in the app's language."""
    try:
        with _os.file_lock(path):
            yield
    except _os.LinkRefused as exc:
        raise ProjectError(tr("심볼릭 링크는 다룰 수 없어요: {path}", path=path)) from exc


# -- project ----------------------------------------------------------------------------------------
def safe_project_path(root: Path, rel: str | Path, *, allowed_subdirs: tuple[str, ...] | None = None) -> Path:
    """Resolve a relative project-owned path inside `root`, rejecting escapes and symlinks."""
    if not isinstance(rel, (str, Path)):
        raise ProjectError(tr("프로젝트 밖의 파일은 다룰 수 없어요: {path}", path=rel))
    raw = rel.as_posix() if isinstance(rel, Path) else rel
    raw = raw.strip()
    # a project path is written with "/" on every system. A backslash or a colon (a drive `C:x`, which is not
    # absolute to Windows yet leaves the root, or an NTFS stream `a.wav:x`) is never part of one
    if not raw or "\x00" in raw or "\\" in raw or ":" in raw:
        raise ProjectError(tr("프로젝트 밖의 파일은 다룰 수 없어요: {path}", path=rel))
    rel_p = PurePosixPath(raw)          # the same split on macOS and Windows
    if rel_p.is_absolute() or ".." in rel_p.parts or not rel_p.parts:
        raise ProjectError(tr("프로젝트 밖의 파일은 다룰 수 없어요: {path}", path=rel))
    # names Windows reads as something else (a device `nul.wav`, a trailing dot or space it drops) are not
    # project files on a Mac either: the folder has to open the same on both
    if not all(_os.portable_name(part) for part in rel_p.parts):
        raise ProjectError(tr("프로젝트 밖의 파일은 다룰 수 없어요: {path}", path=rel))
    cur = root
    for part in rel_p.parts:
        cur = cur / part
        if _os.is_link(cur):            # a symlink, or a junction on Windows
            raise ProjectError(tr("심볼릭 링크는 다룰 수 없어요: {path}", path=rel))
    root_res = _os.resolve(root)
    cand_res = _os.resolve(root.joinpath(*rel_p.parts))
    if not cand_res.is_relative_to(root_res) or cand_res == root_res:
        raise ProjectError(tr("프로젝트 밖의 파일은 다룰 수 없어요: {path}", path=rel))
    rel_parts = cand_res.relative_to(root_res).parts
    if allowed_subdirs is not None and (len(rel_parts) < 2 or rel_parts[0] not in allowed_subdirs):
        raise ProjectError(tr("허용된 프로젝트 하위 폴더 안의 파일만 다룰 수 있어요: {path}", path=rel))
    return cand_res


class Project:
    def __init__(self, root: Path):
        self.root = Path(root)
        if not (self.root / "project.json").exists():
            raise ProjectError(tr("프로젝트가 아니에요: {path}", path=self.root))

    @classmethod
    def open(cls, name_or_path: str) -> "Project":
        raw = name_or_path.strip() if isinstance(name_or_path, str) else ""
        if not raw:
            raise ProjectError(tr("프로젝트를 찾지 못했어요: {name}", name=name_or_path))
        p = Path(raw).expanduser()
        if p.is_absolute() or (p / "project.json").exists():
            return cls(p)
        base = projects_root()
        if "/" not in raw and "\\" not in raw and raw not in (".", "..") and (base / raw / "project.json").exists():
            return cls(base / raw)
        # a folder a Mac named in decomposed Unicode (NFD) is the same name to macOS and another one to
        # Windows and to Python: compare composed
        want = _os.nfc(raw)
        projects = list_projects()
        same = [d for d in projects if _os.nfc(d.name) == want]
        if len(same) == 1:
            return cls(same[0])
        hits = [d for d in projects if want in _os.nfc(d.name)]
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
        return safe_project_path(self.root, self.meta["audio"])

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
        alive = isinstance(pid, int) and not isinstance(pid, bool) and pid > 0 and _os.pid_alive(pid)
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
        with file_lock(self.root / ".engine.lock"):
            yield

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
    return sorted(d for d in base.iterdir() if not d.name.startswith(".") and (d / "project.json").exists())
