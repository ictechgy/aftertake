#!/usr/bin/env python3
"""Put the engine together for the Windows app: a Python of its own with the engine installed in it, one
ffmpeg, the native stretch library, two launchers, the licences and a manifest, in one folder that can be
moved anywhere (a path with spaces or Hangul included).

    <out>/
      engine/python/              a relocatable CPython (python-build-standalone, what `uv python install` gets),
        python.exe                with no pyvenv.cfg: it never looks back at the machine that built it
        Lib/site-packages/        engine/uv.lock's pins for the chosen extra, and aftertake-engine itself (not
                                  editable: projects_root() is then %USERPROFILE%\\AfterTake\\Projects)
          aftertake_engine/_native/prebuilt/win32-amd64/aftertake_stretch-<abi>-<digest>.dll + .sha256
      engine/ffmpeg.exe           the only ffmpeg. Python finds it beside its own folder (project.bundled_ffmpeg),
                                  the Rust core beside the app (pcm.rs find_ffmpeg_from: <exe dir>\\engine\\ffmpeg.exe)
      engine/uv.exe               with --include-uv
      aftertake-engine.cmd        python.exe -m aftertake_engine.cli %*       (CRLF, UTF-8 Python)
      aftertake-mcp.cmd           python.exe -m aftertake_engine.cli mcp %*   (the stdio MCP server)
      LICENSE, THIRD_PARTY_NOTICES.md
      bundle-manifest.json        version, target, extra, Python, and the SHA-256 and size of the files that matter
      aftertake_core.dll, Strings\\, Themes\\, Assets\\, AfterTake.exe    put in by scripts/build-win.ps1

The dependencies are installed with `uv pip install --target <site-packages> --python-platform
x86_64-pc-windows-msvc --only-binary :all: --require-hashes`, from `uv export --frozen --no-dev --no-editable
--no-emit-project`: Windows wheels, the lock's hashes, nothing built here. That runs on a Mac as well, so a
whole bundle can be made there (`uv python install` fetches the Windows Python too); only --run-smoke needs
Windows, because it runs the bundle's python.exe.

Usage:
  scripts/bundle-win-engine.py --out DIR [--ml-extra ml-onnx|ml-win|none] [--python-dir DIR]
                               [--python-version 3.12] [--ffmpeg PATH [--require-custom-ffmpeg]]
                               [--stretch-prebuilt PATH] [--include-uv [--uv PATH]] [--stage-core PATH]
                               [--run-smoke] [--dry-run]
  scripts/bundle-win-engine.py --refresh-manifest DIR [--stage-core PATH]
  scripts/bundle-win-engine.py --verify DIR [--run-smoke]
  scripts/bundle-win-engine.py --check-exports

  --out DIR             make the bundle there (a folder that is empty, absent, or an earlier bundle)
  --ml-extra            which of engine/pyproject.toml's AI extras goes in (default ml-onnx; ml-win: DirectML)
  --python-dir DIR      a Windows python-build-standalone folder (python.exe at its top); without it,
                        `uv python install cpython-<version>-windows-x86_64-none` into a temp folder
  --ffmpeg PATH         ship this ffmpeg.exe (a pinned LGPL build) instead of imageio-ffmpeg's. Without it the
                        bundle falls back to imageio-ffmpeg's build, which may be a GPL build: a warning is
                        printed and the manifest records `ffmpeg_source` / `ffmpeg_custom: false`
  --require-custom-ffmpeg
                        refuse to build without --ffmpeg (for a release bundle)
  --stretch-prebuilt    the library `python -m aftertake_engine._stretch_native` built on Windows (the file
                        or its folder); by default engine/src/aftertake_engine/_native/prebuilt/win32-amd64/
  --include-uv          also ship uv.exe (--uv PATH, else the uv on PATH when that is a Windows uv.exe)
  --stage-core PATH     copy aftertake_core.dll into the bundle (build-win.ps1 does this and refreshes)
  --skip-install        the Python folder already holds the engine and its dependencies: copy, don't install
  --refresh-manifest    hash the files again after build-win.ps1 put the core and the WinUI files in
  --verify DIR          check a bundle: layout, no pyvenv.cfg, one ffmpeg, the manifest's hashes, the
                        launchers, the notices, the stretch library's name and checksum. Non-zero on any fault
  --run-smoke           (Windows) run the bundle's Python as the app would: installed not editable, the projects
                        folder, ffmpeg and its encoders, the CLI, the MCP server's import, the native stretch
  --check-exports       `uv export` for ml-onnx, ml-win and none against engine/uv.lock; writes nothing
  --dry-run             print what a build would do and write nothing

Runs on Python 3.9+, standard library only; needs uv for building and for --check-exports.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ENGINE = ROOT / "engine"
PKG = ENGINE / "src" / "aftertake_engine"
NATIVE = PKG / "_native"
PREBUILT_DEFAULT = NATIVE / "prebuilt" / "win32-amd64"
TARGET = "win-x64"
PYTHON_PLATFORM = "x86_64-pc-windows-msvc"
EXTRAS = ("ml-onnx", "ml-win", "none")
MANIFEST = "bundle-manifest.json"
NOTICES = ("LICENSE", "THIRD_PARTY_NOTICES.md")
PY = "engine/python"
SITE = "engine/python/Lib/site-packages"
FFMPEG = "engine/ffmpeg.exe"
UV_EXE = "engine/uv.exe"
CORE = "aftertake_core.dll"
STRETCH_DIR = f"{SITE}/aftertake_engine/_native/prebuilt/win32-amd64"
# launcher -> what python.exe is given. The MCP server is `aftertake-engine mcp` (mcp_server.py has no
# `__main__`, so `-m aftertake_engine.mcp_server` would import it and exit without serving)
LAUNCHERS = {
    "aftertake-engine.cmd": "-m aftertake_engine.cli %*",
    "aftertake-mcp.cmd": "-m aftertake_engine.cli mcp %*",
}
LAUNCHER_ENV = ("set PYTHONUTF8=1", "set PYTHONIOENCODING=utf-8", "set PYTHONUNBUFFERED=1")
# files whose hash the manifest keeps whenever they are there; the stretch library is added by name
KEY_FILES = (f"{PY}/python.exe", FFMPEG, UV_EXE, CORE, "AfterTake.exe", *LAUNCHERS, *NOTICES)
# PE files (an "MZ" header): a Mac or Linux binary here would never run
PE_FILES = (f"{PY}/python.exe", FFMPEG, UV_EXE, CORE, "AfterTake.exe")
# what the base dependencies always bring, and what tells the extras apart
BASE_PINS = ("numpy", "imageio-ffmpeg", "mcp", "pyyaml", "mido", "python-stretch")
# variables that would make the bundle's Python look elsewhere; cleared for --run-smoke
SMOKE_DROP = ("PYTHONPATH", "PYTHONHOME", "PYTHONSTARTUP", "PYTHONUSERBASE", "PYTHONSAFEPATH", "VIRTUAL_ENV",
              "AFTERTAKE_ALLOW_EXTERNAL_BINARIES", "AFTERTAKE_PROJECTS", "AFTERTAKE_FFMPEG", "IMAGEIO_FFMPEG_EXE", "AFTERTAKE_STRETCH_LIB",
              "AFTERTAKE_NATIVE_CACHE", "AFTERTAKE_MODEL_CACHE", "AFTERTAKE_MCP_STATE")


class Problem(Exception):
    pass


def log(msg: str) -> None:
    print(msg, flush=True)


# -- small helpers ---------------------------------------------------------------------------------------
def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def is_pe(path: Path) -> bool:
    try:
        with open(path, "rb") as f:
            return f.read(2) == b"MZ"
    except OSError:
        return False


def pe_authenticode_info(path: Path) -> tuple[str, bool] | None:
    """Return (pe_content_sha256, is_signed) for a Windows x64 PE32+ image, or None if malformed/truncated."""
    try:
        data = path.read_bytes()
    except OSError:
        return None
    if len(data) < 64 or data[:2] != b"MZ":
        return None
    pe_off = struct.unpack_from("<I", data, 60)[0]
    if pe_off + 24 > len(data) or data[pe_off:pe_off + 4] != b"PE\0\0":
        return None
    machine = struct.unpack_from("<H", data, pe_off + 4)[0]
    opt_off = pe_off + 24
    if machine != 0x8664 or len(data) < opt_off + 152:
        return None
    magic = struct.unpack_from("<H", data, opt_off)[0]
    num_rva = struct.unpack_from("<I", data, opt_off + 108)[0]
    if magic != 0x020B or num_rva < 5:
        return None
    cert_off, cert_size = struct.unpack_from("<II", data, opt_off + 144)
    if cert_off == 0 and cert_size == 0:
        is_signed = False
        body_end = len(data)
    else:
        if cert_off < opt_off + 152 or cert_off % 8 != 0 or cert_size < 8 or cert_off + cert_size != len(data):
            return None
        dw_len, _w_rev, w_type = struct.unpack_from("<IHH", data, cert_off)
        if dw_len < 8 or dw_len > cert_size or w_type != 0x0002:
            return None
        is_signed = True
        body_end = cert_off
    h = hashlib.sha256()
    h.update(data[:opt_off + 64])
    h.update(b"\x00\x00\x00\x00")
    h.update(data[opt_off + 68:opt_off + 144])
    h.update(b"\x00" * 8)
    h.update(data[opt_off + 152:body_end].rstrip(b"\x00"))
    return h.hexdigest(), is_signed


def write_bytes_atomic(path: Path, data: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        if os.name != "nt":
            os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except BaseException:
        Path(tmp).unlink(missing_ok=True)
        raise


def _writable(func, path, _exc):
    """rmtree's onerror: Windows refuses to delete a read-only file; make it writable and try again."""
    os.chmod(path, stat.S_IWRITE)
    func(path)


def rmtree(path: Path) -> None:
    if path.exists():
        if sys.version_info >= (3, 12):
            shutil.rmtree(path, onexc=_writable)
        else:
            shutil.rmtree(path, onerror=_writable)


def run(cmd: list, **kw) -> subprocess.CompletedProcess:
    """A helper program, its output read as UTF-8 (uv and Python write UTF-8 whatever the code page)."""
    kw.setdefault("check", True)
    if kw.pop("capture", False):
        kw.update(capture_output=True, encoding="utf-8", errors="replace")
    return subprocess.run([str(c) for c in cmd], **kw)


def find_uv() -> str:
    exe = os.environ.get("UV") or shutil.which("uv")
    if not exe:
        raise Problem("uv is not on PATH (https://docs.astral.sh/uv/): it exports engine/uv.lock and installs it")
    return exe


def engine_version() -> str:
    text = (ENGINE / "pyproject.toml").read_text(encoding="utf-8")
    project = re.search(r"^\[project\]\s*$(.*?)(?=^\[|\Z)", text, re.M | re.S)
    m = re.search(r'^version\s*=\s*"([^"]+)"', project[1] if project else "", re.M)
    return m[1] if m else "0.1.0"


# -- the native stretch library's name (what aftertake_engine._stretch_native.prebuilt_path() computes) ------
def stretch_abi(pkg: Path = PKG) -> str:
    m = re.search(r'^_ABI_VERSION\s*=\s*"([^"]+)"', (pkg / "_stretch_native.py").read_text(encoding="utf-8"), re.M)
    if not m:
        raise Problem(f"no _ABI_VERSION in {pkg / '_stretch_native.py'}")
    return m[1]


def stretch_digest(native: Path = NATIVE) -> str:
    """`_stretch_native._source_digest()`: SHA-256 over the C++ sources' relative paths and bytes, 12 digits."""
    h = hashlib.sha256()
    for p in sorted(native.rglob("*")):
        if p.is_file() and p.suffix in (".cpp", ".h"):
            h.update(p.relative_to(native).as_posix().encode("utf-8"))
            h.update(p.read_bytes())
    return h.hexdigest()[:12]


def stretch_name(pkg: Path = PKG) -> str:
    return f"aftertake_stretch-{stretch_abi(pkg)}-{stretch_digest(pkg / '_native')}.dll"


def check_stretch_pair(dll: Path, expected: str) -> list[str]:
    """The library has the name the engine looks for and its `.sha256` names its bytes."""
    problems = []
    if dll.name != expected:
        problems.append(f"{dll.name}: the engine looks for {expected} (built from other C++ sources or ABI)")
    sidecar = dll.with_name(dll.name + ".sha256")
    try:
        want = sidecar.read_text(encoding="utf-8").strip().lower()
    except OSError:
        return problems + [f"{sidecar.name} is missing: the engine loads a prebuilt library only with it"]
    if not re.fullmatch(r"[0-9a-f]{64}", want):
        problems.append(f"{sidecar.name} does not hold a SHA-256")
    elif sha256(dll) != want:
        problems.append(f"{dll.name}: its bytes do not match {sidecar.name}")
    return problems


def find_prebuilt(spec: Path | None) -> Path | None:
    """The stretch library to ship: --stretch-prebuilt (file or folder), else the default folder when it holds
    one. None when neither has any (the engine then stretches without formant preservation). Problem when
    what is there has another name or a bad checksum."""
    expected = stretch_name()
    if spec is not None:
        cand = spec / expected if spec.is_dir() else spec
        if not cand.is_file():
            there = sorted(p.name for p in spec.glob("aftertake_stretch-*.dll")) if spec.is_dir() else []
            raise Problem(f"no {expected} at {spec} (there: {there or 'nothing'}); build it with "
                          "`uv run --project engine python -m aftertake_engine._stretch_native` on Windows")
    elif PREBUILT_DEFAULT.is_dir() and any(PREBUILT_DEFAULT.glob("aftertake_stretch-*.dll")):
        cand = PREBUILT_DEFAULT / expected
        if not cand.is_file():
            there = sorted(p.name for p in PREBUILT_DEFAULT.glob("aftertake_stretch-*.dll"))
            raise Problem(f"{PREBUILT_DEFAULT} holds {there}, not {expected}: the C++ sources changed since it "
                          "was built; build it again or pass --stretch-prebuilt")
    else:
        return None
    problems = check_stretch_pair(cand, expected)
    if not is_pe(cand):
        problems.append(f"{cand.name} is not a Windows DLL")
    if problems:
        raise Problem("; ".join(problems))
    return cand


# -- uv export -------------------------------------------------------------------------------------------
def export_cmd(uv: str, extra: str) -> list[str]:
    cmd = [uv, "export", "--project", str(ENGINE), "--frozen", "--no-dev", "--no-editable", "--no-emit-project",
           "--format", "requirements.txt", "--no-header"]
    return cmd + (["--extra", extra] if extra != "none" else [])


def export_requirements(uv: str, extra: str) -> str:
    r = run(export_cmd(uv, extra), capture=True, check=False, cwd=ROOT)
    if r.returncode != 0:
        raise Problem(f"uv export ({extra}) failed: {r.stderr.strip()}")
    return r.stdout


def pins(text: str) -> dict[str, str]:
    """name -> the whole requirement line (`name==version ; markers`), from uv's requirements.txt."""
    out = {}
    for line in text.splitlines():
        if line and not line[0].isspace() and not line.startswith("#") and "==" in line:
            out[line.split("==")[0].strip().lower()] = line.rstrip(" \\")
    return out


# -- environment markers, as a real Windows x64 CPython reads them ----------------------------------------------
# uv's --python-platform x86_64-pc-windows-msvc says platform_machine "x86_64"; CPython on Windows says "AMD64",
# and the lock writes "AMD64" (onnxruntime-directml, its protobuf, sympy...). So the markers are decided here, for
# the machine the bundle runs on, and uv is handed pins without markers: --python-platform then only picks the
# win_amd64 wheels.
WINDOWS_MARKERS = {"os_name": "nt", "sys_platform": "win32", "platform_system": "Windows",
                   "platform_machine": "AMD64", "platform_python_implementation": "CPython",
                   "implementation_name": "cpython"}
VERSION_MARKERS = ("python_version", "python_full_version", "implementation_version")
_MARKER_TOKEN = re.compile(r"""\s*(?:(?P<paren>[()])|(?P<str>'[^']*'|"[^"]*")|(?P<op>===|==|!=|<=|>=|~=|<|>)"""
                           r"""|(?P<word>not\s+in\b|in\b|and\b|or\b)|(?P<name>[A-Za-z_][A-Za-z0-9_.]*))""")


def marker_env(python_version: str) -> dict[str, str]:
    full = python_version if python_version.count(".") >= 2 else python_version + ".0"
    return {**WINDOWS_MARKERS, "python_version": ".".join(full.split(".")[:2]), "python_full_version": full,
            "implementation_version": full}


def _version(text: str) -> tuple:
    parts = text.split(".")
    if not all(p.isdigit() for p in parts):
        raise Problem(f"version {text!r} in a marker: not understood")
    return tuple(int(p) for p in parts)


def _compare(lhs: str, op: str, rhs: str, versions: bool) -> bool:
    if op in ("in", "not in"):
        return (lhs in rhs) == (op == "in")
    if op == "===":
        return lhs == rhs
    if not versions:
        if op in ("==", "!="):
            return (lhs == rhs) == (op == "==")
        raise Problem(f"{op} between strings in a marker")
    if op in ("==", "!=") and rhs.endswith(".*"):
        prefix = _version(rhs[:-2])
        return (_version(lhs)[:len(prefix)] == prefix) == (op == "==")
    a, b = _version(lhs), _version(rhs)
    width = max(len(a), len(b))
    a, b = a + (0,) * (width - len(a)), b + (0,) * (width - len(b))
    if op == "~=":
        n = len(_version(rhs))
        return n >= 2 and a >= b and a[:n - 1] == b[:n - 1]
    return {"==": a == b, "!=": a != b, "<": a < b, "<=": a <= b, ">": a > b, ">=": a >= b}[op]


def marker_holds(marker: str, env: dict[str, str]) -> bool:
    """A PEP 508 marker (and, or, parentheses, comparisons) on `env`. A name it does not know is a Problem,
    never a guess."""
    tokens, pos = [], 0
    while pos < len(marker):
        m = _MARKER_TOKEN.match(marker, pos)
        if not m or m.end() == pos:
            if marker[pos:].strip():
                raise Problem(f"marker {marker!r}: not understood at {marker[pos:]!r}")
            break
        kind = m.lastgroup
        value = m[kind]
        tokens.append((kind, re.sub(r"\s+", " ", value) if kind == "word" else value))
        pos = m.end()
    at = 0

    def peek(*want):
        return at < len(tokens) and (tokens[at][1] in want if want else True)

    def value():
        nonlocal at
        if at >= len(tokens):
            raise Problem(f"marker {marker!r}: ends in the middle of a comparison")
        kind, text = tokens[at]
        at += 1
        if kind == "str":
            return text[1:-1], False
        if kind == "name" and text in env:
            return env[text], text in VERSION_MARKERS
        raise Problem(f"marker {marker!r}: {text!r} is not a variable this bundle knows")

    def atom():
        nonlocal at
        if peek("("):
            at += 1
            result = either()
            if not peek(")"):
                raise Problem(f"marker {marker!r}: a parenthesis does not close")
            at += 1
            return result
        lhs, lv = value()
        if at >= len(tokens) or tokens[at][0] not in ("op", "word") or tokens[at][1] in ("and", "or"):
            raise Problem(f"marker {marker!r}: a comparison is missing its operator")
        op = tokens[at][1]
        at += 1
        rhs, rv = value()
        return _compare(lhs, op, rhs, lv or rv)

    def both():
        nonlocal at
        result = atom()
        while peek("and"):
            at += 1
            result = atom() and result
        return result

    def either():
        nonlocal at
        result = both()
        while peek("or"):
            at += 1
            result = both() or result
        return result

    result = either()
    if at != len(tokens):
        raise Problem(f"marker {marker!r}: {tokens[at][1]!r} left over")
    return result


def requirement_blocks(text: str) -> list[tuple[str, str, str | None, list[str]]]:
    """(name, `name==version`, marker or None, hash lines) for each pin of uv's requirements.txt."""
    blocks = []
    for line in text.splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        if line[0].isspace():
            if not blocks:
                raise Problem(f"requirements: {line.strip()!r} belongs to no pin")
            blocks[-1][3].append(line.strip().rstrip(" \\").strip())
            continue
        spec, _, marker = line.rstrip(" \\").partition(";")
        blocks.append((spec.split("==")[0].strip().lower(), spec.strip(), marker.strip() or None, []))
    return blocks


def windows_requirements(text: str, python_version: str) -> tuple[str, list[str], list[str]]:
    """The pins that apply on Windows x64 CPython, without their markers and with their hashes, as a
    requirements.txt; the names kept; the names left out by their markers."""
    env, out, kept, dropped = marker_env(python_version), [], [], []
    for name, spec, marker, hashes in requirement_blocks(text):
        if marker is not None and not marker_holds(marker, env):
            dropped.append(name)
            continue
        kept.append(name)
        out.append(" \\\n    ".join([spec] + hashes))
    return "\n".join(out) + "\n", kept, dropped


def _canonical(name: str) -> str:
    return re.sub(r"[-_.]+", "-", name).lower()


def installed_names(site: Path) -> set[str]:
    """The distributions in a site-packages folder, by their *.dist-info names."""
    out = set()
    for info in site.glob("*.dist-info"):
        name = info.name[:-len(".dist-info")].rsplit("-", 1)[0]
        out.add(_canonical(name))
    return out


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
    want = {"ml-onnx": ("onnxruntime",), "ml-win": ("onnxruntime-directml",), "none": ()}[extra]
    refuse = {"ml-onnx": ("onnxruntime-directml",), "ml-win": ("onnxruntime",),
              "none": ("onnxruntime", "onnxruntime-directml", "huggingface-hub")}[extra]
    problems += [f"{extra}: {n} is missing" for n in want if n not in p]
    problems += [f"{extra}: {n} should not be there" for n in refuse if n in p]
    try:
        _, kept, _ = windows_requirements(text, "3.12")
    except Problem as e:
        return problems + [f"{extra}: {e}"]
    problems += [f"{extra}: {n} is pinned but its marker leaves it out on Windows x64" for n in want + BASE_PINS
                 if n in p and n not in kept]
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
        p = pins(text)
        ort = next((f"{n}=={p[n].split('==')[1].split()[0]}" for n in ("onnxruntime-directml", "onnxruntime")
                    if n in p), "no onnxruntime")
        try:
            kept = len(windows_requirements(text, "3.12")[1])
        except Problem:
            kept = 0
        lines.append(f"{extra}: {len(p)} pins ({kept} on Windows x64), hashed, {ort}"
                     f"{'' if not more else ' (problems)'}")
    for p in problems:
        print(p, file=sys.stderr)
    cmd = " ".join(export_cmd("uv", "<extra>")[1:]).replace(str(ENGINE), "engine")
    log(f"uv export ({cmd}) for {', '.join(EXTRAS)} from engine/uv.lock: {len(problems)} problems; nothing written")
    for line in lines:
        log("  " + line)
    return 1 if problems else 0


# -- the Python --------------------------------------------------------------------------------------------
def python_version(py: Path) -> str | None:
    """X.Y.Z from include/patchlevel.h, else X.Y from python3XY.dll, else from the folder's name."""
    try:
        m = re.search(r'#define\s+PY_VERSION\s+"(\d+\.\d+\.\d+)', (py / "include" / "patchlevel.h").read_text(
            encoding="utf-8", errors="replace"))
        if m:
            return m[1]
    except OSError:
        pass
    for dll in sorted(py.glob("python3*.dll")):
        if m := re.fullmatch(r"python3(\d+)\.dll", dll.name):
            return f"3.{m[1]}"
    m = re.search(r"cpython-(\d+\.\d+(?:\.\d+)?)", py.name)
    return m[1] if m else None


def fetch_python(uv: str, version: str, into: Path) -> Path:
    """A Windows x64 python-build-standalone, through uv (on any system), in a folder of its own."""
    run([uv, "python", "install", f"cpython-{version}-windows-x86_64-none", "--install-dir", into, "--no-bin",
         "--no-registry"])
    # one Python, however many names it has (uv may add a minor-version link to the patch-version folder)
    found = sorted({p.parent.resolve() for p in into.glob("*/python.exe")})
    if len(found) != 1:
        raise Problem(f"uv python install left {len(found)} Pythons in {into}")
    return found[0]


def is_link(path: Path) -> bool:
    """A symlink, or on Windows a junction (which Python before 3.12 does not call a link)."""
    try:
        st = os.lstat(path)
    except OSError:
        return False
    return stat.S_ISLNK(st.st_mode) or bool(getattr(st, "st_file_attributes", 0) & 0x400)   # REPARSE_POINT


def copy_python(src: Path, dst: Path) -> list[str]:
    """Copy the Python folder without pyvenv.cfg (anywhere) and without links (uv leaves a `python` link on a
    Mac; a link has no place in a folder that moves). What was left out, as relative paths."""
    if not (src / "python.exe").is_file():
        raise Problem(f"{src} has no python.exe at its top: not a Windows Python folder")
    if (src / "pyvenv.cfg").is_file():
        log(f"note: {src} is a virtual environment; its pyvenv.cfg stays behind (copy a base Python instead)")
    left_out = []
    for here, dirs, files in os.walk(src):
        base = Path(here)
        rel = base.relative_to(src)
        for d in list(dirs):
            if is_link(base / d):
                dirs.remove(d)
                left_out.append((rel / d).as_posix())
        (dst / rel).mkdir(parents=True, exist_ok=True)
        for name in files:
            path = base / name
            if name.lower() == "pyvenv.cfg" or is_link(path):
                left_out.append((rel / name).as_posix())
                continue
            shutil.copy2(path, dst / rel / name)
    return left_out


def engine_source_copy(into: Path) -> Path:
    """engine/pyproject.toml and engine/src as git sees them (tracked and new files, nothing git ignores:
    no __pycache__, no prebuilt library, no tool folders), so the wheel holds only the engine."""
    names: list[str] = []
    try:
        r = run(["git", "-C", ROOT, "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--",
                 "engine/pyproject.toml", "engine/src"], capture=True)
        names = [n for n in r.stdout.split("\0") if n]
    except (OSError, subprocess.CalledProcessError):
        names = []
    if not names:                                       # no git: the same, by rule
        skip = {"__pycache__", ".omc", ".omx", "prebuilt", ".pytest_cache"}
        names = ["engine/pyproject.toml"] + [
            p.relative_to(ROOT).as_posix() for p in (ENGINE / "src").rglob("*")
            if p.is_file() and not skip & set(p.relative_to(ENGINE).parts)
            and p.suffix not in (".pyc", ".dll", ".dylib", ".so")]
    dst = into / "engine"
    for name in names:
        src = ROOT / name
        if src.is_file():
            (into / name).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src, into / name)
    if not (dst / "pyproject.toml").is_file() or not (dst / "src" / "aftertake_engine" / "__init__.py").is_file():
        raise Problem("the engine's sources were not copied")
    return dst


def pip_install_cmd(uv: str, site: Path, pyver: str) -> list:
    return [uv, "pip", "install", "--target", site, "--python-platform", PYTHON_PLATFORM, "--python-version", pyver,
            "--no-deps"]


def install(uv: str, out: Path, extra: str, pyver: str, work: Path) -> int:
    """The lock's pins (Windows wheels only, hashes checked), then aftertake-engine, not editable."""
    site = out / SITE
    site.mkdir(parents=True, exist_ok=True)
    before = {p.name for p in site.iterdir()}
    text = export_requirements(uv, extra)
    problems = check_requirements(text, extra)
    if problems:
        raise Problem("; ".join(problems))
    windows, kept, dropped = windows_requirements(text, pyver)
    log(f"   {len(kept)} of {len(kept) + len(dropped)} pins apply on Windows x64"
        + (f" (left out by their markers: {', '.join(dropped)})" if dropped else ""))
    req = work / f"requirements-{extra}-win-x64.txt"
    with open(req, "w", encoding="utf-8", newline="\n") as f:     # Path.write_text takes newline= from 3.10
        f.write(windows)
    run(pip_install_cmd(uv, site, pyver) + ["--only-binary", ":all:", "--require-hashes", "-r", req])
    run(pip_install_cmd(uv, site, pyver) + ["--no-editable", engine_source_copy(work / "src")])
    # --target puts console scripts in <target>/bin, each naming the Python of the machine that built it:
    # the app never runs them (the launchers below do that), so they go
    for name in ("bin", "Scripts"):
        if name not in before and (site / name).is_dir():
            rmtree(site / name)
    missing = sorted({_canonical(n) for n in kept} - installed_names(site))
    if missing or "aftertake-engine" not in installed_names(site):
        raise Problem(f"not installed: {', '.join(missing) or 'aftertake-engine'}")
    return len(kept)


# -- the parts -------------------------------------------------------------------------------------------
FFMPEG_FALLBACK_WARNING = (
    "warning: no --ffmpeg given: shipping imageio-ffmpeg's ffmpeg.exe, which may be a GPL build (its licence "
    "then covers the bundle). For a release, pass --ffmpeg PATH to a pinned LGPL build and --require-custom-ffmpeg; "
    "the manifest records ffmpeg_source and ffmpeg_custom: false.")


def require_custom_ffmpeg(args) -> None:
    """--require-custom-ffmpeg without --ffmpeg: refused before anything is made."""
    if getattr(args, "require_custom_ffmpeg", False) and not args.ffmpeg:
        raise Problem("--require-custom-ffmpeg: pass --ffmpeg PATH (a pinned LGPL ffmpeg.exe); "
                      "imageio-ffmpeg's build is not shipped in a release bundle")


def place_ffmpeg(out: Path, custom: Path | None) -> str:
    """One ffmpeg.exe, at engine/ffmpeg.exe: imageio-ffmpeg's moved there (not copied), or `custom` copied
    there with imageio-ffmpeg's deleted. Where it came from."""
    target = out / FFMPEG
    binaries = out / SITE / "imageio_ffmpeg" / "binaries"
    found = sorted(p for p in binaries.glob("ffmpeg*") if p.is_file()) if binaries.is_dir() else []
    if custom is not None:
        if not custom.is_file() or not is_pe(custom):
            raise Problem(f"--ffmpeg {custom}: not a Windows program")
        shutil.copy2(custom, target)
        source = f"--ffmpeg {custom.name}"
    else:
        exes = [p for p in found if p.suffix.lower() == ".exe"] or found
        if len(exes) != 1:
            raise Problem(f"imageio_ffmpeg/binaries holds {[p.name for p in found] or 'no ffmpeg'}; pass --ffmpeg")
        if not is_pe(exes[0]):
            raise Problem(f"{exes[0].name} is not a Windows program (installed for another platform?)")
        target.unlink(missing_ok=True)
        shutil.move(str(exes[0]), str(target))
        source = f"imageio-ffmpeg {exes[0].name}"
    for p in found:
        p.unlink(missing_ok=True)
    return source


FFMPEG_LGPL = "LGPL-2.1+"
FFMPEG_NOTICES = "engine/licenses/ffmpeg"
FFMPEG_TEXTS = ("ffmpeg-COPYING.LGPLv2.1", "ffmpeg-LICENSE.md", "libogg-COPYING", "libvorbis-COPYING", "opus-COPYING")
PYTHON_NOTICES = "engine/THIRD_PARTY_PYTHON.md"


def ffmpeg_info(path: Path) -> dict:
    """What an ffmpeg is: {"version", "configuration", "license"}. `<ffmpeg> -hide_banner -version` gives the
    version and the configure line; the licence comes from that line (--enable-gpl, --enable-nonfree,
    --enable-version3) and from the licence string every FFmpeg library compiles in ("LGPL version 2.1 or
    later", "GPL version 2 or later", "nonfree and unredistributable"), which is read from the file's bytes,
    so a program that cannot run here is still judged. `license`: LGPL-2.1+, LGPL-3.0+, GPL, nonfree, unknown."""
    version = configuration = None
    try:
        r = subprocess.run([str(path), "-hide_banner", "-version"], capture_output=True, text=True, timeout=60,
                           env=None if os.name == "nt" else {"PATH": "/usr/bin:/bin", "LC_ALL": "C"}, stdin=subprocess.DEVNULL)
        if r.returncode == 0:
            m = re.search(r"^ffmpeg version (\S+)", r.stdout, re.M)
            version = m.group(1) if m else None
            m = re.search(r"^configuration:(.*)$", r.stdout, re.M)
            configuration = m.group(1).strip() if m else None
    except (OSError, subprocess.SubprocessError, UnicodeError):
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


def git_state(root: Path = ROOT) -> dict:
    """The commit the bundle is made from and whether the tree had changes (the research notes RESEARCH*, never
    part of the app, are not counted). None for both outside a git checkout."""
    try:
        commit = subprocess.run(["git", "-C", str(root), "rev-parse", "HEAD"], capture_output=True, text=True,
                                timeout=30, check=True).stdout.strip()
        status = subprocess.run(["git", "-C", str(root), "status", "--porcelain", "--", ".", ":(exclude)RESEARCH*",
                                 ":(exclude)projects", ":(exclude)exports", ":(exclude).omx", ":(exclude).omc"],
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


def packages_at(out: Path, site: Path) -> list[dict]:
    """Every installed distribution in the bundle's site-packages: name, version, licence, licence files (in its
    .dist-info, its licenses/ folder, and beside its top-level packages), as paths relative to the bundle."""
    found = []
    for dist in sorted(site.glob("*.dist-info")) if site.is_dir() else []:
        meta = _metadata(dist)
        name = (meta.get("Name") if meta else None) or dist.name.split("-")[0]
        version = (meta.get("Version") if meta else None) or dist.name[:-len(".dist-info")].split("-")[-1]
        files: set[Path] = set()
        for declared in (meta.get_all("License-File") or []) if meta else []:
            for cand in (dist / "licenses" / declared, dist / declared):
                if ".." not in cand.parts and dist in cand.parents and cand.is_file() and cand.stat().st_size:
                    files.add(cand)
        for p in dist.rglob("*"):
            if p.is_file() and p.stat().st_size and (LICENSE_NAME.match(p.name) or "licenses" in p.relative_to(dist).parts[:-1]):
                files.add(p)
        for top in _top_levels(dist):
            folder = site / top
            if folder.parent != site or not folder.is_dir():
                continue
            for p in folder.iterdir():
                if p.is_file() and p.stat().st_size and LICENSE_NAME.match(p.name):
                    files.add(p)
                elif p.is_dir() and p.name.lower() in ("licenses", "license", "licences"):
                    files.update(q for q in p.rglob("*") if q.is_file() and q.stat().st_size)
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


def check_ffmpeg_license(info: dict, path: Path, required: bool) -> None:
    if not required:
        if info["license"] != FFMPEG_LGPL:
            log(f"warning: ffmpeg licence {info['license']} (development only)")
        return
    cfg = info.get("configuration") or ""
    if (info["license"] != FFMPEG_LGPL or "--disable-gpl" not in cfg.split()
            or re.search(r"--enable-(?:gpl|nonfree|version3)|x26[45]", cfg)):
        raise Problem(f"--require-custom-ffmpeg: expected LGPL-2.1+ ffmpeg, got {info['license']} ({cfg})")
    with path.open("rb") as f:
        mz = f.read(64)
        if len(mz) == 64 and mz.startswith(b"MZ"):
            f.seek(int.from_bytes(mz[60:], "little"))
            header = f.read(26)
            if header.startswith(b"PE\0\0\x64\x86") and header[24:] == b"\x0b\x02":
                return
    raise Problem(f"{path}: expected a Windows x64 PE32+ executable")


def place_ffmpeg_notices(out: Path, custom: Path | None, license_: str, required: bool) -> list[str]:
    if custom is None or license_ != FFMPEG_LGPL:
        return []
    top = custom.resolve().parent.parent
    sources = [top / "share/licenses" / name for name in FFMPEG_TEXTS] + [top / "BUILDINFO.json"]
    if not all(p.is_file() and p.stat().st_size for p in sources):
        if required:
            raise Problem(f"{custom}: incomplete share/licenses or BUILDINFO.json")
        return []
    dest = out / FFMPEG_NOTICES
    dest.mkdir(parents=True, exist_ok=True)
    for src in sources:
        shutil.copy2(src, dest / src.name)
    return [src.name for src in sources]


def python_notices(out: Path, pyver: str) -> bytes:
    packages = packages_at(out, out / SITE)
    apache = _apache_text(out, packages)
    lines = ["# AfterTake for Windows", "", f"CPython {pyver} (python-build-standalone, PSF-2.0)",
             f"- {PY}/LICENSE.txt", "", f"## Python packages ({len(packages)})", ""]
    for pkg in packages:
        lines.extend([f"### {pkg['name']} {pkg['version']}", "", f"- Licence: {pkg['license']}"])
        if pkg["files"]:
            lines.extend(f"- {rel}" for rel in pkg["files"])
        elif _canonical(pkg["name"]) == OWN_PACKAGE:
            lines.append("- LICENSE (AfterTake, MIT)")
        elif _is_apache(pkg["license"]) and apache:
            lines.append(f"- Apache License 2.0 text at {apache}")
        else:
            raise Problem(f"{pkg['name']} {pkg['version']}: no licence file in the bundle")
        lines.append("")
    return "\n".join(lines).encode("utf-8")


def verify_release(out: Path, manifest: dict) -> None:
    if manifest.get("ffmpeg_custom") is not True:
        raise Problem("--require-custom-ffmpeg: a custom LGPL build is required")
    ff = out / FFMPEG
    actual = ffmpeg_info(ff)
    check_ffmpeg_license(actual, ff, True)
    recorded_ffmpeg = manifest.get("ffmpeg")
    if not isinstance(recorded_ffmpeg, dict) or recorded_ffmpeg.get("license") != actual["license"]:
        raise Problem(f"{MANIFEST}: wrong or missing FFmpeg licence")
    folder = out / FFMPEG_NOTICES
    for path in [*(folder / name for name in FFMPEG_TEXTS), folder / "BUILDINFO.json", out / PY / "LICENSE.txt"]:
        if not path.is_file() or not path.stat().st_size:
            raise Problem(f"missing or empty: {path}")
    info = json.loads((folder / "BUILDINFO.json").read_text(encoding="utf-8"))
    actual_sha = sha256(ff)
    buildinfo_sha = info.get("binary_sha256") if isinstance(info, dict) else None
    unsigned_match = isinstance(buildinfo_sha, str) and buildinfo_sha == actual_sha
    pe_expected = manifest.get("ffmpeg_pe_content_sha256")
    pe_info = pe_authenticode_info(ff) if (not unsigned_match and isinstance(pe_expected, str)) else None
    signed_match = (
        isinstance(buildinfo_sha, str)
        and buildinfo_sha == manifest.get("ffmpeg_unsigned_sha256")
        and isinstance(pe_expected, str)
        and bool(re.fullmatch(r"[0-9a-f]{64}", pe_expected))
        and pe_info is not None
        and pe_info[1] is True
        and pe_info[0] == pe_expected
    )
    if (not isinstance(info, dict) or info.get("license") != "LGPL-2.1-or-later"
            or not (unsigned_match or signed_match) or not isinstance(info.get("ffmpeg"), dict)):
        raise Problem("BUILDINFO.json: missing provenance or wrong FFmpeg hash/licence")
    version = info["ffmpeg"].get("version")
    if not version or (actual["version"] and version != actual["version"]):
        raise Problem("BUILDINFO.json: missing or mismatched FFmpeg version")
    libs = info.get("static_libraries")
    if not isinstance(libs, list) or not {"libogg", "libvorbis", "opus"}.issubset(
            lib.get("name") for lib in libs if isinstance(lib, dict) and isinstance(lib.get("name"), str)):
        raise Problem("BUILDINFO.json: missing static library provenance")
    if not installed_names(out / SITE):
        raise Problem("missing Python package metadata")
    if (out / PYTHON_NOTICES).read_bytes() != python_notices(out, manifest["python_version"]):
        raise Problem(f"{PYTHON_NOTICES} is incomplete or outdated")


def place_stretch(out: Path, dll: Path) -> None:
    folder = out / STRETCH_DIR
    folder.mkdir(parents=True, exist_ok=True)
    for old in folder.glob("aftertake_stretch-*"):      # a library made from other sources is never loaded
        old.unlink()
    for src in (dll, dll.with_name(dll.name + ".sha256")):
        shutil.copy2(src, folder / src.name)


def launcher(args: str) -> bytes:
    """A .cmd that starts the bundle's Python from wherever the folder is. `%~dp0` is this file's folder with
    its backslash, expanded as wide characters, so spaces and Hangul in it are fine; the file itself is ASCII."""
    lines = [
        "@echo off",
        "rem Made by scripts/bundle-win-engine.py. Starts AfterTake's engine with the Python bundled beside it.",
        "setlocal disabledelayedexpansion",
        *LAUNCHER_ENV,
        "set PYTHONNOUSERSITE=1",
        'set "PYTHONHOME="',
        'set "PYTHONPATH="',
        'set "PYTHONUSERBASE="',
        'set "PYTHONSTARTUP="',
        'set "VIRTUAL_ENV="',
        f'"%~dp0engine\\python\\python.exe" {args}',
        "exit /b %ERRORLEVEL%",
    ]
    return ("\r\n".join(lines) + "\r\n").encode("ascii")


def stage_core(out: Path, dll: Path) -> None:
    if not dll.is_file() or not is_pe(dll):
        raise Problem(f"--stage-core {dll}: not a Windows DLL")
    shutil.copy2(dll, out / CORE)


# -- the manifest ----------------------------------------------------------------------------------------
def stretch_files(out: Path) -> list[str]:
    folder = out / STRETCH_DIR
    return sorted(f"{STRETCH_DIR}/{p.name}" for p in folder.glob("aftertake_stretch-*")) if folder.is_dir() else []


def recorded(out: Path) -> list[str]:
    """The files whose hash the manifest keeps: the key files that are there, and the stretch library."""
    notices = sorted(p.relative_to(out).as_posix() for p in (out / FFMPEG_NOTICES).glob("*") if p.is_file())
    return [rel for rel in (*KEY_FILES, PYTHON_NOTICES) if (out / rel).is_file()] + notices + stretch_files(out)


def winui_summary(out: Path) -> dict:
    strings, theme, assets = out / "Strings", out / "Themes" / "ThemeResources.xaml", out / "Assets"
    return {
        "strings": {"present": strings.is_dir(),
                    "locales": sorted(p.parent.name for p in strings.glob("*/Resources.resw")),
                    "files": sum(1 for p in strings.rglob("*") if p.is_file()) if strings.is_dir() else 0,
                    "manifest": (strings / "strings.manifest.json").is_file()},
        "theme": {"present": theme.is_file(), "sha256": sha256(theme) if theme.is_file() else None},
        "assets": {"present": assets.is_dir(),
                   "files": sorted(p.name for p in assets.iterdir() if p.is_file()) if assets.is_dir() else []},
    }


def now_utc() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def write_manifest(out: Path, base: dict) -> dict:
    manifest = dict(base)
    manifest["files"] = {rel: {"sha256": sha256(out / rel), "size": (out / rel).stat().st_size}
                         for rel in recorded(out)}
    manifest["winui_resources"] = winui_summary(out)
    write_bytes_atomic(out / MANIFEST, (json.dumps(manifest, ensure_ascii=False, indent=2) + "\n").encode("utf-8"))
    return manifest


def write_sha256_sidecars(out: Path) -> list[str]:
    """Each stretch library's .sha256 from its bytes as they are now (after Authenticode signing)."""
    written = []
    for rel in stretch_files(out):
        if rel.endswith(".dll"):
            lib = out / rel
            write_bytes_atomic(lib.with_name(lib.name + ".sha256"), f"{sha256(lib)}\n".encode("ascii"))
            written.append(rel)
    return written


def refresh_manifest(out: Path) -> dict:
    try:
        old = json.loads((out / MANIFEST).read_text(encoding="utf-8"))
    except (OSError, ValueError) as e:
        raise Problem(f"{out / MANIFEST}: {e}") from e
    sidecars = write_sha256_sidecars(out)
    base = {k: v for k, v in old.items() if k not in ("files", "winui_resources")}
    base["refreshed_at_utc"] = now_utc()
    if old.get("stretch") and sidecars:
        base["stretch"] = {**old["stretch"], "sha256": sha256(out / sidecars[0])}
    return write_manifest(out, base)


# -- verify ----------------------------------------------------------------------------------------------
def verify(out: Path, require_custom_ffmpeg: bool = False) -> list[str]:
    problems: list[str] = []
    if not out.is_dir():
        return [f"{out}: no such folder"]
    required = [f"{PY}/python.exe", FFMPEG, *LAUNCHERS, *NOTICES, MANIFEST,
                f"{SITE}/aftertake_engine/__init__.py", f"{SITE}/aftertake_engine/cli.py"]
    problems += [f"missing: {rel}" for rel in required if not (out / rel).is_file()]
    problems += [f"{rel} is not a Windows program (no MZ header)" for rel in PE_FILES
                 if (out / rel).is_file() and not is_pe(out / rel)]
    problems += [f"{rel} is empty" for rel in NOTICES if (out / rel).is_file() and not (out / rel).stat().st_size]
    for p in out.rglob("pyvenv.cfg"):
        problems.append(f"{p.relative_to(out).as_posix()}: a virtual environment's file; the bundle's Python "
                        "would look for the machine that built it")
    # one ffmpeg: engine/ffmpeg.exe and nothing like it anywhere else
    for p in out.rglob("ffmpeg*"):
        rel = p.relative_to(out).as_posix()
        if p.is_file() and rel != FFMPEG and p.suffix.lower() in (".exe", ""):
            problems.append(f"{rel}: a second ffmpeg (the bundle keeps one, at {FFMPEG})")
    site = out / SITE
    # installed, not editable: no .pth or finder pointing back at a source tree
    for p in list(site.glob("*.pth")) + list(site.glob("__editable__*")):
        text = p.read_text(encoding="utf-8", errors="replace") if p.is_file() else ""
        if p.name.startswith("__editable__") or "aftertake" in text.lower():
            problems.append(f"{p.name}: aftertake-engine is installed editable")
    for direct in site.glob("aftertake_engine-*.dist-info/direct_url.json"):
        try:
            if json.loads(direct.read_text(encoding="utf-8")).get("dir_info", {}).get("editable"):
                problems.append(f"{direct.parent.name}: installed editable")
        except ValueError:
            problems.append(f"{direct}: unreadable")
    problems += verify_launchers(out)
    problems += verify_stretch(out)
    problems += verify_manifest(out)
    if require_custom_ffmpeg and not problems:
        try:
            verify_release(out, json.loads((out / MANIFEST).read_text(encoding="utf-8")))
        except (Problem, OSError, ValueError) as e:
            problems.append(str(e))
    return problems


def verify_launchers(out: Path) -> list[str]:
    problems = []
    for name, args in LAUNCHERS.items():
        try:
            data = (out / name).read_bytes()
        except OSError:
            continue                                    # reported as missing
        if data.count(b"\n") != data.count(b"\r\n") or not data.endswith(b"\r\n"):
            problems.append(f"{name}: not CRLF line ends throughout")
        try:
            lines = data.decode("ascii").split("\r\n")
        except UnicodeDecodeError:
            problems.append(f"{name}: not ASCII")
            continue
        if lines[0] != "@echo off" or "setlocal disabledelayedexpansion" not in lines:
            problems.append(f"{name}: does not start with @echo off and setlocal")
        problems += [f"{name}: no `{env}`" for env in LAUNCHER_ENV if env not in lines]
        call = f'"%~dp0engine\\python\\python.exe" {args}'
        if call not in lines:
            problems.append(f"{name}: does not run {call}")
    return problems


def verify_stretch(out: Path) -> list[str]:
    folder = out / STRETCH_DIR
    dlls = sorted(folder.glob("aftertake_stretch-*.dll")) if folder.is_dir() else []
    if not dlls:
        return []
    pkg = out / SITE / "aftertake_engine"
    try:
        expected = stretch_name(pkg)                    # from the bundle's own sources, as its engine computes it
    except (OSError, Problem) as e:
        return [f"stretch library: {e}"]
    problems = []
    if len(dlls) > 1:
        problems.append(f"{len(dlls)} stretch libraries: {[p.name for p in dlls]}")
    for dll in dlls:
        problems += check_stretch_pair(dll, expected)
        if not is_pe(dll):
            problems.append(f"{dll.name} is not a Windows DLL")
    return problems


def verify_manifest(out: Path) -> list[str]:
    try:
        manifest = json.loads((out / MANIFEST).read_text(encoding="utf-8"))
    except OSError:
        return []                                       # reported as missing
    except ValueError as e:
        return [f"{MANIFEST}: {e}"]
    problems = [f"{MANIFEST}: no {k}" for k in ("version", "target", "ml_extra", "python_version",
                                               "created_at_utc", "files", "winui_resources") if k not in manifest]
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
            problems.append(f"{rel}: changed since the manifest was written (size or SHA-256)")
    for rel in recorded(out):
        if rel not in files:
            problems.append(f"{rel}: in the bundle, not in the manifest (run --refresh-manifest)")
    problems += [f"{MANIFEST}: {rel} is not recorded" for rel in (FFMPEG, *LAUNCHERS) if rel not in files]
    return problems


# -- the smoke test (Windows) ------------------------------------------------------------------------------
SMOKE = r'''
import json, os, subprocess, sys
from pathlib import Path

out = Path(sys.argv[1]).resolve()
want_stretch = sys.argv[2] == "1"
py_root = (out / "engine" / "python").resolve()
assert Path(sys.prefix).resolve() == py_root, ("prefix", sys.prefix)
assert sys.prefix == sys.base_prefix, ("a virtual environment", sys.base_prefix)

import aftertake_engine
from aftertake_engine import _os, _stretch_native, codec, project
import aftertake_engine.mcp_server                                       # the MCP server's dependencies import

pkg = Path(aftertake_engine.__file__).resolve()
assert py_root in pkg.parents, ("not the bundle's install", str(pkg))
home = Path(os.environ["USERPROFILE"])
assert project.projects_root() == home / "AfterTake" / "Projects", ("projects", str(project.projects_root()))
ff = Path(project.ffmpeg()).resolve()
assert ff == (out / "engine" / "ffmpeg.exe").resolve(), ("ffmpeg", str(ff))
assert not project.external_binaries_allowed()
filters = subprocess.check_output([ff, "-hide_banner", "-filters"], text=True)
assert "ebur128" in filters.split()
enc = codec.encoders()
missing = [e for e in ("aac", "alac", "libopus", "libvorbis") if e not in enc]
assert not missing, ("encoders missing", missing)
report = {"engine": str(pkg.parent), "projects": str(project.projects_root()), "ffmpeg": str(ff),
          "encoders": sorted(e for e in enc if e in ("aac", "alac", "libopus", "libvorbis", "flac", "libmp3lame"))}
if json.loads((out / "bundle-manifest.json").read_text(encoding="utf-8"))["ml_extra"] == "ml-onnx":
    from importlib.metadata import version

    import numpy as np
    import swift_f0
    from aftertake_engine import melody

    assert py_root in Path(swift_f0.__file__).resolve().parents, swift_f0.__file__
    sr = 16000
    tone = 0.3 * np.sin(2 * np.pi * 440 * np.arange(sr) / sr)
    report["pitch"] = {"swift-f0 version": version("swift-f0")}
    for backend in ("swift-f0", "auto"):
        track = melody.track(tone, sr, "vocals", backend=backend)
        voiced = [pitch for pitch in track["contour"] if pitch is not None]
        assert track["algorithm"] == "swift-f0" and len(voiced) > 70, (backend, track)
        midi = float(np.median(voiced))
        assert abs(midi - 69) < 0.1, (backend, midi)
        report["pitch"][backend] = midi
if want_stretch:
    import numpy as np

    _os.find_cxx = lambda: None                                        # a user's PC: no compiler
    assert _stretch_native._prebuilt() is not None, ("prebuilt stretch did not load", str(_stretch_native.prebuilt_path()))
    sr = 48000
    t = np.arange(sr) / sr
    x = (0.3 * np.stack([np.sin(2 * np.pi * 220 * t), np.sin(2 * np.pi * 330 * t)], axis=1)).astype(np.float32)
    info = {}
    y = _stretch_native.stretch(x, sr, 2.0, 1.0, keep_formant=True, info=info)
    assert info == {"backend": "native", "formant": "ok"}, info
    assert y.shape == x.shape and np.isfinite(y).all() and float(np.abs(y).max()) > 0.01, y.shape
    report["stretch"] = {"library": _stretch_native.prebuilt_path().name, **info}
print("SMOKE " + json.dumps(report, ensure_ascii=False))
'''


def run_smoke(out: Path) -> list[str]:
    if os.name != "nt":
        return ["--run-smoke runs the bundle's python.exe: only on Windows"]
    # every check runs in a folder of its own (cwd=work): a relative --verify DIR would be looked for there, by
    # the smoke script (whose sys.prefix then is not under it) and by cmd.exe for the launchers ("The system
    # cannot find the path specified"). Windows finds a relative python.exe from this process's folder instead.
    out = out.resolve()
    python = out / PY / "python.exe"
    has_stretch = bool(list((out / STRETCH_DIR).glob("aftertake_stretch-*.dll"))) if (out / STRETCH_DIR).is_dir() else False
    work = Path(tempfile.mkdtemp(prefix="aftertake-smoke-"))
    try:
        home = work / "사용자 home"
        home.mkdir()
        env = {k: v for k, v in os.environ.items() if k.upper() not in SMOKE_DROP}
        env.update(USERPROFILE=str(home), LOCALAPPDATA=str(work / "Local"), AFTERTAKE_NATIVE_CACHE=str(work / "native"),
                   PYTHONUTF8="1", PYTHONIOENCODING="utf-8", PYTHONNOUSERSITE="1", PYTHONDONTWRITEBYTECODE="1")
        script = work / "smoke.py"
        with open(script, "w", encoding="utf-8", newline="\n") as f:
            f.write(SMOKE)
        problems = []
        checks = [
            ("engine", [python, script, out, "1" if has_stretch else "0"]),
            ("cli --help", [python, "-m", "aftertake_engine.cli", "--help"]),
            ("aftertake-engine.cmd --help", [out / "aftertake-engine.cmd", "--help"]),
            ("aftertake-mcp.cmd --help", [out / "aftertake-mcp.cmd", "--help"]),
        ]
        polluted = dict(env, **{key: str(work / "invalid") for key in SMOKE_DROP[:6]})
        for what, cmd in checks:
            child_env = polluted if str(cmd[0]).endswith(".cmd") else env
            r = run(cmd, capture=True, check=False, env=child_env, cwd=work, timeout=600)
            if r.returncode != 0:
                problems.append(f"smoke {what}: exit {r.returncode}\n{r.stdout[-2000:]}{r.stderr[-4000:]}")
            elif what == "engine":
                log(next((line for line in r.stdout.splitlines() if line.startswith("SMOKE ")), r.stdout.strip()))
            else:
                log(f"smoke {what}: exit 0")
        return problems
    finally:
        shutil.rmtree(work, ignore_errors=True)


# -- build -----------------------------------------------------------------------------------------------
def check_out(out: Path) -> None:
    """Only an empty or absent folder, or an earlier bundle, is built into (and an earlier one is emptied)."""
    resolved = out.resolve()
    if resolved == ROOT or resolved in ROOT.parents or ENGINE == resolved or ENGINE in resolved.parents:
        raise Problem(f"--out {out}: not a place for a bundle")
    if resolved.exists() and (not resolved.is_dir() or (any(resolved.iterdir()) and not (resolved / MANIFEST).is_file())):
        raise Problem(f"--out {out} holds other things (no {MANIFEST}): left alone")


def plan(args, uv: str) -> list[str]:
    out = args.out
    steps = []
    if args.python_dir:
        steps.append(f"copy the Python {args.python_dir} -> {out / PY} (without pyvenv.cfg and links)")
    else:
        steps.append(f"{uv} python install cpython-{args.python_version}-windows-x86_64-none --install-dir <temp> "
                     f"--no-bin --no-registry; copy it -> {out / PY}")
    if args.skip_install:
        steps.append("install nothing (--skip-install): the Python folder already holds the engine")
    else:
        steps.append(" ".join(export_cmd(uv, args.ml_extra)) + " > requirements.txt")
        base = " ".join(str(c) for c in pip_install_cmd(uv, out / SITE, args.python_version or "<python>"))
        steps.append(f"{base} --only-binary :all: --require-hashes -r requirements.txt")
        steps.append(f"{base} --no-editable <copy of engine/pyproject.toml + engine/src>")
    steps.append(f"ffmpeg: copy {args.ffmpeg} -> {FFMPEG}, delete imageio_ffmpeg/binaries/ffmpeg*" if args.ffmpeg
                 else f"ffmpeg: move imageio_ffmpeg/binaries/ffmpeg-*.exe -> {FFMPEG} (one copy; may be a GPL "
                      f"build: pass --ffmpeg for a release)")
    try:
        dll = find_prebuilt(args.stretch_prebuilt)
        steps.append(f"stretch: {dll} + .sha256 -> {STRETCH_DIR}/" if dll else
                     f"stretch: none ({stretch_name()} not given and not in {PREBUILT_DEFAULT.relative_to(ROOT)})")
    except Problem as e:
        steps.append(f"stretch: would fail: {e}")
    if args.include_uv:
        steps.append(f"uv: copy {args.uv or uv} -> {UV_EXE}")
    if args.stage_core:
        steps.append(f"core: copy {args.stage_core} -> {CORE}")
    steps.append(f"write {', '.join(LAUNCHERS)} (CRLF), copy {', '.join(NOTICES)}, write {MANIFEST}, --verify"
                 + (", --run-smoke" if args.run_smoke else ""))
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
    if args.require_custom_ffmpeg:
        check_ffmpeg_license(ffmpeg_info(args.ffmpeg), args.ffmpeg, True)
    check_out(out)
    dll = find_prebuilt(args.stretch_prebuilt)          # fail before anything is made
    uv_src = None
    if args.include_uv:
        uv_src = args.uv or Path(uv)
        if not uv_src.is_file() or not is_pe(uv_src):
            raise Problem(f"uv to bundle ({uv_src}) is not a Windows uv.exe; pass --uv PATH\\uv.exe")
    work = Path(tempfile.mkdtemp(prefix="aftertake-bundle-"))
    try:
        rmtree(out)
        out.mkdir(parents=True)
        src_python = args.python_dir or fetch_python(uv, args.python_version, work / "python")
        log(f"== Python: {src_python}")
        left_out = copy_python(src_python, out / PY)
        if left_out:
            log(f"   left out: {', '.join(left_out)}")
        pyver = python_version(out / PY) or args.python_version
        npins = 0
        if not args.skip_install:
            log(f"== dependencies ({args.ml_extra}) and aftertake-engine for Python {pyver}, {PYTHON_PLATFORM}")
            npins = install(uv, out, args.ml_extra, pyver, work)
        log("== ffmpeg")
        ffmpeg_source = place_ffmpeg(out, args.ffmpeg)
        log(f"   {FFMPEG} <- {ffmpeg_source}")
        if not args.ffmpeg:
            print(FFMPEG_FALLBACK_WARNING, file=sys.stderr)
        if dll is not None:
            place_stretch(out, dll)
            log(f"== stretch: {dll.name}")
        else:
            log("== stretch: no prebuilt library (the engine will stretch without formant preservation)")
        if uv_src is not None:
            shutil.copy2(uv_src, out / UV_EXE)
        for name, cmd_args in LAUNCHERS.items():
            write_bytes_atomic(out / name, launcher(cmd_args))
        for name in NOTICES:
            shutil.copy2(ROOT / name, out / name)
        if args.stage_core:
            stage_core(out, args.stage_core)
        ff = ffmpeg_info(out / FFMPEG)
        check_ffmpeg_license(ff, out / FFMPEG, args.require_custom_ffmpeg)
        texts = place_ffmpeg_notices(out, args.ffmpeg, ff["license"], args.require_custom_ffmpeg)
        write_bytes_atomic(out / PYTHON_NOTICES, python_notices(out, pyver))
        ff_pe = pe_authenticode_info(out / FFMPEG)
        base = {"name": "AfterTake", "version": engine_version(), "target": TARGET, "ml_extra": args.ml_extra,
                "python_version": pyver, "python_platform": PYTHON_PLATFORM, "created_at_utc": now_utc(),
                "uv_lock_sha256": sha256(ENGINE / "uv.lock"), "pins": npins, "ffmpeg_source": ffmpeg_source,
                "ffmpeg_custom": bool(args.ffmpeg), "ffmpeg": ff, "ffmpeg_notices": texts,
                "ffmpeg_unsigned_sha256": sha256(out / FFMPEG),
                **({"ffmpeg_pe_content_sha256": ff_pe[0]} if ff_pe is not None else {}),
                **git_state(),
                **({} if args.ffmpeg else {"ffmpeg_license_review": "imageio-ffmpeg build, may be GPL: "
                                                                     "pass --ffmpeg for a release"}),
                "stretch": ({"library": dll.name, "abi": stretch_abi(), "source_digest": stretch_digest()}
                            if dll else None)}
        manifest = write_manifest(out, base)
    finally:
        shutil.rmtree(work, ignore_errors=True)
    problems = verify(out, args.require_custom_ffmpeg)
    if args.run_smoke and not problems:
        problems += run_smoke(out)
    for p in problems:
        print(p, file=sys.stderr)
    size = sum(p.stat().st_size for p in out.rglob("*") if p.is_file())
    log(f"{out}: {TARGET} bundle, {args.ml_extra}, Python {pyver}, {npins} pins, {len(manifest['files'])} files "
        f"hashed, {size / 1e6:.1f} MB, {len(problems)} problems")
    return 1 if problems else 0


def main(argv: list[str]) -> int:
    for stream in (sys.stdout, sys.stderr):     # a Hangul path on a cp1252 console is printed, not a crash
        try:
            stream.reconfigure(errors="backslashreplace")
        except (AttributeError, ValueError):
            pass
    ap = argparse.ArgumentParser(prog="bundle-win-engine.py", description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = ap.add_mutually_exclusive_group(required=True)
    mode.add_argument("--out", type=Path, metavar="DIR")
    mode.add_argument("--verify", type=Path, metavar="DIR")
    mode.add_argument("--refresh-manifest", type=Path, metavar="DIR")
    mode.add_argument("--check-exports", action="store_true")
    ap.add_argument("--ml-extra", choices=EXTRAS, default="ml-onnx")
    ap.add_argument("--python-dir", type=Path)
    ap.add_argument("--python-version", default="3.12")
    ap.add_argument("--ffmpeg", type=Path)
    ap.add_argument("--require-custom-ffmpeg", action="store_true")
    ap.add_argument("--stretch-prebuilt", type=Path)
    ap.add_argument("--include-uv", action="store_true")
    ap.add_argument("--uv", type=Path)
    ap.add_argument("--stage-core", type=Path)
    ap.add_argument("--skip-install", action="store_true")
    ap.add_argument("--run-smoke", action="store_true")
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args(argv)
    try:
        if args.check_exports:
            return check_exports(find_uv())
        if args.verify:
            problems = verify(args.verify, args.require_custom_ffmpeg)
            if args.run_smoke and not problems:
                problems += run_smoke(args.verify)
            for p in problems:
                print(p, file=sys.stderr)
            log(f"{args.verify}: {len(problems)} problems" + (" (smoke test run)" if args.run_smoke else ""))
            return 1 if problems else 0
        if args.refresh_manifest:
            out = args.refresh_manifest
            if args.stage_core:
                stage_core(out, args.stage_core)
            manifest = refresh_manifest(out)
            res = manifest["winui_resources"]
            log(f"{out / MANIFEST}: {len(manifest['files'])} files hashed; WinUI: "
                f"{len(res['strings']['locales'])} string languages, theme {'yes' if res['theme']['present'] else 'no'}, "
                f"{len(res['assets']['files'])} assets")
            return 0
        return build(args)
    except (Problem, subprocess.CalledProcessError, OSError) as e:
        print(f"bundle-win-engine: {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
