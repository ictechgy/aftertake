"""Native MIT C++ wrapper for Signalsmith Stretch (exposes setFormantFactor & setFormantBase)."""
from __future__ import annotations

import ctypes
import hashlib
import os
import platform
import stat
import subprocess
import tempfile
import threading
import warnings
from pathlib import Path

import numpy as np

from .project import ProjectError, file_lock

_NATIVE_DIR = Path(__file__).resolve().parent / "_native"
_ABI_VERSION = "abi1"
_LOAD_LOCK = threading.Lock()
_LOADED: dict[tuple[str, str], ctypes.CDLL] = {}


def _source_digest() -> str:
    h = hashlib.sha256()
    for p in sorted(_NATIVE_DIR.rglob("*")):
        if p.is_file() and p.suffix in (".cpp", ".h"):
            h.update(p.relative_to(_NATIVE_DIR).as_posix().encode("utf-8"))
            h.update(p.read_bytes())
    return h.hexdigest()[:12]


def _file_sha256(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while chunk := f.read(1 << 20):
            h.update(chunk)
    return h.hexdigest()


def _is_trusted_regular_file(path: Path) -> bool:
    try:
        st = os.lstat(path)
    except OSError:
        return False
    return stat.S_ISREG(st.st_mode) and st.st_uid == os.getuid() and (st.st_mode & 0o022) == 0


def _verify_cached_lib(path: Path, sha_path: Path) -> bool:
    if not (_is_trusted_regular_file(path) and _is_trusted_regular_file(sha_path)):
        return False
    try:
        expected = sha_path.read_text(encoding="utf-8").strip().lower()
    except OSError:
        return False
    return len(expected) == 64 and _file_sha256(path) == expected


def _find_clang() -> str | None:
    if os.access("/usr/bin/clang++", os.X_OK):
        return "/usr/bin/clang++"
    if os.access("/usr/bin/xcrun", os.X_OK):
        try:
            r = subprocess.run(["/usr/bin/xcrun", "--find", "clang++"], capture_output=True, text=True, check=True)
            cand = r.stdout.strip()
            if cand and os.access(cand, os.X_OK):
                return cand
        except (OSError, subprocess.CalledProcessError):
            return None
    return None


def _cache_dir() -> Path:
    return Path(os.environ.get("AFTERTAKE_NATIVE_CACHE", Path.home() / "Library/Caches/AfterTake/native")).expanduser()


def _load_lib() -> ctypes.CDLL | None:
    arch = (platform.machine() or "unknown").lower()
    key = f"{_ABI_VERSION}-{arch}-{_source_digest()}"
    cache_dir = _cache_dir()
    cache_key = (str(cache_dir), key)
    with _LOAD_LOCK:
        if cache_key in _LOADED:
            return _LOADED[cache_key]
        target = cache_dir / f"libaftertake_stretch-{key}.dylib"
        sha_path = target.with_suffix(".dylib.sha256")
        try:
            cache_dir.mkdir(parents=True, exist_ok=True)
            try:
                os.chmod(cache_dir, 0o700)
            except OSError:
                pass
            with file_lock(cache_dir / ".build.lock"):
                if _verify_cached_lib(target, sha_path):
                    try:
                        lib = _bind(ctypes.CDLL(str(target)))
                        _LOADED[cache_key] = lib
                        return lib
                    except (OSError, AttributeError):
                        target.unlink(missing_ok=True)
                        sha_path.unlink(missing_ok=True)
                clang = _find_clang()
                if clang is None:
                    return None
                src = _NATIVE_DIR / "stretch_shim.cpp"
                fd, tmp_name = tempfile.mkstemp(prefix=f".{target.name}.", suffix=".tmp", dir=cache_dir)
                os.close(fd)
                tmp = Path(tmp_name)
                sha_tmp: Path | None = None
                try:
                    cmd = [clang, "-O3", "-std=c++17", "-shared", "-fPIC", f"-I{_NATIVE_DIR}",
                           "-framework", "Accelerate", str(src), "-o", str(tmp)]
                    subprocess.run(cmd, check=True, capture_output=True)
                    os.chmod(tmp, 0o600)
                    digest_bin = _file_sha256(tmp)
                    sfd, sha_tmp_name = tempfile.mkstemp(prefix=f".{sha_path.name}.", suffix=".tmp", dir=cache_dir)
                    sha_tmp = Path(sha_tmp_name)
                    with os.fdopen(sfd, "w", encoding="utf-8") as sf:
                        sf.write(f"{digest_bin}\n")
                    os.chmod(sha_tmp, 0o600)
                    os.replace(tmp, target)
                    os.replace(sha_tmp, sha_path)
                    lib = _bind(ctypes.CDLL(str(target)))
                    _LOADED[cache_key] = lib
                    return lib
                except (OSError, subprocess.CalledProcessError, AttributeError):
                    tmp.unlink(missing_ok=True)
                    if sha_tmp is not None:
                        sha_tmp.unlink(missing_ok=True)
                    target.unlink(missing_ok=True)
                    sha_path.unlink(missing_ok=True)
                    return None
        except (OSError, ProjectError):
            return None


def _bind(lib: ctypes.CDLL) -> ctypes.CDLL:
    lib.aftertake_stretch_process.argtypes = [
        ctypes.POINTER(ctypes.c_float),
        ctypes.c_int,
        ctypes.c_int,
        ctypes.c_float,
        ctypes.c_float,
        ctypes.c_float,
        ctypes.c_int,
        ctypes.c_float,
        ctypes.POINTER(ctypes.c_float),
        ctypes.c_int,
    ]
    lib.aftertake_stretch_process.restype = ctypes.c_int
    return lib


def stretch(
    x: np.ndarray,
    sr: int,
    semis: float,
    factor: float,
    keep_formant: bool = True,
    formant_base_hz: float = 0.0,
    info: dict | None = None,
) -> np.ndarray:
    """Process `(samples, channels)` float32 audio through MIT Signalsmith Stretch with optional formant preservation."""
    arr = np.ascontiguousarray(x, dtype=np.float32)
    if arr.ndim == 1:
        arr = arr[:, None]
    in_frames, ch = arr.shape
    out_frames = max(1, int(round(in_frames / float(factor)))) if in_frames > 0 else 0
    if in_frames == 0 or out_frames == 0:
        if info is not None:
            info.update(backend="none", formant="off")
        return np.zeros((0, ch), dtype=np.float32)

    lib = _load_lib()
    if lib is None:
        from python_stretch import Signalsmith

        if keep_formant:
            warnings.warn(
                "Signalsmith native library unavailable; falling back to python-stretch without formant preservation",
                RuntimeWarning,
                stacklevel=2,
            )
        if info is not None:
            info.update(backend="python-stretch", formant="unavailable" if keep_formant else "off")
        st = Signalsmith.Stretch()
        st.preset(int(ch), float(sr))
        st.setTransposeSemitones(float(semis), 0.0)
        st.setTimeFactor(float(factor))
        y = st.process(np.ascontiguousarray(arr.T, dtype=np.float32))
        return np.asarray(y, dtype=np.float32).T

    out = np.zeros((out_frames, ch), dtype=np.float32)
    rc = lib.aftertake_stretch_process(
        arr.ctypes.data_as(ctypes.POINTER(ctypes.c_float)),
        int(in_frames),
        int(ch),
        float(sr),
        float(semis),
        float(factor),
        1 if keep_formant else 0,
        float(formant_base_hz) if keep_formant and formant_base_hz > 0.0 else 0.0,
        out.ctypes.data_as(ctypes.POINTER(ctypes.c_float)),
        int(out_frames),
    )
    if rc != 0:
        raise RuntimeError(f"aftertake_stretch_process failed with code {rc}")
    if info is not None:
        info.update(backend="native", formant="ok" if keep_formant else "off")
    return out
