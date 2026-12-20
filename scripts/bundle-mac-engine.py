#!/usr/bin/env python3
"""Put the engine together for the Mac app: a Python of its own with the engine installed in it, one ffmpeg,
the native stretch library built ahead of time and two launchers, in one folder that lives inside
AfterTake.app (Contents/Resources/engine) and works wherever the app is dropped: no git clone, no uv, no
Xcode on the Mac that runs it, a path with spaces or Hangul included.

    <out>/                        e.g. AfterTake.app/Contents/Resources/engine
      python/                     a relocatable CPython (python-build-standalone, what `uv python install` gets),
        bin/python3.12            with no pyvenv.cfg and no link out of the folder: it never looks back at the
        bin/python3 -> python3.12 machine that built it (the only links kept point inside the folder)
        lib/python3.12/site-packages/
                                  engine/uv.lock's pins for the chosen extra (arm64 wheels, hashes checked) and
                                  aftertake-engine itself (not editable: projects_root() is ~/AfterTake/Projects)
          aftertake_engine/_native/prebuilt/darwin-arm64/aftertake_stretch-<abi>-<digest>.dylib + .sha256
                                  formant-preserving stretch for Macs without a compiler
      ffmpeg                      the only ffmpeg. Python finds it beside its own folder (project.bundled_ffmpeg)
      aftertake-engine            #!/bin/sh: python3 -I -m aftertake_engine.cli "$@"
      aftertake-mcp               #!/bin/sh: python3 -I -m aftertake_engine.cli mcp "$@"  (the stdio MCP server)
      bundle-manifest.json        version, target, extra, Python, ffmpeg's origin, version, licence and SHA-256,
                                  the git commit it was made from, and the SHA-256 and size of the files that matter
      THIRD_PARTY_PYTHON.md       every Python package in the bundle with its version, licence and licence files,
                                  CPython's licence, and mlx-audio-io's compiled-in libsoxr and LAME (LGPL)

Every .py is compiled ahead of time (unchecked-hash .pyc) and the launchers pass -B, so the engine never writes
into the signed app. scripts/package-dmg.sh signs every Mach-O file of the folder (--list-macho), then runs
--refresh-manifest: codesign rewrites the stretch library, so its `.sha256` (which the engine checks before it
loads the library) and the manifest are written again from the signed bytes.

The PEP 508 marker reader and the requirements helpers are bundle-win-engine.py's (imported from beside this
file), with the markers of Apple silicon CPython: uv is handed pins without markers and with their hashes.

Usage:
  scripts/bundle-mac-engine.py --out DIR [--ml-extra all-ml|ml-mlx|ml-onnx|none] [--python-dir DIR]
                               [--python-version 3.12] [--ffmpeg PATH [--require-custom-ffmpeg]]
                               [--stretch-prebuilt PATH | --no-stretch] [--skip-install] [--run-smoke] [--dry-run]
  scripts/bundle-mac-engine.py --refresh-manifest DIR
  scripts/bundle-mac-engine.py --verify DIR [--run-smoke]
  scripts/bundle-mac-engine.py --list-macho DIR
  scripts/bundle-mac-engine.py --check-exports

  --out DIR             make the bundle there (a folder that is empty, absent, or an earlier bundle)
  --ml-extra            which of engine/pyproject.toml's AI extras goes in (default all-ml: MLX and ONNX Runtime)
  --python-dir DIR      a macOS arm64 python-build-standalone folder (bin/python3 inside); without it,
                        `uv python install cpython-<version>-macos-aarch64-none` into a temp folder
  --ffmpeg PATH         ship this ffmpeg (scripts/build-lgpl-ffmpeg-mac.sh's LGPL arm64 build) instead of
                        imageio-ffmpeg's. Without it the bundle falls back to imageio-ffmpeg's build, a GPL build:
                        a warning is printed and the manifest records `ffmpeg_custom: false`, `ffmpeg_license: GPL`.
                        Its licence is read from `<ffmpeg> -version` (and the licence string compiled into it)
  --require-custom-ffmpeg
                        refuse to build without --ffmpeg, or with an ffmpeg that is not LGPL-2.1+ (configured with
                        --enable-gpl or --enable-nonfree, or whose licence cannot be read): for a public release
  --stretch-prebuilt    a library `python -m aftertake_engine._stretch_native` built for macOS arm64 (the file
                        or its folder); by default it is built here with the bundle's own Python and clang++
                        (Xcode command line tools), for macOS 15.0 and later
  --no-stretch          ship no stretch library (the engine then stretches without formant preservation)
  --skip-install        the Python folder already holds the engine and its dependencies: copy, don't install
  --refresh-manifest    after codesign: write each stretch library's .sha256 from its signed bytes, hash again
  --verify DIR          check a bundle: layout, no pyvenv.cfg, no link out of it, one ffmpeg, the launchers and
                        their mode, the manifest's hashes, the stretch library's name and checksum, every Mach-O
                        file arm64 for macOS <= 15.0 linking only the system or itself, THIRD_PARTY_PYTHON.md
                        naming every package and every package carrying its licence file. Non-zero on any fault
  --run-smoke           run the bundle's Python as the app would, with no uv and no repo on PATH or in the
                        environment and a fresh HOME: installed not editable, the projects folder, ffmpeg, the
                        native stretch, the chosen extra's imports, both launchers; nothing written into it
  --list-macho DIR      print the Mach-O files codesign has to sign (executables, libraries, bundles), NUL-ended
  --check-exports       `uv export` for every extra against engine/uv.lock; writes nothing
  --dry-run             print what a build would do and write nothing

Runs on Python 3.9+, standard library only; needs uv for building and for --check-exports.
"""
from __future__ import annotations

import argparse
import errno
import importlib.util
import json
import os
import platform
import re
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ENGINE = ROOT / "engine"
PKG = ENGINE / "src" / "aftertake_engine"


def _load_win_helpers():
    path = Path(__file__).resolve().with_name("bundle-win-engine.py")
    spec = importlib.util.spec_from_file_location("_aftertake_bundle_win_engine", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


_win = _load_win_helpers()
Problem = _win.Problem
sha256 = _win.sha256


def retry_eperm(func, *args, tries: int = 60, **kwargs):
    """macOS refuses a change inside a folder named *.app with EPERM for a moment, now and then, while it looks at
    the bundle (seen here: about 50 ms): wait and try again."""
    for attempt in range(tries):
        try:
            return func(*args, **kwargs)
        except PermissionError as e:
            if e.errno != errno.EPERM or attempt == tries - 1:
                raise
            time.sleep(0.05)


def write_bytes_atomic(path: Path, data: bytes) -> None:
    """bundle-win-engine.py's atomic write, tried again while macOS holds a *.app bundle (retry_eperm)."""
    retry_eperm(_win.write_bytes_atomic, path, data)


rmtree = _win.rmtree
run = _win.run
find_uv = _win.find_uv
engine_version = _win.engine_version
now_utc = _win.now_utc
pins = _win.pins
requirement_blocks = _win.requirement_blocks
marker_holds = _win.marker_holds
installed_names = _win.installed_names
_canonical = _win._canonical
export_cmd = _win.export_cmd
export_requirements = _win.export_requirements
engine_source_copy = _win.engine_source_copy
stretch_abi = _win.stretch_abi
stretch_digest = _win.stretch_digest

TARGET = "darwin-arm64"
PYTHON_PLATFORM = "aarch64-apple-darwin"
DEPLOYMENT_TARGET = "15.0"                  # the app's LSMinimumSystemVersion (scripts/build-app.sh)
EXTRAS = ("all-ml", "ml-mlx", "ml-onnx", "none")
MANIFEST = "bundle-manifest.json"
NOTICES = "THIRD_PARTY_PYTHON.md"
FFMPEG_LGPL = "LGPL-2.1+"
PY = "python"
PYTHON3 = "python/bin/python3"
FFMPEG = "ffmpeg"
STRETCH_PLATFORM = "darwin-arm64"           # _stretch_native.prebuilt_path(): <sys.platform>-<arch>
# what python3 is given after its flags. -I ignores PYTHON* variables, so UTF-8 mode, unbuffered output and no
# .pyc writes into the signed app are asked for with flags (-X utf8 -u -B); the variables are set as well for
# the processes the engine starts
PY_FLAGS = ("-I", "-X", "utf8", "-u", "-B")
LAUNCHERS = {
    "aftertake-engine": "-m aftertake_engine.cli",
    "aftertake-mcp": "-m aftertake_engine.cli mcp",
}
LAUNCHER_ENV = ("PYTHONUTF8=1", "PYTHONIOENCODING=utf-8", "PYTHONUNBUFFERED=1", "PYTHONNOUSERSITE=1",
                "PYTHONDONTWRITEBYTECODE=1")
LAUNCHER_UNSET = "unset PYTHONPATH PYTHONHOME VIRTUAL_ENV PYTHONSTARTUP PYTHONUSERBASE"
BASE_PINS = _win.BASE_PINS
EXTRA_WANT = {
    "all-ml": ("onnxruntime", "swift-f0", "mlx", "mlx-audio-separator", "demucs-mlx", "huggingface-hub"),
    "ml-mlx": ("mlx", "mlx-audio-separator", "demucs-mlx", "huggingface-hub"),
    "ml-onnx": ("onnxruntime", "swift-f0", "huggingface-hub"),
    "none": (),
}
EXTRA_REFUSE = {
    "all-ml": ("onnxruntime-directml",),
    "ml-mlx": ("onnxruntime-directml", "onnxruntime"),
    "ml-onnx": ("onnxruntime-directml", "mlx"),
    "none": ("onnxruntime", "onnxruntime-directml", "mlx", "huggingface-hub"),
}
# what the smoke test imports for each extra (the modules the engine itself imports for them)
EXTRA_IMPORTS = {
    "all-ml": ("mlx.core", "mlx.nn", "mlx.utils", "demucs_mlx.apply_mlx", "demucs_mlx.mlx_convert",
               "mlx_audio_separator.separator.models.roformer.loader",
               "mlx_audio_separator.separator.models.roformer.mel_band_roformer",
               "onnxruntime", "swift_f0", "huggingface_hub"),
    "ml-mlx": ("mlx.core", "mlx.nn", "mlx.utils", "demucs_mlx.apply_mlx", "demucs_mlx.mlx_convert",
               "mlx_audio_separator.separator.models.roformer.loader",
               "mlx_audio_separator.separator.models.roformer.mel_band_roformer", "huggingface_hub"),
    "ml-onnx": ("onnxruntime", "swift_f0", "huggingface_hub"),
    "none": (),
}
# the parts of python-build-standalone the engine never uses: Tcl/Tk, IDLE, pip and its installer, the tools in
# bin/ (their #! lines name the machine that built them) and what only building C extensions needs (a Mach-O
# object file among it, which codesign cannot sign)
TRIM = (
    re.compile(r"^bin/(?!python3(\.\d+)?$|python$)[^/]+$"),
    re.compile(r"^lib/(tcl|tk|itcl|thread)[^/]*(/|$)"),
    re.compile(r"^lib/libtcl[^/]*$"),
    re.compile(r"^lib/pkgconfig(/|$)"),
    re.compile(r"^lib/python3\.\d+/(tkinter|idlelib|turtledemo|ensurepip)(/|$)"),
    re.compile(r"^lib/python3\.\d+/config-[^/]+(/|$)"),
    re.compile(r"^lib/python3\.\d+/lib-dynload/_tkinter[^/]*$"),
    re.compile(r"^lib/python3\.\d+/site-packages/pip(-[^/]*)?(/|$)"),
    re.compile(r"^share(/|$)"),
)
# Apple silicon CPython's environment markers
MAC_MARKERS = {"os_name": "posix", "sys_platform": "darwin", "platform_system": "Darwin",
               "platform_machine": "arm64", "platform_python_implementation": "CPython",
               "implementation_name": "cpython"}
# variables that would make the bundle's Python or the engine look elsewhere; cleared for --run-smoke
SMOKE_DROP_PREFIXES = ("PYTHON", "AFTERTAKE_", "UV_", "CONDA", "PIP_", "IMAGEIO_FFMPEG")
SMOKE_DROP = ("VIRTUAL_ENV", "UV", "DYLD_LIBRARY_PATH", "DYLD_FALLBACK_LIBRARY_PATH", "DYLD_INSERT_LIBRARIES",
              "DYLD_FRAMEWORK_PATH", "HF_HOME", "HF_HUB_CACHE", "XDG_CACHE_HOME")

# -- Mach-O ----------------------------------------------------------------------------------------------
CPU_ARM64 = 0x0100000C
LC_LOAD_DYLIBS = {0x0C: "load", 0x80000018: "weak", 0x8000001F: "reexport", 0x80000023: "upward",
                  0x20: "lazy"}
LC_BUILD_VERSION, LC_VERSION_MIN_MACOSX = 0x32, 0x24
MH_SIGNABLE = {2: "executable", 6: "dylib", 8: "bundle"}
SYSTEM_PREFIXES = ("/usr/lib/", "/System/Library/", "@rpath/", "@loader_path/", "@executable_path/")


THIN_MAGICS = (b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe")
FAT_MAGICS = (b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf")


def macho_info(path: Path) -> dict | None:
    """What a Mach-O file is: {"archs", "filetype", "minos" (arm64 slice), "dylibs" [(kind, name)]}, or None
    when the file is not Mach-O. Only the headers and load commands are read (a library can be 100 MB)."""
    try:
        with open(path, "rb") as f:
            head = f.read(8)
            if len(head) < 8:
                return None
            magic = head[:4]
            if magic in THIN_MAGICS:
                slices = [(struct.unpack_from("<I", head, 4)[0], 0)]
            elif magic in FAT_MAGICS:
                count = struct.unpack_from(">I", head, 4)[0]
                if not 0 < count < 20:                      # 0xCAFEBABE is also a Java class file
                    return None
                wide = magic == FAT_MAGICS[1]
                size = 32 if wide else 20
                table = f.read(count * size)
                slices = []
                for i in range(count):
                    if wide:
                        cpu, _sub, off, _len = struct.unpack_from(">IIQQ", table, i * size)
                    else:
                        cpu, _sub, off, _len = struct.unpack_from(">IIII", table, i * size)
                    slices.append((cpu, off))
            else:
                return None
            info = {"archs": [cpu for cpu, _ in slices], "filetype": None, "minos": None, "dylibs": []}
            arm = next((off for cpu, off in slices if cpu == CPU_ARM64), None)
            if arm is None:
                return info
            f.seek(arm)
            header = f.read(32)
            if len(header) < 32 or header[:4] != THIN_MAGICS[0]:
                return info
            _magic, _cpu, _sub, filetype, ncmds, sizeofcmds, _flags, _res = struct.unpack_from("<IIIIIIII", header)
            info["filetype"] = filetype
            cmds = f.read(sizeofcmds)
    except (OSError, struct.error):
        return None
    at = 0
    for _ in range(ncmds):
        if at + 8 > len(cmds):
            break
        cmd, size = struct.unpack_from("<II", cmds, at)
        if size < 8 or at + size > len(cmds):
            break
        if cmd == LC_BUILD_VERSION and info["minos"] is None:
            info["minos"] = struct.unpack_from("<I", cmds, at + 12)[0]
        elif cmd == LC_VERSION_MIN_MACOSX and info["minos"] is None:
            info["minos"] = struct.unpack_from("<I", cmds, at + 8)[0]
        elif cmd in LC_LOAD_DYLIBS:
            off = struct.unpack_from("<I", cmds, at + 8)[0]
            raw = cmds[at + off:at + size].split(b"\0", 1)[0]
            info["dylibs"].append((LC_LOAD_DYLIBS[cmd], raw.decode("utf-8", "replace")))
        at += size
    return info


def version_tuple(packed: int) -> tuple[int, int]:
    return packed >> 16, (packed >> 8) & 0xFF


def _deployment() -> tuple[int, int]:
    major, minor = DEPLOYMENT_TARGET.split(".")
    return int(major), int(minor)


def is_link(path: Path) -> bool:
    try:
        return stat.S_ISLNK(os.lstat(path).st_mode)
    except OSError:
        return False


def walk_files(top: Path):
    """Every regular file under `top` (links are not followed and not returned)."""
    for here, dirs, files in os.walk(top):
        base = Path(here)
        dirs[:] = [d for d in dirs if not is_link(base / d)]
        for name in files:
            path = base / name
            if not is_link(path):
                yield path


def list_macho(out: Path) -> list[Path]:
    """The files codesign signs: Mach-O executables, libraries and bundles, deepest first."""
    found = [p for p in walk_files(out) if (i := macho_info(p)) and i["filetype"] in MH_SIGNABLE]
    return sorted(found, key=lambda p: (-len(p.parts), str(p)))


# -- the layout ------------------------------------------------------------------------------------------
def python_minor(py: Path) -> str | None:
    """X.Y of a Python folder: include/python3.Y/patchlevel.h, else lib/python3.Y."""
    for header in sorted(py.glob("include/python3.*/patchlevel.h")):
        m = re.search(r'#define\s+PY_VERSION\s+"(\d+)\.(\d+)', header.read_text(encoding="utf-8", errors="replace"))
        if m:
            return f"{m[1]}.{m[2]}"
    libs = sorted(p.name[len("python"):] for p in py.glob("lib/python3.*") if p.is_dir()
                  and re.fullmatch(r"python3\.\d+", p.name))
    return libs[0] if len(libs) == 1 else None


def python_version(py: Path) -> str | None:
    for header in sorted(py.glob("include/python3.*/patchlevel.h")):
        m = re.search(r'#define\s+PY_VERSION\s+"(\d+\.\d+\.\d+)', header.read_text(encoding="utf-8", errors="replace"))
        if m:
            return m[1]
    return python_minor(py)


def site_rel(minor: str) -> str:
    return f"{PY}/lib/python{minor}/site-packages"


def stretch_dir_rel(minor: str) -> str:
    return f"{site_rel(minor)}/aftertake_engine/_native/prebuilt/{STRETCH_PLATFORM}"


def stretch_name(pkg: Path = PKG) -> str:
    """The name aftertake_engine._stretch_native.prebuilt_path() computes on macOS."""
    return f"aftertake_stretch-{stretch_abi(pkg)}-{stretch_digest(pkg / '_native')}.dylib"


def bundle_minor(out: Path) -> str | None:
    found = sorted(p.parent.name[len("python"):] for p in (out / PY / "lib").glob("python3.*/site-packages")
                   if p.is_dir())
    return found[0] if len(found) == 1 else None


def real_python_rel(out: Path, minor: str | None = None) -> str | None:
    minor = minor or bundle_minor(out)
    if not minor:
        return None
    rel = f"{PY}/bin/python{minor}"
    return rel if (out / rel).is_file() and not is_link(out / rel) else None


def stretch_files(out: Path) -> list[str]:
    minor = bundle_minor(out)
    folder = out / stretch_dir_rel(minor) if minor else None
    if folder is None or not folder.is_dir():
        return []
    return sorted(f"{stretch_dir_rel(minor)}/{p.name}" for p in folder.glob("aftertake_stretch-*"))


def recorded(out: Path) -> list[str]:
    """The files whose hash the manifest keeps: the Python, ffmpeg, the launchers, the stretch library."""
    keys = [rel for rel in (real_python_rel(out), FFMPEG, *LAUNCHERS) if rel and (out / rel).is_file()]
    return keys + stretch_files(out)


# -- the requirements --------------------------------------------------------------------------------------
def marker_env(python_version: str) -> dict[str, str]:
    full = python_version if python_version.count(".") >= 2 else python_version + ".0"
    return {**MAC_MARKERS, "python_version": ".".join(full.split(".")[:2]), "python_full_version": full,
            "implementation_version": full}


def mac_requirements(text: str, python_version: str) -> tuple[str, list[str], list[str]]:
    """The pins that apply on Apple silicon CPython, without their markers and with their hashes, as a
    requirements.txt; the names kept; the names left out by their markers."""
    env, out, kept, dropped = marker_env(python_version), [], [], []
    for name, spec, marker, hashes in requirement_blocks(text):
        if marker is not None and not marker_holds(marker, env):
            dropped.append(name)
            continue
        kept.append(name)
        out.append(" \\\n    ".join([spec] + hashes))
    return "\n".join(out) + "\n", kept, dropped


def check_requirements(text: str, extra: str) -> list[str]:
    p, problems = pins(text), []
    if not p:
        return [f"{extra}: no pinned requirement"]
    problems += [f"{extra}: {n} is not pinned" for n in BASE_PINS if n not in p]
    if "aftertake-engine" in p or re.search(r"^\s*-e\s", text, re.M) or "file://" in text:
        problems.append(f"{extra}: the project itself or an editable path is in the export")
    lines = [line for line in text.splitlines() if line and not line[0].isspace() and "==" in line
             and not line.startswith("#")]
    unhashed = [line.split("==")[0] for line in lines if not line.rstrip().endswith("\\")]
    if unhashed or "--hash=sha256:" not in text:
        problems.append(f"{extra}: {len(unhashed)} of {len(lines)} pins have no hash ({', '.join(unhashed[:5])})")
    if len(lines) != len(p):
        problems.append(f"{extra}: a package is pinned twice")
    problems += [f"{extra}: {n} is missing" for n in EXTRA_WANT[extra] if n not in p]
    problems += [f"{extra}: {n} should not be there" for n in EXTRA_REFUSE[extra] if n in p]
    try:
        _, kept, _ = mac_requirements(text, "3.12")
    except Problem as e:
        return problems + [f"{extra}: {e}"]
    problems += [f"{extra}: {n} is pinned but its marker leaves it out on macOS arm64"
                 for n in EXTRA_WANT[extra] + BASE_PINS if n in p and n not in kept]
    return problems


def check_exports(uv: str) -> int:
    problems, lines = [], []
    for extra in EXTRAS:
        try:
            text = export_requirements(uv, extra)
        except Problem as e:
            problems.append(str(e))
            continue
        more = check_requirements(text, extra)
        problems += more
        try:
            kept = len(mac_requirements(text, "3.12")[1])
        except Problem:
            kept = 0
        lines.append(f"{extra}: {len(pins(text))} pins ({kept} on macOS arm64), hashed{' (problems)' if more else ''}")
    for p in problems:
        print(p, file=sys.stderr)
    log(f"uv export for {', '.join(EXTRAS)} from engine/uv.lock: {len(problems)} problems; nothing written")
    for line in lines:
        log("  " + line)
    return 1 if problems else 0


# -- helpers -----------------------------------------------------------------------------------------------
def log(msg: str) -> None:
    print(msg, flush=True)


def build_env(**more: str) -> dict[str, str]:
    """This process's environment for the build tools, with the deployment target of the app."""
    env = {k: v for k, v in os.environ.items() if k not in ("PYTHONPATH", "PYTHONHOME", "VIRTUAL_ENV")}
    env["MACOSX_DEPLOYMENT_TARGET"] = DEPLOYMENT_TARGET
    env.update(more)
    return env


def normalize_modes(out: Path) -> None:
    """0755 for folders and programs, 0644 for the rest: nothing group- or world-writable (the engine loads a
    library only from such a file, _os.trusted_file), everything readable by any account of the Mac."""
    for here, dirs, files in os.walk(out):
        base = Path(here)
        for name in dirs:
            if not is_link(base / name):
                os.chmod(base / name, 0o755)
        for name in files:
            path = base / name
            if is_link(path):
                continue
            mode = os.lstat(path).st_mode
            os.chmod(path, 0o755 if mode & 0o111 else 0o644)
    os.chmod(out, 0o755)


def fetch_python(uv: str, version: str, into: Path) -> Path:
    """A macOS arm64 python-build-standalone through uv: the one uv already installed for itself when there is
    one (only copied from, never changed), else `uv python install` into a folder of its own."""
    key = f"cpython-{version}-macos-aarch64-none"
    found = run([uv, "python", "find", "--managed-python", "--no-python-downloads", key], capture=True, check=False,
                env=build_env())
    if found.returncode == 0 and found.stdout.strip():
        folder = Path(found.stdout.strip().splitlines()[-1]).resolve().parent.parent
        if (folder / "bin" / "python3").exists() and not (folder / "pyvenv.cfg").exists() \
                and re.match(r"cpython-\d+\.\d+\.\d+-macos-aarch64-none$", folder.name):
            log(f"   uv's own {folder.name} (copied, not changed)")
            return folder
    run([uv, "python", "install", key, "--install-dir", into, "--no-bin"], env=build_env())
    found = sorted({p.parent.parent.resolve() for p in into.glob("*/bin/python3") if p.exists()})
    if len(found) != 1:
        raise Problem(f"uv python install left {len(found)} Pythons in {into}")
    return found[0]


def _trimmed(rel: str) -> bool:
    return any(rx.search(rel) for rx in TRIM)


def copy_python(src: Path, dst: Path) -> list[str]:
    """Copy the Python folder without pyvenv.cfg, the parts in TRIM, and links that leave the folder (a link
    inside it, as bin/python3 -> python3.12, moves with it). What was left out, as relative paths."""
    if not (src / "bin" / "python3").exists():
        raise Problem(f"{src} has no bin/python3: not a macOS Python folder")
    if (src / "pyvenv.cfg").is_file():
        log(f"note: {src} is a virtual environment; its pyvenv.cfg stays behind (copy a base Python instead)")
    src_real = src.resolve()
    left_out: list[str] = []
    for here, dirs, files in os.walk(src):
        base = Path(here)
        rel_base = base.relative_to(src)
        for d in list(dirs):
            rel = (rel_base / d).as_posix()
            if _trimmed(rel) or is_link(base / d):
                dirs.remove(d)
                left_out.append(rel + "/")
        (dst / rel_base).mkdir(parents=True, exist_ok=True)
        for name in files:
            path = base / name
            rel = (rel_base / name).as_posix()
            if name == "pyvenv.cfg" or _trimmed(rel):
                left_out.append(rel)
                continue
            if is_link(path):
                target = os.readlink(path)
                inside = not os.path.isabs(target) and src_real in (path.parent.resolve() / target).resolve().parents
                if inside and (path.parent / target).exists():
                    os.symlink(target, dst / rel)
                else:
                    left_out.append(rel)
                continue
            shutil.copy2(path, dst / rel)
    minor = python_minor(dst)
    if not minor or not (dst / "bin" / f"python{minor}").is_file():
        raise Problem(f"{src}: no bin/python3.X program to run")
    if not (dst / "bin" / "python3").exists():
        os.symlink(f"python{minor}", dst / "bin" / "python3")
    return left_out


def pip_install_cmd(uv: str, site: Path, pyver: str) -> list:
    return [uv, "pip", "install", "--target", site, "--python-platform", PYTHON_PLATFORM, "--python-version", pyver,
            "--no-deps"]


def install(uv: str, out: Path, extra: str, pyver: str, work: Path) -> int:
    """The lock's pins (macOS arm64 wheels only, hashes checked), then aftertake-engine, not editable."""
    minor = ".".join(pyver.split(".")[:2])
    site = out / site_rel(minor)
    site.mkdir(parents=True, exist_ok=True)
    before = {p.name for p in site.iterdir()}
    text = export_requirements(uv, extra)
    problems = check_requirements(text, extra)
    if problems:
        raise Problem("; ".join(problems))
    reqs, kept, dropped = mac_requirements(text, pyver)
    log(f"   {len(kept)} of {len(kept) + len(dropped)} pins apply on macOS arm64"
        + (f" (left out by their markers: {', '.join(dropped)})" if dropped else ""))
    req = work / f"requirements-{extra}-{TARGET}.txt"
    with open(req, "w", encoding="utf-8", newline="\n") as f:
        f.write(reqs)
    env = build_env()
    run(pip_install_cmd(uv, site, minor) + ["--only-binary", ":all:", "--require-hashes", "-r", req], env=env)
    run(pip_install_cmd(uv, site, minor) + ["--no-editable", engine_source_copy(work / "src")], env=env)
    # --target puts console scripts in <target>/bin, each naming the Python of the machine that built it: the
    # app never runs them (the launchers do), so they go
    for name in ("bin", "Scripts"):
        if name not in before and (site / name).is_dir():
            rmtree(site / name)
    missing = sorted({_canonical(n) for n in kept} - installed_names(site))
    if missing or "aftertake-engine" not in installed_names(site):
        raise Problem(f"not installed: {', '.join(missing) or 'aftertake-engine'}")
    return len(kept)


def compile_bytecode(out: Path) -> tuple[int, list[str]]:
    """Every .py under python/lib compiled to an unchecked-hash .pyc with the bundle's own Python: read as it
    is, never checked against the source's time, never written again. The files that do not compile (test data
    written to fail) are reported; Python reads those from source when imported."""
    python = out / PYTHON3
    r = run([python, *PY_FLAGS[:1], "-m", "compileall", "-q", "-f", "-j", "0", "--invalidation-mode",
             "unchecked-hash", out / PY / "lib"], capture=True, check=False, env=build_env(), cwd=out)
    failed = sorted(set(re.findall(r"^\*\*\* Error compiling '([^']+)'", r.stdout, re.M)))
    count = sum(1 for _ in (out / PY / "lib").rglob("*.pyc"))
    return count, [str(Path(f).relative_to(out)) if f.startswith(str(out)) else f for f in failed]


# -- the parts -----------------------------------------------------------------------------------------------
FFMPEG_FALLBACK_WARNING = (
    "warning: no --ffmpeg given: shipping imageio-ffmpeg's ffmpeg, which may be a GPL build (its licence then "
    "covers the app). For a public release, pass --ffmpeg PATH to a pinned LGPL arm64 build and "
    "--require-custom-ffmpeg; the manifest records ffmpeg_source and ffmpeg_custom: false.")


def require_custom_ffmpeg(args) -> None:
    if getattr(args, "require_custom_ffmpeg", False) and not args.ffmpeg:
        raise Problem("--require-custom-ffmpeg: pass --ffmpeg PATH (a pinned LGPL ffmpeg for macOS arm64); "
                      "imageio-ffmpeg's build is not shipped in a release bundle")


def _is_arm64_program(path: Path) -> bool:
    info = macho_info(path)
    return bool(info and CPU_ARM64 in info["archs"] and info["filetype"] == 2)


def place_ffmpeg(out: Path, custom: Path | None, minor: str) -> str:
    """One ffmpeg, at <out>/ffmpeg: imageio-ffmpeg's moved there (not copied), or `custom` copied there with
    imageio-ffmpeg's deleted. Where it came from."""
    target = out / FFMPEG
    binaries = out / site_rel(minor) / "imageio_ffmpeg" / "binaries"
    found = sorted(p for p in binaries.glob("ffmpeg*") if p.is_file()) if binaries.is_dir() else []
    if custom is not None:
        if not custom.is_file() or not _is_arm64_program(custom):
            raise Problem(f"--ffmpeg {custom}: not a macOS arm64 program")
        shutil.copy2(custom, target)
        source = f"--ffmpeg {custom.name}"
    else:
        if len(found) != 1:
            raise Problem(f"imageio_ffmpeg/binaries holds {[p.name for p in found] or 'no ffmpeg'}; pass --ffmpeg")
        if not _is_arm64_program(found[0]):
            raise Problem(f"{found[0].name} is not a macOS arm64 program (installed for another platform?)")
        target.unlink(missing_ok=True)
        shutil.move(str(found[0]), str(target))
        source = f"imageio-ffmpeg {found[0].name}"
    for p in found:
        p.unlink(missing_ok=True)
    os.chmod(target, 0o755)
    return source


FFMPEG_NOTICES = "licenses/ffmpeg"     # the given ffmpeg's licence texts and BUILDINFO.json, in the bundle


def ffmpeg_notice_sources(custom: Path) -> list[Path]:
    """The licence texts and BUILDINFO.json scripts/build-lgpl-ffmpeg-mac.sh leaves beside <out>/bin/ffmpeg
    (<out>/share/licenses/*, <out>/BUILDINFO.json); empty when the program was not built that way."""
    top = custom.resolve().parent.parent
    texts = sorted(p for p in (top / "share" / "licenses").glob("*") if p.is_file()) \
        if (top / "share" / "licenses").is_dir() else []
    info = top / "BUILDINFO.json"
    return [*texts, info] if texts and info.is_file() else []


def _missing_ffmpeg_notices(custom: Path) -> str:
    return (f"--ffmpeg {custom}: no share/licenses/ and BUILDINFO.json beside its bin/ folder (an LGPL ffmpeg "
            "ships with its licence text and source record; build it with scripts/build-lgpl-ffmpeg-mac.sh)")


def place_ffmpeg_notices(out: Path, custom: Path | None, license_: str, required: bool) -> list[str]:
    """Copy a given LGPL ffmpeg's licence texts and build record (source URLs, SHA-256, configure line) into
    <out>/licenses/ffmpeg: the LGPL asks that its text and the way to the source go with the program. A release
    (`required`) refuses an LGPL ffmpeg without them. The names copied."""
    if custom is None or license_ not in ("LGPL-2.1+", "LGPL-3.0+"):
        return []
    sources = ffmpeg_notice_sources(custom)
    if not sources:
        msg = _missing_ffmpeg_notices(custom)
        if required:
            raise Problem(msg)
        print(f"warning: {msg}", file=sys.stderr)
        return []
    dest = out / FFMPEG_NOTICES
    dest.mkdir(parents=True, exist_ok=True)
    for src in sources:
        shutil.copy2(src, dest / src.name)
        os.chmod(dest / src.name, 0o644)
    return [src.name for src in sources]


def ffmpeg_info(path: Path) -> dict:
    """What an ffmpeg is: {"version", "configuration", "license"}. `<ffmpeg> -hide_banner -version` gives the
    version and the configure line; the licence comes from that line (--enable-gpl, --enable-nonfree,
    --enable-version3) and from the licence string every FFmpeg library compiles in ("LGPL version 2.1 or
    later", "GPL version 2 or later", "nonfree and unredistributable"), which is read from the file's bytes,
    so a program that cannot run here is still judged. `license`: LGPL-2.1+, LGPL-3.0+, GPL, nonfree, unknown."""
    version = configuration = None
    try:
        r = subprocess.run([str(path), "-hide_banner", "-version"], capture_output=True, text=True, timeout=60,
                           env={"PATH": "/usr/bin:/bin", "LC_ALL": "C"}, stdin=subprocess.DEVNULL)
        if r.returncode == 0:
            m = re.search(r"^ffmpeg version (\S+)", r.stdout, re.M)
            version = m.group(1) if m else None
            m = re.search(r"^configuration:(.*)$", r.stdout, re.M)
            configuration = m.group(1).strip() if m else None
    except (OSError, subprocess.SubprocessError):
        pass
    try:
        data = path.read_bytes()
    except OSError:
        data = b""
    if configuration is None:      # the configure line is compiled in as one string of options
        found = [m.group(0).decode("ascii", "replace") for m in re.finditer(rb"--[a-z][\x20-\x7e]{2,}", data)
                 if b"able-" in m.group(0)]
        configuration = max(found, key=len) if found else None
    cfg = f" {configuration or ''} "
    if " --enable-nonfree " in cfg or b"nonfree and unredistributable" in data:
        license_ = "nonfree"
    elif " --enable-gpl " in cfg or re.search(rb"(?<!L)GPL version [23] or later", data):
        license_ = "GPL"
    elif " --enable-version3 " in cfg or b"LGPL version 3 or later" in data:
        license_ = "LGPL-3.0+"
    elif b"LGPL version 2.1 or later" in data:
        license_ = FFMPEG_LGPL
    else:
        license_ = "unknown"
    return {"version": version, "configuration": configuration, "license": license_}


def check_ffmpeg_license(info: dict, path: Path, required: bool) -> None:
    """--require-custom-ffmpeg ships only an LGPL-2.1+ ffmpeg: one configured with --enable-gpl or
    --enable-nonfree, or whose licence cannot be read, is refused before anything is built. Without it a GPL
    or unreadable licence is a warning."""
    if info["license"] == FFMPEG_LGPL:
        return
    what = (f"{path}: ffmpeg licence {info['license']}"
            + (f" (configuration: {info['configuration']})" if info.get("configuration") else ""))
    if required:
        raise Problem(f"--require-custom-ffmpeg: {what}; a release ships an LGPL-2.1+ build "
                      "(scripts/build-lgpl-ffmpeg-mac.sh: --disable-gpl --disable-nonfree)")
    print(f"warning: {what}: shipping it puts the bundle under that licence's terms", file=sys.stderr)


def git_state(root: Path = ROOT) -> dict:
    """The commit the bundle is made from and whether the tree had changes (the research notes RESEARCH*, never
    part of the app, are not counted). None for both outside a git checkout."""
    try:
        commit = subprocess.run(["git", "-C", str(root), "rev-parse", "HEAD"], capture_output=True, text=True,
                                timeout=30, check=True).stdout.strip()
        status = subprocess.run(["git", "-C", str(root), "status", "--porcelain", "--", ".", ":(exclude)RESEARCH*"],
                                capture_output=True, text=True, timeout=60, check=True).stdout
    except (OSError, subprocess.SubprocessError):
        return {"git_commit": None, "git_dirty": None}
    return {"git_commit": commit or None, "git_dirty": bool(status.strip())}


# -- the Python packages' licences (THIRD_PARTY_PYTHON.md) -------------------------------------------------------
LICENSE_NAME = re.compile(r"^(licen[cs]e|copying|notice|copyright|authors|thirdpartynotices|third_party_notices)"
                          r"([._-].*)?$", re.I)
APACHE_TEXT = (b"Apache License", b"Version 2.0, January 2004")
# packages that carry no licence file of their own and what stands in for it
OWN_PACKAGE = "aftertake-engine"


def _metadata(dist: Path):
    from email.parser import HeaderParser

    try:
        return HeaderParser().parsestr((dist / "METADATA").read_text(encoding="utf-8", errors="replace"))
    except OSError:
        return None


def _license_of(meta) -> str:
    if meta is None:
        return "UNKNOWN"
    if meta.get("License-Expression"):
        return " ".join(meta["License-Expression"].split())
    text = (meta.get("License") or "").strip()
    if text and "\n" not in text and len(text) <= 80 and text.upper() != "UNKNOWN":
        return text
    classifiers = [c.split("::")[-1].strip() for c in meta.get_all("Classifier") or [] if c.startswith("License ::")]
    if classifiers:
        return "; ".join(dict.fromkeys(classifiers))
    return text.splitlines()[0][:80] if text and text.upper() != "UNKNOWN" else "UNKNOWN"


def _top_levels(dist: Path) -> list[str]:
    names: list[str] = []
    top = dist / "top_level.txt"
    if top.is_file():
        names = [n.strip() for n in top.read_text(encoding="utf-8", errors="replace").split() if n.strip()]
    elif (dist / "RECORD").is_file():
        for line in (dist / "RECORD").read_text(encoding="utf-8", errors="replace").splitlines():
            first = line.split(",", 1)[0].split("/", 1)[0]
            if first and not first.endswith((".dist-info", ".data")) and first not in names and first != "..":
                names.append(first.removesuffix(".py"))
    return names


def python_packages(out: Path, minor: str) -> list[dict]:
    """Every installed distribution in the bundle's site-packages: name, version, licence, licence files (in its
    .dist-info, its licenses/ folder, and beside its top-level packages), as paths relative to the bundle."""
    site = out / site_rel(minor)
    found = []
    for dist in sorted(site.glob("*.dist-info")) if site.is_dir() else []:
        meta = _metadata(dist)
        name = (meta.get("Name") if meta else None) or dist.name.split("-")[0]
        version = (meta.get("Version") if meta else None) or dist.name[:-len(".dist-info")].split("-")[-1]
        files: set[Path] = set()
        for declared in (meta.get_all("License-File") or []) if meta else []:
            for cand in (dist / "licenses" / declared, dist / declared):
                if cand.is_file():
                    files.add(cand)
        for p in dist.rglob("*"):
            if p.is_file() and (LICENSE_NAME.match(p.name) or "licenses" in p.relative_to(dist).parts[:-1]):
                files.add(p)
        for top in _top_levels(dist):
            folder = site / top
            if not folder.is_dir():
                continue
            for p in folder.iterdir():
                if p.is_file() and LICENSE_NAME.match(p.name):
                    files.add(p)
                elif p.is_dir() and p.name.lower() in ("licenses", "license", "licences"):
                    files.update(q for q in p.rglob("*") if q.is_file())
        found.append({"name": name, "version": version, "license": _license_of(meta),
                      "files": sorted(f.relative_to(out).as_posix() for f in files)})
    return found


def _apache_text(out: Path, packages: list[dict]) -> str | None:
    for pkg in packages:
        for rel in pkg["files"]:
            try:
                head = (out / rel).read_bytes()[:4096]
            except OSError:
                continue
            if all(t in head for t in APACHE_TEXT):
                return rel
    return None


def _is_apache(license_: str) -> bool:
    return "apache" in license_.lower()


def license_fallback(pkg: dict, apache: str | None) -> str | None:
    """What stands for a package's missing licence file, or None when nothing does (a --verify fault)."""
    if pkg["files"]:
        return None
    if _canonical(pkg["name"]) == OWN_PACKAGE:
        return "AfterTake's own engine: MIT, the LICENSE file in AfterTake.app/Contents/Resources"
    if _is_apache(pkg["license"]) and apache:
        return f"the wheel ships no licence file; the Apache License 2.0 text is {apache}"
    return None


def third_party_problems(out: Path, minor: str) -> list[str]:
    packages = python_packages(out, minor)
    problems = []
    apache = _apache_text(out, packages)
    for pkg in packages:
        if not pkg["files"] and license_fallback(pkg, apache) is None:
            problems.append(f"{pkg['name']} {pkg['version']} ({pkg['license']}): no licence file in the bundle")
    cpython = out / PY / "lib" / f"python{minor}" / "LICENSE.txt"
    if not cpython.is_file():
        problems.append(f"{cpython.relative_to(out).as_posix()}: CPython's licence is missing")
    mlx_audio = out / site_rel(minor) / "mlx_audio_io"
    if mlx_audio.is_dir():
        for rel in ("THIRD_PARTY_NOTICES.md", "licenses/libsoxr/COPYING.LGPL", "licenses/lame/COPYING"):
            if not (mlx_audio / rel).is_file():
                problems.append(f"mlx_audio_io/{rel}: missing (libsoxr and LAME are LGPL: their text must ship)")
    notices = out / NOTICES
    if not notices.is_file():
        problems.append(f"missing: {NOTICES}")
    else:
        text = notices.read_text(encoding="utf-8", errors="replace")
        for pkg in packages:
            if f"### {pkg['name']} {pkg['version']}" not in text:
                problems.append(f"{NOTICES}: {pkg['name']} {pkg['version']} is not listed (bundle changed since)")
    return problems


def write_third_party(out: Path, minor: str, pyver: str) -> int:
    """THIRD_PARTY_PYTHON.md from what is installed: CPython, mlx-audio-io's compiled-in libraries, every
    package. The number of packages listed."""
    packages = python_packages(out, minor)
    apache = _apache_text(out, packages)
    lines = [
        "# AfterTake engine: Python runtime and packages",
        "",
        "Made by scripts/bundle-mac-engine.py from the files in this bundle "
        "(AfterTake.app/Contents/Resources/engine). Paths are relative to that folder.",
        "",
        "## CPython",
        "",
        f"- CPython {pyver} (PSF-2.0), a relocatable build by python-build-standalone "
        "(https://github.com/astral-sh/python-build-standalone): the interpreter, its standard library and the "
        "libraries it links in statically (among them OpenSSL, libffi, zlib, bzip2, xz, SQLite, mpdecimal and "
        "expat, each under its own permissive licence).",
        f"- Licence: {PY}/lib/python{minor}/LICENSE.txt",
        "",
    ]
    buildinfo = out / FFMPEG_NOTICES / "BUILDINFO.json"
    if buildinfo.is_file():
        try:
            bi = json.loads(buildinfo.read_text(encoding="utf-8"))
        except ValueError:
            bi = {}
        ffi = bi.get("ffmpeg") or {}
        lines += [
            "## FFmpeg (the `ffmpeg` program in this folder)",
            "",
            f"- FFmpeg {ffi.get('version', '?')} — {bi.get('license', 'LGPL-2.1-or-later')}, built without GPL, "
            "nonfree or version3 parts by scripts/build-lgpl-ffmpeg-mac.sh. It runs as a separate program; "
            "nothing in AfterTake links to it.",
            f"- Source: {ffi.get('url', '?')} (SHA-256 {ffi.get('sha256', '?')})",
            f"- configure: {ffi.get('configure', '?')}",
        ]
        for lib in bi.get("static_libraries") or []:
            lines.append(f"- {lib.get('name')} {lib.get('version')} ({lib.get('license')}), linked in statically: "
                         f"{lib.get('url')} (SHA-256 {lib.get('sha256')})")
        texts = sorted(p.name for p in (out / FFMPEG_NOTICES).iterdir() if p.is_file())
        lines += [f"- Licence texts and build record: {FFMPEG_NOTICES}/ ({', '.join(texts)})",
                  "- To use a modified FFmpeg, replace this `ffmpeg` with your own build (the app's engine runs "
                  "whatever program is at this path; re-sign the app afterwards).", ""]
    mlx_audio = out / site_rel(minor) / "mlx_audio_io"
    if mlx_audio.is_dir():
        lines += [
            "## Compiled into mlx-audio-io",
            "",
            "- libsoxr (SoX Resampler) — LGPL-2.1-or-later: "
            f"{site_rel(minor)}/mlx_audio_io/licenses/libsoxr/",
            "- LAME 3.100 (libmp3lame) — LGPL-2.0-or-later: "
            f"{site_rel(minor)}/mlx_audio_io/licenses/lame/",
            "- minimp3 — CC0-1.0; DLPack — Apache-2.0",
            f"- The package's own notice: {site_rel(minor)}/mlx_audio_io/THIRD_PARTY_NOTICES.md; the source of every "
            "component compiled in is in mlx-audio-io's source distribution (src/vendor/), so the extension can be "
            "rebuilt against a modified copy.",
            "",
        ]
    lines += [f"## Python packages ({len(packages)})", ""]
    for pkg in packages:
        lines.append(f"### {pkg['name']} {pkg['version']}")
        lines.append("")
        lines.append(f"- Licence: {pkg['license']}")
        if pkg["files"]:
            lines += [f"- {rel}" for rel in pkg["files"]]
        else:
            lines.append(f"- {license_fallback(pkg, apache) or 'NO LICENCE FILE FOUND'}")
        lines.append("")
    write_bytes_atomic(out / NOTICES, ("\n".join(lines).rstrip("\n") + "\n").encode("utf-8"))
    os.chmod(out / NOTICES, 0o644)
    return len(packages)


def check_stretch_pair(lib: Path, expected: str) -> list[str]:
    problems = [f"{lib.name}: the engine looks for {expected} (built from other C++ sources or ABI)"] \
        if lib.name != expected else []
    sidecar = lib.with_name(lib.name + ".sha256")
    try:
        want = sidecar.read_text(encoding="utf-8").strip().lower()
    except OSError:
        return problems + [f"{sidecar.name} is missing: the engine loads a prebuilt library only with it"]
    if not re.fullmatch(r"[0-9a-f]{64}", want):
        problems.append(f"{sidecar.name} does not hold a SHA-256")
    elif sha256(lib) != want:
        problems.append(f"{lib.name}: its bytes do not match {sidecar.name}")
    info = macho_info(lib)
    if not info or CPU_ARM64 not in info["archs"] or info["filetype"] not in (6, 8):
        problems.append(f"{lib.name} is not a macOS arm64 library")
    return problems


def find_prebuilt(spec: Path) -> Path:
    expected = stretch_name()
    cand = spec / expected if spec.is_dir() else spec
    if not cand.is_file():
        there = sorted(p.name for p in spec.glob("aftertake_stretch-*.dylib")) if spec.is_dir() else []
        raise Problem(f"no {expected} at {spec} (there: {there or 'nothing'})")
    problems = check_stretch_pair(cand, expected)
    if problems:
        raise Problem("; ".join(problems))
    return cand


def place_stretch(out: Path, lib: Path, minor: str) -> None:
    folder = out / stretch_dir_rel(minor)
    folder.mkdir(parents=True, exist_ok=True)
    for old in folder.glob("aftertake_stretch-*"):
        old.unlink()
    for src in (lib, lib.with_name(lib.name + ".sha256")):
        shutil.copy2(src, folder / src.name)


def build_stretch(out: Path, minor: str, work: Path) -> Path:
    """Build the library with the bundle's own Python (`python -m aftertake_engine._stretch_native`), into its
    own package, for the app's deployment target. Needs clang++ here, never on the Mac that runs the app."""
    r = run([out / PYTHON3, "-I", "-B", "-m", "aftertake_engine._stretch_native"], capture=True, check=False,
            env=build_env(), cwd=work)
    if r.returncode != 0:
        raise Problem(f"building the native stretch library failed (Xcode command line tools?):\n"
                      f"{r.stdout[-2000:]}{r.stderr[-4000:]}")
    lib = out / stretch_dir_rel(minor) / stretch_name(out / site_rel(minor) / "aftertake_engine")
    problems = check_stretch_pair(lib, lib.name) if lib.is_file() else [f"{lib} was not made"]
    if problems:
        raise Problem("; ".join(problems))
    return lib


def write_sha256_sidecars(out: Path) -> list[str]:
    """Each stretch library's .sha256 from its bytes as they are now (after codesign rewrote them)."""
    written = []
    for rel in stretch_files(out):
        if rel.endswith(".dylib"):
            lib = out / rel
            write_bytes_atomic(lib.with_name(lib.name + ".sha256"), f"{sha256(lib)}\n".encode("ascii"))
            written.append(rel)
    return written


def launcher(args: str) -> bytes:
    """A POSIX sh script that starts the bundle's Python from wherever the folder is (followed through links to
    the script, so a link to it in ~/.local/bin works too). Every path is quoted: spaces and Hangul are fine."""
    lines = [
        "#!/bin/sh",
        "# Made by scripts/bundle-mac-engine.py. Starts AfterTake's engine with the Python bundled beside it.",
        'self=$0',
        'while [ -L "$self" ]; do',
        '    link=$(readlink -- "$self") || break',
        '    case $link in /*) self=$link ;; *) self=$(dirname -- "$self")/$link ;; esac',
        'done',
        'DIR=$(CDPATH= cd -- "$(dirname -- "$self")" && pwd -P) || exit 1',
        LAUNCHER_UNSET,
        *(f"export {env}" for env in LAUNCHER_ENV),
        f'exec "$DIR/{PYTHON3}" {" ".join(PY_FLAGS)} {args} "$@"',
    ]
    return ("\n".join(lines) + "\n").encode("ascii")


# -- the manifest ----------------------------------------------------------------------------------------
def write_manifest(out: Path, base: dict) -> dict:
    manifest = dict(base)
    manifest["files"] = {rel: {"sha256": sha256(out / rel), "size": (out / rel).stat().st_size}
                         for rel in recorded(out)}
    write_bytes_atomic(out / MANIFEST, (json.dumps(manifest, ensure_ascii=False, indent=2) + "\n").encode("utf-8"))
    os.chmod(out / MANIFEST, 0o644)
    return manifest


def refresh_manifest(out: Path) -> tuple[dict, list[str]]:
    try:
        old = json.loads((out / MANIFEST).read_text(encoding="utf-8"))
    except (OSError, ValueError) as e:
        raise Problem(f"{out / MANIFEST}: {e}") from e
    sidecars = write_sha256_sidecars(out)
    for rel in sidecars:
        os.chmod(out / (rel + ".sha256"), 0o644)
    base = {k: v for k, v in old.items() if k != "files"}
    base["refreshed_at_utc"] = now_utc()
    if old.get("stretch") and sidecars:
        base["stretch"] = {**old["stretch"], "sha256": sha256(out / sidecars[0])}
    return write_manifest(out, base), sidecars


# -- verify ----------------------------------------------------------------------------------------------
def verify(out: Path) -> list[str]:
    problems: list[str] = []
    if not out.is_dir():
        return [f"{out}: no such folder"]
    minor = bundle_minor(out)
    if minor is None:
        return [f"{out}: no single {PY}/lib/python3.X/site-packages (not a bundle)"]
    site = site_rel(minor)
    real = real_python_rel(out, minor)
    required = [PYTHON3, FFMPEG, *LAUNCHERS, MANIFEST, f"{site}/aftertake_engine/__init__.py",
                f"{site}/aftertake_engine/cli.py", f"{site}/aftertake_engine/_stretch_native.py"]
    problems += [f"missing: {rel}" for rel in required if not (out / rel).is_file()]
    if real is None:
        problems.append(f"missing: {PY}/bin/python{minor} (a program, not a link)")
    elif not _is_arm64_program(out / real):
        problems.append(f"{real} is not a macOS arm64 program")
    if (out / PYTHON3).exists() and not os.access(out / PYTHON3, os.X_OK):
        problems.append(f"{PYTHON3} is not executable")
    for p in out.rglob("pyvenv.cfg"):
        problems.append(f"{p.relative_to(out).as_posix()}: a virtual environment's file; the bundle's Python "
                        "would look for the machine that built it")
    problems += verify_links(out)
    # one ffmpeg: <out>/ffmpeg and no program like it anywhere else
    for p in out.rglob("ffmpeg*"):
        rel = p.relative_to(out).as_posix()
        if p.is_file() and not is_link(p) and rel != FFMPEG and macho_info(p):
            problems.append(f"{rel}: a second ffmpeg (the bundle keeps one, at {FFMPEG})")
    if (out / FFMPEG).is_file() and not _is_arm64_program(out / FFMPEG):
        problems.append(f"{FFMPEG} is not a macOS arm64 program")
    # installed, not editable: no .pth or finder pointing back at a source tree
    for p in list((out / site).glob("*.pth")) + list((out / site).glob("__editable__*")):
        text = p.read_text(encoding="utf-8", errors="replace") if p.is_file() else ""
        if p.name.startswith("__editable__") or "aftertake" in text.lower():
            problems.append(f"{p.name}: aftertake-engine is installed editable")
    for direct in (out / site).glob("aftertake_engine-*.dist-info/direct_url.json"):
        try:
            if json.loads(direct.read_text(encoding="utf-8")).get("dir_info", {}).get("editable"):
                problems.append(f"{direct.parent.name}: installed editable")
        except ValueError:
            problems.append(f"{direct}: unreadable")
    problems += verify_modes(out)
    problems += verify_launchers(out)
    problems += verify_stretch(out, minor)
    problems += verify_manifest(out)
    problems += verify_macho(out)
    problems += third_party_problems(out, minor)
    return problems


def verify_links(out: Path) -> list[str]:
    problems, top = [], out.resolve()
    for here, dirs, files in os.walk(out):
        for name in dirs + files:
            path = Path(here) / name
            if not is_link(path):
                continue
            target = os.readlink(path)
            rel = path.relative_to(out).as_posix()
            resolved = (path.parent / target).resolve()
            if os.path.isabs(target) or top not in resolved.parents:
                problems.append(f"{rel} -> {target}: a link out of the bundle")
            elif not resolved.exists():
                problems.append(f"{rel} -> {target}: a broken link")
    return problems


def verify_modes(out: Path) -> list[str]:
    problems = []
    for path in walk_files(out):
        if os.lstat(path).st_mode & 0o022:
            problems.append(f"{path.relative_to(out).as_posix()}: group- or world-writable")
            if len(problems) > 20:
                break
    return problems


def verify_launchers(out: Path) -> list[str]:
    problems = []
    for name, args in LAUNCHERS.items():
        path = out / name
        try:
            data = path.read_bytes()
        except OSError:
            continue                                    # reported as missing
        if (os.lstat(path).st_mode & 0o777) != 0o755:
            problems.append(f"{name}: mode {oct(os.lstat(path).st_mode & 0o777)}, not 0755")
        if b"\r" in data or not data.endswith(b"\n"):
            problems.append(f"{name}: not LF line ends")
        try:
            lines = data.decode("ascii").split("\n")
        except UnicodeDecodeError:
            problems.append(f"{name}: not ASCII")
            continue
        if lines[0] != "#!/bin/sh":
            problems.append(f"{name}: does not start with #!/bin/sh")
        problems += [f"{name}: no `export {env}`" for env in LAUNCHER_ENV if f"export {env}" not in lines]
        if LAUNCHER_UNSET not in lines:
            problems.append(f"{name}: does not unset PYTHONPATH, PYTHONHOME and VIRTUAL_ENV")
        call = f'exec "$DIR/{PYTHON3}" {" ".join(PY_FLAGS)} {args} "$@"'
        if call not in lines:
            problems.append(f"{name}: does not run {call}")
    return problems


def verify_stretch(out: Path, minor: str) -> list[str]:
    folder = out / stretch_dir_rel(minor)
    libs = sorted(folder.glob("aftertake_stretch-*.dylib")) if folder.is_dir() else []
    if not libs:
        return []
    try:
        expected = stretch_name(out / site_rel(minor) / "aftertake_engine")   # as the bundle's engine computes it
    except (OSError, Problem) as e:
        return [f"stretch library: {e}"]
    problems = [f"{len(libs)} stretch libraries: {[p.name for p in libs]}"] if len(libs) > 1 else []
    for lib in libs:
        problems += check_stretch_pair(lib, expected)
    return problems


def verify_manifest(out: Path) -> list[str]:
    try:
        manifest = json.loads((out / MANIFEST).read_text(encoding="utf-8"))
    except OSError:
        return []                                       # reported as missing
    except ValueError as e:
        return [f"{MANIFEST}: {e}"]
    problems = [f"{MANIFEST}: no {k}" for k in ("version", "target", "ml_extra", "python_version", "created_at_utc",
                                               "ffmpeg_source", "ffmpeg_custom", "ffmpeg_version", "ffmpeg_license",
                                               "ffmpeg_sha256", "git_commit", "git_dirty", "files")
                if k not in manifest]
    if manifest.get("target") != TARGET:
        problems.append(f"{MANIFEST}: target {manifest.get('target')!r}, not {TARGET}")
    if manifest.get("ml_extra") not in EXTRAS:
        problems.append(f"{MANIFEST}: ml_extra {manifest.get('ml_extra')!r}")
    files = manifest.get("files") or {}
    for rel, entry in files.items():
        path = out / rel
        if not path.is_file():
            problems.append(f"{rel}: in the manifest, not in the bundle")
        elif path.stat().st_size != entry.get("size") or sha256(path) != entry.get("sha256"):
            problems.append(f"{rel}: changed since the manifest was written (size or SHA-256; after codesign, "
                            "run --refresh-manifest)")
    for rel in recorded(out):
        if rel not in files:
            problems.append(f"{rel}: in the bundle, not in the manifest (run --refresh-manifest)")
    problems += [f"{MANIFEST}: {rel} is not recorded" for rel in (FFMPEG, *LAUNCHERS) if rel not in files]
    named = manifest.get("ffmpeg_notices") or []
    if named:                       # recorded at build time: they must all still be there
        notices = out / FFMPEG_NOTICES
        missing = [n for n in named if not (notices / n).is_file()]
        if missing or "BUILDINFO.json" not in named or not any("LGPL" in n for n in named):
            problems.append(f"{FFMPEG_NOTICES}: the LGPL ffmpeg's licence text or BUILDINFO.json is missing "
                            f"({', '.join(missing) or 'not recorded'})")
    return problems


def verify_macho(out: Path) -> list[str]:
    """Every Mach-O file has an arm64 slice for macOS <= DEPLOYMENT_TARGET and links only the system's
    libraries or its own (@rpath, @loader_path): nothing from Homebrew or the machine that built it."""
    problems, limit = [], _deployment()
    for path in walk_files(out):
        info = macho_info(path)
        if info is None:
            continue
        rel = path.relative_to(out).as_posix()
        if CPU_ARM64 not in info["archs"]:
            problems.append(f"{rel}: no arm64 code")
            continue
        if info["filetype"] not in MH_SIGNABLE:
            problems.append(f"{rel}: a Mach-O file of type {info['filetype']} (codesign signs executables, "
                            "libraries and bundles only)")
        if info["minos"] is not None and version_tuple(info["minos"]) > limit:
            major, minor = version_tuple(info["minos"])
            problems.append(f"{rel}: needs macOS {major}.{minor}, the app runs from {DEPLOYMENT_TARGET}")
        for kind, name in info["dylibs"]:
            if kind != "weak" and not name.startswith(SYSTEM_PREFIXES):
                problems.append(f"{rel}: links {name} (not part of macOS or of the bundle)")
    return problems


# -- the smoke test ----------------------------------------------------------------------------------------
SMOKE = r'''
import importlib, json, os, sys
from pathlib import Path

out = Path(sys.argv[1]).resolve()
want_stretch = sys.argv[2] == "1"
extra_imports = [m for m in sys.argv[3].split(",") if m]
py_root = (out / "python").resolve()
assert Path(sys.prefix).resolve() == py_root, ("prefix", sys.prefix)
assert sys.prefix == sys.base_prefix, ("a virtual environment", sys.base_prefix)
assert sys.flags.isolated and sys.flags.utf8_mode and sys.flags.dont_write_bytecode, sys.flags
import shutil
assert shutil.which("uv") is None, ("uv on PATH", shutil.which("uv"))

import aftertake_engine
from aftertake_engine import _os, _stretch_native, codec, project
import aftertake_engine.mcp_server                                       # the MCP server's dependencies import

pkg = Path(aftertake_engine.__file__).resolve()
assert py_root in pkg.parents, ("not the bundle's install", str(pkg))
home = Path(os.environ["HOME"])
assert project.projects_root() == home / "AfterTake" / "Projects", ("projects", str(project.projects_root()))
assert project.bundled_ffmpeg() == (out / "ffmpeg").resolve(), ("bundled ffmpeg", str(project.bundled_ffmpeg()))
ff = Path(project.ffmpeg()).resolve()
assert ff == (out / "ffmpeg").resolve(), ("ffmpeg", str(ff))
enc = codec.encoders()
assert "alac" in enc and ("aac" in enc or "afconvert" in enc), ("encoders", sorted(enc))
report = {"engine": str(pkg.parent), "projects": str(project.projects_root()), "ffmpeg": str(ff),
          "encoders": sorted(e for e in enc if e in ("aac", "aac_at", "alac", "afconvert", "libopus", "libvorbis",
                                                      "flac", "libmp3lame"))}
if want_stretch:
    import numpy as np

    _os.find_cxx = lambda: None                                        # a user's Mac: no compiler
    assert _stretch_native._prebuilt() is not None, ("prebuilt stretch did not load", str(_stretch_native.prebuilt_path()))
    sr = 48000
    t = np.arange(sr) / sr
    x = (0.3 * np.stack([np.sin(2 * np.pi * 220 * t), np.sin(2 * np.pi * 330 * t)], axis=1)).astype(np.float32)
    info = {}
    y = _stretch_native.stretch(x, sr, 2.0, 1.0, keep_formant=True, info=info)
    assert info == {"backend": "native", "formant": "ok"}, info
    assert y.shape == x.shape and np.isfinite(y).all() and float(np.abs(y).max()) > 0.01, y.shape
    report["stretch"] = {"library": _stretch_native.prebuilt_path().name, **info}
loaded = {}
for name in extra_imports:
    module = importlib.import_module(name)
    loaded[name] = getattr(module, "__version__", None) or "ok"
if "mlx.core" in extra_imports:
    import mlx.core as mx

    total = mx.sum(mx.array([1.0, 2.0, 3.0]))
    mx.eval(total)
    assert float(total.item()) == 6.0, total
    loaded["mlx.core"] = f"{loaded['mlx.core']} (default device {mx.default_device()})"
if "onnxruntime" in extra_imports:
    import onnxruntime

    loaded["onnxruntime"] = f"{onnxruntime.__version__} {onnxruntime.get_available_providers()}"
report["imports"] = loaded
print("SMOKE " + json.dumps(report, ensure_ascii=False))
'''


def smoke_env(work: Path) -> dict[str, str]:
    """The environment of a Mac that never had the repo or uv: nothing that points Python or the engine
    elsewhere, PATH without uv and without the repo, HOME a fresh folder (projects and caches go there)."""
    env = {k: v for k, v in os.environ.items()
           if k not in SMOKE_DROP and not k.startswith(SMOKE_DROP_PREFIXES)}
    dirs = []
    for entry in os.environ.get("PATH", "").split(":"):
        if not entry or entry in dirs:
            continue
        resolved = Path(entry).expanduser()
        if (resolved / "uv").exists() or str(ROOT) in str(resolved.resolve()) or ".venv" in resolved.parts:
            continue
        dirs.append(entry)
    for entry in ("/usr/bin", "/bin", "/usr/sbin", "/sbin"):
        if entry not in dirs:
            dirs.append(entry)
    home = work / "사용자 home"
    home.mkdir(parents=True, exist_ok=True)
    (work / "tmp").mkdir(parents=True, exist_ok=True)
    env.update(PATH=":".join(dirs), HOME=str(home), TMPDIR=str(work / "tmp") + "/", LANG="ko_KR.UTF-8",
               AFTERTAKE_NATIVE_CACHE=str(work / "native"))
    return env


def snapshot(out: Path) -> dict[str, tuple[int, int]]:
    return {p.relative_to(out).as_posix(): (os.lstat(p).st_size, os.lstat(p).st_mtime_ns) for p in walk_files(out)}


def run_smoke(out: Path, extra: str | None = None) -> list[str]:
    if sys.platform != "darwin" or platform.machine() != "arm64":
        return ["--run-smoke runs the bundle's arm64 Python: only on a Mac with Apple silicon"]
    out = out.resolve()
    try:
        manifest = json.loads((out / MANIFEST).read_text(encoding="utf-8"))
    except (OSError, ValueError) as e:
        return [f"smoke: {MANIFEST}: {e}"]
    extra = extra or manifest.get("ml_extra", "none")
    minor = bundle_minor(out) or "3.12"
    has_stretch = bool(list((out / stretch_dir_rel(minor)).glob("aftertake_stretch-*.dylib"))) \
        if (out / stretch_dir_rel(minor)).is_dir() else False
    work = Path(tempfile.mkdtemp(prefix="aftertake-smoke-"))
    before = snapshot(out)
    try:
        env = smoke_env(work)
        if shutil.which("uv", path=env["PATH"]):
            return [f"smoke: uv is still on PATH ({shutil.which('uv', path=env['PATH'])})"]
        script = work / "smoke.py"
        with open(script, "w", encoding="utf-8", newline="\n") as f:
            f.write(SMOKE)
        python = out / PYTHON3
        problems = []
        checks = [
            ("engine", [python, *PY_FLAGS, script, out, "1" if has_stretch else "0", ",".join(EXTRA_IMPORTS[extra])]),
            ("python3 -I -m aftertake_engine.cli --help", [python, *PY_FLAGS, "-m", "aftertake_engine.cli", "--help"]),
            ("aftertake-engine --help", [out / "aftertake-engine", "--help"]),
            ("aftertake-mcp --help", [out / "aftertake-mcp", "--help"]),
            ("ffmpeg -version", [out / FFMPEG, "-hide_banner", "-version"]),
        ]
        for what, cmd in checks:
            r = run(cmd, capture=True, check=False, env=env, cwd=work, timeout=900)
            if r.returncode != 0:
                problems.append(f"smoke {what}: exit {r.returncode}\n{r.stdout[-2000:]}{r.stderr[-4000:]}")
            elif what == "engine":
                log(next((line for line in r.stdout.splitlines() if line.startswith("SMOKE ")), r.stdout.strip()))
            else:
                log(f"smoke {what}: exit 0")
        after = snapshot(out)
        changed = sorted(set(after) ^ set(before) | {k for k in after if k in before and after[k] != before[k]})
        if changed:
            problems.append(f"smoke: the run wrote into the bundle ({len(changed)} files, e.g. {changed[:5]})")
        return problems
    finally:
        shutil.rmtree(work, ignore_errors=True)


# -- build -----------------------------------------------------------------------------------------------
def check_out(out: Path) -> None:
    resolved = out.resolve()
    if resolved == ROOT or resolved in ROOT.parents or ENGINE == resolved or ENGINE in resolved.parents:
        raise Problem(f"--out {out}: not a place for a bundle")
    if resolved.exists() and (not resolved.is_dir() or (any(resolved.iterdir()) and not (resolved / MANIFEST).is_file())):
        raise Problem(f"--out {out} holds other things (no {MANIFEST}): left alone")


def plan(args, uv: str) -> list[str]:
    out = args.out
    steps = []
    if args.python_dir:
        steps.append(f"copy the Python {args.python_dir} -> {out / PY} (without pyvenv.cfg, Tcl/Tk, pip, links out)")
    else:
        steps.append(f"{uv} python install cpython-{args.python_version}-macos-aarch64-none --install-dir <temp> "
                     f"--no-bin; copy it -> {out / PY}")
    if args.skip_install:
        steps.append("install nothing (--skip-install): the Python folder already holds the engine")
    else:
        steps.append(" ".join(export_cmd(uv, args.ml_extra)) + " > requirements.txt (arm64 markers applied)")
        base = " ".join(str(c) for c in pip_install_cmd(uv, out / site_rel(args.python_version), args.python_version))
        steps.append(f"MACOSX_DEPLOYMENT_TARGET={DEPLOYMENT_TARGET} {base} --only-binary :all: --require-hashes "
                     "-r requirements.txt")
        steps.append(f"{base} --no-editable <copy of engine/pyproject.toml + engine/src>")
    steps.append(f"ffmpeg: copy {args.ffmpeg} -> {FFMPEG} (its licence texts and BUILDINFO.json -> "
                 f"{FFMPEG_NOTICES}/), delete imageio_ffmpeg/binaries/ffmpeg*" if args.ffmpeg
                 else f"ffmpeg: move imageio_ffmpeg/binaries/ffmpeg-* -> {FFMPEG} (one copy; may be a GPL build: "
                      "pass --ffmpeg for a release)")
    if args.no_stretch:
        steps.append("stretch: none (--no-stretch)")
    elif args.stretch_prebuilt:
        steps.append(f"stretch: {args.stretch_prebuilt} + .sha256 -> {stretch_dir_rel(args.python_version)}/")
    else:
        steps.append(f"stretch: <python> -I -m aftertake_engine._stretch_native (clang++, macOS {DEPLOYMENT_TARGET}) "
                     f"-> {stretch_dir_rel(args.python_version)}/{stretch_name()}")
    steps.append(f"write {NOTICES} from site-packages/*.dist-info, CPython's LICENSE.txt and mlx_audio_io's notices")
    steps.append("compile every .py to unchecked-hash .pyc with the bundle's Python")
    steps.append(f"write {', '.join(LAUNCHERS)} (0755), {MANIFEST}, --verify" + (", --run-smoke" if args.run_smoke else ""))
    return steps


def build(args) -> int:
    uv = find_uv() if not (args.skip_install and args.python_dir) else (os.environ.get("UV") or shutil.which("uv") or "uv")
    out: Path = args.out
    require_custom_ffmpeg(args)
    if args.dry_run:
        log(f"dry run: a {TARGET} bundle ({args.ml_extra}) at {out}; nothing is written")
        for i, step in enumerate(plan(args, uv), 1):
            log(f"  {i}. {step}")
        return 0
    check_out(out)
    given = find_prebuilt(args.stretch_prebuilt) if args.stretch_prebuilt and not args.no_stretch else None
    if args.ffmpeg is not None and (not args.ffmpeg.is_file() or not _is_arm64_program(args.ffmpeg)):
        raise Problem(f"--ffmpeg {args.ffmpeg}: not a macOS arm64 program")
    if args.ffmpeg is not None:        # refused before anything is built: a GPL or nonfree build never ships
        given_ff = ffmpeg_info(args.ffmpeg)
        check_ffmpeg_license(given_ff, args.ffmpeg, args.require_custom_ffmpeg)
        if (args.require_custom_ffmpeg and given_ff["license"] in ("LGPL-2.1+", "LGPL-3.0+")
                and not ffmpeg_notice_sources(args.ffmpeg)):
            raise Problem(_missing_ffmpeg_notices(args.ffmpeg))
    work = Path(tempfile.mkdtemp(prefix="aftertake-bundle-"))
    compiled, failed = 0, []
    # inside a folder named *.app macOS now and then refuses a write for a moment (EPERM) while it looks at the
    # bundle: the engine is put together beside the .app and moved into place in one rename at the end
    final, app = out, next((p for p in [out.absolute(), *out.absolute().parents] if p.suffix == ".app"), None)
    stage = Path(tempfile.mkdtemp(prefix=".aftertake-engine-", dir=app.parent)) if app else None
    try:
        if stage is not None:
            out = stage / "engine"
        else:
            rmtree(out)
        out.mkdir(parents=True)
        src_python = args.python_dir or fetch_python(uv, args.python_version, work / "python")
        log(f"== Python: {src_python}")
        left_out = copy_python(src_python, out / PY)
        if left_out:
            log(f"   left out: {len(left_out)} parts ({', '.join(left_out[:8])}{', …' if len(left_out) > 8 else ''})")
        pyver = python_version(out / PY) or args.python_version
        minor = python_minor(out / PY) or args.python_version
        npins = 0
        if not args.skip_install:
            log(f"== dependencies ({args.ml_extra}) and aftertake-engine for Python {pyver}, {PYTHON_PLATFORM}, "
                f"macOS {DEPLOYMENT_TARGET}+")
            npins = install(uv, out, args.ml_extra, pyver, work)
        log("== ffmpeg")
        ffmpeg_source = place_ffmpeg(out, args.ffmpeg, minor)
        ff = ffmpeg_info(out / FFMPEG)
        ffmpeg_sha = sha256(out / FFMPEG)
        log(f"   {FFMPEG} <- {ffmpeg_source}: version {ff['version'] or '?'}, licence {ff['license']}, "
            f"SHA-256 {ffmpeg_sha}")
        if not args.ffmpeg:
            print(FFMPEG_FALLBACK_WARNING, file=sys.stderr)
        ff_notices = place_ffmpeg_notices(out, args.ffmpeg, ff["license"], args.require_custom_ffmpeg)
        if ff_notices:
            log(f"   {FFMPEG_NOTICES}/: {', '.join(ff_notices)}")
        lib = None
        if args.no_stretch:
            log("== stretch: none (--no-stretch: the engine will stretch without formant preservation)")
        elif given is not None:
            place_stretch(out, given, minor)
            lib = out / stretch_dir_rel(minor) / given.name
            log(f"== stretch: {given.name} (given)")
        else:
            lib = build_stretch(out, minor, work)
            log(f"== stretch: {lib.name} (built for macOS {DEPLOYMENT_TARGET}+)")
        for name, cmd_args in LAUNCHERS.items():
            write_bytes_atomic(out / name, launcher(cmd_args))
            os.chmod(out / name, 0o755)
        npackages = write_third_party(out, minor, pyver)
        log(f"== {NOTICES}: {npackages} Python packages, CPython {pyver}")
        normalize_modes(out)
        if not args.skip_install:
            compiled, failed = compile_bytecode(out)
            log(f"== bytecode: {compiled} .pyc (unchecked-hash)"
                + (f"; {len(failed)} files do not compile (read from source if imported): {', '.join(failed[:4])}"
                   if failed else ""))
            normalize_modes(out)
        base = {"name": "AfterTake", "version": engine_version(), "target": TARGET, "ml_extra": args.ml_extra,
                "python_version": pyver, "python_platform": PYTHON_PLATFORM,
                "macos_deployment_target": DEPLOYMENT_TARGET, "created_at_utc": now_utc(),
                "uv_lock_sha256": sha256(ENGINE / "uv.lock"), "pins": npins, "ffmpeg_source": ffmpeg_source,
                "ffmpeg_custom": bool(args.ffmpeg), "ffmpeg_version": ff["version"], "ffmpeg_license": ff["license"],
                # the bytes as given, before codesign re-signs the program (files.ffmpeg: as shipped)
                "ffmpeg_sha256": ffmpeg_sha, "ffmpeg_configuration": ff["configuration"],
                "ffmpeg_notices": ff_notices,
                **git_state(),
                **({} if args.ffmpeg else {"ffmpeg_license_review": "imageio-ffmpeg build, may be GPL: "
                                                                     "pass --ffmpeg for a public release"}),
                "stretch": ({"library": lib.name, "abi": stretch_abi(), "source_digest": stretch_digest()}
                            if lib else None),
                "bytecode": {"pyc": compiled, "not_compiled": len(failed)}}
        manifest = write_manifest(out, base)
        if stage is not None:
            retry_eperm(rmtree, final)
            retry_eperm(final.parent.mkdir, parents=True, exist_ok=True)
            retry_eperm(os.replace, out, final)
            out = final
    finally:
        shutil.rmtree(work, ignore_errors=True)
        if stage is not None:
            shutil.rmtree(stage, ignore_errors=True)
    problems = verify(out)
    if args.run_smoke and not problems:
        problems += run_smoke(out, args.ml_extra)
    for p in problems:
        print(p, file=sys.stderr)
    size = sum(p.stat().st_size for p in walk_files(out))
    log(f"{out}: {TARGET} bundle, {args.ml_extra}, Python {pyver}, {npins} pins, {len(manifest['files'])} files "
        f"hashed, {size / 1e6:.1f} MB, {len(problems)} problems")
    return 1 if problems else 0


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(prog="bundle-mac-engine.py", description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = ap.add_mutually_exclusive_group(required=True)
    mode.add_argument("--out", type=Path, metavar="DIR")
    mode.add_argument("--verify", type=Path, metavar="DIR")
    mode.add_argument("--refresh-manifest", type=Path, metavar="DIR")
    mode.add_argument("--list-macho", type=Path, metavar="DIR")
    mode.add_argument("--check-exports", action="store_true")
    ap.add_argument("--ml-extra", choices=EXTRAS, default="all-ml")
    ap.add_argument("--python-dir", type=Path)
    ap.add_argument("--python-version", default="3.12")
    ap.add_argument("--ffmpeg", type=Path)
    ap.add_argument("--require-custom-ffmpeg", action="store_true")
    ap.add_argument("--stretch-prebuilt", type=Path)
    ap.add_argument("--no-stretch", action="store_true")
    ap.add_argument("--skip-install", action="store_true")
    ap.add_argument("--run-smoke", action="store_true")
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args(argv)
    try:
        if args.check_exports:
            return check_exports(find_uv())
        if args.list_macho:
            if not args.list_macho.is_dir():
                raise Problem(f"{args.list_macho}: no such folder")
            for path in list_macho(args.list_macho):
                sys.stdout.write(f"{path}\0")
            sys.stdout.flush()
            return 0
        if args.verify:
            problems = verify(args.verify)
            if args.run_smoke and not problems:
                problems += run_smoke(args.verify)
            for p in problems:
                print(p, file=sys.stderr)
            log(f"{args.verify}: {len(problems)} problems" + (" (smoke test run)" if args.run_smoke else ""))
            return 1 if problems else 0
        if args.refresh_manifest:
            manifest, sidecars = refresh_manifest(args.refresh_manifest)
            log(f"{args.refresh_manifest / MANIFEST}: {len(manifest['files'])} files hashed; "
                f"{len(sidecars)} stretch checksums written from the signed bytes")
            return 0
        return build(args)
    except (Problem, subprocess.CalledProcessError, subprocess.TimeoutExpired, OSError) as e:
        print(f"bundle-mac-engine: {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
