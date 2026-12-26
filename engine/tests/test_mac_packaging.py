"""The Mac app's engine bundle (scripts/bundle-mac-engine.py), assembled here from a made-up python-build-standalone
folder whose programs are minimal Mach-O headers: the layout, the launchers, the manifest and its refresh after
codesign, and what --verify refuses. The real bundle (its own Python running, the native stretch library
loading, MLX and ONNX Runtime importing) is checked by `--run-smoke`, which scripts/package-dmg.sh runs on a
signed copy of the app outside the repo."""
import hashlib
import importlib.util
import json
import os
import re
import shutil
import stat
import struct
import subprocess
import sys
from pathlib import Path

import pytest

from aftertake_engine import _os, _stretch_native, project

pytestmark = pytest.mark.skipif(_os.IS_WINDOWS, reason="the Mac bundle: POSIX links and modes")

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "engine" / "src" / "aftertake_engine"
SITE = "python/lib/python3.12/site-packages"


def _script(name: str):
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), ROOT / "scripts" / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


bundler = _script("bundle-mac-engine")


def _macho(filetype: int = 2, minos: tuple[int, int] = (11, 0), dylibs: tuple[str, ...] = (),
           cpu: int = 0x0100000C, tail: bytes = b"") -> bytes:
    """A 64-bit Mach-O header with LC_BUILD_VERSION and LC_LOAD_DYLIB commands: what the bundler reads."""
    cmds = struct.pack("<IIIIII", 0x32, 24, 1, (minos[0] << 16) | (minos[1] << 8), 0, 0)
    for name in dylibs:
        raw = name.encode("utf-8") + b"\0"
        raw += b"\0" * (-(24 + len(raw)) % 8)
        cmds += struct.pack("<IIIIII", 0x0C, 24 + len(raw), 24, 2, 0, 0) + raw
    header = struct.pack("<IIIIIIII", 0xFEEDFACF, cpu, 0, filetype, 1 + len(dylibs), len(cmds), 0, 0)
    return header + cmds + tail


SYSTEM = ("/usr/lib/libSystem.B.dylib",)


def _fake_python(root: Path) -> Path:
    """A python-build-standalone folder for macOS arm64 as uv installs it, with the engine already in its
    site-packages (so nothing is installed: --skip-install) and imageio-ffmpeg's binary, plus what must not
    travel: a pyvenv.cfg, pip and Tcl/Tk, a Mach-O object file, links out of the folder."""
    py = root / "cpython-3.12.13-macos-aarch64-none"
    site = py / "lib" / "python3.12" / "site-packages"
    (py / "bin").mkdir(parents=True)
    (py / "include" / "python3.12").mkdir(parents=True)
    (py / "bin" / "python3.12").write_bytes(_macho(2, dylibs=SYSTEM))
    os.chmod(py / "bin" / "python3.12", 0o700)                     # as uv leaves it: owner only
    os.symlink("python3.12", py / "bin" / "python3")
    os.symlink("python3.12", py / "bin" / "python")
    (py / "bin" / "pip").write_text("#!/install/bin/python3.12\n", encoding="utf-8")
    (py / "bin" / "python3.12-config").write_text("#!/bin/sh\n", encoding="utf-8")
    (py / "include" / "python3.12" / "patchlevel.h").write_text('#define PY_VERSION "3.12.13"\n', encoding="utf-8")
    (py / "pyvenv.cfg").write_text("home = /build/python\n", encoding="utf-8")
    (py / "lib" / "tcl9.0").mkdir(parents=True)
    (py / "lib" / "tcl9.0" / "init.tcl").write_text("#\n", encoding="utf-8")
    (py / "lib" / "libtcl9.0.dylib").write_bytes(_macho(6, dylibs=SYSTEM))
    (py / "lib" / "libpython3.12.dylib").write_bytes(_macho(6, dylibs=SYSTEM))
    (py / "lib" / "python3.12" / "tkinter").mkdir(parents=True)
    (py / "lib" / "python3.12" / "tkinter" / "__init__.py").write_text("", encoding="utf-8")
    (py / "lib" / "python3.12" / "config-3.12-darwin").mkdir()
    (py / "lib" / "python3.12" / "config-3.12-darwin" / "python.o").write_bytes(_macho(1))
    (py / "lib" / "python3.12" / "lib-dynload").mkdir()
    (py / "lib" / "python3.12" / "lib-dynload" / "_dbm.cpython-312-darwin.so").write_bytes(_macho(8, dylibs=SYSTEM))
    os.symlink("/etc/hosts", py / "lib" / "python3.12" / "outside.txt")
    shutil.copytree(PKG, site / "aftertake_engine",
                    ignore=shutil.ignore_patterns("__pycache__", "*.pyc", "prebuilt", ".omc", ".omx", "*.dylib", "*.so"))
    (site / "pip").mkdir()
    (site / "pip" / "__init__.py").write_text("", encoding="utf-8")
    bins = site / "imageio_ffmpeg" / "binaries"
    bins.mkdir(parents=True)
    (site / "imageio_ffmpeg" / "__init__.py").write_text("", encoding="utf-8")
    (bins / "ffmpeg-macos-aarch64-v9.0").write_bytes(_macho(2, dylibs=SYSTEM, tail=GPL_FFMPEG + b"imageio ffmpeg"))
    (bins / "README.md").write_text("binaries\n", encoding="utf-8")
    _fake_packages(py, site)
    return py


# what a real ffmpeg compiles in: its configure line and its licence string (ffmpeg_info reads them from the bytes
# when the program cannot run, as these made-up headers cannot)
LGPL_FFMPEG = b"\0--arch=arm64 --disable-gpl --disable-nonfree --enable-libopus\0LGPL version 2.1 or later\0"
GPL_FFMPEG = b"\0--arch=arm64 --enable-gpl --enable-libx264 --enable-libx265\0GPL version 2 or later\0"
NONFREE_FFMPEG = b"\0--enable-gpl --enable-nonfree --enable-libfdk-aac\0nonfree and unredistributable\0"
APACHE = "\n                                 Apache License\n                           Version 2.0, January 2004\n"


def _dist(site: Path, name: str, version: str, meta: str, files: dict[str, str] = (), top: str | None = None) -> Path:
    dist = site / f"{name.replace('-', '_')}-{version}.dist-info"
    dist.mkdir(parents=True)
    (dist / "METADATA").write_text(f"Metadata-Version: 2.4\nName: {name}\nVersion: {version}\n{meta}\n",
                                   encoding="utf-8")
    for rel, text in dict(files).items():
        (dist / rel).parent.mkdir(parents=True, exist_ok=True)
        (dist / rel).write_text(text, encoding="utf-8")
    if top:
        (dist / "top_level.txt").write_text(top + "\n", encoding="utf-8")
    return dist


def _fake_packages(py: Path, site: Path) -> None:
    """CPython's licence, and installed distributions the way wheels leave them: one with a licence file in
    licenses/, an Apache one with its text, one with none at all (flatbuffers ships so), the engine itself, and
    mlx-audio-io with its compiled-in LGPL libraries' notices."""
    (py / "lib" / "python3.12" / "LICENSE.txt").write_text("PSF LICENSE AGREEMENT FOR PYTHON\n", encoding="utf-8")
    _dist(site, "numpy", "2.2.6", "License-Expression: BSD-3-Clause\nLicense-File: LICENSE.txt",
          {"licenses/LICENSE.txt": "Copyright (c) 2005-2025, NumPy Developers.\n"}, top="numpy")
    _dist(site, "huggingface-hub", "0.30.2", "License: Apache", {"LICENSE": APACHE}, top="huggingface_hub")
    _dist(site, "flatbuffers", "25.12.19", "License: Apache 2.0\nClassifier: License :: OSI Approved :: Apache Software "
          "License", top="flatbuffers")
    _dist(site, "aftertake-engine", "0.1.0", "License-Expression: MIT", top="aftertake_engine")
    _dist(site, "mlx-audio-io", "1.3.24", "License-Expression: MIT", {"licenses/LICENSE": "MIT\n"}, top="mlx_audio_io")
    audio = site / "mlx_audio_io"
    for rel in ("__init__.py", "THIRD_PARTY_NOTICES.md", "licenses/libsoxr/COPYING.LGPL", "licenses/lame/COPYING"):
        (audio / rel).parent.mkdir(parents=True, exist_ok=True)
        (audio / rel).write_text("notice\n", encoding="utf-8")


@pytest.fixture
def python_dir(tmp_path):
    return _fake_python(tmp_path / "src")


def _build(out: Path, python_dir: Path, *more: str) -> int:
    args = ["--out", str(out), "--python-dir", str(python_dir), "--skip-install", "--ml-extra", "none", *more]
    if "--stretch-prebuilt" not in more:
        args.append("--no-stretch")
    return bundler.main(args)


def _sha(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def _manifest(out: Path) -> dict:
    return json.loads((out / "bundle-manifest.json").read_text(encoding="utf-8"))


# -- the layout ------------------------------------------------------------------------------------------
def test_a_bundle_is_assembled_from_a_python_folder(tmp_path, python_dir, capsys):
    out = tmp_path / "AfterTake 한글.app" / "Contents" / "Resources" / "engine"
    assert _build(out, python_dir) == 0
    py = out / "python"
    # the program and its link, nothing that names the machine that built it
    assert (py / "bin" / "python3.12").read_bytes() == (python_dir / "bin" / "python3.12").read_bytes()
    assert os.readlink(py / "bin" / "python3") == "python3.12" and os.access(py / "bin" / "python3", os.X_OK)
    assert sorted(p.name for p in (py / "bin").iterdir()) == ["python", "python3", "python3.12"]
    assert not list(out.rglob("pyvenv.cfg"))
    assert not (py / "lib" / "python3.12" / "outside.txt").exists()              # a link out stayed behind
    for gone in ("lib/tcl9.0", "lib/libtcl9.0.dylib", "lib/python3.12/tkinter", "lib/python3.12/config-3.12-darwin",
                 "lib/python3.12/site-packages/pip"):
        assert not (py / gone).exists(), gone
    assert (py / "lib" / "libpython3.12.dylib").is_file()
    # one ffmpeg, moved beside the Python's folder, where project.bundled_ffmpeg looks
    bins = out / SITE / "imageio_ffmpeg" / "binaries"
    assert sorted(p.name for p in bins.iterdir()) == ["README.md"]
    assert (out / "ffmpeg").read_bytes().endswith(b"imageio ffmpeg")
    assert project.bundled_ffmpeg(str(py / "bin" / "python3"), windows=False) == (out / "ffmpeg").resolve()
    # the source folder is as it was
    assert (python_dir / "pyvenv.cfg").is_file() and (python_dir / "lib" / "tcl9.0").is_dir()
    assert (python_dir / "lib/python3.12/site-packages/imageio_ffmpeg/binaries/ffmpeg-macos-aarch64-v9.0").is_file()
    # modes: programs 0755, the rest 0644, nothing group- or world-writable
    assert stat.S_IMODE(os.lstat(py / "bin" / "python3.12").st_mode) == 0o755
    assert stat.S_IMODE(os.lstat(out / SITE / "aftertake_engine" / "cli.py").st_mode) == 0o644
    assert "may be a GPL build" in capsys.readouterr().err
    manifest = _manifest(out)
    assert (manifest["target"], manifest["ml_extra"], manifest["python_version"]) == ("darwin-arm64", "none", "3.12.13")
    assert manifest["python_platform"] == "aarch64-apple-darwin" and manifest["macos_deployment_target"] == "15.0"
    assert manifest["ffmpeg_source"] == "imageio-ffmpeg ffmpeg-macos-aarch64-v9.0" and manifest["ffmpeg_custom"] is False
    assert "GPL" in manifest["ffmpeg_license_review"] and manifest["stretch"] is None
    assert manifest["ffmpeg_license"] == "GPL" and "--enable-gpl" in manifest["ffmpeg_configuration"]
    assert manifest["ffmpeg_sha256"] == _sha(out / "ffmpeg")                       # before codesign: as given
    assert {"git_commit", "git_dirty"} <= set(manifest)
    assert set(manifest["files"]) == {"python/bin/python3.12", "ffmpeg", "aftertake-engine", "aftertake-mcp"}
    for rel, entry in manifest["files"].items():
        assert entry == {"sha256": _sha(out / rel), "size": (out / rel).stat().st_size}, rel
    assert bundler.verify(out) == []
    assert bundler.main(["--verify", str(out)]) == 0
    # built again over itself: the earlier bundle is replaced, not mixed in
    (out / "stale.txt").write_text("old\n", encoding="utf-8")
    assert _build(out, python_dir) == 0 and not (out / "stale.txt").exists()


def test_the_launchers_are_posix_scripts_that_run_the_bundles_python(tmp_path, python_dir):
    out = tmp_path / "out"
    assert _build(out, python_dir) == 0
    for name, call in (("aftertake-engine", "-m aftertake_engine.cli"), ("aftertake-mcp", "-m aftertake_engine.cli mcp")):
        path = out / name
        assert stat.S_IMODE(os.lstat(path).st_mode) == 0o755
        data = path.read_bytes()
        assert b"\r" not in data and data.endswith(b"\n")
        lines = data.decode("ascii").split("\n")
        assert lines[0] == "#!/bin/sh"
        assert "unset PYTHONPATH PYTHONHOME VIRTUAL_ENV PYTHONSTARTUP PYTHONUSERBASE" in lines
        for env in ("PYTHONUTF8=1", "PYTHONIOENCODING=utf-8", "PYTHONUNBUFFERED=1", "PYTHONNOUSERSITE=1"):
            assert f"export {env}" in lines
        assert f'exec "$DIR/python/bin/python3" -I -X utf8 -u -B {call} "$@"' in lines


def test_a_launcher_runs_from_a_path_with_spaces_and_hangul_and_through_a_link(tmp_path):
    """The script itself, run by /bin/sh: the bundle's folder found from wherever it is (and through a link to
    the script), the arguments passed as they are, the environment cleaned."""
    engine = tmp_path / "Apps 한글" / "AfterTake.app" / "Contents" / "Resources" / "engine"
    (engine / "python" / "bin").mkdir(parents=True)
    fake = engine / "python" / "bin" / "python3"
    fake.write_text('#!/bin/sh\nprintf "%s\\n" "$0" "$@"\necho "PYTHONPATH=${PYTHONPATH-unset}"\n'
                    'echo "VIRTUAL_ENV=${VIRTUAL_ENV-unset}"\necho "PYTHONUTF8=$PYTHONUTF8"\n', encoding="utf-8")
    os.chmod(fake, 0o755)
    launcher = engine / "aftertake-mcp"
    launcher.write_bytes(bundler.launcher(bundler.LAUNCHERS["aftertake-mcp"]))
    os.chmod(launcher, 0o755)
    links = tmp_path / "bin dir"
    links.mkdir()
    os.symlink(launcher, links / "aftertake-mcp")
    env = {**os.environ, "PYTHONPATH": "/somewhere/else", "VIRTUAL_ENV": "/a/venv"}
    for entry in (launcher, links / "aftertake-mcp"):
        r = subprocess.run([str(entry), "a b", "곡"], capture_output=True, encoding="utf-8", env=env, check=True)
        lines = r.stdout.splitlines()
        assert Path(lines[0]).resolve() == fake.resolve()
        assert lines[1:9] == ["-I", "-X", "utf8", "-u", "-B", "-m", "aftertake_engine.cli", "mcp"]
        assert lines[9:11] == ["a b", "곡"]
        assert "PYTHONPATH=unset" in lines and "VIRTUAL_ENV=unset" in lines and "PYTHONUTF8=1" in lines


def _lgpl_build(tmp_path: Path, notices: bool = True) -> Path:
    """An ffmpeg as scripts/build-lgpl-ffmpeg-mac.sh lays it out: bin/ffmpeg-lgpl, share/licenses/, BUILDINFO.json."""
    top = tmp_path / "ffmpeg-lgpl-arm64"
    custom = top / "bin" / "ffmpeg-lgpl"
    custom.parent.mkdir(parents=True)
    custom.write_bytes(_macho(2, dylibs=SYSTEM, tail=LGPL_FFMPEG + b"lgpl build"))
    if notices:
        (top / "share" / "licenses").mkdir(parents=True)
        (top / "share" / "licenses" / "ffmpeg-COPYING.LGPLv2.1").write_text("GNU LESSER GENERAL PUBLIC LICENSE\n", encoding="utf-8")
        (top / "share" / "licenses" / "opus-COPYING").write_text("BSD\n", encoding="utf-8")
        (top / "BUILDINFO.json").write_text(json.dumps({
            "license": "LGPL-2.1-or-later",
            "ffmpeg": {"version": "8.1.4", "url": "https://ffmpeg.org/releases/ffmpeg-8.1.4.tar.xz",
                       "sha256": "8155bdaf", "configure": "--disable-gpl"},
            "static_libraries": [{"name": "opus", "version": "1.5.2", "license": "BSD-3-Clause",
                                  "url": "https://downloads.xiph.org/releases/opus/opus-1.5.2.tar.gz",
                                  "sha256": "65c1d2f7"}]}), encoding="utf-8")
    return custom


def test_a_given_ffmpeg_replaces_imageio_ffmpegs(tmp_path, python_dir, capsys):
    custom = _lgpl_build(tmp_path)
    out = tmp_path / "out"
    assert _build(out, python_dir, "--ffmpeg", str(custom), "--require-custom-ffmpeg") == 0
    # the LGPL's text and the way to the source go with the program
    assert (out / "licenses" / "ffmpeg" / "ffmpeg-COPYING.LGPLv2.1").is_file()
    assert json.loads((out / "licenses" / "ffmpeg" / "BUILDINFO.json").read_text(encoding="utf-8"))["ffmpeg"]["version"] == "8.1.4"
    notices = (out / "THIRD_PARTY_PYTHON.md").read_text(encoding="utf-8")
    assert "## FFmpeg" in notices and "https://ffmpeg.org/releases/ffmpeg-8.1.4.tar.xz" in notices
    assert "opus 1.5.2 (BSD-3-Clause)" in notices
    assert _manifest(out)["ffmpeg_notices"] == ["ffmpeg-COPYING.LGPLv2.1", "opus-COPYING", "BUILDINFO.json"]
    assert (out / "ffmpeg").read_bytes() == custom.read_bytes()
    assert not list((out / SITE / "imageio_ffmpeg" / "binaries").glob("ffmpeg*"))
    manifest = _manifest(out)
    assert manifest["ffmpeg_source"] == "--ffmpeg ffmpeg-lgpl" and manifest["ffmpeg_custom"] is True
    assert "ffmpeg_license_review" not in manifest and manifest["files"]["ffmpeg"]["sha256"] == _sha(custom)
    assert manifest["ffmpeg_license"] == "LGPL-2.1+" and manifest["ffmpeg_sha256"] == _sha(custom)
    assert "may be a GPL build" not in capsys.readouterr().err
    intel = tmp_path / "ffmpeg-x86"
    intel.write_bytes(_macho(2, cpu=0x01000007))
    assert _build(tmp_path / "out2", python_dir, "--ffmpeg", str(intel)) == 1         # would not run here
    assert not (tmp_path / "out2").exists()


def test_a_release_refuses_an_lgpl_ffmpeg_without_its_licence_texts(tmp_path, python_dir, capsys):
    custom = _lgpl_build(tmp_path, notices=False)
    out = tmp_path / "out"
    assert _build(out, python_dir, "--ffmpeg", str(custom), "--require-custom-ffmpeg") == 1
    assert "BUILDINFO.json" in capsys.readouterr().err and not out.exists()
    assert _build(out, python_dir, "--ffmpeg", str(custom)) == 0                     # a test bundle: a warning
    assert "warning:" in capsys.readouterr().err and not (out / "licenses" / "ffmpeg").exists()
    # a release bundle whose ffmpeg notices went missing later fails --verify
    out2 = tmp_path / "out2"
    assert _build(out2, python_dir, "--ffmpeg", str(_lgpl_build(tmp_path / "b")), "--require-custom-ffmpeg") == 0
    shutil.rmtree(out2 / "licenses" / "ffmpeg")
    assert any("licenses/ffmpeg" in p for p in bundler.verify(out2))


def test_a_release_bundle_requires_a_custom_ffmpeg(tmp_path, python_dir, capsys):
    out = tmp_path / "out"
    assert _build(out, python_dir, "--require-custom-ffmpeg") == 1
    assert "--require-custom-ffmpeg" in capsys.readouterr().err and not out.exists()
    assert _build(out, python_dir, "--require-custom-ffmpeg", "--dry-run") == 1


@pytest.mark.parametrize("tail, licence", [(GPL_FFMPEG, "GPL"), (NONFREE_FFMPEG, "nonfree"), (b"no strings", "unknown")])
def test_a_release_refuses_a_gpl_nonfree_or_unreadable_ffmpeg_before_building(tmp_path, python_dir, capsys, tail,
                                                                             licence):
    custom = tmp_path / "ffmpeg-custom"
    custom.write_bytes(_macho(2, dylibs=SYSTEM, tail=tail))
    assert bundler.ffmpeg_info(custom)["license"] == licence
    out = tmp_path / "out"
    assert _build(out, python_dir, "--ffmpeg", str(custom), "--require-custom-ffmpeg") == 1
    err = capsys.readouterr().err
    assert f"ffmpeg licence {licence}" in err and "LGPL-2.1+" in err and not out.exists()
    # without --require-custom-ffmpeg it is a warning, and the manifest says what was shipped
    assert _build(out, python_dir, "--ffmpeg", str(custom)) == 0
    assert "warning:" in capsys.readouterr().err and _manifest(out)["ffmpeg_license"] == licence


def test_ffmpeg_info_reads_the_version_and_configure_line_of_a_program_that_runs(tmp_path):
    fake = tmp_path / "ffmpeg"
    fake.write_text("#!/bin/sh\n# LGPL version 2.1 or later\n"
                    "echo 'ffmpeg version 8.1.4 Copyright (c) 2000-2026 the FFmpeg developers'\n"
                    "echo 'configuration: --arch=arm64 --disable-gpl --disable-nonfree --enable-libopus'\n",
                    encoding="utf-8")
    os.chmod(fake, 0o755)
    info = bundler.ffmpeg_info(fake)
    assert info == {"version": "8.1.4", "configuration": "--arch=arm64 --disable-gpl --disable-nonfree --enable-libopus",
                    "license": "LGPL-2.1+"}
    fake.write_text(fake.read_text(encoding="utf-8").replace("--disable-gpl", "--enable-gpl"), encoding="utf-8")
    assert bundler.ffmpeg_info(fake)["license"] == "GPL"
    fake.write_text(fake.read_text(encoding="utf-8").replace("--disable-nonfree", "--enable-nonfree"), encoding="utf-8")
    assert bundler.ffmpeg_info(fake)["license"] == "nonfree"


# -- the Python packages' licences -------------------------------------------------------------------------
def test_third_party_python_names_every_package_and_its_licence_files(tmp_path, python_dir):
    out = tmp_path / "out"
    assert _build(out, python_dir) == 0
    text = (out / "THIRD_PARTY_PYTHON.md").read_text(encoding="utf-8")
    assert stat.S_IMODE(os.lstat(out / "THIRD_PARTY_PYTHON.md").st_mode) == 0o644
    assert "CPython 3.12.13 (PSF-2.0)" in text and "python/lib/python3.12/LICENSE.txt" in text
    assert "libsoxr (SoX Resampler) — LGPL-2.1-or-later" in text and "LAME 3.100 (libmp3lame) — LGPL-2.0-or-later" in text
    for heading in ("### numpy 2.2.6", "### huggingface-hub 0.30.2", "### flatbuffers 25.12.19",
                    "### aftertake-engine 0.1.0", "### mlx-audio-io 1.3.24"):
        assert heading in text, heading
    assert f"{SITE}/numpy-2.2.6.dist-info/licenses/LICENSE.txt" in text
    assert "- Licence: BSD-3-Clause" in text
    # flatbuffers' wheel carries no licence: the Apache text another package ships stands in for it
    assert f"the Apache License 2.0 text is {SITE}/huggingface_hub-0.30.2.dist-info/LICENSE" in text
    assert "MIT, the LICENSE file in AfterTake.app/Contents/Resources" in text
    assert bundler.verify(out) == []

    # what --verify refuses: a package whose licence file went, a package added later, a missing CPython licence
    (out / SITE / "numpy-2.2.6.dist-info" / "licenses" / "LICENSE.txt").unlink()
    _dist(out / SITE, "late-addition", "1.0", "License-Expression: GPL-3.0-only")
    problems = bundler.verify(out)
    assert any("numpy 2.2.6 (BSD-3-Clause): no licence file" in p for p in problems)
    assert any("late-addition 1.0 is not listed" in p for p in problems)
    assert any("late-addition 1.0 (GPL-3.0-only): no licence file" in p for p in problems)
    (out / "python" / "lib" / "python3.12" / "LICENSE.txt").unlink()
    (out / SITE / "mlx_audio_io" / "licenses" / "lame" / "COPYING").unlink()
    problems = bundler.verify(out)
    assert any("CPython's licence is missing" in p for p in problems)
    assert any("mlx_audio_io/licenses/lame/COPYING: missing" in p for p in problems)
    (out / "THIRD_PARTY_PYTHON.md").unlink()
    assert "missing: THIRD_PARTY_PYTHON.md" in bundler.verify(out)


def test_the_manifest_names_the_commit_it_was_made_from(tmp_path):
    state = bundler.git_state()
    assert set(state) == {"git_commit", "git_dirty"}
    if state["git_commit"] is not None:
        assert re.fullmatch(r"[0-9a-f]{40}", state["git_commit"]) and isinstance(state["git_dirty"], bool)
    assert bundler.git_state(tmp_path) == {"git_commit": None, "git_dirty": None}   # not a checkout


# -- the stretch library and the manifest after codesign -------------------------------------------------------
def _prebuilt(folder: Path, name: str | None = None) -> Path:
    folder.mkdir(parents=True, exist_ok=True)
    lib = folder / (name or bundler.stretch_name())
    lib.write_bytes(_macho(6, minos=(15, 0), dylibs=SYSTEM, tail=b"stretch"))
    (folder / (lib.name + ".sha256")).write_text(_sha(lib) + "\n", encoding="utf-8")
    return lib


def test_the_stretch_library_name_and_folder_are_the_engines(monkeypatch):
    monkeypatch.setattr(_os, "shared_lib_suffix", lambda *a: ".dylib")
    monkeypatch.setattr(_stretch_native, "_arch", lambda: "arm64")
    monkeypatch.setattr(sys, "platform", "darwin")
    path = _stretch_native.prebuilt_path()
    assert path.name == bundler.stretch_name() and path.parent.name == bundler.STRETCH_PLATFORM
    assert bundler.stretch_dir_rel("3.12").endswith("aftertake_engine/_native/prebuilt/darwin-arm64")


def test_codesign_changes_the_library_and_refresh_manifest_writes_its_checksum_again(tmp_path, python_dir):
    """codesign rewrites every Mach-O file it signs: the stretch library's `.sha256` (which the engine checks
    before it loads the library) and the manifest no longer match until --refresh-manifest hashes the signed
    bytes. That is what scripts/package-dmg.sh runs between signing the engine and signing the app."""
    lib = _prebuilt(tmp_path / "prebuilt")
    out = tmp_path / "out"
    assert _build(out, python_dir, "--stretch-prebuilt", str(tmp_path / "prebuilt")) == 0
    rel = f"{bundler.stretch_dir_rel('3.12')}/{lib.name}"
    manifest = _manifest(out)
    assert rel in manifest["files"] and rel + ".sha256" in manifest["files"]
    assert manifest["stretch"]["library"] == lib.name and bundler.verify(out) == []
    assert (out / rel) in bundler.list_macho(out)
    signed = out / rel
    signed.write_bytes(signed.read_bytes() + b"\0" * 64 + b"code signature")      # what codesign does to it
    problems = bundler.verify(out)
    assert any("do not match" in p for p in problems) and any("changed since" in p for p in problems)
    assert not _stretch_native._verify_cached_lib(signed, signed.with_name(signed.name + ".sha256"), allow_root=True)
    assert bundler.main(["--refresh-manifest", str(out)]) == 0
    assert bundler.verify(out) == []
    sidecar = signed.with_name(signed.name + ".sha256")
    assert sidecar.read_text(encoding="utf-8").strip() == _sha(signed)
    assert stat.S_IMODE(os.lstat(sidecar).st_mode) == 0o644
    assert _stretch_native._verify_cached_lib(signed, sidecar, allow_root=True)    # the engine would load it
    refreshed = _manifest(out)
    assert refreshed["created_at_utc"] == manifest["created_at_utc"] and "refreshed_at_utc" in refreshed
    assert refreshed["files"][rel]["sha256"] == _sha(signed)
    assert refreshed["files"][rel + ".sha256"]["sha256"] == _sha(sidecar)


def test_a_stretch_library_from_other_sources_or_with_a_bad_checksum_is_refused(tmp_path, python_dir):
    stale = _prebuilt(tmp_path / "stale", name="aftertake_stretch-abi1-000000000000.dylib")
    assert _build(tmp_path / "out1", python_dir, "--stretch-prebuilt", str(stale)) == 1
    lib = _prebuilt(tmp_path / "bad")
    (tmp_path / "bad" / (lib.name + ".sha256")).write_text("0" * 64 + "\n", encoding="utf-8")
    assert _build(tmp_path / "out2", python_dir, "--stretch-prebuilt", str(tmp_path / "bad")) == 1
    assert not (tmp_path / "out1").exists() and not (tmp_path / "out2").exists()


# -- verify --------------------------------------------------------------------------------------------------
def test_verify_finds_what_was_changed_or_added(tmp_path, python_dir):
    out = tmp_path / "out"
    py = out / "python"
    bins = out / SITE / "imageio_ffmpeg" / "binaries"
    cases = [
        (lambda: (out / "ffmpeg").write_bytes(_macho(2, tail=b"tampered")), "changed since"),
        (lambda: (py / "pyvenv.cfg").write_text("home = /x\n", encoding="utf-8"), "pyvenv.cfg"),
        (lambda: (bins / "ffmpeg-macos-aarch64-v9.0").write_bytes(_macho(2)), "a second ffmpeg"),
        (lambda: os.chmod(out / "aftertake-engine", 0o644), "not 0755"),
        (lambda: os.symlink("/usr/bin/python3", py / "bin" / "python-host"), "a link out of the bundle"),
        (lambda: os.chmod(out / SITE / "aftertake_engine" / "cli.py", 0o664), "group- or world-writable"),
        (lambda: (out / SITE / "new.so").write_bytes(_macho(8, minos=(26, 0))), "needs macOS 26.0"),
        (lambda: (out / SITE / "brew.so").write_bytes(_macho(8, dylibs=("/opt/homebrew/lib/libsndfile.1.dylib",))),
         "links /opt/homebrew/lib/libsndfile.1.dylib"),
        (lambda: (out / SITE / "intel.so").write_bytes(_macho(8, cpu=0x01000007)), "no arm64 code"),
        (lambda: (out / SITE / "obj.o").write_bytes(_macho(1)), "codesign signs executables"),
        (lambda: (out / "aftertake-mcp").write_bytes(b"#!/bin/sh\nexec python3 -m aftertake_engine.cli mcp\n"),
         "does not run"),
    ]
    for change, expect in cases:
        shutil.rmtree(out, ignore_errors=True)
        assert _build(out, python_dir) == 0 and bundler.verify(out) == []
        change()
        problems = bundler.verify(out)
        assert any(expect in p for p in problems), (expect, problems)
        assert bundler.main(["--verify", str(out)]) == 1


def test_the_signing_list_is_every_mach_o_program_and_library_and_nothing_else(tmp_path, python_dir, capsysbinary):
    out = tmp_path / "out"
    assert _build(out, python_dir) == 0
    capsysbinary.readouterr()                                                     # the build's own log
    assert bundler.main(["--list-macho", str(out)]) == 0
    listed = [Path(p.decode("utf-8")) for p in capsysbinary.readouterr().out.split(b"\0") if p]
    rels = sorted(p.relative_to(out).as_posix() for p in listed)
    assert rels == ["ffmpeg", "python/bin/python3.12", "python/lib/libpython3.12.dylib",
                    "python/lib/python3.12/lib-dynload/_dbm.cpython-312-darwin.so"]
    assert len(listed[0].parts) >= len(listed[-1].parts)                          # deepest first


def test_a_folder_that_is_not_a_bundle_is_left_alone(tmp_path, python_dir):
    out = tmp_path / "Documents"
    out.mkdir()
    (out / "mine.txt").write_text("keep\n", encoding="utf-8")
    assert _build(out, python_dir) == 1
    assert (out / "mine.txt").read_text(encoding="utf-8") == "keep\n" and len(list(out.iterdir())) == 1
    assert bundler.main(["--out", str(ROOT / "engine" / "x"), "--python-dir", str(python_dir), "--skip-install"]) == 1


def test_a_dry_run_writes_nothing(tmp_path, python_dir, capsys):
    out = tmp_path / "out"
    assert bundler.main(["--out", str(out), "--dry-run", "--ml-extra", "all-ml"]) == 0
    printed = capsys.readouterr().out
    assert not out.exists()
    assert "--extra all-ml" in printed and "MACOSX_DEPLOYMENT_TARGET=15.0" in printed
    assert "--python-platform aarch64-apple-darwin" in printed and "_stretch_native" in printed


# -- the requirements --------------------------------------------------------------------------------------
def test_mac_markers_keep_apple_silicon_pins_and_drop_windows_ones():
    text = "".join(f"{spec} \\\n    --hash=sha256:{'a' * 64}\n" for spec in (
        "numpy==2.0", "pywin32==312 ; sys_platform == 'win32'",
        "mlx==0.30 ; platform_machine == 'arm64' and sys_platform == 'darwin'",
        "colorama==0.4 ; sys_platform == 'win32'", "h11==0.16 ; sys_platform != 'emscripten'"))
    reqs, kept, dropped = bundler.mac_requirements(text, "3.12.13")
    assert kept == ["numpy", "mlx", "h11"] and dropped == ["pywin32", "colorama"]
    assert ";" not in reqs and reqs.count("--hash=sha256:") == 3


def test_the_requirement_check_refuses_what_should_not_ship():
    good = "".join(f"{n}==1.0 \\\n    --hash=sha256:{'b' * 64}\n" for n in bundler.BASE_PINS)
    assert bundler.check_requirements(good, "none") == []
    assert bundler.check_requirements(good + "pyyaml==6.0\n", "none")                    # no hash
    assert bundler.check_requirements(good + "-e ./engine\n", "none")
    assert bundler.check_requirements(good, "ml-mlx") == [f"ml-mlx: {n} is missing" for n in bundler.EXTRA_WANT["ml-mlx"]]
    onnx = good + "".join(f"{n}==1.0 \\\n    --hash=sha256:{'c' * 64}\n" for n in bundler.EXTRA_WANT["ml-onnx"])
    assert bundler.check_requirements(onnx, "ml-onnx") == []
    assert "ml-onnx: mlx should not be there" in bundler.check_requirements(
        onnx + "mlx==0.3 \\\n    --hash=sha256:" + "d" * 64 + "\n", "ml-onnx")


@pytest.mark.skipif(shutil.which("uv") is None, reason="uv is not on PATH")
def test_the_lock_has_hashed_arm64_pins_for_every_extra(capsys):
    assert bundler.main(["--check-exports"]) == 0
    printed = capsys.readouterr().out
    assert "0 problems; nothing written" in printed
    text = bundler.export_requirements(shutil.which("uv"), "all-ml")
    _, kept, dropped = bundler.mac_requirements(text, "3.12.13")
    for name in ("mlx", "mlx-metal", "onnxruntime", "swift-f0", "demucs-mlx", "numpy", "python-stretch"):
        assert name in kept, name
    assert "pywin32" in dropped and "onnxruntime-directml" not in kept


# -- the smoke test's environment -----------------------------------------------------------------------------
def test_the_smoke_environment_has_no_uv_no_repo_and_a_fresh_home(tmp_path, monkeypatch):
    uv_dir = tmp_path / "uv bin"
    uv_dir.mkdir()
    (uv_dir / "uv").write_bytes(b"")
    venv = ROOT / "engine" / ".venv" / "bin"
    monkeypatch.setenv("PATH", f"{uv_dir}:{venv}:/usr/bin:/bin")
    for var in ("AFTERTAKE_PROJECTS", "PYTHONPATH", "VIRTUAL_ENV", "UV_PROJECT", "IMAGEIO_FFMPEG_EXE", "PYTHONHOME"):
        monkeypatch.setenv(var, "/repo")
    env = bundler.smoke_env(tmp_path / "work")
    assert env["PATH"].split(":") == ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
    assert shutil.which("uv", path=env["PATH"]) is None or not str(shutil.which("uv", path=env["PATH"])).startswith(str(uv_dir))
    for var in ("AFTERTAKE_PROJECTS", "PYTHONPATH", "VIRTUAL_ENV", "UV_PROJECT", "IMAGEIO_FFMPEG_EXE", "PYTHONHOME"):
        assert var not in env, var
    assert Path(env["HOME"]).is_dir() and Path(env["HOME"]).name == "사용자 home"
    assert env["HOME"] != os.path.expanduser("~")


@pytest.mark.skipif(sys.platform == "darwin" and os.uname().machine == "arm64", reason="runs the real bundle here")
def test_the_smoke_test_needs_apple_silicon(tmp_path, python_dir):
    out = tmp_path / "out"
    assert _build(out, python_dir) == 0
    assert bundler.run_smoke(out) == ["--run-smoke runs the bundle's arm64 Python: only on a Mac with Apple silicon"]


# -- scripts/package-dmg.sh --notarize: only a commit that is done, with the owner's checks ------------------------------

RELEASE_WORDS = ("completion-status", "previous-release", "verify-done")


def _notarize(tmp_path: Path, says: dict, gh: bool = True) -> tuple:
    """package-dmg.sh --notarize up to its next check, with a made-up `gh` and a `python3` that answers for harness.py as told
    (word: (exit code, what it prints)). The feed URL is a bad one, so a run that gets past the release checks stops right there:
    nothing is ever built, signed or sent."""
    bins = tmp_path / "bin"
    bins.mkdir()
    asked = tmp_path / "asked.txt"
    cases = "".join(f'  {word}) echo "{said}"; exit {code} ;;\n' for word, (code, said) in says.items())
    (bins / "python3").write_text(f'#!/bin/sh\necho "$@" >> "{asked}"\ncase "$2" in\n{cases}esac\nexit 9\n', encoding="utf-8")
    (bins / "gh").write_text("#!/bin/sh\nexit 9\n", encoding="utf-8")
    (bins / "git").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    for tool in ("python3", "gh", "git"):
        (bins / tool).chmod(0o755)
    if not gh:
        (bins / "gh").unlink()
    done = subprocess.run(["/bin/bash", str(ROOT / "scripts" / "package-dmg.sh"), "--version", "9.8.7", "--notarize", "--keychain-profile", "none",
                           "--sparkle-public-key", "none", "--sparkle-feed-url", "not-a-url"],
                          env={"PATH": f"{bins}:/usr/bin:/bin", "HOME": str(tmp_path), "TMPDIR": str(tmp_path)}, stdin=subprocess.DEVNULL,
                          capture_output=True, timeout=60)
    assert done.returncode == 1
    lines = asked.read_text(encoding="utf-8").splitlines() if asked.is_file() else []
    return done.stderr.decode("utf-8").strip().splitlines()[-1], [line.split("harness.py ", 1)[1] for line in lines]


@pytest.mark.skipif(sys.platform != "darwin" or os.uname().machine != "arm64", reason="package-dmg.sh runs on an Apple silicon Mac")
def test_a_dmg_is_notarized_only_from_a_commit_that_is_done(tmp_path):
    last = "9" * 40                                      # the commit the last release is of, and not its name
    fine = {"completion-status": (0, "completion=PASS"), "previous-release": (0, last), "verify-done": (0, "READY")}
    cases = {
        "passed": (fine, "must be an https URL", RELEASE_WORDS),
        "no-completion": ({**fine, "completion-status": (3, "completion=NOT_THERE")}, "completion has not passed on main", RELEASE_WORDS[:1]),
        "completion-failed": ({**fine, "completion-status": (1, "completion=FAIL")}, "completion has not passed on main", RELEASE_WORDS[:1]),
        "nobody-listened": ({**fine, "verify-done": (3, "INCOMPLETE")}, "are not all there", RELEASE_WORDS),
        "no-last-release": ({**fine, "previous-release": (1, "")}, "cannot tell what the last release of the Mac app was", RELEASE_WORDS[:2]),
    }
    for name, (says, words, asked) in cases.items():
        folder = tmp_path / name
        folder.mkdir()
        said, commands = _notarize(folder, says)
        assert words in said, (name, said)
        assert tuple(c.split(" ", 1)[0] for c in commands) == asked, (name, commands)
        if name == "passed":
            assert commands[0] == "completion-status --commit HEAD --repository ictechgy/aftertake --branch main"
            # the Mac's own checks and the shared ones, since the last release that had a DMG: not what only Windows waits for
            assert commands[1:] == ["previous-release --tag v9.8.7 --platform mac --repository ictechgy/aftertake", f"verify-done --stage release --platform mac --base {last}"]
    folder = tmp_path / "no-gh"
    folder.mkdir()
    said, commands = _notarize(folder, fine, gh=False)
    assert "install gh" in said and not commands


@pytest.mark.skipif(sys.platform != "darwin" or os.uname().machine != "arm64", reason="package-dmg.sh runs on an Apple silicon Mac")
def test_package_dmg_notary_api_key_validation_and_redaction(tmp_path):
    last = "9" * 40
    fine = {"completion-status": (0, "completion=PASS"), "previous-release": (0, last), "verify-done": (0, "READY")}
    key_file = tmp_path / "AuthKey_TEST123456.p8"
    key_file.write_text("dummy-test-key-material\n", encoding="utf-8")
    empty_key = tmp_path / "empty.p8"
    empty_key.write_bytes(b"")
    missing_key = tmp_path / "missing.p8"
    good_id = "ABCD123456"
    good_issuer = "11111111-2222-3333-4444-555555555555"

    def run_pkg(extra: list[str], folder_name: str) -> tuple[str, list[str]]:
        folder = tmp_path / folder_name
        folder.mkdir()
        bins = folder / "bin"
        bins.mkdir()
        asked = folder / "asked.txt"
        cases = "".join(f'  {word}) echo "{said}"; exit {code} ;;\n' for word, (code, said) in fine.items())
        (bins / "python3").write_text(f'#!/bin/sh\necho "$@" >> "{asked}"\ncase "$2" in\n{cases}esac\nexit 9\n', encoding="utf-8")
        (bins / "gh").write_text("#!/bin/sh\nexit 9\n", encoding="utf-8")
        (bins / "git").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        for tool in ("python3", "gh", "git"):
            (bins / tool).chmod(0o755)
        done = subprocess.run(
            ["/bin/bash", str(ROOT / "scripts" / "package-dmg.sh"), "--version", "9.8.7", "--notarize",
             "--sparkle-public-key", "none", "--sparkle-feed-url", "not-a-url", *extra],
            env={"PATH": f"{bins}:/usr/bin:/bin", "HOME": str(folder), "TMPDIR": str(folder)},
            stdin=subprocess.DEVNULL, capture_output=True, timeout=60,
        )
        assert done.returncode == 1
        out = (done.stdout + done.stderr).decode("utf-8")
        lines = asked.read_text(encoding="utf-8").splitlines() if asked.is_file() else []
        return out, [line.split("harness.py ", 1)[1] for line in lines]

    out, cmds = run_pkg([], "no-auth")
    assert "--notarize needs --keychain-profile PROFILE or --notary-key PATH --notary-key-id ID" in out and not cmds

    for idx, combo in enumerate((
        ["--keychain-profile", "prof", "--notary-key", str(key_file)],
        ["--keychain-profile", "prof", "--notary-key-id", good_id],
        ["--keychain-profile", "prof", "--notary-issuer", good_issuer],
    )):
        out, cmds = run_pkg(combo, f"mix-{idx}")
        assert "--keychain-profile cannot be combined" in out and not cmds
        assert good_id not in out and good_issuer not in out

    for idx, bad_pair in enumerate((
        ["--notary-key", str(key_file)],
        ["--notary-key-id", good_id],
        ["--notary-issuer", good_issuer],
    )):
        out, cmds = run_pkg(bad_pair, f"incomplete-{idx}")
        assert "--notary-key and --notary-key-id must be given together" in out and not cmds
        assert good_id not in out and good_issuer not in out

    other_regular = tmp_path / "regular.txt"
    other_regular.write_text("not-a-dir\n", encoding="utf-8")
    for idx, bad_file in enumerate((
        missing_key,
        empty_key,
        tmp_path / "no_such_dir" / ".." / key_file.name,
        str(key_file) + "/",
        str(other_regular) + "/../" + key_file.name,
    )):
        out, cmds = run_pkg(["--notary-key", str(bad_file), "--notary-key-id", good_id], f"badfile-{idx}")
        assert "--notary-key must be a readable non-empty file" in out and not cmds
        assert good_id not in out and key_file.name not in out

    bad_id = "bad id!"
    out, cmds = run_pkg(["--notary-key", str(key_file), "--notary-key-id", bad_id], "bad-id")
    assert "--notary-key-id must be 4-32 ASCII letters or digits" in out and not cmds
    assert bad_id not in out

    bad_issuer = "not-a-uuid"
    out, cmds = run_pkg(["--notary-key", str(key_file), "--notary-key-id", good_id, "--notary-issuer", bad_issuer], "bad-issuer")
    assert "--notary-issuer must be a UUID" in out and not cmds
    assert good_id not in out and bad_issuer not in out

    out, cmds = run_pkg(["--notary-key", str(key_file), "--notary-key-id", good_id, "--notary-issuer", good_issuer], "valid-team")
    assert "must be an https URL" in out
    assert tuple(c.split(" ", 1)[0] for c in cmds) == RELEASE_WORDS
    assert good_id not in out and good_issuer not in out and str(key_file) not in out

    out, cmds = run_pkg(["--notary-key", str(key_file), "--notary-key-id", good_id], "valid-individual")
    assert "must be an https URL" in out
    assert tuple(c.split(" ", 1)[0] for c in cmds) == RELEASE_WORDS
    assert good_id not in out and str(key_file) not in out

    for idx, argv in enumerate((
        ["--notary-key=" + str(key_file)],
        ["--notary-key-id=" + good_id],
        ["--notary-issuer=" + good_issuer],
        ["-x" + good_id],
        [good_id],
        ["--notary-key", "--notary-key-id", good_id],
        ["--notary-key-id", "--notary-issuer", good_issuer],
    )):
        folder = tmp_path / f"parser-redact-{idx}"
        folder.mkdir()
        done = subprocess.run(
            ["/bin/bash", str(ROOT / "scripts" / "package-dmg.sh"), *argv],
            env={"PATH": "/usr/bin:/bin", "HOME": str(folder), "TMPDIR": str(folder)},
            stdin=subprocess.DEVNULL, capture_output=True, timeout=60,
        )
        assert done.returncode == 2, (idx, done.returncode)
        combined = (done.stdout + done.stderr).decode("utf-8")
        assert good_id not in combined and good_issuer not in combined and str(key_file) not in combined

    multi_id = f"{good_id}\nevil"
    out, cmds = run_pkg(["--notary-key", str(key_file), "--notary-key-id", multi_id], "multi-id")
    assert "--notary-key-id must be 4-32 ASCII letters or digits" in out and not cmds
    assert good_id not in out and "evil" not in out

    multi_issuer = f"{good_issuer}\nevil"
    out, cmds = run_pkg(["--notary-key", str(key_file), "--notary-key-id", good_id, "--notary-issuer", multi_issuer], "multi-issuer")
    assert "--notary-issuer must be a UUID" in out and not cmds
    assert good_id not in out and good_issuer not in out and "evil" not in out


@pytest.mark.skipif(sys.platform != "darwin" or os.uname().machine != "arm64", reason="package-dmg.sh runs on an Apple silicon Mac")
def test_package_dmg_notarize_end_to_end_path_resolution_and_stream_redaction(tmp_path):
    repo = tmp_path / "repo"
    (repo / "scripts").mkdir(parents=True)
    (repo / "app" / "Resources").mkdir(parents=True)
    (repo / "app" / "Sources" / "AfterTake" / "UI" / "Sheets").mkdir(parents=True)
    shutil.copy2(ROOT / "scripts" / "package-dmg.sh", repo / "scripts" / "package-dmg.sh")
    (repo / "scripts" / "package-dmg.sh").chmod(0o755)
    shutil.copy2(ROOT / "scripts" / "completion.py", repo / "scripts" / "completion.py")
    shutil.copy2(ROOT / "scripts" / "fewer.py", repo / "scripts" / "fewer.py")
    shutil.copy2(ROOT / "app" / "Resources" / "AfterTake.entitlements", repo / "app" / "Resources" / "AfterTake.entitlements")
    shutil.copy2(ROOT / "app" / "Resources" / "AfterTakeEngine.entitlements", repo / "app" / "Resources" / "AfterTakeEngine.entitlements")
    (repo / "app" / "Sources" / "AfterTake" / "UI" / "Sheets" / "ReleaseNotesSheet.swift").write_text(
        "enum ReleaseNotesCatalog {\n"
        "    static let baselineVersion = \"0.1.0\"\n"
        "    static let latestNotesVersion = \"0.2.0\"\n"
        "    static func catalogEntries() -> [ReleaseNoteEntry] {\n"
        "        let v020 = ReleaseNoteEntry(\n"
        "            version: \"0.2.0\",\n"
        "            summary: String(localized: \"Synthetic 0.2.0 summary\"),\n"
        "            items: [\n"
        "                ReleaseNoteItem(id: \"s1\", symbol: \"sparkles\", title: String(localized: \"Item 1\"), detail: String(localized: \"Detail 1\")),\n"
        "                ReleaseNoteItem(id: \"s2\", symbol: \"timer\", title: String(localized: \"Item 2\"), detail: String(localized: \"Detail 2\")),\n"
        "                ReleaseNoteItem(id: \"s3\", symbol: \"bolt\", title: String(localized: \"Item 3\"), detail: String(localized: \"Detail 3\")),\n"
        "            ]\n"
        "        )\n"
        "        let v010 = ReleaseNoteEntry(\n"
        "            version: \"0.1.0\",\n"
        "            summary: String(localized: \"Synthetic 0.1.0 summary\"),\n"
        "            items: [\n"
        "                ReleaseNoteItem(id: \"b1\", symbol: \"waveform\", title: String(localized: \"Base 1\"), detail: String(localized: \"Base detail 1\")),\n"
        "                ReleaseNoteItem(id: \"b2\", symbol: \"cpu\", title: String(localized: \"Base 2\"), detail: String(localized: \"Base detail 2\")),\n"
        "                ReleaseNoteItem(id: \"b3\", symbol: \"dial.medium\", title: String(localized: \"Base 3\"), detail: String(localized: \"Base detail 3\")),\n"
        "            ]\n"
        "        )\n"
        "        return [v020, v010]\n"
        "    }\n"
        "}\n",
        encoding="utf-8",
    )

    (repo / "scripts" / "harness.py").write_text(
        "import sys\n"
        "if 'previous-release' in sys.argv:\n"
        "    print('9' * 40)\n"
        "elif 'completion-status' in sys.argv:\n"
        "    print('completion=PASS')\n"
        "else:\n"
        "    print('READY')\n",
        encoding="utf-8",
    )
    (repo / "scripts" / "build-app.sh").write_text(
        "#!/bin/bash\nset -euo pipefail\nOUT=''\n"
        "while [ $# -gt 0 ]; do\n"
        "  if [ \"$1\" = --out ]; then OUT=\"$2\"; shift 2; else shift; fi\n"
        "done\n"
        "mkdir -p \"$OUT/Contents/MacOS\" \"$OUT/Contents/Resources\" "
        "\"$OUT/Contents/Frameworks/Sparkle.framework/Versions/B/Resources\" "
        "\"$OUT/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Downloader.xpc\" "
        "\"$OUT/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Installer.xpc\" "
        "\"$OUT/Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app\"\n"
        "printf '#!/bin/sh\\nexit 0\\n' > \"$OUT/Contents/MacOS/AfterTake\"\n"
        "chmod +x \"$OUT/Contents/MacOS/AfterTake\"\n"
        "printf 'stub\\n' > \"$OUT/Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle\"\n"
        "printf 'stub\\n' > \"$OUT/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate\"\n"
        "printf 'ok\\n' > \"$OUT/Contents/Resources/LICENSE\"\n"
        "printf 'ok\\n' > \"$OUT/Contents/Resources/THIRD_PARTY_NOTICES.md\"\n"
        "cat > \"$OUT/Contents/Frameworks/Sparkle.framework/Versions/B/Resources/Info.plist\" << 'PLIST'\n"
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?><!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\"><plist version=\"1.0\"><dict><key>CFBundleShortVersionString</key><string>2.11.0</string></dict></plist>\n"
        "PLIST\n"
        "python3 -c 'import os, plistlib, sys; p = {"
        "\"CFBundleIdentifier\": \"com.coden.AfterTake\", "
        "\"CFBundleVersion\": \"6\", "
        "\"AfterTakeBundledRelease\": True, "
        "\"SUFeedURL\": os.environ[\"AFTERTAKE_SPARKLE_FEED_URL\"], "
        "\"SUPublicEDKey\": os.environ[\"AFTERTAKE_SPARKLE_PUBLIC_KEY\"], "
        "\"SUEnableSystemProfile\": False, "
        "\"SUEnableAutomaticChecks\": True, "
        "\"SUScheduledCheckInterval\": 86400}; "
        "open(sys.argv[1], \"wb\").write(plistlib.dumps(p))' \"$OUT/Contents/Info.plist\"\n",
        encoding="utf-8",
    )
    (repo / "scripts" / "build-app.sh").chmod(0o755)

    (repo / "scripts" / "bundle-mac-engine.py").write_text(
        "import json, pathlib, sys\n"
        "args = sys.argv[1:]\n"
        "if args[0] == '--out':\n"
        "    out = pathlib.Path(args[1])\n"
        "    (out / 'python' / 'bin').mkdir(parents=True)\n"
        "    (out / 'licenses' / 'ffmpeg').mkdir(parents=True)\n"
        "    py = out / 'python' / 'bin' / 'python3.12'\n"
        "    py.write_text('#!/bin/sh\\nexit 0\\n', encoding='utf-8'); py.chmod(0o755)\n"
        "    (out / 'python' / 'bin' / 'python3').symlink_to('python3.12')\n"
        "    lib = out / 'libfake.dylib'\n"
        "    lib.write_bytes(b'stub')\n"
        "    (out / 'licenses' / 'ffmpeg' / 'BUILDINFO.json').write_text('{}', encoding='utf-8')\n"
        "    (out / 'licenses' / 'ffmpeg' / 'COPYING.LGPLv2.1').write_text('LGPL', encoding='utf-8')\n"
        "    (out / 'THIRD_PARTY_PYTHON.md').write_text('ok', encoding='utf-8')\n"
        "    (out / 'bundle-manifest.json').write_text(json.dumps({'ffmpeg_license': 'LGPL-2.1+', 'ffmpeg_version': '8.1.4', 'ffmpeg_custom': True, 'git_commit': 'abc', 'git_dirty': False}), encoding='utf-8')\n"
        "elif args[0] == '--list-macho':\n"
        "    out = pathlib.Path(args[1])\n"
        "    sys.stdout.buffer.write(str(out / 'libfake.dylib').encode() + b'\\0' + str(out / 'python' / 'bin' / 'python3.12').encode() + b'\\0')\n"
        "elif args[0] in ('--refresh-manifest', '--verify'):\n"
        "    pass\n",
        encoding="utf-8",
    )

    bins = tmp_path / "bins"
    bins.mkdir()
    xcrun_log = tmp_path / "xcrun.log"
    for name, body in {
        "gh": "#!/bin/sh\nexit 0\n",
        "git": "#!/bin/sh\nif [ \"$2\" = rev-parse ] || [ \"$3\" = rev-parse ]; then echo abcdef; fi\nexit 0\n",
        "security": "#!/bin/sh\necho '  1) AAAA \"Developer ID Application: Test (TEAM123456)\"'\n",
        "codesign": "#!/bin/sh\nif [ \"$1\" = -d ] && [ \"$2\" = --verbose=2 ]; then echo 'TeamIdentifier=TEAM123456'; echo 'flags=0x10000(runtime)'; exit 0; fi\nif [ \"$1\" = -d ]; then exit 0; fi\nexit 0\n",
        "otool": "#!/bin/sh\nif [ \"$1\" = -L ]; then echo '\t@rpath/Sparkle.framework/Versions/B/Sparkle (compatibility version 1.0.0)'; else printf '          path @executable_path/../Frameworks (offset 12)\\n'; fi\n",
        "spctl": "#!/bin/sh\nexit 0\n",
    }.items():
        tool = bins / name
        tool.write_text(body, encoding="utf-8")
        tool.chmod(0o755)

    (bins / "hdiutil").write_text(
        "#!/usr/bin/env python3\nimport pathlib, sys\n"
        "if len(sys.argv) > 1 and sys.argv[1] == 'create':\n"
        "    for i, a in enumerate(sys.argv):\n"
        "        if a == '-format' and i + 2 < len(sys.argv):\n"
        "            pathlib.Path(sys.argv[i + 2]).write_bytes(b'DMGDATA')\n"
        "sys.exit(0)\n",
        encoding="utf-8",
    )
    (bins / "hdiutil").chmod(0o755)

    (bins / "xcrun").write_text(
        "#!/usr/bin/env python3\nimport json, os, pathlib, sys\n"
        "args = sys.argv[1:]\n"
        f"with open({str(xcrun_log)!r}, 'a', encoding='utf-8') as f:\n"
        "    f.write(json.dumps(args) + '\\n')\n"
        "if args[:2] == ['notarytool', 'submit']:\n"
        "    mode = os.environ.get('STUB_NOTARY_MODE', 'accept')\n"
        "    key = args[args.index('--key') + 1]\n"
        "    kid = args[args.index('--key-id') + 1]\n"
        "    iss = args[args.index('--issuer') + 1] if '--issuer' in args else ''\n"
        "    leak = f'LEAK {os.environ.get(\"STUB_RAW_KEY\", \"\")} {key} {kid} {iss}'\n"
        "    if mode == 'submit_fail':\n"
        "        sys.stdout.write('stdout ' + leak + '\\n')\n"
        "        sys.stderr.write('stderr ' + leak + '\\n')\n"
        "        sys.exit(1)\n"
        "    if mode == 'invalid':\n"
        "        sys.stderr.write('WARN_SUBMIT_INVALID ' + leak + '\\n')\n"
        "        print(json.dumps({'status': 'Invalid', 'id': 'sub-bad-1'}))\n"
        "        sys.exit(0)\n"
        "    sys.stderr.write('WARN_SUBMIT_OK ' + leak + '\\n')\n"
        "    print(json.dumps({'status': 'Accepted', 'id': 'sub-ok-1'}))\n"
        "    sys.exit(0)\n"
        "if args[:2] == ['notarytool', 'log']:\n"
        "    key = args[args.index('--key') + 1]\n"
        "    kid = args[args.index('--key-id') + 1]\n"
        "    iss = args[args.index('--issuer') + 1] if '--issuer' in args else ''\n"
        "    leak = f'LOGLEAK {os.environ.get(\"STUB_RAW_KEY\", \"\")} {key} {kid} {iss}'\n"
        "    sys.stdout.write('log-stdout ' + leak + '\\n')\n"
        "    sys.stderr.write('log-stderr ' + leak + '\\n')\n"
        "    sys.exit(0)\n"
        "sys.exit(0)\n",
        encoding="utf-8",
    )
    (bins / "xcrun").chmod(0o755)

    cwd = tmp_path / "cwd"
    cdpath_dir = tmp_path / "cdpath_root"
    real_dir = tmp_path / "real_target"
    (real_dir / "sub").mkdir(parents=True)
    cwd.mkdir()
    (cdpath_dir / "link").mkdir(parents=True)
    real_key = real_dir / "AuthKey.p8"
    real_key.write_text("synthetic-real-key\n", encoding="utf-8")
    decoy_key = cwd / "AuthKey.p8"
    decoy_key.write_text("synthetic-decoy-key\n", encoding="utf-8")
    (cwd / "link").symlink_to(real_dir / "sub")
    raw_key = "link/../AuthKey.p8"
    dummy_ffmpeg = tmp_path / "ffmpeg"
    dummy_ffmpeg.write_bytes(b"ff")
    good_id = "KEYID987654"
    good_issuer = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
    abs_key = str(cwd / raw_key)
    resolved_key = str(real_key.resolve())
    out_dmg = tmp_path / "out.dmg"

    base_env = {
        "PATH": f"{bins}:/usr/bin:/bin",
        "HOME": str(tmp_path / "home"),
        "TMPDIR": str(tmp_path / "tmp"),
        "CDPATH": str(cdpath_dir),
        "STUB_RAW_KEY": raw_key,
    }
    Path(base_env["HOME"]).mkdir()
    Path(base_env["TMPDIR"]).mkdir()

    def run_e2e(mode: str) -> subprocess.CompletedProcess[bytes]:
        if xcrun_log.exists():
            xcrun_log.unlink()
        return subprocess.run(
            ["/bin/bash", str(repo / "scripts" / "package-dmg.sh"),
             "--version", "0.2.0", "--build", "6", "--ffmpeg", str(dummy_ffmpeg),
             "--sparkle-public-key", "PUBKEYTEST", "--out", str(out_dmg),
             "--notarize", "--notary-key", raw_key, "--notary-key-id", good_id, "--notary-issuer", good_issuer],
            cwd=cwd, env={**base_env, "STUB_NOTARY_MODE": mode},
            stdin=subprocess.DEVNULL, capture_output=True, timeout=60,
        )

    for secret_mode in ("submit_fail", "invalid"):
        res = run_e2e(secret_mode)
        assert res.returncode == 1, (secret_mode, res.stdout, res.stderr)
        err = res.stderr.decode("utf-8")
        combined = (res.stdout + res.stderr).decode("utf-8")
        assert "[REDACTED]" in err
        for needle in (raw_key, abs_key, resolved_key, str(decoy_key), good_id, good_issuer):
            assert needle not in combined, (secret_mode, needle, combined)
        calls = [json.loads(line) for line in xcrun_log.read_text(encoding="utf-8").splitlines()]
        submit_call = next(c for c in calls if c[:2] == ["notarytool", "submit"])
        assert submit_call[submit_call.index("--key") + 1] == resolved_key
        if secret_mode == "invalid":
            assert "WARN_SUBMIT_INVALID" in err and "[REDACTED]" in err
            log_call = next(c for c in calls if c[:2] == ["notarytool", "log"])
            assert log_call[2] == "sub-bad-1"
            assert log_call[log_call.index("--key") + 1] == resolved_key
            assert log_call[log_call.index("--key-id") + 1] == good_id
            assert log_call[log_call.index("--issuer") + 1] == good_issuer

    ok = run_e2e("accept")
    assert ok.returncode == 0, (ok.stdout, ok.stderr)
    ok_err = ok.stderr.decode("utf-8")
    ok_text = (ok.stdout + ok.stderr).decode("utf-8")
    assert "notarized:    yes" in ok_text
    assert "WARN_SUBMIT_OK" in ok_err and "[REDACTED]" in ok_err
    for needle in (raw_key, abs_key, resolved_key, str(decoy_key), good_id, good_issuer):
        assert needle not in ok_text, (needle, ok_text)
    calls = [json.loads(line) for line in xcrun_log.read_text(encoding="utf-8").splitlines()]
    submits = [c for c in calls if c[:2] == ["notarytool", "submit"]]
    assert len(submits) == 2
    assert all(c[c.index("--key") + 1] == resolved_key for c in submits)

    # A symlink targeting a filename ending in LF is refused instead of truncating to its sibling.
    lf_dir = tmp_path / "lf_dir"
    lf_dir.mkdir()
    lf_key = lf_dir / "AuthKey.p8\n"
    lf_key.write_text("synthetic-lf-key\n", encoding="utf-8")
    sibling_key = lf_dir / "AuthKey.p8"
    sibling_key.write_text("synthetic-sibling-key\n", encoding="utf-8")
    lf_link = tmp_path / "link_to_lf.p8"
    lf_link.symlink_to(lf_key)
    if xcrun_log.exists():
        xcrun_log.unlink()
    lf_res = subprocess.run(
        ["/bin/bash", str(repo / "scripts" / "package-dmg.sh"),
         "--version", "0.2.0", "--build", "6", "--ffmpeg", str(dummy_ffmpeg),
         "--sparkle-public-key", "PUBKEYTEST", "--out", str(out_dmg),
         "--notarize", "--notary-key", str(lf_link), "--notary-key-id", good_id, "--notary-issuer", good_issuer],
        cwd=cwd, env={**base_env, "STUB_NOTARY_MODE": "accept"},
        stdin=subprocess.DEVNULL, capture_output=True, timeout=60,
    )
    assert lf_res.returncode == 1
    lf_text = (lf_res.stdout + lf_res.stderr).decode("utf-8")
    assert "--notary-key path must not contain line breaks" in lf_text
    assert str(lf_link) not in lf_text and str(sibling_key) not in lf_text and good_id not in lf_text
    assert not xcrun_log.exists()


@pytest.mark.skipif(sys.platform != "darwin" or os.uname().machine != "arm64", reason="package-dmg.sh runs on an Apple silicon Mac")
def test_package_dmg_refuses_in_tree_notary_key_before_git_object_retention(tmp_path):
    git_bin = shutil.which("git")
    assert git_bin
    repo = tmp_path / "repo"
    (repo / "scripts").mkdir(parents=True)
    (repo / "contract" / "product").mkdir(parents=True)
    (repo / "engine").mkdir(parents=True)
    (repo / "app" / "Sources" / "AfterTake" / "UI" / "Sheets").mkdir(parents=True)
    for name in ("package-dmg.sh", "harness.py", "completion.py", "fewer.py", "render.py"):
        shutil.copy2(ROOT / "scripts" / name, repo / "scripts" / name)
    (repo / "scripts" / "package-dmg.sh").chmod(0o755)
    for name in ("completion-policy.json", "gates.json", "invariants.json", "features.json"):
        shutil.copy2(ROOT / "contract" / "product" / name, repo / "contract" / "product" / name)
    (repo / "contract" / "product" / "acks.json").write_text(json.dumps({"schema_version": 1, "acks": []}), encoding="utf-8")
    (repo / ".gitignore").write_text("build/\n__pycache__/\n*.pyc\n", encoding="utf-8")
    (repo / "engine" / ".keep").write_text("keep\n", encoding="utf-8")
    rn = repo / "app" / "Sources" / "AfterTake" / "UI" / "Sheets" / "ReleaseNotesSheet.swift"
    rn.write_text(
        "enum ReleaseNotesCatalog {\n"
        "    static let baselineVersion = \"0.1.0\"\n"
        "    static let latestNotesVersion = \"0.1.0\"\n"
        "    static func catalogEntries() -> [ReleaseNoteEntry] {\n"
        "        let v010 = ReleaseNoteEntry(\n"
        "            version: \"0.1.0\",\n"
        "            summary: String(localized: \"Base\"),\n"
        "            items: [\n"
        "                ReleaseNoteItem(id: \"b1\", symbol: \"waveform\", title: String(localized: \"T1\"), detail: String(localized: \"D1\")),\n"
        "                ReleaseNoteItem(id: \"b2\", symbol: \"cpu\", title: String(localized: \"T2\"), detail: String(localized: \"D2\")),\n"
        "                ReleaseNoteItem(id: \"b3\", symbol: \"dial.medium\", title: String(localized: \"T3\"), detail: String(localized: \"D3\")),\n"
        "            ]\n"
        "        )\n"
        "        return [v010]\n"
        "    }\n"
        "}\n",
        encoding="utf-8",
    )

    isolated_home = tmp_path / "git_home"
    empty_hooks = isolated_home / "empty-hooks"
    empty_hooks.mkdir(parents=True)
    gitconfig = isolated_home / "gitconfig"
    gitconfig.write_text("", encoding="utf-8")
    git_env = {
        "PATH": "/usr/bin:/bin",
        "HOME": str(isolated_home),
        "TMPDIR": str(tmp_path),
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": str(gitconfig),
        "GIT_TERMINAL_PROMPT": "0",
    }

    def git(*args: str, input_bytes: bytes | None = None) -> str:
        res = subprocess.run(
            [git_bin, "-C", str(repo), *args],
            input=input_bytes, env=git_env, check=True, capture_output=True,
        )
        return res.stdout.decode("utf-8").strip()

    git("init", "-b", "main")
    git("config", "user.name", "author")
    git("config", "user.email", "author@example.com")
    git("config", "commit.gpgsign", "false")
    git("config", "tag.gpgsign", "false")
    git("config", "core.hooksPath", str(empty_hooks))
    git("add", ".")
    git("commit", "-m", "base")
    base_sha = git("rev-parse", "HEAD")
    git("tag", "v0.1.0")

    rn.write_text(
        "enum ReleaseNotesCatalog {\n"
        "    static let baselineVersion = \"0.1.0\"\n"
        "    static let latestNotesVersion = \"0.2.0\"\n"
        "    static func catalogEntries() -> [ReleaseNoteEntry] {\n"
        "        let v020 = ReleaseNoteEntry(\n"
        "            version: \"0.2.0\",\n"
        "            summary: String(localized: \"Next\"),\n"
        "            items: [\n"
        "                ReleaseNoteItem(id: \"n1\", symbol: \"sparkles\", title: String(localized: \"N1\"), detail: String(localized: \"DN1\")),\n"
        "                ReleaseNoteItem(id: \"n2\", symbol: \"timer\", title: String(localized: \"N2\"), detail: String(localized: \"DN2\")),\n"
        "                ReleaseNoteItem(id: \"n3\", symbol: \"bolt\", title: String(localized: \"N3\"), detail: String(localized: \"DN3\")),\n"
        "            ]\n"
        "        )\n"
        "        let v010 = ReleaseNoteEntry(\n"
        "            version: \"0.1.0\",\n"
        "            summary: String(localized: \"Base\"),\n"
        "            items: [\n"
        "                ReleaseNoteItem(id: \"b1\", symbol: \"waveform\", title: String(localized: \"T1\"), detail: String(localized: \"D1\")),\n"
        "                ReleaseNoteItem(id: \"b2\", symbol: \"cpu\", title: String(localized: \"T2\"), detail: String(localized: \"D2\")),\n"
        "                ReleaseNoteItem(id: \"b3\", symbol: \"dial.medium\", title: String(localized: \"T3\"), detail: String(localized: \"D3\")),\n"
        "            ]\n"
        "        )\n"
        "        return [v020, v010]\n"
        "    }\n"
        "}\n",
        encoding="utf-8",
    )
    git("add", ".")
    git("commit", "-m", "v0.2.0 notes")
    reviewed_tree = git("rev-parse", "HEAD^{tree}")
    for gate in ("eyes.mac", "listening", "release-notes.mac"):
        ack_res = subprocess.run(
            [sys.executable, "-B", str(repo / "scripts" / "harness.py"), "ack", gate, "--note", "ok", "--base", "v0.1.0"],
            cwd=repo, env=git_env, capture_output=True, text=True,
        )
        assert ack_res.returncode == 0, (gate, ack_res.stdout, ack_res.stderr)
    git("add", "contract/product/acks.json")
    git("commit", "-m", "acks")
    git("commit", "--allow-empty", "-m", "review", "-m", f"Reviewed-Tree: {reviewed_tree} approve by=reviewer author=author")
    head_sha = git("rev-parse", "HEAD")

    bins = tmp_path / "bins"
    bins.mkdir()
    (bins / "gh").write_text(
        "#!/usr/bin/env python3\nimport json, sys\n"
        "path = sys.argv[2] if len(sys.argv) > 2 else ''\n"
        "if 'actions/workflows/ci.yml/runs' in path:\n"
        f"    print(json.dumps({{'workflow_runs': [{{'id': 1, 'head_sha': {head_sha!r}, 'event': 'push', 'head_branch': 'main'}}]}}))\n"
        "elif 'actions/runs/1/jobs' in path:\n"
        "    print(json.dumps({'jobs': [{'name': 'completion', 'conclusion': 'success'}]}))\n"
        "elif 'releases?' in path:\n"
        "    print(json.dumps([{'tag_name': 'v0.1.0', 'draft': False, 'published_at': '2026-12-20T00:00:00Z', 'assets': [{'name': 'AfterTake-0.1.0-arm64.dmg', 'state': 'uploaded', 'size': 123}]}]))\n"
        "elif 'commits/tags/v0.1.0' in path:\n"
        f"    print(json.dumps({{'sha': {base_sha!r}}}))\n"
        "else:\n"
        "    sys.exit(1)\n",
        encoding="utf-8",
    )
    (bins / "gh").chmod(0o755)
    (bins / "python3").symlink_to(sys.executable)

    def blob_oid(data: bytes) -> str:
        return git("hash-object", "--stdin", input_bytes=data)

    def blob_exists(sha: str) -> bool:
        return subprocess.run(
            [git_bin, "-C", str(repo), "cat-file", "-e", sha], env=git_env, capture_output=True,
        ).returncode == 0

    assert blob_exists(blob_oid(b"keep\n"))

    def invoke(key_arg: Path, key_id: str, extra_args: list[str] | None = None) -> subprocess.CompletedProcess[bytes]:
        args = ["/bin/bash", str(repo / "scripts" / "package-dmg.sh"), "--version", "0.2.0", "--notarize"]
        if extra_args is not None:
            args.extend(extra_args)
        else:
            args.extend(["--notary-key", str(key_arg), "--notary-key-id", key_id])
        args.extend(["--sparkle-public-key", "PUBKEYTEST", "--sparkle-feed-url", "not-a-url"])
        return subprocess.run(
            args,
            cwd=tmp_path,
            env={**git_env, "PATH": f"{bins}:/usr/bin:/bin"},
            stdin=subprocess.DEVNULL, capture_output=True, timeout=60,
        )

    # 1-4 (+ case-insensitive checkout aliases on APFS): refused before require_done, zero blob retention, zero leakage
    outside_ok_id = "OUTSIDEOK1"
    outside_ok = tmp_path / f"AuthKey_{outside_ok_id}.p8"
    outside_ok_bytes = b"synthetic-outside-ok-key\n"
    outside_ok.write_bytes(outside_ok_bytes)

    cases: list[tuple[str, Path, Path | None, bytes, str]] = [
        ("root", repo / "AuthKey_ROOTKEY111.p8", None, b"synthetic-root-key-1\n", "ROOTKEY111"),
        ("engine", repo / "engine" / "AuthKey_ENGKEY2222.p8", None, b"synthetic-engine-key-2\n", "ENGKEY2222"),
        ("outside-link", tmp_path / "ext_to_engine.p8", repo / "engine" / "AuthKey_LINKKEY333.p8", b"synthetic-link-key-3\n", "LINKKEY333"),
        ("intree-link", repo / "engine" / "inlink_INLINK4444.p8", outside_ok, outside_ok_bytes, "INLINK4444"),
    ]
    alt_repo = repo.parent / "REPO"
    if alt_repo.exists() and os.path.samefile(repo, alt_repo):
        cases.append(("alt-root", alt_repo / "AuthKey_ALTROOT66.p8", None, b"synthetic-alt-root-key-6\n", "ALTROOT66"))
        cases.append(("alt-engine", alt_repo / "ENGINE" / "AuthKey_ALTENG777.p8", None, b"synthetic-alt-eng-key-7\n", "ALTENG777"))

    for label, arg_path, real_target, payload, key_id in cases:
        if real_target is None:
            arg_path.write_bytes(payload)
        else:
            if not real_target.exists():
                real_target.write_bytes(payload)
            arg_path.symlink_to(real_target)
        res = invoke(arg_path, key_id)
        out = (res.stdout + res.stderr).decode("utf-8")
        assert res.returncode == 1, (label, out)
        assert "--notary-key must be outside the repository (or inside a git-ignored folder)" in out, (label, out)
        assert key_id not in out and arg_path.name not in out, (label, out)
        if real_target is not None:
            assert real_target.name not in out, (label, out)
        if label != "intree-link":
            assert not blob_exists(blob_oid(payload)), (label, "blob retained in .git/objects")
        arg_path.unlink()
        if real_target is not None and real_target != outside_ok:
            real_target.unlink()

    # Unrelated dirty tree with --keychain-profile is also rejected before verify-done retains blobs or prints names.
    dirty_id = "DIRTY8888"
    dirty_key = repo / "engine" / f"AuthKey_{dirty_id}.p8"
    dirty_bytes = b"synthetic-dirty-key-8\n"
    dirty_key.write_bytes(dirty_bytes)
    res_dirty = invoke(dirty_key, dirty_id, extra_args=["--keychain-profile", "prof"])
    out_dirty = (res_dirty.stdout + res_dirty.stderr).decode("utf-8")
    assert res_dirty.returncode == 1 and "--notarize refuses uncommitted or untracked files" in out_dirty, out_dirty
    assert not blob_exists(blob_oid(dirty_bytes))
    assert dirty_id not in out_dirty and dirty_key.name not in out_dirty
    dirty_key.unlink()

    # 5: ignored under build/ passes guard and real release checks (no blob retained)
    ignored_id = "IGNORED555"
    (repo / "build").mkdir(exist_ok=True)
    ignored_key = repo / "build" / f"AuthKey_{ignored_id}.p8"
    ignored_bytes = b"synthetic-ignored-key-5\n"
    ignored_key.write_bytes(ignored_bytes)
    res_ign = invoke(ignored_key, ignored_id)
    out_ign = (res_ign.stdout + res_ign.stderr).decode("utf-8")
    assert res_ign.returncode == 1 and "must be an https URL" in out_ign, out_ign
    assert "READY" in out_ign and not blob_exists(blob_oid(ignored_bytes))
    assert ignored_id not in out_ign and ignored_key.name not in out_ign
    ignored_key.unlink()

    # 6: outside checkout passes guard and real release checks (no blob retained)
    res_out = invoke(outside_ok, outside_ok_id)
    out_out = (res_out.stdout + res_out.stderr).decode("utf-8")
    assert res_out.returncode == 1 and "must be an https URL" in out_out, out_out
    assert "READY" in out_out and not blob_exists(blob_oid(outside_ok_bytes))
    assert outside_ok_id not in out_out and outside_ok.name not in out_out


@pytest.mark.skipif(sys.platform != "darwin" or os.uname().machine != "arm64", reason="package-dmg.sh runs on an Apple silicon Mac")
def test_packaging_and_appcast_refuse_missing_release_notes(tmp_path):
    dummy_ffmpeg = tmp_path / "ffmpeg"
    dummy_ffmpeg.write_bytes(b"")
    pkg = subprocess.run(
        ["/bin/bash", str(ROOT / "scripts" / "package-dmg.sh"), "--version", "9.8.7", "--ffmpeg", str(dummy_ffmpeg)],
        stdin=subprocess.DEVNULL, capture_output=True, timeout=60,
    )
    assert pkg.returncode == 1
    assert "ReleaseNotesSheet.swift has no release notes entry for v9.8.7" in pkg.stderr.decode("utf-8")

    sparkle_bin = tmp_path / "sparkle-bin"
    sparkle_bin.mkdir()
    for tool in ("generate_keys", "sign_update", "generate_appcast"):
        t = sparkle_bin / tool
        t.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        t.chmod(0o755)
    dummy_dmg = tmp_path / "AfterTake-0.2.0-arm64.dmg"
    dummy_dmg.write_bytes(b"")
    out_xml = tmp_path / "appcast.xml"

    missing = subprocess.run(
        ["/bin/bash", str(ROOT / "scripts" / "make-appcast.sh"), "--dmg", str(dummy_dmg),
         "--download-url-prefix", "https://example.com/", "--out", str(out_xml), "--sparkle-bin", str(sparkle_bin)],
        stdin=subprocess.DEVNULL, capture_output=True, timeout=60,
    )
    assert missing.returncode == 1
    assert "--dmg needs --release-notes" in missing.stderr.decode("utf-8")

    empty_md = tmp_path / "empty.md"
    empty_md.write_text("   \n\t\n", encoding="utf-8")
    empty = subprocess.run(
        ["/bin/bash", str(ROOT / "scripts" / "make-appcast.sh"), "--dmg", str(dummy_dmg),
         "--download-url-prefix", "https://example.com/", "--out", str(out_xml),
         "--release-notes", str(empty_md), "--sparkle-bin", str(sparkle_bin)],
        stdin=subprocess.DEVNULL, capture_output=True, timeout=60,
    )
    assert empty.returncode == 1
    assert "--release-notes is empty" in empty.stderr.decode("utf-8")

    bom_md = tmp_path / "bom.md"
    bom_md.write_bytes(b"\xef\xbb\xbf  \n\t\n")
    bom = subprocess.run(
        ["/bin/bash", str(ROOT / "scripts" / "make-appcast.sh"), "--dmg", str(dummy_dmg),
         "--download-url-prefix", "https://example.com/", "--out", str(out_xml),
         "--release-notes", str(bom_md), "--sparkle-bin", str(sparkle_bin)],
        stdin=subprocess.DEVNULL, capture_output=True, timeout=60,
    )
    assert bom.returncode == 1
    assert "--release-notes is empty" in bom.stderr.decode("utf-8")

    combo = subprocess.run(
        ["/bin/bash", str(ROOT / "scripts" / "make-appcast.sh"), "--dmg", str(dummy_dmg),
         "--download-url-prefix", "https://example.com/", "--out", str(out_xml),
         "--release-notes", str(bom_md), "--allow-no-release-notes", "--sparkle-bin", str(sparkle_bin)],
        stdin=subprocess.DEVNULL, capture_output=True, timeout=60,
    )
    assert combo.returncode == 1
    assert "cannot be used together" in combo.stderr.decode("utf-8")

    init_sparkle = tmp_path / "init-sparkle-bin"
    init_sparkle.mkdir()
    gk = init_sparkle / "generate_keys"
    gk.write_text("#!/bin/sh\nexit 99\n", encoding="utf-8")
    gk.chmod(0o755)
    init_bad = subprocess.run(
        ["/bin/bash", str(ROOT / "scripts" / "make-appcast.sh"), "--init-key",
         "--allow-no-release-notes", "--sparkle-bin", str(init_sparkle)],
        stdin=subprocess.DEVNULL, capture_output=True, timeout=60,
    )
    assert init_bad.returncode == 1
    assert "--allow-no-release-notes is only for --dmg" in init_bad.stderr.decode("utf-8")

    # Comment-only version mentions must never pass, while valid multi-line Swift syntax passes.
    sys.path.insert(0, str(ROOT / "scripts"))
    import completion as comp
    fake_root = tmp_path / "repo"
    notes_file = fake_root / comp.RELEASE_NOTES_MAC
    notes_file.parent.mkdir(parents=True)
    swift_base = '''enum ReleaseNotesCatalog {
    static let baselineVersion = "0.1.0"
    static let latestNotesVersion = "0.2.0"
    static func catalogEntries() -> [ReleaseNoteEntry] {
        let v020 = ReleaseNoteEntry(
            version:
                "0.2.0",
            summary: String(localized: "summary"),
            items: [
                ReleaseNoteItem(id: "a", symbol: "sparkles", title: String(localized: "A"), detail: String(localized: "desc A")),
                ReleaseNoteItem(id: "b", symbol: "timer", title: String(localized: "B"), detail: String(localized: "desc B")),
                ReleaseNoteItem(id: "c", symbol: "bolt", title: String(localized: "C"), detail: String(localized: "desc C")),
            ]
        )
        let v010 = ReleaseNoteEntry(
            version: "0.1.0",
            summary: String(localized: "base"),
            items: [
                ReleaseNoteItem(id: "v010-a", symbol: "waveform", title: String(localized: "Base"), detail: String(localized: "desc base")),
            ]
        )
        return [v020, v010]
    }
}
'''
    notes_file.write_text(swift_base + '// version: "9.8.7", latestNotesVersion = "9.8.7"\n', encoding="utf-8")
    assert comp.release_notes_version_problem(fake_root, "9.8.7", notarize=True) is not None
    assert comp.release_notes_version_problem(fake_root, "0.2.0", notarize=True) is None


@pytest.mark.skipif(
    sys.platform != "darwin"
    or os.uname().machine != "arm64"
    or not (ROOT / "app/.build/artifacts/sparkle/Sparkle/bin/generate_appcast").is_file()
    or shutil.which("ssh-keygen") is None,
    reason="requires Apple silicon macOS with resolved Sparkle tools and ssh-keygen",
)
def test_make_appcast_embeds_release_notes_and_replaces_stale_link_on_regeneration(tmp_path):
    import base64
    import xml.etree.ElementTree as ET

    def read_ssh_string(buf: bytes, off: int) -> tuple[bytes, int]:
        ln = struct.unpack_from(">I", buf, off)[0]
        return buf[off + 4:off + 4 + ln], off + 4 + ln

    # Disposable Ed25519 key pair via built-in ssh-keygen (never touches login keychain).
    ssh_key = tmp_path / "sparkle_ed25519"
    subprocess.run(["ssh-keygen", "-t", "ed25519", "-N", "", "-f", str(ssh_key), "-q"], check=True)
    pub_raw = base64.b64decode(ssh_key.with_suffix(".pub").read_text(encoding="ascii").split()[1])
    ktype, off = read_ssh_string(pub_raw, 0)
    assert ktype == b"ssh-ed25519"
    pub_bytes, _ = read_ssh_string(pub_raw, off)
    assert len(pub_bytes) == 32

    priv_b64 = "".join(
        line.strip()
        for line in ssh_key.read_text(encoding="ascii").splitlines()
        if line and not line.startswith("-----")
    )
    priv_raw = base64.b64decode(priv_b64)
    assert priv_raw.startswith(b"openssh-key-v1\x00")
    off = len(b"openssh-key-v1\x00")
    _, off = read_ssh_string(priv_raw, off)  # ciphername
    _, off = read_ssh_string(priv_raw, off)  # kdfname
    _, off = read_ssh_string(priv_raw, off)  # kdfoptions
    nkeys = struct.unpack_from(">I", priv_raw, off)[0]
    assert nkeys == 1
    off += 4
    _, off = read_ssh_string(priv_raw, off)  # public blob
    priv_blob, _ = read_ssh_string(priv_raw, off)
    poff = 8  # checkint1 + checkint2
    pktype, poff = read_ssh_string(priv_blob, poff)
    assert pktype == b"ssh-ed25519"
    priv_pub, poff = read_ssh_string(priv_blob, poff)
    priv64, _ = read_ssh_string(priv_blob, poff)
    assert priv_pub == pub_bytes and len(priv64) == 64 and priv64[32:] == pub_bytes
    seed_b64 = base64.b64encode(priv64[:32]).decode("ascii")
    pub_b64 = base64.b64encode(pub_bytes).decode("ascii")
    key_file = tmp_path / "ed25519.key"
    key_file.write_text(seed_b64 + "\n", encoding="utf-8")

    # Minimal ad-hoc signed .app inside Review.dmg (build 23).
    stage = tmp_path / "stage"
    app = stage / "Review.app"
    macos = app / "Contents" / "MacOS"
    macos.mkdir(parents=True)
    exe = macos / "Review"
    exe.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    exe.chmod(0o755)
    (app / "Contents" / "Info.plist").write_text(
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
        '<plist version="1.0"><dict>'
        '<key>CFBundleExecutable</key><string>Review</string>'
        '<key>CFBundleIdentifier</key><string>com.example.Review</string>'
        '<key>CFBundleName</key><string>Review</string>'
        '<key>CFBundlePackageType</key><string>APPL</string>'
        '<key>CFBundleShortVersionString</key><string>0.2.0</string>'
        '<key>CFBundleVersion</key><string>23</string>'
        '<key>LSMinimumSystemVersion</key><string>15.0</string>'
        f'<key>SUPublicEDKey</key><string>{pub_b64}</string>'
        '</dict></plist>\n',
        encoding="utf-8",
    )
    subprocess.run(["codesign", "--force", "--sign", "-", str(app)], check=True, capture_output=True)
    dmg = tmp_path / "Review.dmg"
    subprocess.run(
        ["hdiutil", "create", "-volname", "Review", "-srcfolder", str(stage), "-ov", "-format", "UDZO", str(dmg)],
        check=True, capture_output=True,
    )
    subprocess.run(["codesign", "--force", "--sign", "-", str(dmg)], check=True, capture_output=True)

    # Stub only `xcrun stapler` so real Sparkle tools run against the ad-hoc DMG.
    stub_bin = tmp_path / "stub-bin"
    stub_bin.mkdir()
    xcrun = stub_bin / "xcrun"
    xcrun.write_text('#!/bin/sh\nif [ "$1" = stapler ]; then exit 0; fi\nexec /usr/bin/xcrun "$@"\n', encoding="utf-8")
    xcrun.chmod(0o755)
    env = {**os.environ, "PATH": f"{stub_bin}:{os.environ.get('PATH', '/usr/bin:/bin')}"}

    out_xml = tmp_path / "appcast.xml"
    old_prefix = "https://example.invalid/releases/download/v0.1.0/"
    prefix = "https://example.invalid/releases/download/v0.2.0/"
    notes1 = tmp_path / "notes1.md"
    notes1.write_text("## First notes\n- Embedded item one\n", encoding="utf-8")
    notes2 = tmp_path / "notes2.md"
    notes2.write_text("## Updated notes\n- Embedded item two\n", encoding="utf-8")

    sparkle_ns = "http://www.andymatuschak.org/xml-namespaces/sparkle"
    pub_date = "Thu, 25 Dec 2026 00:00:00 +0000"
    # Seed two unrelated historical items (one with identical basename Review.dmg, one under the same prefix)
    # plus build 23 on beta channel with a phased rollout interval, pubDate, and stale releaseNotesLink.
    out_xml.write_text(
        '<?xml version="1.0" encoding="utf-8"?>'
        f'<rss version="2.0" xmlns:sparkle="{sparkle_ns}">'
        '<channel><title>Review</title>'
        '<item><title>0.1.0</title>'
        f'<sparkle:releaseNotesLink>{old_prefix}Review.md</sparkle:releaseNotesLink>'
        f'<enclosure url="{old_prefix}Review.dmg" sparkle:version="5" sparkle:shortVersionString="0.1.0" length="1" type="application/octet-stream"/>'
        '</item>'
        '<item><title>0.2.0-rc1</title>'
        f'<sparkle:releaseNotesLink>{prefix}Prior.md</sparkle:releaseNotesLink>'
        f'<enclosure url="{prefix}Prior.dmg" sparkle:version="22" sparkle:shortVersionString="0.2.0" length="1" type="application/octet-stream"/>'
        '</item>'
        '<item><title>0.2.0</title>'
        f'<pubDate>{pub_date}</pubDate>'
        '<sparkle:channel>beta</sparkle:channel>'
        '<sparkle:phasedRolloutInterval>86400</sparkle:phasedRolloutInterval>'
        f'<sparkle:releaseNotesLink>{prefix}Review.md</sparkle:releaseNotesLink>'
        f'<enclosure url="{prefix}Review.dmg" sparkle:version="23" sparkle:shortVersionString="0.2.0" length="1" type="application/octet-stream"/>'
        '</item></channel></rss>\n',
        encoding="utf-8",
    )

    for notes, expected in ((notes1, "Embedded item one"), (notes2, "Embedded item two")):
        res = subprocess.run(
            ["/bin/bash", str(ROOT / "scripts" / "make-appcast.sh"),
             "--dmg", str(dmg), "--download-url-prefix", prefix,
             "--release-notes", str(notes), "--ed-key-file", str(key_file),
             "--out", str(out_xml)],
            env=env, stdin=subprocess.DEVNULL, capture_output=True, timeout=60,
        )
        assert res.returncode == 0, res.stderr.decode("utf-8") + res.stdout.decode("utf-8")
        channel = ET.parse(out_xml).getroot().find("channel")
        assert channel is not None
        items = channel.findall("item")
        assert len(items) == 3
        by_url = {}
        for item in items:
            enc = item.find("enclosure")
            assert enc is not None
            url = enc.attrib["url"]
            assert url not in by_url
            by_url[url] = item
        assert set(by_url) == {f"{old_prefix}Review.dmg", f"{prefix}Prior.dmg", f"{prefix}Review.dmg"}

        # Unrelated items keep their external releaseNotesLink untouched.
        assert by_url[f"{old_prefix}Review.dmg"].findtext(f"{{{sparkle_ns}}}releaseNotesLink") == f"{old_prefix}Review.md"
        assert by_url[f"{prefix}Prior.dmg"].findtext(f"{{{sparkle_ns}}}releaseNotesLink") == f"{prefix}Prior.md"

        # Target build 23 embeds fresh notes with no releaseNotesLink and preserves targeting/history.
        target = by_url[f"{prefix}Review.dmg"]
        assert not any(child.tag.split("}", 1)[-1] == "releaseNotesLink" for child in target)
        desc = target.find("description")
        assert desc is not None and desc.text and expected in desc.text
        assert target.findtext(f"{{{sparkle_ns}}}channel") == "beta"
        assert target.findtext(f"{{{sparkle_ns}}}phasedRolloutInterval") == "86400"
        assert target.findtext("pubDate") == pub_date


@pytest.mark.skipif(
    sys.platform != "darwin" or os.uname().machine != "arm64",
    reason="requires Apple silicon macOS hdiutil and codesign",
)
def test_make_appcast_rejects_unversioned_url_match_reused_build_contradictory_versions_and_failed_detach(tmp_path):
    stage = tmp_path / "stage"
    app = stage / "Review.app"
    macos = app / "Contents" / "MacOS"
    macos.mkdir(parents=True)
    exe = macos / "Review"
    exe.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    exe.chmod(0o755)
    (app / "Contents" / "Info.plist").write_text(
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
        '<plist version="1.0"><dict>'
        '<key>CFBundleExecutable</key><string>Review</string>'
        '<key>CFBundleIdentifier</key><string>com.example.Review</string>'
        '<key>CFBundleName</key><string>Review</string>'
        '<key>CFBundlePackageType</key><string>APPL</string>'
        '<key>CFBundleShortVersionString</key><string>0.2.0</string>'
        '<key>CFBundleVersion</key><string>23</string>'
        '<key>LSMinimumSystemVersion</key><string>15.0</string>'
        '</dict></plist>\n',
        encoding="utf-8",
    )
    subprocess.run(["codesign", "--force", "--sign", "-", str(app)], check=True, capture_output=True)
    dmg = tmp_path / "Review_23.dmg"
    subprocess.run(
        ["hdiutil", "create", "-volname", "Review", "-srcfolder", str(stage), "-ov", "-format", "UDZO", str(dmg)],
        check=True, capture_output=True,
    )
    subprocess.run(["codesign", "--force", "--sign", "-", str(dmg)], check=True, capture_output=True)

    notes = tmp_path / "notes.md"
    notes.write_text("## Release notes\n- Body\n", encoding="utf-8")
    sparkle_bin = tmp_path / "sparkle-bin"
    sparkle_bin.mkdir()
    gen_log = tmp_path / "gen.log"
    for tool in ("generate_keys", "sign_update"):
        t = sparkle_bin / tool
        t.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        t.chmod(0o755)
    ga = sparkle_bin / "generate_appcast"
    ga.write_text(f'#!/bin/sh\necho called >> "{gen_log}"\nexit 99\n', encoding="utf-8")
    ga.chmod(0o755)

    stub_bin = tmp_path / "stub-bin"
    stub_bin.mkdir()
    xcrun = stub_bin / "xcrun"
    xcrun.write_text('#!/bin/sh\nif [ "$1" = stapler ]; then exit 0; fi\nexec /usr/bin/xcrun "$@"\n', encoding="utf-8")
    xcrun.chmod(0o755)
    base_env = {**os.environ, "PATH": f"{stub_bin}:{os.environ.get('PATH', '/usr/bin:/bin')}"}

    sparkle_ns = "http://www.andymatuschak.org/xml-namespaces/sparkle"
    prefix = "https://example.invalid/v0.2.0/"
    old_prefix = "https://example.invalid/v0.1.0/"

    cases = [
        (
            "unversioned-url",
            f'<item><sparkle:channel>beta</sparkle:channel><enclosure url="{prefix}Review_23.dmg" length="1" type="application/octet-stream"/></item>',
            "expected explicit 23",
        ),
        (
            "reused-build",
            f'<item><title>0.1.0</title><enclosure url="{old_prefix}Old.dmg" sparkle:version="23" sparkle:shortVersionString="0.1.0" length="1" type="application/octet-stream"/></item>',
            "already used by",
        ),
        (
            "contradictory-version",
            f'<item><sparkle:version>22</sparkle:version><enclosure url="{prefix}Review_23.dmg" sparkle:version="23" length="1" type="application/octet-stream"/></item>',
            "contradictory sparkle:version",
        ),
    ]
    for name, item_xml, expected in cases:
        out_xml = tmp_path / f"{name}.xml"
        seed = (
            '<?xml version="1.0" encoding="utf-8"?>'
            f'<rss version="2.0" xmlns:sparkle="{sparkle_ns}"><channel><title>Review</title>{item_xml}</channel></rss>\n'
        )
        out_xml.write_text(seed, encoding="utf-8")
        res = subprocess.run(
            ["/bin/bash", str(ROOT / "scripts" / "make-appcast.sh"),
             "--dmg", str(dmg), "--download-url-prefix", prefix,
             "--release-notes", str(notes), "--sparkle-bin", str(sparkle_bin),
             "--out", str(out_xml)],
            env=base_env, stdin=subprocess.DEVNULL, capture_output=True, timeout=60,
        )
        assert res.returncode != 0, name
        assert expected in res.stderr.decode("utf-8"), (name, res.stderr.decode("utf-8"))
        assert out_xml.read_text(encoding="utf-8") == seed, name
        assert not gen_log.exists(), name

    # Failed hdiutil detach must stop execution, retry during cleanup, and retain the mount work folder.
    detach_log = tmp_path / "detach.log"
    hdiutil_stub = stub_bin / "hdiutil"
    hdiutil_stub.write_text(
        '#!/bin/sh\n'
        'if [ "$1" = attach ]; then\n'
        '  mp=""\n'
        '  while [ "$#" -gt 0 ]; do\n'
        '    if [ "$1" = -mountpoint ]; then mp="$2"; shift 2; else shift; fi\n'
        '  done\n'
        '  mkdir -p "$mp/Review.app/Contents"\n'
        f'  cp "{app}/Contents/Info.plist" "$mp/Review.app/Contents/Info.plist"\n'
        '  exit 0\n'
        'fi\n'
        'if [ "$1" = detach ]; then\n'
        f'  echo "$2" >> "{detach_log}"\n'
        '  exit 10\n'
        'fi\n'
        'exit 1\n',
        encoding="utf-8",
    )
    hdiutil_stub.chmod(0o755)
    detach_tmp = tmp_path / "detach-tmp"
    detach_tmp.mkdir()
    detach_out = tmp_path / "detach.xml"
    try:
        res = subprocess.run(
            ["/bin/bash", str(ROOT / "scripts" / "make-appcast.sh"),
             "--dmg", str(dmg), "--download-url-prefix", prefix,
             "--release-notes", str(notes), "--sparkle-bin", str(sparkle_bin),
             "--out", str(detach_out)],
            env={**base_env, "TMPDIR": str(detach_tmp)},
            stdin=subprocess.DEVNULL, capture_output=True, timeout=60,
        )
        stderr = res.stderr.decode("utf-8")
        assert res.returncode == 1
        assert "could not detach" in stderr, stderr
        assert "retaining" in stderr, stderr
        assert not gen_log.exists()
        assert not detach_out.exists()
        detaches = detach_log.read_text(encoding="utf-8").splitlines()
        assert len(detaches) >= 2
        retained = [p for p in detach_tmp.iterdir() if p.name.startswith("aftertake-appcast.")]
        assert len(retained) == 1
    finally:
        shutil.rmtree(detach_tmp, ignore_errors=True)
