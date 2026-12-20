"""Native MIT C++ wrapper for Signalsmith Stretch (exposes setFormantFactor & setFormantBase).

The library is looked for in four places, first hit wins:
1. `AFTERTAKE_STRETCH_LIB`, a path (for tests and for trying a build by hand);
2. one built ahead of time and shipped in the package (how Windows users get it: they have no compiler),
   `_native/prebuilt/<platform>-<arch>/aftertake_stretch-<abi>-<source digest><ext>` with its `.sha256`;
3. one built here on first use into the cache (`AFTERTAKE_NATIVE_CACHE`), when a C++ compiler is around;
4. none: `python-stretch`, which has no formant preservation (the caller is told, see `stretch`).
The digest is of the C++ sources, so a library made from other sources is never picked up.
In the app's bundled engine (`project.bundled_engine_root()`) only 2 is tried (1 only with
`AFTERTAKE_ALLOW_EXTERNAL_BINARIES=1`): the shipped library is loaded whoever owns the app (another account
may have installed it) as long as its `.sha256` matches and nothing is group- or world-writable, and no
compiler is ever looked for, so the `/usr/bin/clang++` stub never asks to install the command line tools.
"""
from __future__ import annotations

import ctypes
import hashlib
import os
import platform
import subprocess
import sys
import tempfile
import threading
import warnings
from pathlib import Path

import numpy as np

from . import _os
from . import project as _project
from .project import ProjectError, file_lock

_NATIVE_DIR = Path(__file__).resolve().parent / "_native"
_ABI_VERSION = "abi1"
_LOAD_LOCK = threading.Lock()
_LOADED: dict[tuple, ctypes.CDLL] = {}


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


def _is_trusted_regular_file(path: Path, *, allow_root: bool = False, any_owner: bool = False) -> bool:
    return _os.trusted_file(path, allow_root=allow_root, any_owner=any_owner)


def _verify_cached_lib(path: Path, sha_path: Path, *, allow_root: bool = False, any_owner: bool = False) -> bool:
    """A regular file nobody else could have written, whose bytes are the ones its `.sha256` names."""
    if not (_is_trusted_regular_file(path, allow_root=allow_root, any_owner=any_owner)
            and _is_trusted_regular_file(sha_path, allow_root=allow_root, any_owner=any_owner)):
        return False
    try:
        expected = sha_path.read_text(encoding="utf-8").strip().lower()
    except OSError:
        return False
    return len(expected) == 64 and _file_sha256(path) == expected


def _cache_dir() -> Path:
    return Path(os.environ.get("AFTERTAKE_NATIVE_CACHE") or _os.user_cache_dir() / "native").expanduser()


def _arch() -> str:
    arch = (platform.machine() or "unknown").lower()
    return {"x86_64": "amd64", "aarch64": "arm64"}.get(arch, arch)


def prebuilt_path() -> Path:
    """Where a library built ahead of time for this platform and these sources is looked for (CI builds the
    Windows one and names it with this)."""
    name = f"aftertake_stretch-{_ABI_VERSION}-{_source_digest()}{_os.shared_lib_suffix()}"
    return _NATIVE_DIR / "prebuilt" / f"{sys.platform}-{_arch()}" / name


def build_command(kind: str, compiler: str, out: Path, work: Path) -> list[str]:
    """The compiler call that makes the library at `out` (`work`: a folder for MSVC's side files)."""
    src = str(_NATIVE_DIR / "stretch_shim.cpp")
    if kind == "msvc":         # static runtime (/MT): no Visual C++ redistributable needed where it runs
        return [compiler, "/nologo", "/O2", "/std:c++17", "/EHsc", "/MT", "/LD", f"/I{_NATIVE_DIR}", src,
                f"/Fo{work}{os.sep}", f"/Fe{out}"]
    cmd = [compiler, "-O3", "-std=c++17", "-shared", f"-I{_NATIVE_DIR}"]
    if not _os.IS_WINDOWS:
        cmd.append("-fPIC")
    if _os.IS_MAC:             # linked as before; the shim's FFT is the portable one on every system
        cmd += ["-framework", "Accelerate"]
    return [*cmd, src, "-o", str(out)]


def build_prebuilt() -> Path:
    """Build the library for this platform into the package, at `prebuilt_path()`, with its checksum beside
    it: what CI runs for Windows (`python -m aftertake_engine._stretch_native`). The file is not kept in git;
    the installer build puts it in place."""
    found = _os.find_cxx()
    if found is None:
        raise ProjectError("no C++ compiler on PATH (macOS: Xcode command line tools; Windows: a developer prompt)")
    kind, compiler = found
    target = prebuilt_path()
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".build-", dir=target.parent, ignore_cleanup_errors=True) as work:
        out = Path(work) / target.name
        _os.run(build_command(kind, compiler, out, Path(work)), check=True, cwd=work)
        _os.replace(out, target)
    sha_path = target.with_name(target.name + ".sha256")
    sha_path.write_text(f"{_file_sha256(target)}\n", encoding="utf-8", newline="\n")
    return target


def _open(path: Path) -> ctypes.CDLL | None:
    try:
        return _bind(ctypes.CDLL(str(path)))
    except (OSError, AttributeError):      # not loadable here (other architecture), or without our function
        return None


def _explicit() -> ctypes.CDLL | None:
    raw = os.environ.get("AFTERTAKE_STRETCH_LIB")
    if not raw or not _project.external_binaries_allowed():
        return None
    path = Path(raw).expanduser()
    return _open(path) if _is_trusted_regular_file(path, allow_root=True) else None


def _prebuilt() -> ctypes.CDLL | None:
    path = prebuilt_path()
    sha_path = path.with_name(path.name + ".sha256")
    bundled = _project.bundled_engine_root() is not None
    return _open(path) if _verify_cached_lib(path, sha_path, allow_root=True, any_owner=bundled) else None


def _cached_or_built(cache_dir: Path, key: str) -> ctypes.CDLL | None:
    suffix = _os.shared_lib_suffix()
    target = cache_dir / f"{'' if _os.IS_WINDOWS else 'lib'}aftertake_stretch-{key}{suffix}"
    sha_path = target.with_name(target.name + ".sha256")
    try:
        cache_dir.mkdir(parents=True, exist_ok=True)
        try:
            _os.publish_mode(cache_dir, 0o700)
        except OSError:
            pass
        with file_lock(cache_dir / ".build.lock"):
            if _verify_cached_lib(target, sha_path):
                if (lib := _open(target)) is not None:
                    return lib
                target.unlink(missing_ok=True)
                sha_path.unlink(missing_ok=True)
            found = _os.find_cxx()
            if found is None:
                return None
            kind, compiler = found
            fd, tmp_name = tempfile.mkstemp(prefix=f".{target.name}.", suffix=".tmp", dir=cache_dir)
            os.close(fd)
            tmp = Path(tmp_name)
            sha_tmp: Path | None = None
            try:
                with tempfile.TemporaryDirectory(prefix=".build-", dir=cache_dir, ignore_cleanup_errors=True) as work:
                    # MSVC writes an import library and an export file beside its output: keep them in `work`
                    out = Path(work) / f"stretch{suffix}" if kind == "msvc" else tmp
                    _os.run(build_command(kind, compiler, out, Path(work)), check=True, capture_output=True,
                            cwd=work)
                    if out != tmp:
                        _os.replace(out, tmp)
                _os.publish_mode(tmp, 0o600)
                digest_bin = _file_sha256(tmp)
                sfd, sha_tmp_name = tempfile.mkstemp(prefix=f".{sha_path.name}.", suffix=".tmp", dir=cache_dir)
                sha_tmp = Path(sha_tmp_name)
                with os.fdopen(sfd, "w", encoding="utf-8", newline="\n") as sf:
                    sf.write(f"{digest_bin}\n")
                _os.publish_mode(sha_tmp, 0o600)
                _os.replace(tmp, target)
                _os.replace(sha_tmp, sha_path)
                lib = _bind(ctypes.CDLL(str(target)))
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


def _load_lib() -> ctypes.CDLL | None:
    key = f"{_ABI_VERSION}-{(platform.machine() or 'unknown').lower()}-{_source_digest()}"
    cache_dir = _cache_dir()
    cache_key = (str(cache_dir), key, os.environ.get("AFTERTAKE_STRETCH_LIB") or "")
    with _LOAD_LOCK:
        if cache_key in _LOADED:
            return _LOADED[cache_key]
        lib = _explicit() or _prebuilt()
        if lib is None and _project.bundled_engine_root() is None:   # the app's engine never compiles (no clang++ stub)
            lib = _cached_or_built(cache_dir, key)
        if lib is not None:
            _LOADED[cache_key] = lib
        return lib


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


if __name__ == "__main__":
    print(build_prebuilt())
