"""The engine on macOS and Windows: `_os.py` is the only place that knows the difference. The Windows side is
tested here on any system by handing the functions a platform, a fake `msvcrt` or a fake `kernel32`; what only a
real Windows shows (the lock itself, a held file, cp949 pipes) runs in CI (.github/workflows/engine.yml)."""
import ast
import ctypes
import errno
import io
import os
import re
import stat
import subprocess
import sys
import threading
import time
import unicodedata
from pathlib import Path, PureWindowsPath
from types import SimpleNamespace

import numpy as np
import pytest

from aftertake_engine import _os, _stretch_native, cli, mcp_server, models
from aftertake_engine import codec as C
from aftertake_engine import importer as I
from aftertake_engine import master as M
from aftertake_engine import project as P
from aftertake_engine import similarity as S
from aftertake_engine.project import Project, ProjectError, encode, ffmpeg, read_json, safe_project_path, write_json
from oshelp import symlink

SRC = Path(_os.__file__).resolve().parent
SR = 48000
NFC_NAME = "한글-노래"
NFD_NAME = unicodedata.normalize("NFD", NFC_NAME)


def _tone(sec=2.0, ch=2, sr=SR):
    t = np.arange(int(sec * sr)) / sr
    y = sum(np.sin(2 * np.pi * f * t) / (k + 1) for k, f in enumerate((220.0, 277.2, 329.6, 440.0))) * 0.2
    return np.stack([y, np.roll(y, 5)], axis=1)[:, :ch].astype(np.float32)


def _project(root: Path, audio=None, title="곡") -> Project:
    audio = _tone() if audio is None else audio
    encode(audio, root / "audio.wav", SR)
    write_json(root / "project.json", {"schema_version": 1, "title": title, "slug": root.name, "audio": "audio.wav",
                                       "sample_rate": SR, "channels": audio.shape[1], "duration": len(audio) / SR,
                                       "source": {"song_dir": "/x", "audio": "audio.wav", "imported_at": ""}})
    write_json(root / "marks.json", {"schema_version": 1, "marks": []})
    write_json(root / "lyrics.json", {"lines": []})
    return Project(root)


@pytest.fixture
def song(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    return _project(tmp_path / "p")


# -- folders ----------------------------------------------------------------------------------------
def test_cache_folder_per_system():
    home = Path("/Users/a")
    assert _os.user_cache_dir("darwin", {}, home) == home / "Library" / "Caches" / "AfterTake"
    win = _os.user_cache_dir("win32", {"LOCALAPPDATA": r"C:\Users\a\AppData\Local"}, r"C:\Users\a")
    assert PureWindowsPath(win) == PureWindowsPath(r"C:\Users\a\AppData\Local\AfterTake")
    bare = _os.user_cache_dir("win32", {}, r"C:\Users\a")          # the variable missing: the usual place
    assert PureWindowsPath(bare) == PureWindowsPath(r"C:\Users\a\AppData\Local\AfterTake")
    assert _os.user_cache_dir("linux", {"XDG_CACHE_HOME": "/x/cache"}, "/home/a") == Path("/x/cache/aftertake")
    assert _os.user_cache_dir("linux", {}, "/home/a") == Path("/home/a/.cache/aftertake")


def test_config_folder_per_system():
    home = Path("/Users/a")
    assert _os.user_config_dir("darwin", {}, home) == home / "Library" / "Application Support" / "AfterTake"
    win = _os.user_config_dir("win32", {"APPDATA": r"C:\Users\a\AppData\Roaming"}, r"C:\Users\a")
    assert PureWindowsPath(win) == PureWindowsPath(r"C:\Users\a\AppData\Roaming\AfterTake")
    bare = _os.user_config_dir("win32", {}, r"C:\Users\a")
    assert PureWindowsPath(bare) == PureWindowsPath(r"C:\Users\a\AppData\Roaming\AfterTake")
    assert _os.user_config_dir("linux", {"XDG_CONFIG_HOME": "/x/cfg"}, "/home/a") == Path("/x/cfg/aftertake")
    assert _os.user_config_dir("linux", {}, "/home/a") == Path("/home/a/.config/aftertake")


def test_default_projects_folder_per_system():
    win = _os.default_projects_dir("win32", {"USERPROFILE": r"C:\Users\a"}, r"C:\other")
    assert PureWindowsPath(win) == PureWindowsPath(r"C:\Users\a\AfterTake\Projects")
    assert PureWindowsPath(_os.default_projects_dir("win32", {}, r"C:\Users\b")) == \
        PureWindowsPath(r"C:\Users\b\AfterTake\Projects")
    assert _os.default_projects_dir("darwin", {}, "/Users/a") == Path("/Users/a/AfterTake/Projects")


def test_every_cache_path_comes_from_the_one_helper(monkeypatch, tmp_path):
    for name in ("AFTERTAKE_MODEL_CACHE", "AFTERTAKE_MCP_STATE", "AFTERTAKE_NATIVE_CACHE"):
        monkeypatch.delenv(name, raising=False)
    monkeypatch.setattr(_os, "user_cache_dir", lambda *a, **k: tmp_path / "cache")
    assert models.cache_root() == tmp_path / "cache" / "models"
    assert mcp_server._mcp_state_path() == tmp_path / "cache" / "mcp_seen.json"
    assert _stretch_native._cache_dir() == tmp_path / "cache" / "native"
    monkeypatch.setenv("AFTERTAKE_MODEL_CACHE", str(tmp_path / "m"))
    monkeypatch.setenv("AFTERTAKE_MCP_STATE", str(tmp_path / "s.json"))
    monkeypatch.setenv("AFTERTAKE_NATIVE_CACHE", str(tmp_path / "n"))
    assert (models.cache_root(), mcp_server._mcp_state_path(), _stretch_native._cache_dir()) == \
        (tmp_path / "m", tmp_path / "s.json", tmp_path / "n")


def test_projects_root_env_then_repo_then_installed_default(monkeypatch, tmp_path):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "mine"))
    assert P.projects_root() == tmp_path / "mine"
    monkeypatch.delenv("AFTERTAKE_PROJECTS")
    repo = Path(P.__file__).resolve().parents[3]
    assert P.projects_root() == repo / "projects"                  # run from the repo: as before
    # installed as a package (site-packages, no pyproject.toml beside it): this user's projects folder
    monkeypatch.setattr(P, "__file__", str(tmp_path / "lib" / "site-packages" / "aftertake_engine" / "project.py"))
    monkeypatch.setattr(_os, "default_projects_dir", lambda *a, **k: tmp_path / "AfterTake" / "Projects")
    assert P.projects_root() == tmp_path / "AfterTake" / "Projects"


# -- which ffmpeg -----------------------------------------------------------------------------------
def _fake_bundle(root: Path, windows: bool) -> tuple[Path, Path]:
    """The Windows app's layout (`engine/python/python.exe` beside `engine/ffmpeg.exe`), or a relocatable
    Python's elsewhere (`python/bin/python3` beside `python/ffmpeg`): (the Python, its ffmpeg)."""
    if windows:
        python, ff = root / "engine" / "python" / "python.exe", root / "engine" / "ffmpeg.exe"
    else:
        python, ff = root / "python" / "bin" / "python3", root / "python" / "ffmpeg"
    python.parent.mkdir(parents=True)
    python.write_bytes(b"")
    ff.write_bytes(b"")
    return python, ff


@pytest.mark.parametrize("windows", [True, False])
def test_the_bundles_ffmpeg_is_the_one_beside_its_python(tmp_path, windows):
    python, ff = _fake_bundle(tmp_path / "AfterTake 한글", windows)
    assert P.bundled_ffmpeg(str(python), windows=windows) == ff.resolve()
    # the other system's name is not taken: python.exe looks for ffmpeg.exe, python3 for ffmpeg
    assert P.bundled_ffmpeg(str(python), windows=not windows) is None
    ff.unlink()
    assert P.bundled_ffmpeg(str(python), windows=windows) is None
    assert P.bundled_ffmpeg("", windows=windows) is None             # an embedded Python without a path


@pytest.mark.parametrize("program", ["python3", "python3.12"])
def test_the_mac_bundles_ffmpeg_sits_beside_the_python_folder(tmp_path, program):
    """The Mac app's layout (scripts/bundle-mac-engine.py): `engine/python/bin/python3[.12]` and
    `engine/ffmpeg`, in a folder with spaces and Hangul, reached through the `python3` link as the app runs it."""
    engine = tmp_path / "AfterTake 한글.app" / "Contents" / "Resources" / "engine"
    real = engine / "python" / "bin" / "python3.12"
    real.parent.mkdir(parents=True)
    real.write_bytes(b"")
    link = real.with_name("python3")
    os.symlink("python3.12", link)
    ff = engine / "ffmpeg"
    ff.write_bytes(b"")
    exe = real if program == "python3.12" else link
    assert P.bundled_ffmpeg(str(exe), windows=False) == ff.resolve()
    assert P.bundled_ffmpeg(str(exe), windows=True) is None          # python3 never takes ffmpeg.exe
    # a relocatable Python's own ffmpeg beside its bin/ comes first
    own = engine / "python" / "ffmpeg"
    own.write_bytes(b"")
    assert P.bundled_ffmpeg(str(exe), windows=False) == own.resolve()
    own.unlink()
    ff.unlink()
    assert P.bundled_ffmpeg(str(exe), windows=False) is None
    # two levels up is only looked at from a bin/ folder: <x>/python.exe never reaches <x>/../../ffmpeg
    win = tmp_path / "w" / "engine" / "python" / "python.exe"
    win.parent.mkdir(parents=True)
    win.write_bytes(b"")
    (tmp_path / "w" / "ffmpeg.exe").write_bytes(b"")
    assert P.bundled_ffmpeg(str(win), windows=True) is None


def test_ffmpeg_is_looked_for_in_order(tmp_path, monkeypatch):
    """IMAGEIO_FFMPEG_EXE, AFTERTAKE_FFMPEG (each only when it names a file), the bundle's, imageio-ffmpeg's,
    PATH. A development `.venv` has no `<venv>/ffmpeg`, so there nothing changes."""
    import shutil

    import imageio_ffmpeg

    for var in ("IMAGEIO_FFMPEG_EXE", "AFTERTAKE_FFMPEG"):
        monkeypatch.delenv(var, raising=False)
    python, bundled = _fake_bundle(tmp_path / "app", _os.IS_WINDOWS)
    named = {k: tmp_path / f"{k}.exe" for k in ("imageio_env", "aftertake_env", "wheel", "path")}
    for f in named.values():
        f.write_bytes(b"")
    monkeypatch.setattr(sys, "executable", str(python))
    monkeypatch.setattr(imageio_ffmpeg, "get_ffmpeg_exe", lambda: str(named["wheel"]))
    monkeypatch.setattr(shutil, "which", lambda name: str(named["path"]) if name == "ffmpeg" else None)

    monkeypatch.setenv("IMAGEIO_FFMPEG_EXE", str(named["imageio_env"]))
    monkeypatch.setenv("AFTERTAKE_FFMPEG", str(named["aftertake_env"]))
    assert ffmpeg() == str(named["imageio_env"])                                     # 1
    monkeypatch.setenv("IMAGEIO_FFMPEG_EXE", str(tmp_path / "not-there.exe"))       # a name that is no file
    assert ffmpeg() == str(named["aftertake_env"])                                   # 2
    monkeypatch.delenv("IMAGEIO_FFMPEG_EXE")
    monkeypatch.setenv("AFTERTAKE_FFMPEG", "")
    assert ffmpeg() == str(bundled.resolve())                                        # 3
    bundled.unlink()                                       # a development .venv: no ffmpeg beside it
    assert ffmpeg() == str(named["wheel"])                                           # 4

    def no_wheel():
        raise RuntimeError("no ffmpeg binary in imageio_ffmpeg/binaries")

    monkeypatch.setattr(imageio_ffmpeg, "get_ffmpeg_exe", no_wheel)
    assert ffmpeg() == str(named["path"])                                            # 5
    monkeypatch.setattr(shutil, "which", lambda name: None)
    with pytest.raises(RuntimeError):
        ffmpeg()


def test_the_development_venv_keeps_its_ffmpeg():
    """Run from the repo's `.venv` (this test run), nothing sits beside the interpreter's folder: the
    ffmpeg is imageio-ffmpeg's or one named by the environment, as before the bundle."""
    assert P.bundled_ffmpeg() is None
    if not (os.environ.get("IMAGEIO_FFMPEG_EXE") or os.environ.get("AFTERTAKE_FFMPEG")):
        import imageio_ffmpeg

        assert ffmpeg() == imageio_ffmpeg.get_ffmpeg_exe()


# -- names and links --------------------------------------------------------------------------------
@pytest.mark.parametrize("name", ["CON", "con", "nul.wav", "NUL.tar.gz", "COM1", "lpt9.txt", "aux ", "a.", "a ",
                                  "a:b", "a?b", "a*b", 'a"b', "a<b", "a|b", "a\\b", "a/b", "a\x01b", "", ".", ".."])
def test_names_windows_would_misread_are_not_portable(name):
    assert _os.portable_name(name) is False


@pytest.mark.parametrize("name", ["audio.wav", "한글-노래", NFD_NAME, ".cache", "vocals-ab12.wav", "console", "com10",
                                  "nulls.wav", "a b.wav", "a.b.c"])
def test_ordinary_names_are_portable(name):
    assert _os.portable_name(name) is True


def test_a_junction_is_a_link_and_a_cloud_placeholder_is_not():
    plain = SimpleNamespace(st_mode=stat.S_IFREG | 0o644)
    assert _os._stat_is_link(plain) is False
    assert _os._stat_is_link(SimpleNamespace(st_mode=stat.S_IFLNK | 0o777)) is True
    junction = SimpleNamespace(st_mode=stat.S_IFDIR | 0o755, st_file_attributes=0x410, st_reparse_tag=0xA0000003)
    assert _os._stat_is_link(junction) is True
    onedrive = SimpleNamespace(st_mode=stat.S_IFREG | 0o644, st_file_attributes=0x400, st_reparse_tag=0x9000001A)
    assert _os._stat_is_link(onedrive) is False                    # the file itself, not yet downloaded
    assert _os.is_link(Path("no") / "such" / "thing") is False


@pytest.mark.parametrize("rel", [
    "C:foo", "C:/x/a.wav", "C:\\x\\a.wav", "//server/share/a.wav", "\\\\server\\share\\a.wav", "/etc/passwd",
    "stems/a.wav:stream", "CON", "stems/nul.wav", "stems/COM1", "stems/a.wav.", "stems /a.wav", "stems./a.wav",
    "../x", "stems/../../x", "a\\b", "", ".", "a\x00b"])
def test_project_paths_that_leave_or_misname_are_refused(tmp_path, rel):
    with pytest.raises(ProjectError):
        safe_project_path(tmp_path, rel)


def test_project_paths_split_on_slash_everywhere(tmp_path):
    (tmp_path / "stems").mkdir()
    got = safe_project_path(tmp_path, "stems/vocals-ab12.wav", allowed_subdirs=("stems",))
    assert got == tmp_path.resolve() / "stems" / "vocals-ab12.wav"
    assert safe_project_path(tmp_path, Path("stems") / "x.wav") == tmp_path.resolve() / "stems" / "x.wav"
    assert safe_project_path(tmp_path, "./stems/한글.wav").name == "한글.wav"
    with pytest.raises(ProjectError):
        safe_project_path(tmp_path, "work/x.npz", allowed_subdirs=("stems",))


def test_a_junction_inside_a_project_is_refused(tmp_path, monkeypatch):
    (tmp_path / "stems").mkdir()                                   # as a junction reads on Windows
    monkeypatch.setattr(_os, "is_link", lambda p: Path(p).name == "stems")
    with pytest.raises(ProjectError, match="심볼릭 링크"):
        safe_project_path(tmp_path, "stems/a.wav")


def test_a_symlink_inside_a_project_is_refused(tmp_path):
    (tmp_path / "outside").mkdir()
    root = tmp_path / "root"
    root.mkdir()
    symlink(root / "stems", tmp_path / "outside")
    with pytest.raises(ProjectError, match="심볼릭 링크"):
        safe_project_path(root, "stems/a.wav")


def test_a_project_file_resolved_with_the_windows_prefix_is_still_inside(tmp_path, monkeypatch):
    """Windows' realpath keeps the `\\\\?\\` of a final path when the file is being replaced at that moment
    (test_numbering's four fixes of one marker added at once): the file is still the project's."""
    assert _os._plain("\\\\?\\C:\\p\\candidates\\a.wav") == "C:\\p\\candidates\\a.wav"
    assert _os._plain("\\\\?\\UNC\\server\\share\\p") == "\\\\server\\share\\p"
    assert _os._plain("C:\\p") == "C:\\p" and _os._plain("/Users/a/p") == "/Users/a/p"
    (tmp_path / "candidates").mkdir()
    (tmp_path / "candidates" / "a.wav").write_bytes(b"x")
    real = Path.resolve
    want = real(tmp_path / "candidates" / "a.wav")
    monkeypatch.setattr(_os, "IS_WINDOWS", True)
    monkeypatch.setattr(Path, "resolve", lambda self, strict=False: type(self)("\\\\?\\" + str(real(self, strict))))
    assert safe_project_path(tmp_path, "candidates/a.wav") == want


# -- locks ------------------------------------------------------------------------------------------
class FakeMsvcrt:
    LK_NBLCK, LK_UNLCK, LK_LOCK = 2, 0, 1

    def __init__(self, busy=0, error=errno.EACCES):
        self.busy, self.error, self.calls = busy, error, []

    def locking(self, fd, mode, nbytes):
        assert os.lseek(fd, 0, os.SEEK_CUR) == 0 and nbytes == 1   # the first byte, wherever the file was read to
        self.calls.append(mode)
        if mode == self.LK_NBLCK and self.busy > 0:
            self.busy -= 1
            raise OSError(self.error, "locked")


def test_the_windows_lock_waits_and_always_unlocks(tmp_path, monkeypatch):
    fake = FakeMsvcrt(busy=3)
    monkeypatch.setattr(_os, "_msvcrt", fake)
    lock = tmp_path / ".engine.lock"
    lock.write_bytes(b"kept")
    with pytest.raises(RuntimeError):
        with _os.file_lock(lock):
            assert fake.calls == [fake.LK_NBLCK] * 4               # never LK_LOCK, which gives up after 10 s
            raise RuntimeError("the job failed")
    assert fake.calls[-1] == fake.LK_UNLCK
    assert lock.read_bytes() == b"kept"                            # opened without truncating


def test_the_windows_lock_passes_on_a_real_error(tmp_path, monkeypatch):
    monkeypatch.setattr(_os, "_msvcrt", FakeMsvcrt(busy=1, error=errno.EBADF))
    with pytest.raises(OSError) as e:
        with _os.file_lock(tmp_path / "x.lock"):
            pass
    assert e.value.errno == errno.EBADF


def test_the_lock_holds_between_threads(tmp_path):
    lock, order = tmp_path / ".engine.lock", []
    inside = threading.Event()

    def second():
        inside.wait(5)
        with P.file_lock(lock):
            order.append("second")

    t = threading.Thread(target=second)
    t.start()
    with P.file_lock(lock):
        inside.set()
        time.sleep(0.3)
        order.append("first")
    t.join(10)
    assert order == ["first", "second"]


def test_a_lock_file_that_is_a_link_is_refused_and_left_alone(tmp_path):
    victim = tmp_path / "victim.txt"
    victim.write_text("keep-me", encoding="utf-8")
    symlink(tmp_path / ".engine.lock", victim)
    with pytest.raises(_os.LinkRefused):
        with _os.file_lock(tmp_path / ".engine.lock"):
            pass
    with pytest.raises(ProjectError, match="심볼릭 링크"):
        with P.file_lock(tmp_path / ".engine.lock"):
            pass
    assert victim.read_text(encoding="utf-8") == "keep-me"


# -- publishing a file ------------------------------------------------------------------------------
def _held(winerror):
    e = PermissionError(errno.EACCES, "held")
    e.winerror = winerror
    return e


def _failing(real, errors):
    calls = []

    def call(*a, **k):
        calls.append(a)
        if len(calls) <= len(errors):
            raise errors[len(calls) - 1]
        return real(*a, **k)
    return call, calls


@pytest.mark.parametrize("winerror", [5, 32, 1224])
def test_replace_waits_out_a_file_windows_holds(tmp_path, monkeypatch, winerror):
    src, dst = tmp_path / "a.tmp", tmp_path / "a.json"
    src.write_text("new", encoding="utf-8")
    dst.write_text("old", encoding="utf-8")
    call, calls = _failing(os.replace, [_held(winerror)] * 2)
    monkeypatch.setattr(_os.os, "replace", call)
    _os.replace(src, dst, wait=0)
    assert len(calls) == 3 and dst.read_text(encoding="utf-8") == "new" and not src.exists()


def test_replace_raises_other_errors_at_once_and_gives_up_in_the_end(tmp_path, monkeypatch):
    call, calls = _failing(os.replace, [PermissionError(errno.EACCES, "read-only folder")])
    monkeypatch.setattr(_os.os, "replace", call)
    with pytest.raises(PermissionError):                           # macOS, or Windows for another reason
        _os.replace(tmp_path / "a", tmp_path / "b", wait=0)
    assert len(calls) == 1
    call, calls = _failing(os.replace, [_held(32)] * 99)
    monkeypatch.setattr(_os.os, "replace", call)
    with pytest.raises(PermissionError):
        _os.replace(tmp_path / "a", tmp_path / "b", tries=5, wait=0)
    assert len(calls) == 5


def test_write_json_goes_through_the_waiting_replace(tmp_path, monkeypatch):
    call, calls = _failing(os.replace, [_held(32)])
    monkeypatch.setattr(_os.os, "replace", call)
    monkeypatch.setattr(_os.time, "sleep", lambda s: None)
    write_json(tmp_path / "x.json", {"가": 1})
    assert len(calls) == 2 and read_json(tmp_path / "x.json") == {"가": 1}
    assert not list(tmp_path.glob(".x.json.*"))                    # no temp file left


def test_rename_waits_unless_the_name_was_taken(tmp_path, monkeypatch):
    src, dst = tmp_path / "tmp-folder", tmp_path / "song-2026"
    src.mkdir()
    call, calls = _failing(os.rename, [_held(5)])
    monkeypatch.setattr(_os.os, "rename", call)
    _os.rename(src, dst, wait=0)
    assert len(calls) == 2 and dst.is_dir()
    src.mkdir()                                                    # taken meanwhile: the caller picks the next name
    call, calls = _failing(os.rename, [_held(5)] * 9)
    monkeypatch.setattr(_os.os, "rename", call)
    with pytest.raises(PermissionError):
        _os.rename(src, dst, wait=0)
    assert len(calls) == 1


def test_remove_staging_tree_retries_a_sharing_violation(tmp_path, monkeypatch):
    stage = tmp_path / "staging"
    stage.mkdir()
    (stage / "partial").write_bytes(b"x")
    call, calls = _failing(_os.shutil.rmtree, [_held(32)])
    monkeypatch.setattr(_os.shutil, "rmtree", call)
    _os.remove_tree(stage, wait=0)
    assert len(calls) == 2 and not stage.exists()


def test_unlink_says_whether_the_file_went(tmp_path, monkeypatch):
    f = tmp_path / "x"
    f.write_bytes(b"1")
    assert _os.unlink(f) is True and not f.exists()
    assert _os.unlink(f) is True                                   # not there: nothing to do
    f.write_bytes(b"1")
    call, calls = _failing(os.unlink, [_held(32)] * 99)
    monkeypatch.setattr(_os.os, "unlink", call)
    assert _os.unlink(f, tries=3, wait=0) is False and len(calls) == 3 and f.exists()
    call, calls = _failing(os.unlink, [IsADirectoryError(errno.EISDIR, "dir")])
    monkeypatch.setattr(_os.os, "unlink", call)
    with pytest.raises(IsADirectoryError):
        _os.unlink(f, wait=0)


def test_publish_exclusive_posix_and_mocked_windows(tmp_path, monkeypatch):
    # POSIX: atomic link publish removes src and leaves complete dst.
    src = tmp_path / "seed.tmp"
    dst = tmp_path / "marks.json"
    src.write_bytes(b'{"ok": true}\n')
    assert _os.publish_exclusive(src, dst) is True
    assert not src.exists()
    assert dst.read_bytes() == b'{"ok": true}\n'

    # Existing destination is preserved and publish_exclusive returns False.
    src2 = tmp_path / "seed2.tmp"
    src2.write_bytes(b'{"new": true}\n')
    assert _os.publish_exclusive(src2, dst) is False
    assert dst.read_bytes() == b'{"ok": true}\n'
    assert src2.exists()

    # Symlink (including dangling symlink) is refused without touching target.
    target = tmp_path / "outside.json"
    target.write_bytes(b"keep")
    link = tmp_path / "link.json"
    symlink(link, target)
    with pytest.raises(_os.LinkRefused):
        _os.publish_exclusive(src2, link)
    assert target.read_bytes() == b"keep"

    dangling = tmp_path / "dangling.json"
    symlink(dangling, tmp_path / "missing-target.json")
    with pytest.raises(_os.LinkRefused):
        _os.publish_exclusive(src2, dangling)
    assert not (tmp_path / "missing-target.json").exists()

    # Mocked Windows: retry transient sharing violations when dst absent, stop if dst appears.
    monkeypatch.setattr(_os, "IS_WINDOWS", True)
    monkeypatch.setattr(_os.time, "sleep", lambda _: None)
    win_dst = tmp_path / "win-marks.json"
    real_rename = os.rename
    attempts = 0

    def flaky_rename(s, d):
        nonlocal attempts
        attempts += 1
        if attempts < 2:
            raise _held(32)
        real_rename(s, d)

    monkeypatch.setattr(_os.os, "rename", flaky_rename)
    assert _os.publish_exclusive(src2, win_dst, tries=3, wait=0) is True
    assert attempts == 2 and win_dst.read_bytes() == b'{"new": true}\n'

    src3 = tmp_path / "seed3.tmp"
    src3.write_bytes(b'{"race": true}\n')
    race_calls = 0

    def appear_during_rename(s, d):
        nonlocal race_calls
        race_calls += 1
        Path(d).write_bytes(b'{"winner": true}\n')
        raise _held(32)

    win_race = tmp_path / "win-race.json"
    monkeypatch.setattr(_os.os, "rename", appear_during_rename)
    assert _os.publish_exclusive(src3, win_race, tries=3, wait=0) is False
    assert race_calls == 1 and win_race.read_bytes() == b'{"winner": true}\n'

    src4 = tmp_path / "seed4.tmp"
    src4.write_bytes(b'{"exists": true}\n')
    monkeypatch.setattr(_os.os, "rename", lambda s, d: (_ for _ in ()).throw(FileExistsError(errno.EEXIST, "exists")))
    assert _os.publish_exclusive(src4, win_dst, tries=3, wait=0) is False
    with pytest.raises(_os.LinkRefused):
        _os.publish_exclusive(src4, link, tries=3, wait=0)


def test_publish_exclusive_posix_fallbacks_when_link_unsupported(tmp_path, monkeypatch):
    if _os.IS_WINDOWS:
        pytest.skip("POSIX fallback test")
    monkeypatch.setattr(_os.os, "link", lambda s, d: (_ for _ in ()).throw(OSError(errno.ENOTSUP, "not supported")))

    target = tmp_path / "outside.json"
    target.write_bytes(b"keep")
    link = tmp_path / "link.json"
    symlink(link, target)
    dangling = tmp_path / "dangling.json"
    symlink(dangling, tmp_path / "missing-target.json")

    if _os.IS_MAC:
        s1 = tmp_path / "mac1.tmp"
        d1 = tmp_path / "mac1.json"
        s1.write_bytes(b'{"via": "renameatx_np"}\n')
        assert _os.publish_exclusive(s1, d1) is True
        assert not s1.exists()
        assert d1.read_bytes() == b'{"via": "renameatx_np"}\n'

        s2 = tmp_path / "mac2.tmp"
        s2.write_bytes(b'{"overwrite": true}\n')
        assert _os.publish_exclusive(s2, d1) is False
        assert d1.read_bytes() == b'{"via": "renameatx_np"}\n'

        with pytest.raises(_os.LinkRefused):
            _os.publish_exclusive(s2, link)
        assert target.read_bytes() == b"keep"

    # Simulate filesystem where both os.link and renameatx_np(RENAME_EXCL) are unsupported (e.g. exFAT):
    # publish_exclusive refuses cleanly without creating a 0-byte file, while links still raise LinkRefused.
    monkeypatch.setattr(_os, "_rename_excl_mac", lambda s, d: None)
    f1 = tmp_path / "fb1.tmp"
    fd1 = tmp_path / "fb1.json"
    f1.write_bytes(b'{"via": "none"}\n')
    with pytest.raises(_os.AtomicExclusiveUnsupported):
        _os.publish_exclusive(f1, fd1)
    assert not fd1.exists()
    assert f1.exists()

    existing = tmp_path / "existing.json"
    existing.write_bytes(b'{"keep": true}\n')
    with pytest.raises(_os.AtomicExclusiveUnsupported):
        _os.publish_exclusive(f1, existing)
    assert existing.read_bytes() == b'{"keep": true}\n'

    with pytest.raises(_os.LinkRefused):
        _os.publish_exclusive(f1, link)
    with pytest.raises(_os.LinkRefused):
        _os.publish_exclusive(f1, dangling)
    assert target.read_bytes() == b"keep"
    assert not (tmp_path / "missing-target.json").exists()


def test_read_json_retries_transient_windows_sharing_violation(tmp_path, monkeypatch):
    from aftertake_engine.project import read_json

    f = tmp_path / "marks.json"
    f.write_text('{"schema_version": 1, "ok": true}\n', encoding="utf-8")
    real_read_text = Path.read_text
    attempts = 0

    def flaky_read_text(self, *args, **kwargs):
        nonlocal attempts
        if self == f and attempts < 2:
            attempts += 1
            err = PermissionError(errno.EACCES, "sharing violation", str(self))
            err.winerror = 32
            raise err
        return real_read_text(self, *args, **kwargs)

    monkeypatch.setattr(Path, "read_text", flaky_read_text)
    monkeypatch.setattr(_os.time, "sleep", lambda _: None)
    assert read_json(f) == {"schema_version": 1, "ok": True}
    assert attempts == 2


def test_publish_mode_is_skipped_on_windows(tmp_path, monkeypatch):
    f = tmp_path / "x"
    f.write_bytes(b"1")
    monkeypatch.setattr(_os, "IS_WINDOWS", True)
    monkeypatch.setattr(_os.os, "chmod", lambda *a: pytest.fail("chmod on Windows"))
    _os.publish_mode(f)


# -- processes --------------------------------------------------------------------------------------
class FakeKernel32:
    def __init__(self, handle, exit_code=259, error=0):
        self.handle, self.exit_code, self.error, self.closed, self.access = handle, exit_code, error, [], None

    def OpenProcess(self, access, inherit, pid):
        self.access = access
        return self.handle

    def GetExitCodeProcess(self, handle, code):
        code.contents.value = self.exit_code
        return 1

    def CloseHandle(self, handle):
        self.closed.append(handle)
        return 1


def test_a_windows_process_is_opened_and_asked_not_signalled():
    running = FakeKernel32(handle=77)
    assert _os._pid_alive_windows(1234, running, lambda: 0) is True
    assert running.access == 0x1000 and running.closed == [77]     # PROCESS_QUERY_LIMITED_INFORMATION
    ended = FakeKernel32(handle=78, exit_code=0)
    assert _os._pid_alive_windows(1234, ended, lambda: 0) is False and ended.closed == [78]
    assert _os._pid_alive_windows(1234, FakeKernel32(handle=0), lambda: 87) is False     # no such process
    assert _os._pid_alive_windows(4, FakeKernel32(handle=0), lambda: 5) is True          # there, not ours to open


def test_pid_alive_on_windows_never_calls_os_kill(monkeypatch, tmp_path):
    # there, signal 0 is CTRL_C_EVENT: os.kill(pid, 0) would send Ctrl+C to the app's process group
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    p = _project(tmp_path / "p")
    write_json(p.root / "session.json", {"pid": 4321, "playhead": 1.0})
    monkeypatch.setattr(_os, "IS_WINDOWS", True)
    monkeypatch.setattr(_os, "_kernel32", lambda: FakeKernel32(handle=9))
    monkeypatch.setattr(_os.os, "kill", lambda *a: pytest.fail("os.kill on Windows"))
    assert _os.pid_alive(4321) is True
    assert p.session["app_running"] is True
    monkeypatch.setattr(_os, "_kernel32", lambda: FakeKernel32(handle=9, exit_code=1))
    assert p.session["app_running"] is False


@pytest.mark.parametrize("pid", [0, -1, True, "12", None, 1.0, 2 ** 70])
def test_what_is_not_a_process_id_is_not_alive(pid):
    assert _os.pid_alive(pid) is False


def test_pid_alive_here():
    assert _os.pid_alive(os.getpid()) is True
    child = subprocess.Popen([sys.executable, "-c", "pass"])
    child.wait()
    assert _os.pid_alive(child.pid) is False


def test_windows_job_object_attaches_terminates_and_closes(monkeypatch):
    assert ctypes.sizeof(_os._JOBOBJECT_EXTENDED_LIMIT_INFORMATION) in (112, 144)

    class FakeJobKernel32:
        def __init__(self, *, job_handle=88, set_ok=1, assign_ok=1, term_ok=1):
            self.job_handle = job_handle
            self.set_ok = set_ok
            self.assign_ok = assign_ok
            self.term_ok = term_ok
            self.info_calls = []
            self.assigned = []
            self.terminated = []
            self.closed = []

        def CreateJobObjectW(self, sec, name):
            assert sec is None and name is None
            return self.job_handle

        def SetInformationJobObject(self, job, info_class, info_ptr, size):
            flags = info_ptr._obj.BasicLimitInformation.LimitFlags
            self.info_calls.append((job, info_class, flags, size))
            return self.set_ok

        def AssignProcessToJobObject(self, job, proc_handle):
            self.assigned.append((job, proc_handle))
            return self.assign_ok

        def TerminateJobObject(self, job, exit_code):
            self.terminated.append((job, exit_code))
            return self.term_ok

        def CloseHandle(self, handle):
            self.closed.append(handle)
            return 1

    proc = SimpleNamespace(_handle=901)
    k_ok = FakeJobKernel32()
    assert _os._attach_job_object_windows(proc, k_ok) == 88
    assert proc._aftertake_job == 88
    assert k_ok.info_calls == [(88, 9, 0x2000, ctypes.sizeof(_os._JOBOBJECT_EXTENDED_LIMIT_INFORMATION))]
    assert k_ok.assigned == [(88, 901)]

    assert _os._terminate_job_object_windows(proc, k_ok) is True
    assert proc._aftertake_job is None
    assert k_ok.terminated == [(88, 1)]
    assert k_ok.closed == [88]
    # Idempotent once cleared
    assert _os._terminate_job_object_windows(proc, k_ok) is False
    _os._close_job_object_windows(proc, k_ok)

    # Normal exit cleanup closes handle without TerminateJobObject
    proc2 = SimpleNamespace(_handle=902)
    k_close = FakeJobKernel32(job_handle=99)
    assert _os._attach_job_object_windows(proc2, k_close) == 99
    _os._close_job_object_windows(proc2, k_close)
    assert proc2._aftertake_job is None and k_close.terminated == [] and k_close.closed == [99]

    # AssignProcessToJobObject failure cleans up the job handle and returns None
    proc3 = SimpleNamespace(_handle=903)
    k_fail = FakeJobKernel32(job_handle=77, assign_ok=0)
    assert _os._attach_job_object_windows(proc3, k_fail) is None
    assert getattr(proc3, "_aftertake_job", None) is None
    assert k_fail.closed == [77]

    # close_tree is a no-op outside Windows
    monkeypatch.setattr(_os, "IS_WINDOWS", False)
    _os.close_tree(SimpleNamespace(_aftertake_job=123))


def test_helper_programs_start_without_a_window_and_are_read_as_utf8(monkeypatch):
    seen = {}
    monkeypatch.setattr(_os.subprocess, "run", lambda cmd, **kw: seen.update(kw) or "done")
    monkeypatch.setattr(_os, "IS_WINDOWS", True)
    assert _os.run(["ffmpeg"], capture_output=True, text=True) == "done"
    assert seen == {"capture_output": True, "creationflags": 0x08000000, "encoding": "utf-8", "errors": "replace"}
    seen.clear()
    _os.run(["ffmpeg"], check=True)                                # bytes: no decoding at all
    assert seen == {"check": True, "creationflags": 0x08000000}
    seen.clear()
    monkeypatch.setattr(_os, "IS_WINDOWS", False)
    _os.run(["ffmpeg"], text=True)
    assert seen == {"encoding": "utf-8", "errors": "replace"}


def test_output_is_utf8_whatever_the_code_page(monkeypatch):
    # what ffmpeg does with a Korean path, and a byte that is no UTF-8 at all
    code = "import sys; sys.stdout.buffer.write('한글 노래.wav'.encode('utf-8') + b' \\xff')"
    monkeypatch.setenv("PYTHONIOENCODING", "cp949")
    r = _os.run([sys.executable, "-c", code], capture_output=True, text=True)
    assert r.stdout == "한글 노래.wav \ufffd"


def test_probe_reads_a_file_with_a_korean_path(tmp_path):
    wav = tmp_path / "한글 폴더" / "노래 한 곡.wav"
    encode(_tone(0.2, ch=1), wav, 44100)
    assert P.probe(wav) == (44100, 1)
    assert C.probe(wav) == {"rate": 44100, "channels": 1}


def test_the_cli_writes_utf8_to_a_cp949_pipe(monkeypatch):
    raw = io.BytesIO()
    monkeypatch.setattr(sys, "stdout", io.TextIOWrapper(raw, encoding="cp949"))
    monkeypatch.setattr(sys, "stderr", io.TextIOWrapper(io.BytesIO(), encoding="cp949"))
    _os.utf8_stdio()
    print("✗ 한글 日本語 中文")                                      # ✗ and 日本語 are not in cp949
    sys.stdout.flush()
    assert raw.getvalue().decode("utf-8").strip() == "✗ 한글 日本語 中文"
    monkeypatch.setattr(sys, "stdout", io.StringIO())              # a host that is no TextIOWrapper: left alone
    _os.utf8_stdio()


def test_the_cli_reads_stdin_json_as_bytes(monkeypatch):
    data = '{"rate": 48000, "title": "한글"}'.encode("utf-8")
    monkeypatch.setattr(sys, "stdin", io.TextIOWrapper(io.BytesIO(data), encoding="cp949"))
    assert cli._stdin_json() == {"rate": 48000, "title": "한글"}
    monkeypatch.setattr(sys, "stdin", io.StringIO('{"a": 1}'))
    assert cli._stdin_json() == {"a": 1}


# -- same bytes on both systems ---------------------------------------------------------------------
def test_engine_text_files_have_lf_line_ends(song, tmp_path):
    write_json(tmp_path / "x.json", {"a": [1, 2], "가": "나"})
    assert b"\r" not in (tmp_path / "x.json").read_bytes() and (tmp_path / "x.json").read_bytes().endswith(b"}\n")
    I._write_text_atomic(tmp_path / "suno-alignment.json", '{\n  "a": 1\n}\n')
    assert (tmp_path / "suno-alignment.json").read_bytes() == b'{\n  "a": 1\n}\n'
    write_json(song.root / "lyrics.json", {"lines": [
        {"s": 0.2, "e": 1.0, "text": "첫 줄", "section": "절", "words": [{"s": 0.2, "e": 1.0, "text": "첫 줄"}]}]})
    write_json(song.root / "marks.json", {"schema_version": 1, "marks": [
        {"id": "m1", "start": 0.5, "end": 0.7, "kind": "noise", "note": "틱"}]})
    folder = Path(M.export(song, tmp_path, export_daw="reaper")["folder"])
    texts = [f for f in folder.iterdir() if f.suffix in (".json", ".md", ".txt", ".lrc", ".ttml", ".rpp")]
    assert {f.suffix for f in texts} == {".json", ".md", ".txt", ".lrc", ".ttml", ".rpp"}
    for f in texts:
        assert b"\r" not in f.read_bytes(), f.name


def _calls(tree, *names):
    for node in ast.walk(tree):
        if isinstance(node, ast.Call):
            f = node.func
            name = f.attr if isinstance(f, ast.Attribute) else getattr(f, "id", None)
            if name in names:
                yield node


def test_every_text_writer_and_temp_folder_is_written_for_windows_too():
    """Text mode on Windows turns "\\n" into "\\r\\n" unless told not to, and a temp folder there fails to
    clean up while a scanner still holds a file in it."""
    for path in sorted(SRC.rglob("*.py")):
        tree = ast.parse(path.read_text(encoding="utf-8"))
        for call in _calls(tree, "write_text", "fdopen", "open"):
            name = call.func.attr if isinstance(call.func, ast.Attribute) else call.func.id
            mode = next((a.value for a in call.args[1:2] if isinstance(a, ast.Constant)), None)
            mode = next((k.value.value for k in call.keywords if k.arg == "mode" and isinstance(k.value, ast.Constant)),
                        mode)
            writes_text = name == "write_text" or (isinstance(mode, str) and set(mode) & set("wax") and "b" not in mode)
            if writes_text:
                assert any(k.arg == "newline" for k in call.keywords), f"{path.name}:{call.lineno} needs newline="
        for call in _calls(tree, "TemporaryDirectory"):
            assert any(k.arg == "ignore_cleanup_errors" for k in call.keywords), f"{path.name}:{call.lineno}"


def _locale_text_io(source: str) -> list[int]:
    """Lines that read or write text in the machine's code page: `read_text`, `write_text`, the builtin `open`
    and `os.fdopen` in text mode, with no encoding given (by keyword or in its place)."""
    found = []
    for call in _calls(ast.parse(source), "read_text", "write_text", "open", "fdopen"):
        name = call.func.attr if isinstance(call.func, ast.Attribute) else call.func.id
        if name == "open" and isinstance(call.func, ast.Attribute):
            continue                                    # Path.open, wave.open, os.open: not the builtin
        at = {"read_text": 0, "write_text": 1}.get(name, 3)
        if len(call.args) > at or any(k.arg == "encoding" for k in call.keywords):
            continue
        if name in ("open", "fdopen"):
            mode = "r" if len(call.args) < 2 else next((a.value for a in call.args[1:2] if isinstance(a, ast.Constant)), None)
            mode = next((k.value.value for k in call.keywords if k.arg == "mode" and isinstance(k.value, ast.Constant)),
                        mode)
            if not isinstance(mode, str) or "b" in mode:
                continue
        found.append(call.lineno)
    return found


def test_every_text_read_and_write_names_its_encoding():
    """Without one, Python uses the code page (cp1252, cp949) wherever PYTHONUTF8 is not 1, as on a Windows CI
    runner: the engine's files are UTF-8, so their Hangul comes back as mojibake or a UnicodeDecodeError. The
    tests are held to it too: they read what the engine wrote."""
    bad = 'import os\np.read_text()\np.write_text(s)\nopen(p)\nopen(p, "w", newline="\\n")\nos.fdopen(fd, "w")\n'
    good = 'p.read_text("utf-8")\np.write_text(s, encoding="utf-8")\nopen(p, "rb")\nopen(p, encoding="utf-8")\nwave.open(p)\n'
    assert _locale_text_io(bad) == [2, 3, 4, 5, 6] and _locale_text_io(good) == []
    for path in sorted([*SRC.rglob("*.py"), *Path(__file__).parent.glob("*.py")]):
        assert not (lines := _locale_text_io(path.read_text(encoding="utf-8"))), f"{path.name}: lines {lines}"


# -- no platform code outside _os.py ----------------------------------------------------------------
_OS_ONLY_ATTRS = {
    "os": {"kill", "getuid", "geteuid", "O_CLOEXEC", "chmod", "replace", "rename", "startfile"},
    "subprocess": {"run", "Popen", "call", "check_call", "check_output", "getoutput", "getstatusoutput"},
}
_OS_ONLY_MODULES = {"fcntl", "msvcrt", "winreg", "_winapi"}
# A file that is installed alone into a runner's own environment cannot import `_os`: the one call it may make
# itself, each with its Windows side written out (test_the_standalone_wrapper_...). By its path under SRC: another
# file of the same name in a subfolder is not let through.
_STANDALONE = {"_stem_fission_wrapper.py": {"subprocess.run"}}


def _docstrings(tree) -> set[int]:
    out = set()
    for node in ast.walk(tree):
        if isinstance(node, (ast.Module, ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)) and node.body:
            first = node.body[0]
            if isinstance(first, ast.Expr) and isinstance(first.value, ast.Constant):
                out.add(id(first.value))
    return out


def _platform_code(source: str) -> list[str]:
    tree = ast.parse(source)
    docs = _docstrings(tree)
    found = []
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            found += [f"{node.lineno}: import {a.name}" for a in node.names if a.name.split(".")[0] in _OS_ONLY_MODULES]
        elif isinstance(node, ast.ImportFrom):
            if (node.module or "").split(".")[0] in _OS_ONLY_MODULES:
                found.append(f"{node.lineno}: from {node.module} import ...")
            for a in node.names:
                if a.name in _OS_ONLY_ATTRS.get(node.module or "", ()):
                    found.append(f"{node.lineno}: from {node.module} import {a.name}")
        elif isinstance(node, ast.Attribute) and isinstance(node.value, ast.Name):
            if node.attr in _OS_ONLY_ATTRS.get(node.value.id, ()):
                found.append(f"{node.lineno}: {node.value.id}.{node.attr}")
        elif isinstance(node, ast.Constant) and isinstance(node.value, str) and id(node) not in docs:
            if node.value == "Library" or "Library/" in node.value or "/usr/bin" in node.value:
                found.append(f"{node.lineno}: {node.value[:40]!r}")
    return found


def _platform_code_under(root: Path) -> dict[str, list[str]]:
    found = {}
    for path in sorted(root.rglob("*.py")):
        rel = path.relative_to(root).as_posix()
        if rel == "_os.py":
            continue
        allowed = _STANDALONE.get(rel, set())
        hits = [h for h in _platform_code(path.read_text(encoding="utf-8")) if h.split(": ", 1)[1] not in allowed]
        if hits:
            found[rel] = hits
    return found


def test_the_checker_sees_what_it_is_for():
    bad = '''
import fcntl
from subprocess import run
import os, subprocess
def f(pid, p):
    """A docstring may say ~/Library/Caches or /usr/bin/afconvert."""
    os.kill(pid, 0); os.getuid(); os.O_CLOEXEC; os.replace(p, p); os.chmod(p, 0o644)
    subprocess.run(["x"])
    return p / "Library" / "Caches", "/usr/bin/afconvert", "~/Library/Caches/AfterTake"
'''
    assert len(_platform_code(bad)) == 11
    good = "import os, subprocess\ntry:\n    os.close(3)\nexcept subprocess.CalledProcessError:\n    pass\n"
    assert _platform_code(good) == []


def test_platform_code_lives_only_in_os_py():
    """A lock, a process probe, a helper program, a rename onto a live file, a cache path, a system tool's
    path: each has a Windows side, written once in `_os.py`. Anything here is a line that works on a Mac and
    breaks (or does something else) on Windows; call the `_os` function instead."""
    assert _platform_code_under(SRC) == {}


def test_only_the_standalone_wrapper_itself_is_let_through(tmp_path):
    """A nested file of the same name is checked like any other, and the wrapper only gets its one call."""
    wrapper = tmp_path / "_stem_fission_wrapper.py"
    nested = tmp_path / "sub" / wrapper.name
    nested.parent.mkdir()
    for path in (wrapper, nested):
        path.write_text("import subprocess\nsubprocess.run(['x'])\n", encoding="utf-8", newline="\n")
    assert _platform_code_under(tmp_path) == {"sub/_stem_fission_wrapper.py": ["2: subprocess.run"]}
    wrapper.write_text("import os\nos.replace('a', 'b')\n", encoding="utf-8", newline="\n")
    assert _platform_code_under(tmp_path)["_stem_fission_wrapper.py"] == ["2: os.replace"]


def test_the_standalone_wrapper_is_standalone_and_opens_no_console_window():
    """What `_STANDALONE` lets through: one ffmpeg call, by a file that really has no engine to call, which asks
    Windows for no console window as `_os.run` does."""
    for rel, allowed in _STANDALONE.items():
        tree = ast.parse((SRC / rel).read_text(encoding="utf-8"))
        for node in ast.walk(tree):
            if isinstance(node, ast.ImportFrom):
                assert node.level == 0 and not (node.module or "").startswith("aftertake_engine")
            elif isinstance(node, ast.Import):
                assert not any(a.name.startswith("aftertake_engine") for a in node.names)
        assert allowed == {"subprocess.run"}
        calls = [c for c in _calls(tree, "run") if isinstance(c.func, ast.Attribute)]
        assert len(calls) == 1
        keywords = {k.arg: ast.unparse(k.value) for k in calls[0].keywords}
        assert "CREATE_NO_WINDOW" in keywords["creationflags"] and keywords["stdin"] == "subprocess.DEVNULL"
        assert "shell" not in keywords


def test_project_reexports_the_lock_for_its_importers():
    assert models.file_lock is P.file_lock and _stretch_native.file_lock is P.file_lock


# -- Korean names: composed and decomposed ----------------------------------------------------------
def test_a_project_is_found_by_its_composed_name(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    _project(tmp_path / NFD_NAME)                                  # as Finder names a folder
    assert NFD_NAME != NFC_NAME and len(NFD_NAME) > len(NFC_NAME)
    assert _os.nfc(Project.open(NFC_NAME).root.name) == NFC_NAME
    assert _os.nfc(Project.open("노래").root.name) == NFC_NAME      # part of the name, composed
    assert _os.nfc(Project.open(NFD_NAME).root.name) == NFC_NAME
    with pytest.raises(ProjectError):
        Project.open("없는곡")


def test_a_composed_name_wins_over_names_that_contain_it(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    monkeypatch.setattr(P, "list_projects", lambda: [tmp_path / NFD_NAME, tmp_path / (NFD_NAME + "-2")])
    _project(tmp_path / (NFD_NAME + "-2"))
    _project(tmp_path / NFD_NAME)
    monkeypatch.setattr(Path, "exists", lambda self: False if self.parent.name == NFC_NAME else os.path.exists(self))
    assert Project.open(NFC_NAME).root == tmp_path / NFD_NAME      # where the file system tells the forms apart
    with pytest.raises(ProjectError, match="여러 프로젝트"):
        Project.open("한글")


def test_the_ai_seen_file_keys_projects_by_composed_name(tmp_path, monkeypatch):
    state = tmp_path / "mcp_seen.json"
    monkeypatch.setenv("AFTERTAKE_MCP_STATE", str(state))
    write_json(state, {"project_requests_seen": {NFD_NAME: "2026-12-01T00:00:00.000+09:00", "other": "x"}})
    mcp_server._record_mcp_seen("get_requests", seen_request_slugs=[NFD_NAME])
    seen = read_json(state)["project_requests_seen"]
    assert set(seen) == {NFC_NAME, "other"} and seen[NFC_NAME] > "2026-12-01"


def test_slugs_are_composed_short_and_never_a_device_name():
    assert I._slug(Path(NFD_NAME)) == NFC_NAME
    assert I._slug(Path("con")) == "con-song" and I._slug(Path("NUL")) == "NUL-song"
    assert I._slug(Path("My Song (final)?")) == "My-Song-final"
    long = I._slug(Path("가" * 200 + "-끝"))
    assert len(long) == I.MAX_SLUG and not long.endswith("-")
    assert I._slug(Path("---")) == "song"


@pytest.mark.parametrize("slug", ["a:b", "what?", "nul", "COM1", "name.", "a/b", "a\\b", "..", " "])
def test_a_given_project_name_must_be_portable(tmp_path, monkeypatch, slug):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    wav = tmp_path / "song.wav"
    encode(_tone(0.5), wav, SR)
    with pytest.raises(ProjectError, match="프로젝트 이름"):
        I.import_song(wav, slug=slug, log=lambda *_: None)
    assert not (tmp_path / "projects").exists() or not any((tmp_path / "projects").iterdir())


def test_a_given_project_name_is_stored_composed(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    wav = tmp_path / (NFD_NAME + ".wav")
    encode(_tone(0.5), wav, SR)
    dst = I.import_song(wav, slug=NFD_NAME, log=lambda *_: None)
    assert dst.name == NFC_NAME
    meta = read_json(dst / "project.json")
    assert meta["title"] == NFC_NAME                               # the title from a Mac file name, composed too


def test_the_mix_is_found_when_a_zip_and_its_file_differ_in_form(tmp_path):
    folder = tmp_path / NFC_NAME
    folder.mkdir()
    mix, stem = folder / (NFD_NAME + ".wav"), folder / "something else.wav"
    for f in (mix, stem):
        f.write_bytes(b"")
    assert I._select_mix([mix, stem], {}, [folder]) == mix


def test_export_names_are_composed_and_never_a_device_name():
    assert M._safe(NFD_NAME) == NFC_NAME
    assert M._safe("con") == "con-song" and M._safe("NUL") == "NUL-song"
    assert M._safe('a/b:c*d?"e<f>g|h') == "abcdefgh"
    assert M._safe("  My  Song.  ") == "My-Song"
    assert M._safe("...") == "song" and M._safe("x" * 79 + ".y") == "x" * 79


# -- encoders where there is no afconvert (Windows) -------------------------------------------------
def test_without_afconvert_nothing_asks_for_it(monkeypatch):
    monkeypatch.setattr(C, "AFCONVERT", None)
    C.encoders.cache_clear()
    try:
        assert "afconvert" not in C.encoders() and "aac" in C.encoders()
    finally:
        C.encoders.cache_clear()
    monkeypatch.setattr(C, "encoders", lambda: frozenset({"afconvert", "aac"}))      # even if something says so
    made = C.recipes(C.PRESETS[0], 48000, 2)
    assert [name for name, _, _ in made] == ["aac"] and all(None not in cmd for _, _, cmd in made)


def test_codec_preview_with_only_ffmpegs_encoders(song, monkeypatch):
    monkeypatch.setattr(C, "AFCONVERT", None)
    monkeypatch.setattr(C, "encoders", lambda: frozenset({"aac", "libopus", "libvorbis"}))
    M.build(song)
    c = C.build(song)
    assert {v["preset"]: v["encoder"] for v in c["versions"]} == \
        {"apple": "aac", "youtube": "libopus", "spotify": "libvorbis"}
    apple = c["versions"][0]
    assert apple["stream"] == {"rate": SR, "channels": 2} and c["skipped"] == []
    assert C._reasons([{"preset": "youtube", "why": "encoder"}]) == "이 컴퓨터에 인코더가 없음 (YouTube)"


def _stream(path: Path) -> str:
    err = _os.run([ffmpeg(), "-hide_banner", "-i", str(path)], capture_output=True, text=True).stderr
    return re.search(r"Audio: .*", err).group(0)


def _rms_db(x):
    return 20 * np.log10(np.sqrt(np.mean(np.square(x.astype(np.float64)))))


def test_export_without_afconvert_is_24_bit_alac_and_equal_power_aac(tmp_path, monkeypatch):
    monkeypatch.setattr(_os, "AFCONVERT", None)
    stereo, mono = tmp_path / "st.wav", tmp_path / "mono.wav"
    encode(_tone(3.0), stereo, SR)
    encode(_tone(3.0, ch=1), mono, 96000)
    alac = tmp_path / M._encode_export_audio(stereo, tmp_path, "st", SR, 2, "alac")
    assert re.search(r"alac.*48000 Hz, stereo, s32p \(24 bit\)", _stream(alac))
    assert np.array_equal(P.decode(alac, SR), P.decode(stereo, SR))               # lossless
    aac = tmp_path / M._encode_export_audio(stereo, tmp_path, "st", SR, 2, "aac")
    assert re.search(r"aac.*48000 Hz, stereo", _stream(aac))
    # mono at 96 kHz: stereo at 48 kHz, each side 3.01 dB under the mono (the same as the afconvert path)
    out = tmp_path / M._encode_export_audio(mono, tmp_path, "mono", 96000, 1, "aac")
    assert re.search(r"aac.*48000 Hz, stereo", _stream(out))
    y, x = P.decode(out, 48000), P.decode(mono, 48000, 1)
    n = min(len(x), len(y))
    mid = slice(n // 4, 3 * n // 4)
    for side in (0, 1):
        assert _rms_db(y[mid, side]) - _rms_db(x[mid, 0]) == pytest.approx(-3.01, abs=0.25)
    assert not list(tmp_path.glob(".*-mono-st.wav"))                               # the stereo copy is gone


def test_export_folder_with_only_ffmpegs_encoders(song, tmp_path, monkeypatch):
    monkeypatch.setattr(_os, "AFCONVERT", None)
    for fmt in ("alac", "aac"):
        r = M.export(song, tmp_path, export_format=fmt)
        assert f"곡-{fmt}.m4a" in r["files"] and (Path(r["folder"]) / f"곡-{fmt}.m4a").stat().st_size > 1000


# -- the native stretch library ---------------------------------------------------------------------
def test_library_names_per_system(monkeypatch):
    assert [_os.shared_lib_suffix(p) for p in ("darwin", "win32", "linux")] == [".dylib", ".dll", ".so"]
    path = _stretch_native.prebuilt_path()
    assert path.parent.parent == _stretch_native._NATIVE_DIR / "prebuilt"
    assert path.parent.name == f"{sys.platform}-{_stretch_native._arch()}"
    assert re.fullmatch(rf"aftertake_stretch-abi1-[0-9a-f]{{12}}\{_os.shared_lib_suffix()}", path.name)


def test_the_shim_exports_its_function_for_msvc():
    shim = (_stretch_native._NATIVE_DIR / "stretch_shim.cpp").read_text(encoding="utf-8")
    assert "__declspec(dllexport)" in shim and "AT_EXPORT int aftertake_stretch_process(" in shim


def test_build_commands(monkeypatch, tmp_path):
    out, work = tmp_path / "x.dll", tmp_path / "work"
    msvc = _stretch_native.build_command("msvc", "cl", out, work)
    assert {"/LD", "/MT", "/std:c++17", "/EHsc"} <= set(msvc) and f"/Fe{out}" in msvc
    assert any(a.startswith("/Fo") and a.endswith(os.sep) for a in msvc)
    monkeypatch.setattr(_os, "IS_WINDOWS", True)
    monkeypatch.setattr(_os, "IS_MAC", False)
    clang = _stretch_native.build_command("clang", "clang++", out, work)
    assert "-shared" in clang and "-fPIC" not in clang and "-framework" not in clang and clang[-2:] == ["-o", str(out)]


@pytest.fixture
def built(tmp_path, monkeypatch):
    """The library built into a private cache (needs a compiler: a Mac has one, a Windows user does not)."""
    if _os.find_cxx() is None:
        pytest.skip("no C++ compiler here")
    monkeypatch.delenv("AFTERTAKE_STRETCH_LIB", raising=False)
    monkeypatch.setenv("AFTERTAKE_NATIVE_CACHE", str(tmp_path / "native"))
    monkeypatch.setattr(_stretch_native, "prebuilt_path", lambda: tmp_path / "no-prebuilt" / "none")
    _stretch_native._LOADED.clear()
    assert _stretch_native._load_lib() is not None
    libs = [f for f in (tmp_path / "native").iterdir() if f.suffix == _os.shared_lib_suffix()]
    assert len(libs) == 1 and not list((tmp_path / "native").glob(".build-*"))
    yield libs[0]
    _stretch_native._LOADED.clear()


def test_a_prebuilt_library_is_used_only_with_its_checksum(built, tmp_path, monkeypatch):
    shipped = tmp_path / "prebuilt" / "here" / ("aftertake_stretch-abi1-000000000000" + built.suffix)
    shipped.parent.mkdir(parents=True)
    shipped.write_bytes(built.read_bytes())
    monkeypatch.setattr(_stretch_native, "prebuilt_path", lambda: shipped)
    assert _stretch_native._prebuilt() is None                     # no .sha256 beside it
    sha = shipped.with_name(shipped.name + ".sha256")
    sha.write_text("0" * 64 + "\n", encoding="utf-8", newline="\n")
    assert _stretch_native._prebuilt() is None                     # not the bytes it names
    sha.write_text(_stretch_native._file_sha256(shipped) + "\n", encoding="utf-8", newline="\n")
    assert _stretch_native._prebuilt() is not None
    # and it is used before anything is compiled: no compiler, an empty cache
    monkeypatch.setattr(_os, "find_cxx", lambda: pytest.fail("compiled although a prebuilt library was there"))
    monkeypatch.setenv("AFTERTAKE_NATIVE_CACHE", str(tmp_path / "empty-cache"))
    _stretch_native._LOADED.clear()
    info = {}
    y = _stretch_native.stretch(_tone(0.25), SR, 1.0, 1.0, keep_formant=True, info=info)
    assert info == {"backend": "native", "formant": "ok"} and y.shape == (int(0.25 * SR), 2)
    assert not (tmp_path / "empty-cache").exists()


def test_the_prebuilt_library_is_made_where_the_engine_looks_for_it(tmp_path, monkeypatch):
    if _os.find_cxx() is None:
        pytest.skip("no C++ compiler here")
    name = _stretch_native.prebuilt_path().name
    monkeypatch.setattr(_stretch_native, "prebuilt_path", lambda: tmp_path / "prebuilt" / "here" / name)
    made = _stretch_native.build_prebuilt()                        # what CI runs for the Windows DLL
    assert made == tmp_path / "prebuilt" / "here" / name and [f.name for f in sorted(made.parent.iterdir())] == \
        [name, name + ".sha256"]
    assert b"\r" not in (made.parent / (name + ".sha256")).read_bytes()
    assert _stretch_native._prebuilt() is not None


def test_a_library_named_by_the_environment_comes_first(built, tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_STRETCH_LIB", str(built))
    monkeypatch.setattr(_stretch_native, "_prebuilt", lambda: pytest.fail("looked further"))
    _stretch_native._LOADED.clear()
    assert _stretch_native._load_lib() is not None
    monkeypatch.setenv("AFTERTAKE_STRETCH_LIB", str(tmp_path / "missing.dll"))
    assert _stretch_native._explicit() is None                     # not there: the next place is tried


def test_without_a_compiler_or_a_prebuilt_library_the_fallback_is_reported(tmp_path, monkeypatch):
    monkeypatch.delenv("AFTERTAKE_STRETCH_LIB", raising=False)
    monkeypatch.setenv("AFTERTAKE_NATIVE_CACHE", str(tmp_path / "native"))
    monkeypatch.setattr(_os, "find_cxx", lambda: None)             # a Windows user's machine
    monkeypatch.setattr(_stretch_native, "prebuilt_path", lambda: tmp_path / "none" / "x.dll")
    _stretch_native._LOADED.clear()
    assert _stretch_native._load_lib() is None
    info = {}
    with pytest.warns(RuntimeWarning, match="formant"):
        _stretch_native.stretch(_tone(0.25), SR, 1.0, 1.0, keep_formant=True, info=info)
    assert info == {"backend": "python-stretch", "formant": "unavailable"}
    _stretch_native._LOADED.clear()


def test_loaded_code_must_be_a_plain_file_nobody_else_could_write(tmp_path, monkeypatch):
    lib = tmp_path / "x.dll"
    lib.write_bytes(b"MZ")
    assert _os.trusted_file(lib) is True
    assert _os.trusted_file(tmp_path) is False and _os.trusted_file(tmp_path / "none") is False
    if not _os.IS_WINDOWS:
        lib.chmod(0o666)
        assert _os.trusted_file(lib) is False
        lib.chmod(0o644)
    monkeypatch.setattr(_os, "IS_WINDOWS", True)                   # no owner or mode bits to ask: the checksum decides
    monkeypatch.setattr(_os.os, "getuid", lambda: pytest.fail("os.getuid on Windows"), raising=False)
    assert _os.trusted_file(lib) is True
    monkeypatch.undo()
    symlink(tmp_path / "link.dll", lib)
    assert _os.trusted_file(tmp_path / "link.dll") is False


@pytest.mark.skipif(_os.IS_WINDOWS, reason="owners and mode bits: POSIX")
def test_the_apps_shipped_library_loads_whoever_installed_the_app(tmp_path, monkeypatch):
    """Another account dragged AfterTake.app to /Applications: the shipped library is not this user's, yet it is
    the signed app's own. Accepted when neither it nor its folder is group- or world-writable."""
    folder = tmp_path / "prebuilt"
    folder.mkdir(mode=0o755)
    lib = folder / "aftertake_stretch.dylib"
    lib.write_bytes(b"\xcf\xfa\xed\xfe")
    lib.chmod(0o644)
    monkeypatch.setattr(_os.os, "getuid", lambda: 4242)            # someone else owns it
    assert _os.trusted_file(lib) is False and _os.trusted_file(lib, allow_root=True) is False
    assert _os.trusted_file(lib, any_owner=True) is True
    folder.chmod(0o777)
    assert _os.trusted_file(lib, any_owner=True) is False          # a folder anyone could swap it in
    folder.chmod(0o755)
    lib.chmod(0o664)
    assert _os.trusted_file(lib, any_owner=True) is False


def test_the_bundled_engine_never_compiles_and_ignores_binaries_named_by_the_environment(tmp_path, monkeypatch):
    from aftertake_engine import project

    engine = tmp_path / "AfterTake.app" / "Contents" / "Resources" / "engine"
    (engine / "python").mkdir(parents=True)
    assert project.bundled_engine_root(str(engine / "python")) is None   # no manifest: not the app's engine
    (engine / "bundle-manifest.json").write_text("{}", encoding="utf-8", newline="\n")
    assert project.bundled_engine_root(str(engine / "python")) == engine.resolve()
    assert project.bundled_engine_root() is None                         # this test run: a development venv
    assert project.external_binaries_allowed() is True

    other = tmp_path / "my-ffmpeg"
    other.write_bytes(b"#!/bin/sh\n")
    monkeypatch.setenv("AFTERTAKE_FFMPEG", str(other))
    monkeypatch.setenv("IMAGEIO_FFMPEG_EXE", str(other))
    monkeypatch.setenv("AFTERTAKE_STRETCH_LIB", str(other))
    monkeypatch.delenv("AFTERTAKE_ALLOW_EXTERNAL_BINARIES", raising=False)
    assert project.ffmpeg() == str(other)                                # development: as before
    shipped = engine / "ffmpeg"
    shipped.write_bytes(b"\xcf\xfa\xed\xfe")
    monkeypatch.setattr(project, "bundled_engine_root", lambda prefix=None: engine)
    monkeypatch.setattr(project, "bundled_ffmpeg", lambda *a, **k: shipped)
    assert project.external_binaries_allowed() is False
    assert project.ffmpeg() == str(shipped)                              # the app's own, whatever is set
    assert _stretch_native._explicit() is None
    monkeypatch.setenv("AFTERTAKE_ALLOW_EXTERNAL_BINARIES", "1")
    assert project.external_binaries_allowed() is True and project.ffmpeg() == str(other)
    monkeypatch.delenv("AFTERTAKE_ALLOW_EXTERNAL_BINARIES")

    # no shipped library here: the bundled engine gives up without looking for a compiler (the clang++ stub
    # would ask to install the command line tools) and without touching the cache
    monkeypatch.setattr(_stretch_native, "prebuilt_path", lambda: tmp_path / "none" / "x.dylib")
    monkeypatch.setattr(_os, "find_cxx", lambda: pytest.fail("looked for a compiler in the app's engine"))
    monkeypatch.setenv("AFTERTAKE_NATIVE_CACHE", str(tmp_path / "cache"))
    _stretch_native._LOADED.clear()
    try:
        assert _stretch_native._load_lib() is None
    finally:
        _stretch_native._LOADED.clear()
    assert not (tmp_path / "cache").exists()


# -- comparing songs: the file check without directory descriptors (Windows) -------------------------
def test_a_plain_file_is_opened_by_name_and_links_are_refused(tmp_path):
    root = S._path(tmp_path)
    (root / "real").mkdir()
    (root / "real" / "a.json").write_text('{"a": 1}', encoding="utf-8", newline="\n")
    with S._regular_by_name(root / "real" / "a.json") as f:
        assert f.read() == b'{"a": 1}'
    assert S._regular_by_name(root / "real" / "none.json", optional=True) is None
    for bad in (root / "real" / "none.json", root / "real", root / "none" / "a.json"):
        with pytest.raises(ProjectError, match="일반 파일"):
            S._regular_by_name(bad)
    symlink(root / "alias", root / "real")
    symlink(root / "real" / "link.json", root / "real" / "a.json")
    for bad in (root / "alias" / "a.json", root / "real" / "link.json"):
        with pytest.raises(ProjectError, match="일반 파일"):
            S._regular_by_name(bad)


def test_comparing_songs_works_without_dev_fd(tmp_path, monkeypatch):
    import wave

    def wav(path, shift):
        t = np.arange(SR // 12) / 8000
        notes = [60, 64, 67, 69, 62, 65, 70, 67, 72, 69, 65, 64, 62, 67, 64, 60]
        x = np.concatenate([np.sin(2 * np.pi * 440 * 2 ** ((p + shift - 69) / 12) * t) for p in notes])
        with wave.open(str(path), "wb") as f:
            f.setparams((1, 2, 8000, 0, "NONE", ""))
            f.writeframes((x * 16000).astype("<i2").tobytes())

    monkeypatch.setattr(S, "_BY_FD", False)                        # as on Windows: ffmpeg is given the path
    (tmp_path / "한글 곡").mkdir()
    wav(tmp_path / "한글 곡" / "mix.wav", 0)
    write_json(tmp_path / "한글 곡" / "project.json", {"audio": "mix.wav", "title": "곡"})
    wav(tmp_path / "다른 노래.wav", 3)
    hit = S.compare_similarity(tmp_path / "한글 곡", ref_audio_paths=[str(tmp_path / "다른 노래.wav")])["candidates"][0]
    assert hit["transpose_semitones"] == 3 and hit["harmony_score"] > .85


# -- model downloads --------------------------------------------------------------------------------
def test_the_hub_copy_of_a_model_is_dropped_once_ours_is_in_place(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_MODEL_CACHE", str(tmp_path))
    hub = tmp_path / "_hf"
    for folder in (hub / "models--org--name" / "blobs", hub / ".locks" / "models--org--name",
                   hub / "models--org--other" / "blobs"):
        folder.mkdir(parents=True)
        (folder / "x").write_bytes(b"1")
    models._drop_hub_copy("org/name")
    assert not (hub / "models--org--name").exists() and not (hub / ".locks" / "models--org--name").exists()
    assert (hub / "models--org--other" / "blobs" / "x").exists()
    models._drop_hub_copy("org/never-fetched")                     # nothing there: no error


def test_onnx_sessions_try_directml_before_the_cpu(tmp_path, monkeypatch):
    from aftertake_engine import melody

    made = []

    class Session:
        def __init__(self, path, providers, sess_options=None):
            made.append((providers, sess_options))
            if providers[0] != "CPUExecutionProvider" and getattr(Session, "refuse", False):
                raise RuntimeError("graph not supported")

    class Options:
        enable_mem_pattern, execution_mode = True, None

    fake = SimpleNamespace(InferenceSession=Session, SessionOptions=Options,
                           ExecutionMode=SimpleNamespace(ORT_SEQUENTIAL="sequential"),
                           get_available_providers=lambda: ["DmlExecutionProvider", "CPUExecutionProvider"])
    monkeypatch.setitem(sys.modules, "onnxruntime", fake)
    monkeypatch.setattr(models, "resolve_model", lambda *a, **k: tmp_path / "m.onnx")
    melody.ort_session("rmvpe-onnx")
    providers, opts = made[-1]
    assert providers == ["DmlExecutionProvider", "CPUExecutionProvider"]
    assert opts.enable_mem_pattern is False and opts.execution_mode == "sequential"
    Session.refuse = True
    melody.ort_session("rmvpe-onnx")
    assert made[-1] == (["CPUExecutionProvider"], None)            # DirectML refused the graph: the CPU
    fake.get_available_providers = lambda: ["CoreMLExecutionProvider", "CPUExecutionProvider"]
    Session.refuse = False
    melody.ort_session("rmvpe-onnx")
    assert made[-1] == (["CoreMLExecutionProvider", "CPUExecutionProvider"], None)    # a Mac: as before


# -- the whole engine as Windows sees it --------------------------------------------------------------
_AS_WINDOWS = r'''
import os, subprocess, sys, types
from pathlib import Path

import aftertake_engine.cli, aftertake_engine.mcp_server, aftertake_engine.codec       # every import warmed up,
import aftertake_engine.similarity, aftertake_engine._stretch_native                   # then the engine dropped
import aftertake_engine.semantic, aftertake_engine.transcribe, aftertake_engine.stems_local
import imageio_ffmpeg
exe = aftertake_engine.project.ffmpeg()                  # the real ffmpeg of this machine, found before the disguise
imageio_ffmpeg.get_ffmpeg_exe = lambda: exe
for name in [m for m in sys.modules if m.split(".")[0] == "aftertake_engine"]:
    del sys.modules[name]

# what Windows does not have, and what it has instead
sys.platform = "win32"
sys.modules["fcntl"] = None                              # import fcntl -> ImportError
for gone in ("O_CLOEXEC", "O_NOFOLLOW", "getuid"):
    delattr(os, gone)
os.kill = lambda *a: sys.exit("os.kill was called")
os.chmod = lambda *a, **k: sys.exit("os.chmod was called")
locked = []
msvcrt = types.ModuleType("msvcrt")
msvcrt.LK_NBLCK, msvcrt.LK_UNLCK = 2, 0
msvcrt.locking = lambda fd, mode, n: locked.append(mode)
sys.modules["msvcrt"] = msvcrt
real_run, flags = subprocess.run, []
def run(cmd, **kw):
    flags.append(kw.pop("creationflags", None))          # the real flag only exists on Windows
    return real_run(cmd, **kw)
subprocess.run = run

import numpy as np
from aftertake_engine import _os, cli, codec, importer, master, mcp_server, models, similarity, _stretch_native
from aftertake_engine.project import Project, ProjectError, decode, encode, probe, read_json, safe_project_path, write_json

assert _os.IS_WINDOWS and not _os.IS_MAC and _os.AFCONVERT is None and codec.AFCONVERT is None
assert similarity._BY_FD is False
env = {"LOCALAPPDATA": r"C:\Users\a\AppData\Local"}
assert str(_os.user_cache_dir(env=env, home="C:/Users/a")).replace("/", "\\") == r"C:\Users\a\AppData\Local\AfterTake"
assert _os.shared_lib_suffix() == ".dll" and _stretch_native.prebuilt_path().suffix == ".dll"
assert _stretch_native.prebuilt_path().parent.name.startswith("win32-")

root = Path(sys.argv[1]) / "한글 곡"
x = (np.sin(2 * np.pi * 220 * np.arange(24000) / 48000) * 0.2).astype(np.float32)[:, None].repeat(2, axis=1)
encode(x, root / "audio.wav", 48000)
write_json(root / "project.json", {"schema_version": 1, "title": "곡", "slug": root.name, "audio": "audio.wav"})
assert b"\r" not in (root / "project.json").read_bytes()
p = Project(root)
assert probe(p.audio_path) == (48000, 2) and decode(p.audio_path, 48000).shape == x.shape
assert flags and set(flags) == {0x08000000}, flags       # every helper program: no console window
with p.lock():
    assert locked == [msvcrt.LK_NBLCK]
assert locked == [msvcrt.LK_NBLCK, msvcrt.LK_UNLCK]
for bad in ("C:x", "stems/nul.wav", "a\\b"):
    try:
        safe_project_path(root, bad)
    except ProjectError:
        continue
    sys.exit(f"accepted {bad}")

class K32:
    def OpenProcess(self, *a): return 5
    def GetExitCodeProcess(self, h, code): code.contents.value = 259; return 1
    def CloseHandle(self, h): return 1
_os._kernel32 = K32
write_json(root / "session.json", {"pid": 4321})
assert p.session["app_running"] is True                  # asked through kernel32, never os.kill
assert _os.trusted_file(root / "audio.wav")              # no os.getuid there
assert "afconvert" not in codec.encoders() and "aac" in codec.encoders()
print("ok")
'''


@pytest.mark.skipif(_os.IS_WINDOWS, reason="the real thing runs here")
def test_the_engine_imports_and_runs_with_what_windows_has(tmp_path):
    """A second Python with the engine re-imported as on Windows: no fcntl, no os.O_CLOEXEC, os.O_NOFOLLOW or
    os.getuid, a fake msvcrt and kernel32, sys.platform "win32". Before the port the first import failed
    (`import fcntl`)."""
    r = subprocess.run([sys.executable, "-c", _AS_WINDOWS, str(tmp_path)], capture_output=True, text=True,
                       encoding="utf-8", errors="replace")
    assert r.returncode == 0 and r.stdout.strip() == "ok", r.stdout + r.stderr


def test_detect_nvidia_gpu_parses_windows_nvidia_smi():
    import types

    assert _os.detect_nvidia_gpu(platform="darwin", runner=lambda *a, **kw: (_ for _ in ()).throw(AssertionError("should not run"))) is None

    ok = lambda *a, **kw: types.SimpleNamespace(returncode=0, stdout="NVIDIA GeForce RTX 4090, 566.36, 24564\n")
    assert _os.detect_nvidia_gpu(platform="win32", runner=ok) == {
        "name": "NVIDIA GeForce RTX 4090",
        "driver_version": "566.36",
        "memory_mb": 24564,
    }
    bad_rc = lambda *a, **kw: types.SimpleNamespace(returncode=1, stdout="")
    assert _os.detect_nvidia_gpu(platform="win32", runner=bad_rc) is None
    empty = lambda *a, **kw: types.SimpleNamespace(returncode=0, stdout="\n   \n")
    assert _os.detect_nvidia_gpu(platform="win32", runner=empty) is None

    def boom(*a, **kw):
        raise FileNotFoundError("nvidia-smi")

    assert _os.detect_nvidia_gpu(platform="win32", runner=boom) is None
    diag = lambda *a, **kw: types.SimpleNamespace(returncode=0, stdout="No devices were found\n")
    assert _os.detect_nvidia_gpu(platform="win32", runner=diag) is None
    inf_mem = lambda *a, **kw: types.SimpleNamespace(returncode=0, stdout="NVIDIA GeForce RTX 4090, 566.36, inf\n")
    assert _os.detect_nvidia_gpu(platform="win32", runner=inf_mem) == {
        "name": "NVIDIA GeForce RTX 4090",
        "driver_version": "566.36",
        "memory_mb": None,
    }
