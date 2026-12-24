"""The Windows app's packaging, on any system: the icon and tile images made from the Mac app's icon
(scripts/export-winui-icons.py) and the engine bundle (scripts/bundle-win-engine.py), assembled here from a
made-up Python folder. What only Windows can show (the bundle's own python.exe running, the native stretch
library loading) runs in CI: `.github/workflows/windows-core.yml`, job `windows-bundle`, `--verify --run-smoke`."""
import base64
import hashlib
import importlib.util
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import zlib
from pathlib import Path

import pytest

from aftertake_engine import _os, _stretch_native

ROOT = Path(__file__).resolve().parents[2]
ICNS = ROOT / "app" / "Resources" / "AppIcon.icns"
PKG = ROOT / "engine" / "src" / "aftertake_engine"


def _script(name: str):
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), ROOT / "scripts" / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


icons = _script("export-winui-icons")
bundler = _script("bundle-win-engine")


@pytest.fixture(scope="module")
def icon():
    return icons.Icon(ICNS.read_bytes())


@pytest.fixture(scope="module")
def assets(tmp_path_factory, icon):
    out = tmp_path_factory.mktemp("Assets 한글")
    assert icons.main(["--out", str(out)]) == 0
    return out


# -- the icon -------------------------------------------------------------------------------------------
def test_the_icon_check_passes_and_writes_nothing(capsys):
    before = {p.name for p in (ROOT / "windows" / "WinUI").iterdir()}
    assert icons.main(["--check"]) == 0
    out = capsys.readouterr().out
    assert "0 problems; checked in a temp folder, nothing written" in out
    assert {p.name for p in (ROOT / "windows" / "WinUI").iterdir()} == before


def test_apples_run_length_planes():
    # 0x80 and up: the next byte (n - 125) times; below 0x80: n + 1 bytes as they are
    assert icons.unpack_icns_rle(bytes([0x80, 7, 0x02, 1, 2, 3]), 6) == bytearray([7, 7, 7, 1, 2, 3])
    assert icons.unpack_icns_rle(bytes([0xFF, 9]), 130) == bytearray([9] * 130)
    with pytest.raises(icons.Problem):
        icons.unpack_icns_rle(bytes([0x80, 7]), 4)                  # ends early
    with pytest.raises(icons.Problem):
        icons.unpack_icns_rle(bytes([0x81, 7]), 3)                  # runs past the size


def test_ic04_decodes_to_the_16_px_drawing(icon):
    img = icons.decode_argb(icon.chunks["ic04"], 16)
    assert (img.width, img.height) == (16, 16) and len(img.rgba) == 16 * 16 * 4
    assert 100 < img.visible() < 256                               # the plate, clear corners
    assert img.pixel(0, 0)[3] == 0 and img.pixel(8, 8)[3] == 255
    r, g, b, a = img.pixel(2, 8)                                    # the white plate left of the bars
    assert a == 255 and min(r, g, b) > 200
    # the same decoder on the 32 px ARGB chunk gives exactly the 32 px PNG's pixels
    assert icons.decode_argb(icon.chunks["ic05"], 32).rgba == icons.png_decode(icon.chunks["ic11"]).rgba


def test_the_ico_holds_seven_png_sizes(assets, icon):
    data = (assets / "AppIcon.ico").read_bytes()
    reserved, kind, count = struct.unpack("<HHH", data[:6])
    assert (reserved, kind, count) == (0, 1, 7)
    entries = icons.ico_entries(data)
    assert [(w, h) for w, h, _ in entries] == [(s, s) for s in (16, 24, 32, 48, 64, 128, 256)]
    assert data[6 + 16 * 6] == 0                                  # 256 is written as 0 in the directory
    images = {}
    for w, h, png in entries:
        assert png[:8] == b"\x89PNG\r\n\x1a\n" and png[12:16] == b"IHDR"
        assert struct.unpack(">II", png[16:24]) == (w, h)
        images[w] = icons.png_decode(png)
    # exact where the .icns has the size
    assert images[16].rgba == icons.decode_argb(icon.chunks["ic04"], 16).rgba
    assert images[32].rgba == icons.png_decode(icon.chunks["ic11"]).rgba
    assert images[64].rgba == icons.png_decode(icon.chunks["ic12"]).rgba
    assert images[128].rgba == icons.png_decode(icon.chunks["ic07"]).rgba
    assert images[256].rgba == icons.png_decode(icon.chunks["ic08"]).rgba
    # made smaller from the drawing of their own layout: 24 from the five-bar 32, 48 from the seven-bar 128
    assert icon.source_for(24) == 32 and icon.source_for(48) == 128
    assert images[24].rgba == icons.resize(icons.png_decode(icon.chunks["ic11"]), 24, 24).rgba
    for side, img in images.items():
        r, g, b, a = img.pixel(int(side * 0.15), side // 2)       # the plate: opaque and light
        assert a >= 250 and min(r, g, b) >= 200, (side, (r, g, b, a))
        assert img.pixel(0, 0)[3] == 0                            # a clear corner


def _mean_difference(a, b) -> float:
    return sum(abs(x - y) for x, y in zip(a.rgba, b.rgba)) / len(a.rgba)


def test_small_sizes_come_from_the_five_bar_drawing(assets, icon):
    """make-icon.swift draws five bars and a wider marker at 16 and 32 px, seven bars above. The 24 px icon is
    the five-bar drawing made smaller, and that differs from what the seven-bar one would give."""
    entries = {w: icons.png_decode(png) for w, _, png in icons.ico_entries((assets / "AppIcon.ico").read_bytes())}
    five = icons.resize(icons.png_decode(icon.chunks["ic11"]), 24, 24)
    seven = icons.resize(icons.png_decode(icon.chunks["ic07"]), 24, 24)
    assert entries[24].rgba == five.rgba
    assert _mean_difference(entries[24], seven) > 4 * _mean_difference(entries[24], five) + 3
    assert entries[48].rgba == icons.resize(icons.png_decode(icon.chunks["ic07"]), 48, 48).rgba


def test_every_winui_png_has_its_size_and_the_icon_centred(assets, icon):
    assert set(icons.PNGS) == {
        "StoreLogo.png", "Square44x44Logo.png", "Square44x44Logo.scale-200.png",
        "Square44x44Logo.targetsize-24_altform-unplated.png", "Square44x44Logo.targetsize-48_altform-unplated.png",
        "Square150x150Logo.png", "Square150x150Logo.scale-200.png", "LockScreenLogo.scale-200.png",
        "Wide310x150Logo.scale-200.png", "SplashScreen.scale-200.png"}
    sizes = {"StoreLogo.png": (50, 50), "Square44x44Logo.png": (44, 44), "Square44x44Logo.scale-200.png": (88, 88),
             "Square44x44Logo.targetsize-24_altform-unplated.png": (24, 24),
             "Square44x44Logo.targetsize-48_altform-unplated.png": (48, 48), "Square150x150Logo.png": (150, 150),
             "Square150x150Logo.scale-200.png": (300, 300), "LockScreenLogo.scale-200.png": (48, 48),
             "Wide310x150Logo.scale-200.png": (620, 300), "SplashScreen.scale-200.png": (1240, 600)}
    for name, (w, h) in sizes.items():
        data = (assets / name).read_bytes()
        assert data[:8] == b"\x89PNG\r\n\x1a\n" and icons.png_size(data) == (w, h), name
        img = icons.png_decode(data)
        assert img.visible() > icons.PNGS[name][2] ** 2 // 2, name
        side = icons.PNGS[name][2]
        left, top = (w - side) // 2, (h - side) // 2
        # the square icon of that side, pixel for pixel, in the middle of a clear canvas
        square = icon.at(side)
        for y in range(side):
            o = ((top + y) * w + left) * 4
            assert img.rgba[o:o + side * 4] == square.rgba[y * side * 4:(y + 1) * side * 4], (name, y)
        if (w, h) != (side, side):
            assert img.visible() == square.visible(), name                     # nothing outside the square
            box = img.bbox()
            assert abs(box[0] - (w - box[2])) <= 1, (name, box)                # centred left to right
            assert box[0] > 0 and box[1] > 0 and box[2] < w and box[3] < h
    assert icon.source_for(300) == 512 and icon.source_for(150) == 512 and icon.source_for(88) == 256


def test_resizing_never_darkens_an_edge():
    """A white square on clear pixels that are black underneath (as a PNG stores them): every visible pixel
    of a smaller copy stays white, at whole and at fractional scales."""
    img = icons.Image(32, 32)
    for y in range(6, 26):
        for x in range(5, 27):
            o = (y * 32 + x) * 4
            img.rgba[o:o + 4] = b"\xff\xff\xff\xff"
    for size in (24, 17, 16, 11, 5):
        small = icons.resize(img, size, size)
        edge = 0
        for i in range(0, len(small.rgba), 4):
            r, g, b, a = small.rgba[i:i + 4]
            if a:
                assert (r, g, b) == (255, 255, 255), (size, i // 4, (r, g, b, a))
                edge += a < 255
        assert edge > 0                                              # there were partly covered pixels
        # the coverage is kept: total alpha scales with the area
        total = sum(small.rgba[3::4]) / 255
        assert abs(total - 20 * 22 * (size / 32) ** 2) < size * 0.6


def _png_with_filters(img, kinds) -> bytes:
    """A PNG whose rows use the given filter types (0-4), filtered the reference way, one byte at a time."""
    stride, bpp, raw, prev = img.width * 4, 4, b"", bytes(img.width * 4)
    for y in range(img.height):
        row = img.rgba[y * stride:(y + 1) * stride]
        kind = kinds[y % len(kinds)]
        out = bytearray()
        for i, x in enumerate(row):
            a = row[i - bpp] if i >= bpp else 0
            b = prev[i]
            c = prev[i - bpp] if i >= bpp else 0
            if kind == 0:
                pred = 0
            elif kind == 1:
                pred = a
            elif kind == 2:
                pred = b
            elif kind == 3:
                pred = (a + b) // 2
            else:
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pred = a if pa <= pb and pa <= pc else b if pb <= pc else c
            out.append((x - pred) & 255)
        raw += bytes([kind]) + bytes(out)
        prev = bytes(row)

    def chunk(t, body):
        return struct.pack(">I", len(body)) + t + body + struct.pack(">I", zlib.crc32(t + body) & 0xFFFFFFFF)

    ihdr = struct.pack(">IIBBBBB", img.width, img.height, 8, 6, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")


def test_png_filters_and_round_trip():
    img = icons.Image(19, 13)
    for i in range(len(img.rgba)):
        img.rgba[i] = (i * 37 + (i // 76) * 11) & 255
    for kinds in ([0], [1], [2], [3], [4], [4, 3, 2, 1, 0]):
        assert icons.png_decode(_png_with_filters(img, kinds)).rgba == img.rgba, kinds
    data = icons.png_encode(img)
    assert icons.png_decode(data).rgba == img.rgba and icons.png_encode(img) == data   # same bytes every time
    with pytest.raises(icons.Problem):
        icons.png_decode(data[:40] + bytes([data[40] ^ 1]) + data[41:])                # a CRC that does not match


# -- the engine bundle ------------------------------------------------------------------------------------
def _uv():
    return os.environ.get("UV") or shutil.which("uv")


@pytest.mark.skipif(_uv() is None, reason="uv is not on PATH")
def test_the_lock_exports_for_every_extra_without_writing(capsys):
    lock = ROOT / "engine" / "uv.lock"
    before = hashlib.sha256(lock.read_bytes()).hexdigest(), lock.stat().st_mtime_ns
    assert bundler.main(["--check-exports"]) == 0
    out = capsys.readouterr().out
    assert "--frozen --no-dev --no-editable --no-emit-project" in out and "0 problems" in out
    uv = _uv()
    found = {}
    for extra in ("ml-onnx", "ml-win", "none"):
        text = bundler.export_requirements(uv, extra)
        assert bundler.check_requirements(text, extra) == [], extra
        found[extra] = bundler.pins(text)
        assert "aftertake-engine" not in found[extra] and "-e " not in text
    assert "onnxruntime" in found["ml-onnx"] and "onnxruntime-directml" not in found["ml-onnx"]
    assert "onnxruntime-directml" in found["ml-win"] and "onnxruntime" not in found["ml-win"]
    assert not {"onnxruntime", "onnxruntime-directml"} & set(found["none"])
    assert (hashlib.sha256(lock.read_bytes()).hexdigest(), lock.stat().st_mtime_ns) == before


MARKERS = [
    "sys_platform != 'emscripten'", "sys_platform == 'win32'", "sys_platform == 'darwin'",
    "platform_machine == 'AMD64' and sys_platform == 'win32'",
    "platform_machine == 'arm64' and sys_platform == 'darwin'",
    "platform_python_implementation != 'PyPy'",
    "implementation_name != 'PyPy' and platform_python_implementation != 'PyPy'",
    "platform_machine == 'AMD64' or platform_machine == 'ARM64' or platform_machine == 'aarch64' "
    "or platform_machine == 'amd64' or platform_machine == 'arm64' or platform_machine == 'x86_64'",
    "python_full_version >= '3.13'", "python_full_version < '3.13'", "python_version < '3.11'",
    "(sys_platform == 'win32' or sys_platform == 'linux') and python_version >= '3.12'",
    "os_name == 'nt' and platform_system == 'Windows'", "'win' in sys_platform", "python_version ~= '3.10'",
    "python_full_version == '3.12.*'",
]


@pytest.mark.parametrize("marker", MARKERS)
def test_markers_are_read_as_a_windows_x64_cpython_reads_them(marker):
    """uv's --python-platform x86_64-pc-windows-msvc calls the machine "x86_64"; CPython on Windows says
    "AMD64", which is what the lock writes (onnxruntime-directml). The bundle decides the markers itself."""
    markers = pytest.importorskip("packaging.markers")
    env = bundler.marker_env("3.12.13")
    full = {**env, "platform_release": "10", "platform_version": "10.0.26100", "extra": ""}
    assert bundler.marker_holds(marker, env) == markers.Marker(marker).evaluate(full)


def test_an_unknown_marker_is_refused_not_guessed():
    for bad in ("platform_release >= '10'", "extra == 'ml'", "sys_platform == ", "(sys_platform == 'win32'"):
        with pytest.raises(bundler.Problem):
            bundler.marker_holds(bad, bundler.marker_env("3.12"))


@pytest.mark.skipif(_uv() is None, reason="uv is not on PATH")
def test_the_windows_pins_keep_directml_and_drop_what_is_for_other_systems():
    text = bundler.export_requirements(_uv(), "ml-win")
    windows, kept, dropped = bundler.windows_requirements(text, "3.12.13")
    for name in ("onnxruntime-directml", "protobuf", "sympy", "flatbuffers", "numpy", "pywin32"):
        assert name in kept, name
    assert dropped and all(name not in kept for name in dropped)
    assert ";" not in windows                                       # no marker left for uv to misread
    blocks = bundler.requirement_blocks(windows)
    assert [b[0] for b in blocks] == kept and all(b[3] and b[2] is None for b in blocks)   # every pin hashed


def test_the_requirement_check_refuses_what_should_not_ship():
    good = "numpy==2.0 \\\n    --hash=sha256:" + "a" * 64 + "\n"
    good += "".join(f"{n}==1.0 \\\n    --hash=sha256:{'b' * 64}\n" for n in bundler.BASE_PINS if n != "numpy")
    assert bundler.check_requirements(good, "none") == []
    assert bundler.check_requirements(good + "-e ./engine\n", "none")
    assert bundler.check_requirements(good + "onnxruntime==1.0 \\\n    --hash=sha256:" + "c" * 64 + "\n", "none")
    assert bundler.check_requirements(good, "ml-onnx") == ["ml-onnx: onnxruntime is missing"]
    assert bundler.check_requirements(good + "pyyaml==6.0\n", "none")                    # a pin without a hash


MZ = b"MZ\x90\x00"


def _fake_python(root: Path) -> Path:
    """A python-build-standalone folder for Windows as uv installs it, with the engine already in its
    site-packages (so nothing is installed: --skip-install) and imageio-ffmpeg's binary, plus a pyvenv.cfg
    that must not travel."""
    py = root / "cpython-3.12.13-windows-x86_64-none"
    site = py / "Lib" / "site-packages"
    (py / "include").mkdir(parents=True)
    (py / "python.exe").write_bytes(MZ + b"python")
    (py / "python312.dll").write_bytes(MZ + b"dll")
    (py / "include" / "patchlevel.h").write_text('#define PY_VERSION "3.12.13"\n', encoding="utf-8")
    (py / "pyvenv.cfg").write_text("home = C:\\build\\python\n", encoding="utf-8")
    (py / "Lib" / "test").mkdir(parents=True)
    (py / "Lib" / "test" / "pyvenv.cfg").write_text("home = elsewhere\n", encoding="utf-8")
    shutil.copytree(PKG, site / "aftertake_engine",
                    ignore=shutil.ignore_patterns("__pycache__", "*.pyc", "prebuilt", ".omc", ".omx", "*.dylib", "*.so"))
    bins = site / "imageio_ffmpeg" / "binaries"
    bins.mkdir(parents=True)
    (site / "imageio_ffmpeg" / "__init__.py").write_text("", encoding="utf-8")
    (bins / "ffmpeg-win64-v7.exe").write_bytes(MZ + b"imageio ffmpeg")
    (bins / "README.md").write_text("binaries\n", encoding="utf-8")
    return py


@pytest.fixture
def python_dir(tmp_path):
    return _fake_python(tmp_path / "src")


def _build(out: Path, python_dir: Path, *more: str) -> int:
    return bundler.main(["--out", str(out), "--python-dir", str(python_dir), "--skip-install", "--ml-extra", "none",
                         *more])


def _sha(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def test_a_bundle_is_assembled_from_a_python_folder(tmp_path, python_dir, monkeypatch):
    # Keep this fixture independent of a locally built Windows native-stretch DLL. The test exercises the
    # no-prebuilt bundle path; real bundle builds still discover and include the verified default library.
    monkeypatch.setattr(bundler, "PREBUILT_DEFAULT", tmp_path / "no-default-stretch")
    out = tmp_path / "AfterTake 한글 win-x64"
    assert _build(out, python_dir) == 0
    py, site = out / "engine" / "python", out / "engine" / "python" / "Lib" / "site-packages"
    assert (py / "python.exe").read_bytes() == MZ + b"python"
    assert not list(out.rglob("pyvenv.cfg"))                                   # neither at the top nor below
    bins = site / "imageio_ffmpeg" / "binaries"
    assert sorted(p.name for p in bins.iterdir()) == ["README.md"]             # one ffmpeg, moved
    assert (out / "engine" / "ffmpeg.exe").read_bytes() == MZ + b"imageio ffmpeg"
    assert sum(1 for p in out.rglob("ffmpeg*") if p.is_file()) == 1
    # the Python folder it came from is as it was
    assert (python_dir / "pyvenv.cfg").is_file()
    assert (python_dir / "Lib" / "site-packages" / "imageio_ffmpeg" / "binaries" / "ffmpeg-win64-v7.exe").is_file()
    for name, call in (("aftertake-engine.cmd", "-m aftertake_engine.cli %*"),
                       ("aftertake-mcp.cmd", "-m aftertake_engine.cli mcp %*")):
        data = (out / name).read_bytes()
        assert data.count(b"\r\n") == data.count(b"\n") > 5 and data.endswith(b"\r\n")
        lines = data.decode("ascii").split("\r\n")
        assert lines[0] == "@echo off" and "setlocal disabledelayedexpansion" in lines
        for env in ("set PYTHONUTF8=1", "set PYTHONIOENCODING=utf-8", "set PYTHONUNBUFFERED=1"):
            assert env in lines
        assert f'"%~dp0engine\\python\\python.exe" {call}' in lines              # quoted: spaces and Hangul
    for name in ("LICENSE", "THIRD_PARTY_NOTICES.md"):
        assert (out / name).read_bytes() == (ROOT / name).read_bytes()
    manifest = json.loads((out / "bundle-manifest.json").read_text(encoding="utf-8"))
    assert (manifest["target"], manifest["ml_extra"], manifest["python_version"]) == ("win-x64", "none", "3.12.13")
    assert manifest["version"] == bundler.engine_version() == "0.1.0" and manifest["created_at_utc"].endswith("Z")
    assert set(manifest["files"]) == {"engine/python/python.exe", "engine/ffmpeg.exe", "aftertake-engine.cmd",
                                      "aftertake-mcp.cmd", "LICENSE", "THIRD_PARTY_NOTICES.md", bundler.PYTHON_NOTICES}
    for rel, entry in manifest["files"].items():
        assert entry == {"sha256": _sha(out / rel), "size": (out / rel).stat().st_size}, rel
    assert manifest["stretch"] is None and manifest["winui_resources"]["assets"]["present"] is False
    assert bundler.verify(out) == []
    assert bundler.main(["--verify", str(out)]) == 0
    # built again over itself: the earlier bundle is replaced, not mixed in
    (out / "stale.txt").write_text("old\n", encoding="utf-8")
    assert _build(out, python_dir) == 0 and not (out / "stale.txt").exists()


def test_a_given_ffmpeg_replaces_imageio_ffmpegs(tmp_path, python_dir):
    custom = tmp_path / "ffmpeg-lgpl.exe"
    custom.write_bytes(MZ + b"lgpl build")
    out = tmp_path / "out"
    assert _build(out, python_dir, "--ffmpeg", str(custom)) == 0
    assert (out / "engine" / "ffmpeg.exe").read_bytes() == MZ + b"lgpl build"
    bins = out / "engine" / "python" / "Lib" / "site-packages" / "imageio_ffmpeg" / "binaries"
    assert not list(bins.glob("ffmpeg*"))
    manifest = json.loads((out / "bundle-manifest.json").read_text(encoding="utf-8"))
    assert manifest["ffmpeg_source"] == "--ffmpeg ffmpeg-lgpl.exe"
    assert manifest["files"]["engine/ffmpeg.exe"]["sha256"] == _sha(custom)
    mac = tmp_path / "ffmpeg"
    mac.write_bytes(b"\xcf\xfa\xed\xfe a Mac binary")
    assert _build(tmp_path / "out2", python_dir, "--ffmpeg", str(mac)) == 1     # would never run on Windows


def _prebuilt(folder: Path, name: str | None = None, sha: str | None = None) -> Path:
    folder.mkdir(parents=True, exist_ok=True)
    dll = folder / (name or bundler.stretch_name())
    dll.write_bytes(MZ + b"stretch")
    (folder / (dll.name + ".sha256")).write_text((sha or _sha(dll)) + "\n", encoding="utf-8")
    return dll


def test_the_stretch_library_name_is_the_engines(monkeypatch):
    monkeypatch.setattr(_os, "shared_lib_suffix", lambda *a: ".dll")
    assert _stretch_native.prebuilt_path().name == bundler.stretch_name()
    assert bundler.stretch_digest() == _stretch_native._source_digest()


def test_a_prebuilt_stretch_library_goes_in_with_its_checksum(tmp_path, python_dir):
    dll = _prebuilt(tmp_path / "prebuilt")
    out = tmp_path / "out"
    assert _build(out, python_dir, "--stretch-prebuilt", str(tmp_path / "prebuilt")) == 0
    rel = f"{bundler.STRETCH_DIR}/{dll.name}"
    assert (out / rel).read_bytes() == dll.read_bytes() and (out / (rel + ".sha256")).is_file()
    manifest = json.loads((out / "bundle-manifest.json").read_text(encoding="utf-8"))
    assert rel in manifest["files"] and rel + ".sha256" in manifest["files"]
    assert manifest["stretch"]["library"] == dll.name
    assert bundler.verify(out) == []
    (out / rel).write_bytes(MZ + b"stretch, changed")                          # its checksum no longer agrees
    problems = bundler.verify(out)
    assert any("do not match" in p for p in problems) and any("changed since" in p for p in problems)


def test_a_stretch_library_from_other_sources_or_with_a_bad_checksum_is_refused(tmp_path, python_dir):
    stale = _prebuilt(tmp_path / "stale", name="aftertake_stretch-abi1-000000000000.dll")
    assert _build(tmp_path / "out1", python_dir, "--stretch-prebuilt", str(stale)) == 1
    assert _build(tmp_path / "out1", python_dir, "--stretch-prebuilt", str(tmp_path / "stale")) == 1
    _prebuilt(tmp_path / "bad", sha="0" * 64)
    assert _build(tmp_path / "out2", python_dir, "--stretch-prebuilt", str(tmp_path / "bad")) == 1
    # refused before anything was made
    assert not (tmp_path / "out1").exists() and not (tmp_path / "out2").exists()


def test_verify_finds_what_was_changed_or_added(tmp_path, python_dir):
    out = tmp_path / "out"
    assert _build(out, python_dir) == 0
    py = out / "engine" / "python"
    bins = py / "Lib" / "site-packages" / "imageio_ffmpeg" / "binaries"
    cases = [
        (lambda: (out / "engine" / "ffmpeg.exe").write_bytes(MZ + b"tampered"), "changed since"),
        (lambda: (py / "pyvenv.cfg").write_text("home = C:\\x\n", encoding="utf-8"), "pyvenv.cfg"),
        (lambda: (bins / "ffmpeg-win64-v7.exe").write_bytes(MZ), "a second ffmpeg"),
        (lambda: (out / "aftertake-engine.cmd").write_bytes(
            (out / "aftertake-engine.cmd").read_bytes().replace(b"\r\n", b"\n")), "CRLF"),
        (lambda: (out / "LICENSE").unlink(), "missing: LICENSE"),
        (lambda: (out / "aftertake_core.dll").write_bytes(MZ + b"core"), "not in the manifest"),
    ]
    for change, expect in cases:
        shutil.rmtree(out)
        assert _build(out, python_dir) == 0 and bundler.verify(out) == []
        change()
        problems = bundler.verify(out)
        assert any(expect in p for p in problems), (expect, problems)
        assert bundler.main(["--verify", str(out)]) == 1


def test_the_manifest_is_refreshed_after_the_core_and_winui_files_go_in(tmp_path, python_dir, assets):
    out = tmp_path / "out"
    assert _build(out, python_dir) == 0
    created = json.loads((out / "bundle-manifest.json").read_text(encoding="utf-8"))["created_at_utc"]
    core = tmp_path / "target" / "aftertake_core.dll"
    core.parent.mkdir()
    core.write_bytes(MZ + b"core")
    (out / "Strings" / "ko-KR").mkdir(parents=True)
    (out / "Strings" / "ko-KR" / "Resources.resw").write_text("<root/>\n", encoding="utf-8")
    (out / "Strings" / "strings.manifest.json").write_text("{}\n", encoding="utf-8")
    (out / "Themes").mkdir()
    (out / "Themes" / "ThemeResources.xaml").write_text("<ResourceDictionary/>\n", encoding="utf-8")
    shutil.copytree(assets, out / "Assets")
    assert bundler.main(["--refresh-manifest", str(out), "--stage-core", str(core)]) == 0
    manifest = json.loads((out / "bundle-manifest.json").read_text(encoding="utf-8"))
    assert manifest["created_at_utc"] == created and "refreshed_at_utc" in manifest
    assert manifest["files"]["aftertake_core.dll"]["sha256"] == _sha(core)
    res = manifest["winui_resources"]
    assert res["strings"]["locales"] == ["ko-KR"] and res["strings"]["manifest"] is True
    assert res["theme"]["present"] and res["theme"]["sha256"] == _sha(out / "Themes" / "ThemeResources.xaml")
    assert len(res["assets"]["files"]) == 11 and "AppIcon.ico" in res["assets"]["files"]
    assert bundler.verify(out) == []


def test_a_folder_that_is_not_a_bundle_is_left_alone(tmp_path, python_dir):
    out = tmp_path / "Documents"
    out.mkdir()
    (out / "mine.txt").write_text("keep\n", encoding="utf-8")
    assert _build(out, python_dir) == 1
    assert (out / "mine.txt").read_text(encoding="utf-8") == "keep\n" and len(list(out.iterdir())) == 1
    assert bundler.main(["--out", str(ROOT), "--python-dir", str(python_dir), "--skip-install"]) == 1


def test_a_dry_run_writes_nothing(tmp_path, python_dir, capsys):
    out = tmp_path / "out"
    assert _build(out, python_dir, "--dry-run") == 0
    assert not out.exists()
    printed = capsys.readouterr().out
    assert "imageio_ffmpeg/binaries/ffmpeg-*.exe -> engine/ffmpeg.exe" in printed and "--verify" in printed
    assert bundler.main(["--out", str(out), "--dry-run", "--ml-extra", "ml-win", "--python-dir", str(python_dir)]) == 0
    assert "--extra ml-win" in capsys.readouterr().out and not out.exists()


@pytest.mark.skipif(_os.IS_WINDOWS, reason="on Windows the smoke test runs the bundle (CI: windows-bundle)")
def test_the_smoke_test_needs_windows(tmp_path, python_dir):
    out = tmp_path / "out"
    assert _build(out, python_dir) == 0
    assert bundler.run_smoke(out) == ["--run-smoke runs the bundle's python.exe: only on Windows"]
    assert bundler.main(["--verify", str(out), "--run-smoke"]) == 1


def test_a_bundled_python_finds_the_bundles_ffmpeg(tmp_path):
    """`project.bundled_ffmpeg` and the bundle agree on where ffmpeg is: <app>/engine/python/python.exe ->
    <app>/engine/ffmpeg.exe (the Rust core's find_ffmpeg_from looks at <exe dir>/engine/ffmpeg.exe)."""
    from aftertake_engine import project

    python = tmp_path / "AfterTake" / bundler.PY / "python.exe"
    python.parent.mkdir(parents=True)
    python.write_bytes(MZ)
    (tmp_path / "AfterTake" / bundler.FFMPEG).write_bytes(MZ)
    assert project.bundled_ffmpeg(str(python), windows=True) == (tmp_path / "AfterTake" / bundler.FFMPEG).resolve()


def test_the_imageio_ffmpeg_fallback_warns_and_is_recorded(tmp_path, python_dir, capsys, monkeypatch):
    monkeypatch.setattr(bundler, "PREBUILT_DEFAULT", tmp_path / "no-default-stretch")
    out = tmp_path / "out"
    assert _build(out, python_dir) == 0
    assert "may be a GPL build" in capsys.readouterr().err
    manifest = json.loads((out / "bundle-manifest.json").read_text(encoding="utf-8"))
    assert manifest["ffmpeg_source"].startswith("imageio-ffmpeg ") and manifest["ffmpeg_custom"] is False
    assert "GPL" in manifest["ffmpeg_license_review"]


def test_lgpl_builds_use_the_same_pinned_sources():
    def pins(platform):
        script = (ROOT / "scripts" / f"build-lgpl-ffmpeg-{platform}.sh").read_text(encoding="utf-8")
        return dict(re.findall(r'^([A-Z]+_(?:VERSION|SHA256))="([a-f0-9.]+)"$', script, re.M))

    windows = pins("win")
    assert windows == pins("mac")
    for source in ("FFMPEG", "OGG", "VORBIS", "OPUS"):
        assert windows[f"{source}_VERSION"]
        assert len(windows[f"{source}_SHA256"]) == 64


def test_a_release_bundle_requires_a_custom_ffmpeg(tmp_path, python_dir, capsys):
    out = tmp_path / "out"
    assert _build(out, python_dir, "--require-custom-ffmpeg") == 1
    assert "--require-custom-ffmpeg" in capsys.readouterr().err and not out.exists()
    assert _build(out, python_dir, "--require-custom-ffmpeg", "--dry-run") == 1
    custom = tmp_path / "ffmpeg-lgpl.exe"
    custom.write_bytes(MZ + b"lgpl build")
    assert _build(out, python_dir, "--require-custom-ffmpeg", "--ffmpeg", str(custom)) == 1
    assert _build(out, python_dir) == 0
    assert bundler.main(["--verify", str(out), "--require-custom-ffmpeg"]) == 1


@pytest.mark.parametrize("flags", [b"--enable-gpl", b"--enable-version3", b"--enable-nonfree", b"--enable-libx264", b""])
def test_release_rejects_forged_mz_or_non_lgpl(tmp_path, python_dir, flags):
    fake = tmp_path / "ffmpeg.exe"
    fake.write_bytes(MZ + b"\0--disable-gpl " + flags + b"\0LGPL version 2.1 or later")
    out = tmp_path / "out"
    assert _build(out, python_dir, "--require-custom-ffmpeg", "--ffmpeg", str(fake)) == 1
    assert not out.exists()


def test_release_notices_and_reverification(tmp_path, python_dir):
    custom = tmp_path / "bin/ffmpeg.exe"
    custom.parent.mkdir()
    # The same PE32+ machine and magic fields and embedded configuration as the release.
    custom.write_bytes(b"MZ" + bytes(58) + (64).to_bytes(4, "little") + b"PE\0\0\x64\x86" + bytes(18)
                       + b"\x0b\x02\0--disable-gpl --disable-nonfree --disable-version3\0LGPL version 2.1 or later")
    out = tmp_path / "out"
    args = ["--require-custom-ffmpeg", "--ffmpeg", str(custom)]
    assert _build(tmp_path / "missing-texts", python_dir, *args) == 1
    texts = tmp_path / "share/licenses"
    texts.mkdir(parents=True)
    for name in bundler.FFMPEG_TEXTS:
        (texts / name).write_bytes(b"notice")
    (tmp_path / "BUILDINFO.json").write_text(json.dumps({"license": "LGPL-2.1-or-later",
        "binary_sha256": _sha(custom), "ffmpeg": {"version": "8.1.4"},
        "static_libraries": [{"name": name} for name in ("libogg", "libvorbis", "opus")]}), encoding="utf-8")
    (python_dir / "LICENSE.txt").write_bytes(b"PSF")
    dist = python_dir / "Lib/site-packages/example-1.dist-info"
    dist.mkdir()
    (dist / "METADATA").write_bytes(b"Name: example\nVersion: 1\nLicense: MIT\n")
    assert _build(tmp_path / "missing-license", python_dir, *args) == 1
    (dist / "LICENSE").write_bytes(b"MIT")
    assert _build(out, python_dir, *args) == 0
    verify = ["--verify", str(out), "--require-custom-ffmpeg"]
    assert bundler.main(verify) == 0
    buildinfo = out / bundler.FFMPEG_NOTICES / "BUILDINFO.json"
    provenance = json.loads(buildinfo.read_text(encoding="utf-8"))
    provenance["static_libraries"].pop()
    buildinfo.write_text(json.dumps(provenance), encoding="utf-8")
    bundler.refresh_manifest(out)
    assert bundler.main(verify) == 1
    shutil.copyfile(tmp_path / "BUILDINFO.json", buildinfo)
    bundler.refresh_manifest(out)
    assert bundler.main(verify) == 0
    notices = out / bundler.PYTHON_NOTICES
    assert "### example 1" in notices.read_text(encoding="utf-8")
    assert (out / bundler.FFMPEG_NOTICES / "opus-COPYING").read_bytes() == b"notice"
    for path in (notices, out / bundler.FFMPEG_NOTICES / "BUILDINFO.json", out / bundler.FFMPEG_NOTICES / "libogg-COPYING",
                 out / bundler.FFMPEG, out / bundler.SITE / dist.name / "LICENSE"):
        before = path.read_bytes()
        path.write_bytes(b"MZ\0--enable-gpl\0GPL version 3 or later" if path.name == "ffmpeg.exe" else b"")
        bundler.refresh_manifest(out)
        assert bundler.main(verify) == 1
        path.write_bytes(before)


@pytest.mark.parametrize("layout", ["windows", "mac", "dev"])
def test_bundled_engine_isolation(tmp_path, monkeypatch, layout):
    from aftertake_engine import project
    engine = tmp_path / "engine"
    engine.mkdir()
    (tmp_path if layout == "windows" else engine).joinpath("bundle-manifest.json").write_text("{}", encoding="utf-8")
    monkeypatch.setattr(project.sys, "prefix", str(engine / (".venv" if layout == "dev" else "python")))
    monkeypatch.delenv("AFTERTAKE_ALLOW_EXTERNAL_BINARIES", raising=False)
    assert project.external_binaries_allowed() is (layout == "dev")


def test_win_update_manifest_and_installer_sanity(tmp_path):
    import subprocess
    script = ROOT / "scripts" / "make-win-update-manifest.py"
    installer = tmp_path / "AfterTake-0.2.0-win-x64-setup.exe"
    installer.write_bytes(b"MZsetup")
    portable = tmp_path / "AfterTake-win-x64.zip"
    portable.write_bytes(b"PKzip")
    out = tmp_path / "windows-update.json"
    r = subprocess.run([
        sys.executable, str(script),
        "--version", "0.2.0",
        "--build", "3",
        "--installer", str(installer),
        "--zip", str(portable),
        "--download-url-prefix", "https://github.com/ictechgy/aftertake/releases/download/v0.2.0/",
        "--out", str(out),
    ], capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    data = json.loads(out.read_text(encoding="utf-8"))
    assert data["schema_version"] == 1
    assert data["version"] == "0.2.0" and data["build"] == 3
    assert data["installer_sha256"] == _sha(installer) and data["installer_size"] == 7
    assert data["zip_sha256"] == _sha(portable) and data["zip_size"] == 5
    assert subprocess.run([sys.executable, str(script), "--verify", str(out)], capture_output=True, text=True).returncode == 0

    for bad_patch in (
        {"installer_url": "http://github.com/ictechgy/aftertake/releases/download/v0.2.0/a.exe"},
        {"installer_url": "https://evil.example/a.exe"},
        {"installer_url": "https://github.com/ictechgy/other/a.exe"},
        {"installer_url": "https://github.com/ictechgy/aftertake-other/a.exe"},
        {"installer_url": "https://github.com/ictechgy/aftertake/../other/a.exe"},
        {"release_notes_url": "https://github.com/ictechgy/aftertake/a/%2e%2E/notes"},
        {"release_notes_url": "https://github.com/ictechgy/aftertake/%252e%252e/notes"},
        {"zip_url": "https://github.com/ictechgy/aftertake/a%2f..%2ffile"},
        {"release_notes_url": "https://github.com/other/aftertake/releases"},
        {"installer_url": "https://release-assets.githubusercontent.com/file"},
        {"release_notes_url": "https://objects.githubusercontent.com/file"},
        {"installer_sha256": "not-a-hash"},
        {"version": "0.2"},
        {"min_windows_build": 10000},
    ):
        bad = dict(data, **bad_patch)
        bad_path = tmp_path / "bad.json"
        bad_path.write_text(json.dumps(bad), encoding="utf-8")
        assert subprocess.run([sys.executable, str(script), "--verify", str(bad_path)], capture_output=True, text=True).returncode == 1

    iss = (ROOT / "windows" / "installer" / "AfterTake.iss").read_text(encoding="ascii")
    for token in ("NeedsVcRedist", "[InstallDelete]", "AppMutex=Local\\AfterTakeRunning", "MinVersion=10.0.19041",
                  "vc_redist.x64.exe", "HKLM64"):
        assert token in iss, token
    ps1 = (ROOT / "scripts" / "build-win.ps1").read_text(encoding="ascii")
    for token in ("-Installer", "Assert-MicrosoftSignedVcRedist", "Find-InnoSetup", "AfterTake.iss"):
        assert token in ps1, token


def test_signed_win_update_manifest(tmp_path):
    script = ROOT / "scripts" / "make-win-update-manifest.py"

    def run(*args, stdin=None, ok=True):
        result = subprocess.run([sys.executable, script, *args], input=stdin, capture_output=True)
        assert result.returncode == (0 if ok else 1), result.stderr
        return result

    key, pub = tmp_path / "signing key.pem", tmp_path / "public.b64"
    init = ["--init-key", "--private-key-out", key, "--public-key-out", pub]
    run(*init)
    original = key.read_bytes()
    run(*init, ok=False)
    assert key.read_bytes() == original
    if os.name != "nt":
        assert key.stat().st_mode & 0o077 == 0
    spki = pub.read_text(encoding="ascii").strip()
    assert len(base64.b64decode(spki, validate=True)) == 91

    installer, notes, out = tmp_path / "setup.exe", tmp_path / "notes.txt", tmp_path / "update.json"
    installer.write_bytes(b"MZfixture")
    text = "업데이트\n改善点 🎵".ljust(8192, "가")
    notes.write_bytes(text.encode("utf-8"))
    create = ["--version", "1.2.3", "--build", "42", "--installer", installer, "--release-notes-file", notes,
              "--download-url-prefix", "https://github.com/ictechgy/aftertake/releases/download/v1.2.3", "--out", out]
    verify = ["--verify", out, "--verify-public-key", spki]
    run(*create)
    run(*verify, ok=False)
    for private, stdin in ((key, None), ("-", original)):
        result = run(*create, "--sign-key-file", private, stdin=stdin)
        assert b"PRIVATE KEY" not in result.stdout + result.stderr
        run(*verify)
    data = json.loads(out.read_bytes())
    assert data["release_notes"] == text and data["installer_sig_alg"] == "ecdsa-p256-sha256"
    assert data["schema_version"] == 1 and data["installer_size"] == 9
    signature = base64.b64decode(data["installer_signature"], validate=True)
    assert signature[:2] == bytes([0x30, len(signature) - 2])
    # Independently assemble the exact bytes expected by WinUI, including the last LF.
    expected = ("aftertake-win-update-v1\nversion=1.2.3\nbuild=42\nmin_windows_build=19041\n"
                f"installer_size=9\ninstaller_sha256={_sha(installer)}\n").encode("ascii")
    pub_pem, sig = tmp_path / "pub.pem", tmp_path / "sig.der"
    pub_pem.write_bytes(b"-----BEGIN PUBLIC KEY-----\n" + base64.encodebytes(base64.b64decode(spki)) + b"-----END PUBLIC KEY-----\n")
    sig.write_bytes(signature)
    subprocess.run(["openssl", "dgst", "-sha256", "-verify", pub_pem, "-signature", sig], input=expected, check=True)
    run("--init-key", "--private-key-out", tmp_path / "other.pem", "--public-key-out", tmp_path / "other.b64")
    run("--verify", out, "--verify-public-key", (tmp_path / "other.b64").read_text(encoding="ascii").strip(), ok=False)
    run("--verify", out, "--verify-public-key", "invalid!", ok=False)
    for name, value in (
        ("version", "1.2.4"), ("build", 43), ("min_windows_build", 19042), ("installer_size", 10),
        ("installer_sha256", "f" * 64), ("installer_sig_alg", "other"), ("installer_signature", "!!!"),
        ("installer_signature", base64.b64encode(signature[:-1] + bytes([signature[-1] ^ 1])).decode("ascii")),
        ("release_notes", text + "x"), ("release_notes", None),
    ):
        out.write_text(json.dumps({**data, name: value}, ensure_ascii=False), encoding="utf-8")
        run(*verify, ok=False)
    for missing in ("installer_sig_alg", "installer_signature"):
        out.write_text(json.dumps({k: v for k, v in data.items() if k != missing}), encoding="utf-8")
        run("--verify", out, ok=False)
    for bad_notes in (b"x" * 8193, b"\xff"):
        notes.write_bytes(bad_notes)
        run(*create, ok=False)
    notes.write_bytes(b"")
    other_curve = subprocess.check_output(["openssl", "ecparam", "-name", "secp384r1", "-genkey", "-noout"])
    run(*create, "--sign-key-file", "-", stdin=other_curve, ok=False)


def _spki(curve: str = "", encoding: str = "named_curve") -> str:
    """The Base64 SPKI of a new public key, as `--init-key` writes one: on this curve, or RSA."""
    options = (["-algorithm", "ec", "-pkeyopt", f"ec_paramgen_curve:{curve}", "-pkeyopt", f"ec_param_enc:{encoding}"] if curve
               else ["-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048"])
    private = subprocess.run(["openssl", "genpkey", *options], capture_output=True, check=True).stdout
    return base64.b64encode(subprocess.run(["openssl", "pkey", "-pubout", "-outform", "DER"], input=private, capture_output=True, check=True).stdout).decode("ascii")


def test_the_update_public_key_is_checked_and_trimmed(tmp_path):
    script = ROOT / "scripts" / "make-win-update-manifest.py"

    def check(value: str, *more: str) -> subprocess.CompletedProcess:
        return subprocess.run([sys.executable, "-I", script, "--check-public-key", value, *more], capture_output=True, text=True)

    key = _spki("P-256")
    der = base64.b64decode(key)
    assert len(der) == 91
    for value in (key, f"  {key}", f"{key}\n", f"\r\n\t {key} \r\n\n"):
        done = check(value)
        assert (done.returncode, done.stdout, done.stderr) == (0, key + "\n", ""), done
    # Base64 leaves four bits of the last letter unused here: the same bytes, spelled in another way
    letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    respelled = key[:-3] + letters[letters.index(key[-3]) + 1] + "=="
    assert base64.b64decode(respelled) == der
    refused = {
        "empty": "", "whitespace": " \r\n", "not Base64": "!!", "not ASCII": key[:-4] + "가", "broken into lines": key[:64] + "\n" + key[64:],
        "without its padding": key.rstrip("="), "respelled": respelled, "with something after it": key + " x",
        "P-384": _spki("P-384"), "secp256k1": _spki("secp256k1"), "RSA": _spki(), "P-256 spelled out": _spki("P-256", "explicit"),
        "one byte short": base64.b64encode(der[:-1]).decode("ascii"), "one byte long": base64.b64encode(der + b"\0").decode("ascii"),
        "a point that is not on the curve": base64.b64encode(der[:-1] + bytes([der[-1] ^ 1])).decode("ascii"),
        "a PEM": "-----BEGIN PUBLIC KEY-----\n" + key + "\n-----END PUBLIC KEY-----",
    }
    for what, value in refused.items():
        done = check(value)
        assert done.returncode != 0 and done.stdout == "" and "Traceback" not in done.stderr, (what, done)
    assert check(key, "--sign-key-file", "-").returncode == 1 and check(key, "--verify-public-key", key).returncode == 1
    assert check(key, "--verify", str(tmp_path / "update.json")).returncode == 2


def test_windows_upgrade_is_explicit_and_waits_for_the_parent():
    iss = (ROOT / "windows/installer/AfterTake.iss").read_text(encoding="ascii")
    runs, code = iss.split("[Run]\n")[1].split("[Code]\n")
    assert runs.count('Filename: "{app}\\AfterTake.exe"') == 2
    assert "postinstall skipifsilent" in runs and "runasoriginaluser; Check: ShouldRelaunchAfterUpdate" in runs
    assert "WizardSilent() and (ExpandConstant('{param:AFTERTAKE_RELAUNCH|0}') = '1')" in code
    # Setup can wait for AfterTake before it tells AfterTake to close, and tells nothing when it cannot
    init = code.split("function InitializeSetup(): Boolean;")[1].split("\nend;")[0]
    assert "{param:WAITPID|0}" in init and "if ParentPid > 0 then" in init
    in_order = ["Result := False;", "ParentHandle := OpenProcess($00100000, False, ParentPid);", "if DLLGetLastError <> 87 then", "Exit;", "try",
                "Result := SignalReadyIfRequested();", "if Result and (ParentHandle <> 0) then", "Result := WaitForSingleObject(ParentHandle, 60000) = 0;",
                "finally\n    if ParentHandle <> 0 then CloseHandle(ParentHandle);", "ParentExited := Result;"]
    at = [init.index(step) for step in in_order]
    assert at == sorted(at) and all(init.count(step) == 1 for step in in_order), init
    assert code.count("SignalReadyIfRequested()") == 2 and code.count("SetEvent(Ready)") == 1        # the function, and its one call
    assert "{param:AFTERTAKE_READY_EVENT|}" in code and "Local\\AfterTakeUpdateReady-" in code
    assert "OpenEventW($0002, False, EventName)" in code and "if Ready = 0 then Exit" in code
    assert "SetEvent(Ready)" in code and "finally\n    CloseHandle(Ready)" in code
    assert "if CurStep = ssDone then InstallCompleted := True" in code
    fallback = code.split("procedure DeinitializeSetup();")[1]
    assert "not ParentExited or InstallCompleted or not ShouldRelaunchAfterUpdate()" in fallback
    # {app} has no value yet when Setup stops at AppMutex, and expanding it raises: the folder comes from /DIR alone
    assert "{app}" not in fallback and fallback.count("ExpandConstant(") == 1
    assert "Dir := RemoveBackslashUnlessRoot(ExpandConstant('{param:DIR|}'));\n  if Dir = '' then Exit;\n" in fallback
    assert "Exe := AddBackslash(Dir) + 'AfterTake.exe';\n  if FileExists(Exe) then\n" in fallback
    assert "ExecAsOriginalUser(Exe, '--update-failed', Dir, SW_SHOWNORMAL, ewNoWait, ResultCode)" in fallback
    launch = (ROOT / "windows/WinUI/Core/UpdateLaunch.cs").read_text(encoding="utf-8")
    assert launch.index("if (AnotherWindow()") < launch.index("if (ToolRunning(") < launch.index("Process.Start(")
    assert "/AFTERTAKE_READY_EVENT={name}" in launch and "Local\\AfterTakeUpdateReady-" in launch
    window = (ROOT / "windows/WinUI/MainWindow.cs").read_text(encoding="utf-8").split("private async Task InstallVerifiedUpdateAsync")[1]
    assert window.index("ReleaseRunningMutex()") < window.index("await Task.Run(() => UpdateLaunch.Start(") < window.index("verified.Dispose()")
    assert window.index("if (outcome != UpdateLaunchResult.Ready) Program.ReacquireRunningMutex()") < window.index("_forceClosing = true")
    # the window says what it waits for before it waits
    assert window.index("_waitingForSetup = _blockingCommand = true") < window.index("ShowLibrary();") < window.index("UpdateLaunch.Start(")
    footer = (ROOT / "windows/WinUI/MainWindow.cs").read_text(encoding="utf-8").split("private void UpdateFooter()")[1].split("\n    }\n")[0]
    assert '_waitingForSetup ? Strings.T("설치 승인을 기다리는 중…")' in footer
    assert "if (_waitingForSetup || " in (ROOT / "windows/WinUI/Views/LibraryView.cs").read_text(encoding="utf-8")
    # another window or a connected tool is said before anything is downloaded, and before the download's own dialog opens
    whole = (ROOT / "windows/WinUI/Views/Dialogs/UpdateDialog.cs").read_text(encoding="utf-8")
    gate, shown = whole.split("private static async Task DownloadAsync(")[1].split("private static async Task ShowDownloadAsync(")
    in_order = ["if (host.Jobs.Busy)", 'host.Notify(Strings.T("진행 중인 작업이 끝나면 다시 업데이트해 주세요."), severity: InfoBarSeverity.Warning);\n            return;',
                "await UpdateLaunch.DownloadUnlessBlockedAsync(", "() => UpdateLaunch.PreDownloadBlocker(AppContext.BaseDirectory),",
                "blocked => host.Notify(UpdateLaunch.Message(blocked)),", "() => host.IsClosed ? Task.CompletedTask : ShowDownloadAsync("]
    at = [gate.index(step) for step in in_order]
    assert at == sorted(at) and all(gate.count(step) == 1 for step in in_order), gate
    assert whole.count("ShowDownloadAsync(") == 2 and whole.count("DownloadAndVerifyInstallerAsync(") == 1       # no way past the gate
    assert shown.index("new ContentDialog") < shown.index("DownloadAndVerifyInstallerAsync(")
    assert "AnotherWindow(" not in whole                        # this window still holds the mutex: it would find itself
    # which of the two it is, a window before a tool, and nothing downloaded for either
    asked = launch.split("internal static UpdateLaunchResult? Blocker(")[1].split("\n    }\n")[0]
    assert "Blocker(installDir, Environment.ProcessPath, Programs());" in launch and "pid == Environment.ProcessId" in asked
    assert asked.index("return UpdateLaunchResult.OtherWindow;") < asked.index("found = UpdateLaunchResult.ToolRunning;") < asked.index("return found;")
    assert "if (await Task.Run(blocker) is UpdateLaunchResult blocked) say(blocked);\n        else await download();" in launch
    for result, text in (("OtherWindow", "다른 AfterTake 창을 닫고 다시 업데이트해 주세요."), ("ToolRunning", "AfterTake에 연결된 AI 도구를 종료한 뒤 다시 업데이트해 주세요.")):
        assert f'UpdateLaunchResult.{result} => Strings.T("{text}"),' in launch
    assert "Notify(UpdateLaunch.Message(outcome));" in window


def test_the_retake_dialog_stops_a_recording_that_is_over_when_its_start_is_answered():
    dialog = (ROOT / "windows/WinUI/Views/Dialogs/RetakeDialog.cs").read_text(encoding="utf-8")
    click = dialog.split("record.Click += ")[1].split("            };\n")[0]
    # within the same RunRetakeAsync: a second one inside it returns at once, and the stop would be skipped without a word
    assert ("else await RunRetakeAsync(() => RetakeState.RecordAsync(\n"
            "                    () => _host.BlockingCommandAsync(() => _core.RetakeRecordStart(0)),\n"
            "                    started => RefreshUi(started, syncNumbers: false),\n"
            "                    StopRecordingCoreAsync));\n") in click
    assert "if (_host.IsClosed || editing || _host.IsBusy || pendingJob is not null) return;" in dialog
    stop = dialog.split("async Task StopRecordingCoreAsync()")[1].split("\n            }\n")[0]
    assert "RunRetakeAsync(" not in stop and stop.index("_core.RetakeRecordStop") < stop.index("RefreshUi(state, syncNumbers: true)") < stop.index("ShowError(")
    assert "Task StopRecordingAsync() => RunRetakeAsync(StopRecordingCoreAsync);" in dialog
    assert dialog.count("_core.RetakeRecordStart(") == 1 and dialog.count("_core.RetakeRecordStop") == 1
    # the timer stops only what it saw recording: a failed take's state keeps its error until the next start
    assert "if (recBefore && RetakeState.NeedsImmediateStop(cur))" in dialog


def test_ci_runs_the_installer_against_a_running_aftertake():
    import yaml
    steps = yaml.safe_load((ROOT / ".github/workflows/windows-core.yml").read_text(encoding="utf-8"))["jobs"]["windows-bundle"]["steps"]
    named = {step.get("name"): step for step in steps}
    held = named["A silent update stops at a running AfterTake and reopens it (nothing is installed)"]
    for token in ("[Threading.Mutex]::new($false, 'Local\\AfterTakeRunning')", "/SILENT /SUPPRESSMSGBOXES /CURRENTUSER /NORESTART", "/AFTERTAKE_RELAUNCH=1",
                  "raised an exception", '"--update-failed|$dir"', "$run.ExitCode -ne 1"):
        assert token in held["run"], token
    handoff = named["Silent install and uninstall check (Hangul path, preserves user projects)"]["run"]
    assert handoff.index("OpenRead($setup)") < handoff.index("/WAITPID=$($parent.Id) /AFTERTAKE_READY_EVENT=$eventName") < handoff.index("$ready.WaitOne(60000)")
    assert not any("continue-on-error" in step or "if" in step for step in (held, named["Silent install and uninstall check (Hangul path, preserves user projects)"]))


def test_release_binds_manifest_to_embedded_public_key():
    import yaml
    workflow = yaml.safe_load((ROOT / ".github/workflows/windows-release.yml").read_text(encoding="utf-8"))
    assert "vars.WINDOWS_UPDATE_PUBLIC_KEY" in workflow["env"]["AFTERTAKE_UPDATE_PUBLIC_KEY"]
    jobs = workflow["jobs"]
    assert [job for job, data in jobs.items() if "WINDOWS_UPDATE_SIGNING_KEY_PEM" in str(data)] == ["publish-release"]
    preflight = jobs["preflight"]["steps"]
    checked, = [s for s in preflight if "AFTERTAKE_UPDATE_PUBLIC_KEY" in s.get("run", "")]
    assert checked["if"] == "inputs.signing_provider != 'unsigned-dryrun' && inputs.upload_to_release"
    assert 'python3 -I scripts/make-win-update-manifest.py --check-public-key "$AFTERTAKE_UPDATE_PUBLIC_KEY" >/dev/null' in checked["run"]
    assert "actions/checkout" in preflight[preflight.index(checked) - 1]["uses"]                  # the script has to be there, and nothing slow comes before
    for job in ("build-inline", "signpath-verify"):
        step = next(s for s in jobs[job]["steps"] if s.get("name") == "Build and verify windows-update.json")
        assert "--verify windows/dist/windows-update.json" in step["run"] and "--sign-key-file" not in step["run"]
    steps = jobs["publish-release"]["steps"]
    sign, = [s for s in steps if "secrets.WINDOWS_UPDATE_SIGNING_KEY_PEM" in str(s)]
    assert "env.AFTERTAKE_UPDATE_PUBLIC_KEY" in sign["env"]["WINDOWS_UPDATE_PUBLIC_KEY"]
    in_order = ("unset WINDOWS_UPDATE_SIGNING_KEY_PEM", 'trimmed_key="$(python3 -I scripts/make-win-update-manifest.py --check-public-key "$WINDOWS_UPDATE_PUBLIC_KEY")"',
                "--sign-key-file", '--verify-public-key "$trimmed_key"')
    at = [sign["run"].index(step) for step in in_order]
    assert at == sorted(at) and '--verify-public-key "$WINDOWS_UPDATE_PUBLIC_KEY"' not in sign["run"]
    cleanup = steps[steps.index(sign) + 1]
    assert cleanup["if"] == "always()" and "aftertake-update.pem" in cleanup["run"]
    build = (ROOT / "scripts/build-win.ps1").read_text(encoding="ascii")
    assert "$env:AFTERTAKE_UPDATE_PUBLIC_KEY" in build and "-p:AfterTakeUpdatePublicKey=$UpdatePublicKey" in build
    assert 'AssemblyMetadata Include="AfterTakeUpdatePublicKey"' in (ROOT / "windows/WinUI/AfterTake.csproj").read_text(encoding="utf-8")


def _make_pe32_plus(payload: bytes) -> bytes:
    """Build a minimal valid x64 PE32+ image large enough to contain DataDirectory[4] (Certificate Table)."""
    import struct
    pe_off = 0x40
    opt_off = pe_off + 24
    opt_size = 240  # standard PE32+ optional header with 16 data directories
    buf = bytearray(opt_off + opt_size)
    buf[0:2] = b"MZ"
    struct.pack_into("<I", buf, 60, pe_off)
    buf[pe_off:pe_off + 4] = b"PE\0\0"
    struct.pack_into("<H", buf, pe_off + 4, 0x8664)  # IMAGE_FILE_MACHINE_AMD64
    struct.pack_into("<H", buf, pe_off + 20, opt_size)
    struct.pack_into("<H", buf, opt_off, 0x020B)  # PE32+ magic
    struct.pack_into("<I", buf, opt_off + 108, 16)  # NumberOfRvaAndSizes
    return bytes(buf) + payload


def _simulate_authenticode_sign(data: bytes) -> bytes:
    """Append an 8-byte aligned WIN_CERTIFICATE (PKCS_SIGNED_DATA) and mutate PE CheckSum."""
    import struct
    buf = bytearray(data)
    pe_off = struct.unpack_from("<I", buf, 60)[0]
    opt_off = pe_off + 24
    struct.pack_into("<I", buf, opt_off + 64, 0x12345678)  # CheckSum updated by signtool
    pad = (-len(buf)) % 8
    buf.extend(b"\x00" * pad)
    cert_off = len(buf)
    pkcs7 = b"FAKE_PKCS7_SIGNED_DATA_BLOCK"
    dw_len = 8 + len(pkcs7)
    cert_pad = (-dw_len) % 8
    cert_size = dw_len + cert_pad
    buf.extend(struct.pack("<IHH", dw_len, 0x0200, 0x0002))
    buf.extend(pkcs7)
    buf.extend(b"\x00" * cert_pad)
    struct.pack_into("<II", buf, opt_off + 144, cert_off, cert_size)
    return bytes(buf)


def test_signed_ffmpeg_and_stretch_survive_refresh_and_reject_tampering(tmp_path, python_dir):
    import struct
    custom = tmp_path / "bin" / "ffmpeg.exe"
    custom.parent.mkdir()
    unsigned_ff = _make_pe32_plus(b"--disable-gpl --disable-nonfree --disable-version3\0LGPL version 2.1 or later\0")
    custom.write_bytes(unsigned_ff)
    texts = tmp_path / "share" / "licenses"
    texts.mkdir(parents=True)
    for name in bundler.FFMPEG_TEXTS:
        (texts / name).write_bytes(b"notice")
    buildinfo_src = tmp_path / "BUILDINFO.json"
    buildinfo_src.write_text(json.dumps({
        "license": "LGPL-2.1-or-later",
        "binary_sha256": _sha(custom),
        "ffmpeg": {"version": "8.1.4"},
        "static_libraries": [{"name": name} for name in ("libogg", "libvorbis", "opus")],
    }), encoding="utf-8")
    (python_dir / "LICENSE.txt").write_bytes(b"PSF")
    dist = python_dir / "Lib" / "site-packages" / "example-1.dist-info"
    dist.mkdir()
    (dist / "METADATA").write_bytes(b"Name: example\nVersion: 1\nLicense: MIT\n")
    (dist / "LICENSE").write_bytes(b"MIT")
    stretch_dll = _prebuilt(tmp_path / "prebuilt")
    out = tmp_path / "out"
    assert _build(out, python_dir, "--require-custom-ffmpeg", "--ffmpeg", str(custom),
                  "--stretch-prebuilt", str(tmp_path / "prebuilt")) == 0
    verify = ["--verify", str(out), "--require-custom-ffmpeg"]
    assert bundler.main(verify) == 0

    ff_bundle = out / bundler.FFMPEG
    signed_ff = _simulate_authenticode_sign(unsigned_ff)
    ff_bundle.write_bytes(signed_ff)
    stretch_bundle = out / bundler.STRETCH_DIR / stretch_dll.name
    signed_stretch = _simulate_authenticode_sign(_make_pe32_plus(b"stretch"))
    stretch_bundle.write_bytes(signed_stretch)

    # Before refresh_manifest, both manifest hashes and stretch .sha256 disagree.
    assert bundler.main(verify) == 1

    bundler.refresh_manifest(out)
    assert stretch_bundle.with_name(stretch_bundle.name + ".sha256").read_text(encoding="utf-8").strip() == _sha(stretch_bundle)
    assert bundler.main(verify) == 0

    # Tampering with 1 byte inside the PE body must fail even after refresh_manifest.
    tampered = bytearray(signed_ff)
    pe_off = struct.unpack_from("<I", tampered, 60)[0]
    tampered[pe_off + 24 + 240] ^= 0x01
    ff_bundle.write_bytes(bytes(tampered))
    bundler.refresh_manifest(out)
    assert bundler.main(verify) == 1

    # Restoring signed ffmpeg.exe but altering BUILDINFO binary_sha256 must also fail.
    ff_bundle.write_bytes(signed_ff)
    bi_path = out / bundler.FFMPEG_NOTICES / "BUILDINFO.json"
    bi_data = json.loads(bi_path.read_text(encoding="utf-8"))
    bi_data["binary_sha256"] = "0" * 64
    bi_path.write_text(json.dumps(bi_data), encoding="utf-8")
    bundler.refresh_manifest(out)
    assert bundler.main(verify) == 1


def _asked_for(path: str) -> set:
    """The gates contract/product/completion-policy.json asks for when `path` changes."""
    sys.path.insert(0, str(ROOT / "scripts"))            # completion.py takes fewer.py, which is beside it
    try:
        completion = _script("completion")
    finally:
        sys.path.remove(str(ROOT / "scripts"))
    policy = json.loads((ROOT / "contract" / "product" / "completion-policy.json").read_text(encoding="utf-8"))
    assert (ROOT / path).is_file(), path
    return set(completion.plan([path], policy))


def test_windows_release_waits_for_completion_and_for_the_owner():
    import yaml
    jobs = yaml.safe_load((ROOT / ".github" / "workflows" / "windows-release.yml").read_text(encoding="utf-8"))["jobs"]

    def needs(job: str) -> list:
        said = jobs[job].get("needs", [])
        return [said] if isinstance(said, str) else said

    def waits(job: str) -> bool:
        return "preflight" in needs(job) or any(waits(n) for n in needs(job))
    assert all(waits(job) for job in jobs if job != "preflight")
    publish = jobs["publish-release"]
    assert publish["environment"] == "release" and "preflight" in needs("publish-release")
    assert "needs.preflight.result == 'success'" in publish["if"]
    steps = jobs["preflight"]["steps"]
    by_command = {word: step for step in steps for word in ("completion-status", "verify-done --stage release") if word in step.get("run", "")}
    assert by_command["completion-status"]["if"] == "inputs.signing_provider != 'unsigned-dryrun'"      # a dry run signs nothing and goes on
    assert by_command["verify-done --stage release"]["if"] == "inputs.signing_provider != 'unsigned-dryrun' && inputs.upload_to_release"
    assert jobs["preflight"]["permissions"] == {"contents": "read", "actions": "read"}
    # what is uploaded is what main has: a branch's own completion is enough to sign for a test, and for nothing else
    assert by_command["completion-status"]["env"]["BRANCH"] == "${{ inputs.upload_to_release && 'main' || '' }}"
    assert by_command["completion-status"]["run"].endswith('--repository "$GITHUB_REPOSITORY" --branch "$BRANCH"')
    # the Windows checks since the last release that had the Windows app, and not the Mac's
    owner = by_command["verify-done --stage release"]
    assert 'previous-release --tag "$tag" --platform windows --repository "$GITHUB_REPOSITORY"' in owner["run"]
    assert 'verify-done --stage release --platform windows --base "$previous"' in owner["run"]
    assert owner["env"]["GH_TOKEN"] == "${{ github.token }}"


def test_ci_runs_for_main_and_for_every_agents_branch():
    import yaml
    said = yaml.safe_load((ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8"))
    on = said[True]                                      # YAML reads `on` as a yes
    assert on["push"] == {"branches": ["main", "agent/**"]}
    assert "pull_request" in on and on["pull_request"] is None


def _bash(script: str, cwd: Path, env: dict, **stubs: str) -> subprocess.CompletedProcess:
    """A step of a workflow, as GitHub runs one with `shell: bash`, with made-up programs before the real ones."""
    bins = cwd / "bin"
    bins.mkdir(exist_ok=True)
    for name, text in stubs.items():
        (bins / name).write_text(f"#!/bin/sh\n{text}\n", encoding="utf-8")
        (bins / name).chmod(0o755)
    return subprocess.run(["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", script], cwd=cwd, stdin=subprocess.DEVNULL, capture_output=True, timeout=60,
                          env={"PATH": f"{bins}:{os.environ['PATH']}", "HOME": str(cwd), **env})


@pytest.mark.skipif(os.name == "nt", reason="the job runs on Ubuntu")
def test_approved_publish_signs_only_for_the_matching_tag_and_keys(tmp_path):
    import yaml
    jobs = yaml.safe_load((ROOT / ".github/workflows/windows-release.yml").read_text(encoding="utf-8"))["jobs"]
    preflight, = [s["run"] for s in jobs["preflight"]["steps"] if "AFTERTAKE_UPDATE_PUBLIC_KEY" in s.get("run", "")]
    steps = jobs["publish-release"]["steps"]
    sign = next(s for s in steps if "--sign-key-file" in s.get("run", ""))
    before, cleanup = (steps[steps.index(sign) + offset]["run"] for offset in (-1, 1))
    assets = tmp_path / "release-assets"
    assets.mkdir()
    setup = assets / "AfterTake-1.2.3-win-x64-setup.exe"
    setup.write_bytes(b"MZapproved")
    portable = assets / "AfterTake-win-x64.zip"
    portable.write_bytes(b"PKapproved")
    out = assets / "windows-update.json"
    out.write_bytes(b"unsigned placeholder")
    script = tmp_path / "scripts/make-win-update-manifest.py"
    script.parent.mkdir()
    shutil.copyfile(ROOT / "scripts" / script.name, script)
    env = {"RUNNER_TEMP": str(tmp_path), "APP_VERSION": "1.2.3", "BUILD_NUMBER": "42", "RELEASE_TAG": "v1.2.3-rc",
           "GH_REPO": "o/n", "GITHUB_SHA": "a" * 40, "TAG_AT": "a" * 40, "BODY": "새 버전 🎵"}
    stubs = {"git": 'echo "$GITHUB_SHA"', "gh": 'case "$1 $2" in "api repos/o/n/commits/tags/v1.2.3-rc") echo "$TAG_AT" ;; '
             '"release view") [ "$*" = "release view v1.2.3-rc --json body --jq .body" ] || exit 1; echo "$BODY" ;; *) exit 1 ;; esac'}
    assert _bash(before, tmp_path, {**env, "TAG_AT": "b" * 40}, **stubs).returncode != 0
    assert not (tmp_path / "release-notes.txt").exists()
    assert _bash(before, tmp_path, env, **stubs).returncode == 0

    def keys(name):
        key, pub = tmp_path / f"{name}.pem", tmp_path / f"{name}.b64"
        subprocess.run([sys.executable, script, "--init-key", "--private-key-out", key, "--public-key-out", pub],
                       capture_output=True, check=True)
        return key.read_text(encoding="ascii"), pub.read_text(encoding="ascii").strip()

    pem, pub = keys("test")
    _, wrong = keys("other")
    p384 = _spki("P-384")
    # what the last job would refuse, the first one refuses, before anything is built
    for public, ok in (("", False), ("  ", False), ("configured", False), (p384, False), (pub[:-4], False), (pub, True), (f" {pub}\r\n", True)):
        early = _bash(preflight, tmp_path, {"AFTERTAKE_UPDATE_PUBLIC_KEY": public})
        assert (early.returncode == 0) == ok and early.stdout == b"", (public, early.stderr)
        assert ok or b"WINDOWS_UPDATE_PUBLIC_KEY is missing or is not" in early.stderr
    temporary = tmp_path / "aftertake-update.pem"
    for private, public, ok in (("", pub, False), (pem, "", False), (pem, wrong, False), (pem, p384, False), (pem, "configured", False),
                                (pem, f"\n {pub} \n", True), (pem, pub, True)):
        result = _bash(sign["run"], tmp_path, {**env, "WINDOWS_UPDATE_SIGNING_KEY_PEM": private, "WINDOWS_UPDATE_PUBLIC_KEY": public})
        assert (result.returncode == 0) == ok, result.stderr
        assert b"PRIVATE KEY" not in result.stderr + result.stdout
        if private and public:
            assert temporary.stat().st_mode & 0o077 == 0
        assert _bash(cleanup, tmp_path, env).returncode == 0 and not temporary.exists()
    signed = json.loads(out.read_bytes())
    assert signed["installer_sha256"] == _sha(setup) and signed["zip_sha256"] == _sha(portable)
    assert signed["release_notes"].strip() == env["BODY"] and signed["release_notes_url"].endswith("/tag/v1.2.3-rc")
    assert signed["installer_signature"] and signed["build"] == 42
    assert _bash(before, tmp_path, {**env, "BODY": ""}, **stubs).returncode == 0
    assert _bash(sign["run"], tmp_path, {**env, "WINDOWS_UPDATE_SIGNING_KEY_PEM": pem, "WINDOWS_UPDATE_PUBLIC_KEY": pub}).returncode == 0
    assert _bash(cleanup, tmp_path, env).returncode == 0 and not temporary.exists()
    assert "release_notes" not in json.loads(out.read_bytes())


@pytest.mark.skipif(os.name == "nt", reason="the job runs on Ubuntu")
def test_what_is_published_is_of_the_commit_that_was_checked(tmp_path):
    """The isolated signer and the release tag must both match the approved commit."""
    import yaml
    publish = yaml.safe_load((ROOT / ".github" / "workflows" / "windows-release.yml").read_text(encoding="utf-8"))["jobs"]["publish-release"]
    checkout, = [s["with"] for s in publish["steps"] if "actions/checkout" in s.get("uses", "")]
    assert checkout == {"ref": "${{ github.sha }}", "sparse-checkout": "scripts/make-win-update-manifest.py",
                        "sparse-checkout-cone-mode": False, "persist-credentials": False}
    step = next(step for step in publish["steps"] if "gh release upload" in step.get("run", ""))
    values = {"${{ github.token }}": "none", "${{ github.repository }}": "o/n", "${{ needs.build-inline.outputs.release_tag }}": "v9.8.7", "${{ needs.signpath-build.outputs.release_tag }}": ""}
    env = {name: values[value] for name, value in step["env"].items()}
    assert env["GH_REPO"] == "o/n"
    sha, asked = "a" * 40, tmp_path / "asked.txt"
    (tmp_path / "release-assets").mkdir()
    (tmp_path / "release-assets" / "AfterTake-win-x64.zip").write_bytes(b"made up")
    gh = f'echo "$GH_REPO $@" >> "{asked}"\ncase "$1" in api) [ -n "$TAG_AT" ] || exit 1; echo "$TAG_AT" ;; esac'
    look = "o/n api repos/o/n/commits/tags/v9.8.7 --jq .sha"
    for tag_at, code, words, commands in (
        (sha, 0, "", [look, "o/n release upload v9.8.7 release-assets/AfterTake-win-x64.zip"]),
        ("b" * 40, 1, f"v9.8.7 is of {'b' * 40}, and these files are of {sha}: nothing was uploaded", [look]),
        ("", 1, "There is no tag v9.8.7", [look]),
    ):
        asked.unlink(missing_ok=True)
        done = _bash(step["run"], tmp_path, {**env, "GITHUB_SHA": sha, "TAG_AT": tag_at}, gh=gh)
        assert (done.returncode, words in done.stderr.decode("utf-8")) == (code, True), (tag_at, done.stderr)
        assert asked.read_text(encoding="utf-8").splitlines() == commands


@pytest.mark.skipif(os.name == "nt", reason="the job runs on Ubuntu")
def test_a_tag_of_another_commit_stops_a_release_before_it_is_built(tmp_path):
    import yaml
    steps = yaml.safe_load((ROOT / ".github" / "workflows" / "windows-release.yml").read_text(encoding="utf-8"))["jobs"]["preflight"]["steps"]
    step = next(step for step in steps if "refs/tags/$tag" in step.get("run", ""))
    assert step["if"] == "inputs.signing_provider != 'unsigned-dryrun' && inputs.upload_to_release"

    def git(*args: str) -> str:
        env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        return subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false", *args], cwd=tmp_path, env=env,
                              check=True, capture_output=True, stdin=subprocess.DEVNULL).stdout.decode("utf-8").strip()
    project = tmp_path / "windows" / "WinUI" / "AfterTake.csproj"
    project.parent.mkdir(parents=True)
    project.write_text("<Project>\n  <Version>9.8.7</Version>\n</Project>\n", encoding="utf-8")
    git("init", "-q")
    git("add", "windows")
    git("commit", "-q", "-m", "one")
    first = git("rev-parse", "HEAD")
    git("commit", "-q", "--allow-empty", "-m", "two")
    second = git("rev-parse", "HEAD")

    def look(tag: str = "") -> tuple:
        done = _bash(step["run"], tmp_path, {"GITHUB_SHA": second, "INPUT_RELEASE_TAG": tag})
        return done.returncode, done.stderr.decode("utf-8")
    assert look()[0] == 1 and "There is no tag v9.8.7" in look()[1]
    git("tag", "-a", "v9.8.7", "-m", "an annotated one", first)
    assert look()[0] == 1 and f"v9.8.7 is of {first}" in look()[1]
    git("tag", "v9.8.8", second)
    assert look("v9.8.8") == (0, "")
    git("tag", "-f", "-a", "v9.8.7", "-m", "again", second)
    assert look() == (0, "")


def test_windows_signing_scripts_and_release_workflow_sanity():
    import yaml
    sign_ps1 = (ROOT / "scripts" / "sign-win.ps1").read_text(encoding="ascii")
    for token in ("-VerifyOnly", "Azure.CodeSigning.Dlib.dll", "AFTERTAKE_SIGN_THUMBPRINT",
                  "AFTERTAKE_SIGN_PFX", "TimeStamperCertificate"):
        assert token in sign_ps1, token
    build_ps1 = (ROOT / "scripts" / "build-win.ps1").read_text(encoding="ascii")
    for token in ("$RequireSigned", "$RequireSignedPayload", "$PackageOnly", "Get-OwnedSignTargets",
                  "MyUseSignTool", "Saftertake="):
        assert token in build_ps1, token
    iss = (ROOT / "windows" / "installer" / "AfterTake.iss").read_text(encoding="ascii")
    for token in ("MyUseSignTool", "SignedUninstaller=yes", "SignTool=aftertake"):
        assert token in iss, token

    rel_wf = yaml.safe_load((ROOT / ".github" / "workflows" / "windows-release.yml").read_text(encoding="utf-8"))
    assert rel_wf["permissions"] == {"contents": "read"}
    dispatch = rel_wf[True]["workflow_dispatch"]
    assert dispatch["inputs"]["signing_provider"]["options"] == ["signpath", "azure", "signtool", "unsigned-dryrun"]
    rel_text = (ROOT / ".github" / "workflows" / "windows-release.yml").read_text(encoding="utf-8")
    for token in ("signpath/github-action-submit-signing-request@v3", "azure/login@v2", "scripts/sign-win.ps1"):
        assert token in rel_text, token

    # A change to what is signed, or to how, runs the Windows build and these tests, and somebody else reads it.
    for path in ("scripts/sign-win.ps1", "scripts/build-win.ps1", "scripts/bundle-win-engine.py", "scripts/make-win-update-manifest.py",
                 "windows/installer/AfterTake.iss", "windows/SIGNING.md", "LICENSE", "THIRD_PARTY_NOTICES.md"):
        needs = _asked_for(path)
        assert {"win-build", "engine-tests.mac", "engine-tests.win", "review"} <= needs, (path, needs)
    assert {"engine-tests.mac", "engine-tests.win", "review"} <= _asked_for(".github/workflows/windows-release.yml")
    core_wf = yaml.safe_load((ROOT / ".github" / "workflows" / "windows-core.yml").read_text(encoding="utf-8"))
    assert set(core_wf[True]) == {"workflow_call", "workflow_dispatch"}          # ci.yml starts it, by the policy
    core_text = (ROOT / ".github" / "workflows" / "windows-core.yml").read_text(encoding="utf-8")
    assert "'sign-win.ps1'" in core_text

    signing_md = (ROOT / "windows" / "SIGNING.md").read_text(encoding="utf-8")
    for token in ("SignPath Foundation", "Azure Artifact Signing", "signtool.exe"):
        assert token in signing_md, token
