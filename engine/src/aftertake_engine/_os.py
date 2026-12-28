"""What differs between macOS, Windows and other systems, in one place: where caches live, file locks, the
rename that publishes a file, whether a process is alive, how a helper program is started, links, and names
both systems accept. The rest of the engine calls these and holds no platform code of its own
(tests/test_os_compat.py checks that). Standard library only.

Functions that pick by platform take it as an argument, so the Windows side is tested on a Mac.
"""
from __future__ import annotations

import contextlib
import ctypes
import errno
import math
import os
import re
import shutil
import stat
import subprocess
import sys
import time
import unicodedata
from pathlib import Path

IS_WINDOWS = sys.platform == "win32"
IS_MAC = sys.platform == "darwin"
# macOS's own audio converter (Apple's AAC and ALAC encoders). None where there is no such tool.
AFCONVERT: str | None = "/usr/bin/afconvert" if IS_MAC else None
CREATE_NO_WINDOW = 0x08000000

if IS_WINDOWS:
    import msvcrt as _msvcrt
    _fcntl = None
else:
    import fcntl as _fcntl
    _msvcrt = None


class LinkRefused(OSError):
    """A path that is a link (symlink, junction) or not a regular file, where only a plain file is accepted."""


class AtomicExclusiveUnsupported(OSError):
    """The filesystem supports neither hard links nor atomic non-replacing rename."""


# -- folders ----------------------------------------------------------------------------------------
def _where(platform, env, home) -> tuple[str, dict, Path]:
    return (sys.platform if platform is None else platform, os.environ if env is None else env,
            Path.home() if home is None else Path(home))


def user_cache_dir(platform: str | None = None, env=None, home=None) -> Path:
    """This user's AfterTake cache folder (models, the native library, what the AI has seen):
    macOS `~/Library/Caches/AfterTake`, Windows `%LOCALAPPDATA%\\AfterTake` (not Roaming: models are large),
    elsewhere `$XDG_CACHE_HOME/aftertake` or `~/.cache/aftertake`. The Windows app computes the same path."""
    platform, env, home = _where(platform, env, home)
    if platform == "darwin":
        return home / "Library" / "Caches" / "AfterTake"
    if platform == "win32":
        local = env.get("LOCALAPPDATA")
        return (Path(local) if local else home / "AppData" / "Local") / "AfterTake"
    xdg = env.get("XDG_CACHE_HOME")
    return (Path(xdg) if xdg else home / ".cache") / "aftertake"


def user_config_dir(platform: str | None = None, env=None, home=None) -> Path:
    """This user's AfterTake settings folder (mirrors Rust `Host::settings_dir`):
    macOS `~/Library/Application Support/AfterTake`, Windows `%APPDATA%\\AfterTake`,
    elsewhere `$XDG_CONFIG_HOME/aftertake` or `~/.config/aftertake`."""
    platform, env, home = _where(platform, env, home)
    if platform == "darwin":
        return home / "Library" / "Application Support" / "AfterTake"
    if platform == "win32":
        roaming = env.get("APPDATA")
        return (Path(roaming) if roaming else home / "AppData" / "Roaming") / "AfterTake"
    xdg = env.get("XDG_CONFIG_HOME")
    return (Path(xdg) if xdg else home / ".config") / "aftertake"


def default_projects_dir(platform: str | None = None, env=None, home=None) -> Path:
    """Where projects go when the engine is installed (no repo around it) and `AFTERTAKE_PROJECTS` is unset:
    `<home>/AfterTake/Projects`, on Windows under `%USERPROFILE%` (not Documents, which OneDrive often
    takes over: a sync client holding files breaks the rename that publishes them)."""
    platform, env, home = _where(platform, env, home)
    if platform == "win32" and env.get("USERPROFILE"):
        home = Path(env["USERPROFILE"])
    return home / "AfterTake" / "Projects"


# -- names ------------------------------------------------------------------------------------------
def nfc(s: str) -> str:
    """Composed Unicode. A Mac hands out file names decomposed (NFD: 한 as ㅎㅏㄴ) and finds either form;
    Windows keeps them apart, so names are compared and stored composed."""
    return unicodedata.normalize("NFC", s)


_RESERVED = frozenset(["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"]
                      + [f"{dev}{n}" for dev in ("COM", "LPT") for n in "123456789"])
_FORBIDDEN = frozenset('<>:"/\\|?*')


def reserved_name(name: str) -> bool:
    """A Windows device name (CON, NUL, COM1...), with or without an extension: `nul.wav` opens the device."""
    return name.split(".", 1)[0].rstrip(" ").upper() in _RESERVED


def portable_name(name: str) -> bool:
    """Whether one path component names the same file on macOS and Windows: no character Windows forbids,
    no control character, no trailing dot or space (Windows drops them), not a device name."""
    if not name or name[-1] in ". " or any(c in _FORBIDDEN or ord(c) < 32 for c in name):
        return False
    return not reserved_name(name)


# -- links ------------------------------------------------------------------------------------------
_REPARSE_POINT = 0x400            # FILE_ATTRIBUTE_REPARSE_POINT
_NAME_SURROGATE = 0x20000000      # reparse tags that stand for another path: symlinks and junctions


def _stat_is_link(st) -> bool:
    if stat.S_ISLNK(st.st_mode):
        return True
    # a junction is not a symlink to Python, but it leads elsewhere just the same. Other reparse points
    # (a OneDrive file not yet downloaded) are the file itself and are let through
    return bool(getattr(st, "st_file_attributes", 0) & _REPARSE_POINT
                and getattr(st, "st_reparse_tag", 0) & _NAME_SURROGATE)


def is_link(path) -> bool:
    """A symlink, or on Windows a junction. False for a plain file or folder and for nothing there."""
    try:
        return _stat_is_link(os.lstat(path))
    except (OSError, ValueError):
        return False


def probe_path(path) -> str:
    """Classify a path via ``os.lstat`` without conflating access errors with absence.

    Returns ``"missing"`` ONLY on ``FileNotFoundError``, ``"link"`` for symlinks or Windows junctions,
    ``"dir"`` for directories, ``"file"`` for regular files, ``"other"`` for special files, and
    ``"error"`` for any other ``OSError`` (such as ``PermissionError`` or ``NotADirectoryError``) or ``ValueError``.
    """
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return "missing"
    except (OSError, ValueError):
        return "error"
    if _stat_is_link(st):
        return "link"
    if stat.S_ISDIR(st.st_mode):
        return "dir"
    if stat.S_ISREG(st.st_mode):
        return "file"
    return "other"


def _plain(path: str) -> str:
    """A Windows path without the `\\\\?\\` (or `\\\\?\\UNC\\`) prefix of its final-path form."""
    if path.startswith("\\\\?\\UNC\\"):
        return "\\\\" + path[8:]
    return path[4:] if path.startswith("\\\\?\\") else path


def extended_path(path: Path, *, reserve: int = 0) -> Path:
    """Allow long Windows paths, leaving room for children or temporary suffixes (UTF-16 units)."""
    if not IS_WINDOWS:
        return path
    absolute = os.path.abspath(path)
    if len(absolute.encode("utf-16-le", "surrogatepass")) // 2 + reserve <= 247:
        return path
    if absolute.startswith("\\\\?\\") or not Path(absolute).drive:
        return path
    if absolute.startswith("\\\\"):
        return Path("\\\\?\\UNC\\" + absolute[2:])
    return Path("\\\\?\\" + absolute)


def plain_path(path: Path) -> Path:
    """Keep Windows filesystem prefixes out of user-visible paths and manifests."""
    return Path(_plain(str(path))) if IS_WINDOWS else path


def resolve(path) -> Path:
    """`Path(path).resolve()`, always as a plain path. Windows' realpath gets a file's final path as
    `\\\\?\\C:\\...` and takes the prefix off only when the plain form opens to the same file; while another
    thread replaces that file the second open fails and the prefix stays, and a project file then does not
    compare as inside its folder (four fixes of one marker added at once)."""
    return plain_path(Path(path).resolve())


def trusted_file(path, *, allow_root: bool = False, any_owner: bool = False) -> bool:
    """A regular file, not a link, that others cannot have written: for code the engine is about to load.
    POSIX: owned by this user (or root with `allow_root`) and not group- or world-writable. `any_owner`: a
    file inside the signed app that another account of this Mac copied to /Applications; whoever owns it,
    neither it nor its folder may be group- or world-writable (the caller checks its checksum as well).
    Windows has no such mode bits; there the caller's checksum is the check."""
    try:
        st = os.lstat(path)
    except OSError:
        return False
    if not stat.S_ISREG(st.st_mode) or _stat_is_link(st):
        return False
    if IS_WINDOWS:
        return True
    if (st.st_mode & 0o022) != 0:
        return False
    if any_owner:
        try:
            folder = os.lstat(os.path.dirname(os.path.abspath(path)))
        except OSError:
            return False
        return (folder.st_mode & 0o022) == 0
    owners = (os.getuid(), 0) if allow_root else (os.getuid(),)
    return st.st_uid in owners


# -- locks ------------------------------------------------------------------------------------------
def _lock_windows(fd: int, msvcrt, wait: float = 0.05, sleep=time.sleep) -> None:
    """Wait for the lock without `LK_LOCK`, which gives up after ten seconds: a 완성본 lock is held longer.
    Each try is short, so Ctrl+C gets in between."""
    while True:
        os.lseek(fd, 0, os.SEEK_SET)          # locking() locks from the file position
        try:
            msvcrt.locking(fd, msvcrt.LK_NBLCK, 1)      # one byte, which may lie past the end of an empty file
            return
        except OSError as exc:
            if exc.errno not in (errno.EACCES, errno.EDEADLK):
                raise
        sleep(wait)


def _unlock_windows(fd: int, msvcrt) -> None:
    os.lseek(fd, 0, os.SEEK_SET)
    msvcrt.locking(fd, msvcrt.LK_UNLCK, 1)


@contextlib.contextmanager
def file_lock(path):
    """Exclusive lock on a regular file, without following a link or truncating what is there. It holds
    between processes and between threads of one process (each call opens its own handle), and goes when
    its process dies. Raises LinkRefused for a link or anything that is not a regular file."""
    flags = (os.O_CREAT | os.O_RDWR | getattr(os, "O_CLOEXEC", 0) | getattr(os, "O_NOFOLLOW", 0)
             | getattr(os, "O_NOINHERIT", 0) | getattr(os, "O_BINARY", 0))
    if not hasattr(os, "O_NOFOLLOW") and is_link(path):     # Windows: nothing to ask the open for
        raise LinkRefused(errno.ELOOP, "link", str(path))
    try:
        fd = os.open(path, flags, 0o600)
    except OSError as exc:
        if exc.errno == errno.ELOOP:
            raise LinkRefused(errno.ELOOP, "link", str(path)) from exc
        raise
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise LinkRefused(errno.EINVAL, "not a regular file", str(path))
        if _msvcrt is not None:
            _lock_windows(fd, _msvcrt)
        else:
            _fcntl.flock(fd, _fcntl.LOCK_EX)
        try:
            yield
        finally:
            if _msvcrt is not None:
                _unlock_windows(fd, _msvcrt)
            else:
                _fcntl.flock(fd, _fcntl.LOCK_UN)
    finally:
        os.close(fd)


# -- publishing a file ------------------------------------------------------------------------------
# Windows refuses to replace or remove a file someone has open (the app reading it, a virus scanner or the
# search index looking at a file just closed, a sync client): access denied, sharing violation, mapped section
_HELD = (5, 32, 1224)


def _held(exc: OSError) -> bool:
    return isinstance(exc, PermissionError) and getattr(exc, "winerror", None) in _HELD


def replace(src, dst, *, tries: int = 40, wait: float = 0.05) -> None:
    """`os.replace`, tried again for a while (2 s) when Windows says the target is held. Any other error,
    and every error on macOS, is raised at once."""
    for left in range(max(1, tries) - 1, -1, -1):
        try:
            os.replace(src, dst)
            return
        except OSError as exc:
            if left == 0 or not _held(exc):
                raise
        time.sleep(wait)


def rename(src, dst, *, tries: int = 40, wait: float = 0.05) -> None:
    """`os.rename` (which, unlike replace, never lands on an existing folder with files in it), tried again
    while Windows holds a file inside the folder being moved."""
    for left in range(max(1, tries) - 1, -1, -1):
        try:
            os.rename(src, dst)
            return
        except OSError as exc:
            if left == 0 or not _held(exc) or os.path.lexists(dst):
                raise
        time.sleep(wait)


_AT_FDCWD = -2
_RENAME_EXCL = 0x00000004
_LINK_UNSUPPORTED = frozenset(
    e for e in (errno.EPERM, errno.EOPNOTSUPP, getattr(errno, "ENOTSUP", None), errno.EINVAL) if e is not None
)


def _rename_excl_mac(src, dst) -> bool | None:
    """macOS atomic non-replacing rename (`renameatx_np(..., RENAME_EXCL)`).
    Returns True if published, False if dst exists, None if unsupported on this filesystem."""
    libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
    fn = libc.renameatx_np
    fn.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
    fn.restype = ctypes.c_int
    ctypes.set_errno(0)
    if fn(_AT_FDCWD, os.fsencode(src), _AT_FDCWD, os.fsencode(dst), _RENAME_EXCL) == 0:
        return True
    err = ctypes.get_errno()
    if err == errno.EEXIST:
        if is_link(dst):
            raise LinkRefused(errno.ELOOP, "link", str(dst))
        return False
    if err in _LINK_UNSUPPORTED:
        return None
    raise OSError(err, os.strerror(err), str(dst))


def publish_exclusive(src, dst, *, tries: int = 40, wait: float = 0.05) -> bool:
    """Atomically publish a completed file `src` to `dst` only if `dst` does not exist.
    Never overwrites or removes `dst`, and refuses links (including dangling symlinks).
    Raises AtomicExclusiveUnsupported on POSIX filesystems that lack both hard links and
    atomic non-replacing rename."""
    if is_link(dst):
        raise LinkRefused(errno.ELOOP, "link", str(dst))
    if IS_WINDOWS:
        for left in range(max(1, tries) - 1, -1, -1):
            try:
                os.rename(src, dst)
                return True
            except FileExistsError:
                if is_link(dst):
                    raise LinkRefused(errno.ELOOP, "link", str(dst)) from None
                return False
            except OSError as exc:
                if is_link(dst):
                    raise LinkRefused(errno.ELOOP, "link", str(dst)) from exc
                if os.path.lexists(dst):
                    return False
                if left == 0 or not _held(exc):
                    raise
            time.sleep(wait)
        return False
    try:
        os.link(src, dst)
    except FileExistsError:
        if is_link(dst):
            raise LinkRefused(errno.ELOOP, "link", str(dst)) from None
        return False
    except OSError as exc:
        if exc.errno not in _LINK_UNSUPPORTED:
            raise
        if IS_MAC:
            res = _rename_excl_mac(src, dst)
            if res is not None:
                return res
        raise AtomicExclusiveUnsupported(
            exc.errno, exc.strerror or "atomic exclusive publish unsupported", str(dst)
        ) from exc
    try:
        unlink(src)
    except OSError:
        pass
    return True


def remove_tree(path, *, tries: int = 40, wait: float = 0.05) -> None:
    """Clean a private staging tree, retrying short Windows sharing violations as for replace()."""
    for left in range(max(1, tries) - 1, -1, -1):
        try:
            shutil.rmtree(path)
            return
        except OSError as exc:
            if left == 0 or not _held(exc):
                raise
        time.sleep(wait)


def unlink(path, *, tries: int = 8, wait: float = 0.05) -> bool:
    """Remove a file. True when it is gone (or was not there), False when Windows still holds it after
    the tries (the caller decides whether that matters). Other errors are raised."""
    for left in range(max(1, tries) - 1, -1, -1):
        try:
            os.unlink(path)
            return True
        except FileNotFoundError:
            return True
        except OSError as exc:
            if not _held(exc):
                raise
            if left == 0:
                return False
        time.sleep(wait)
    return False


def read_text(path, *, encoding: str = "utf-8", tries: int = 40, wait: float = 0.05) -> str:
    """Read UTF-8 text, retrying short Windows sharing violations as for replace()."""
    p = Path(path)
    for left in range(max(1, tries) - 1, -1, -1):
        try:
            return p.read_text(encoding=encoding)
        except OSError as exc:
            if left == 0 or not _held(exc):
                raise
        time.sleep(wait)
    raise AssertionError("unreachable")


def publish_mode(path, mode: int = 0o644) -> None:
    """Give a file made with mkstemp (0600) the mode of a published one. Windows has no such bits."""
    if not IS_WINDOWS:
        os.chmod(path, mode)


# -- processes --------------------------------------------------------------------------------------
_QUERY_LIMITED = 0x1000           # PROCESS_QUERY_LIMITED_INFORMATION
_STILL_ACTIVE = 259
_ACCESS_DENIED = 5
_JOB_OBJECT_EXTENDED_LIMIT_INFORMATION = 9
_JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x2000


class _JOBOBJECT_BASIC_LIMIT_INFORMATION(ctypes.Structure):
    _fields_ = [
        ("PerProcessUserTimeLimit", ctypes.c_int64),
        ("PerJobUserTimeLimit", ctypes.c_int64),
        ("LimitFlags", ctypes.c_uint32),
        ("MinimumWorkingSetSize", ctypes.c_size_t),
        ("MaximumWorkingSetSize", ctypes.c_size_t),
        ("ActiveProcessLimit", ctypes.c_uint32),
        ("Affinity", ctypes.c_size_t),
        ("PriorityClass", ctypes.c_uint32),
        ("SchedulingClass", ctypes.c_uint32),
    ]


class _IO_COUNTERS(ctypes.Structure):
    _fields_ = [
        ("ReadOperationCount", ctypes.c_uint64),
        ("WriteOperationCount", ctypes.c_uint64),
        ("OtherOperationCount", ctypes.c_uint64),
        ("ReadTransferCount", ctypes.c_uint64),
        ("WriteTransferCount", ctypes.c_uint64),
        ("OtherTransferCount", ctypes.c_uint64),
    ]


class _JOBOBJECT_EXTENDED_LIMIT_INFORMATION(ctypes.Structure):
    _fields_ = [
        ("BasicLimitInformation", _JOBOBJECT_BASIC_LIMIT_INFORMATION),
        ("IoInfo", _IO_COUNTERS),
        ("ProcessMemoryLimit", ctypes.c_size_t),
        ("JobMemoryLimit", ctypes.c_size_t),
        ("PeakProcessMemoryUsed", ctypes.c_size_t),
        ("PeakJobMemoryUsed", ctypes.c_size_t),
    ]


def _kernel32():
    from ctypes import wintypes

    k32 = ctypes.WinDLL("kernel32", use_last_error=True)
    k32.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
    k32.OpenProcess.restype = wintypes.HANDLE
    k32.GetExitCodeProcess.argtypes = [wintypes.HANDLE, ctypes.POINTER(wintypes.DWORD)]
    k32.GetExitCodeProcess.restype = wintypes.BOOL
    k32.CreateJobObjectW.argtypes = [ctypes.c_void_p, wintypes.LPCWSTR]
    k32.CreateJobObjectW.restype = wintypes.HANDLE
    k32.SetInformationJobObject.argtypes = [wintypes.HANDLE, ctypes.c_int, ctypes.c_void_p, wintypes.DWORD]
    k32.SetInformationJobObject.restype = wintypes.BOOL
    k32.AssignProcessToJobObject.argtypes = [wintypes.HANDLE, wintypes.HANDLE]
    k32.AssignProcessToJobObject.restype = wintypes.BOOL
    k32.TerminateJobObject.argtypes = [wintypes.HANDLE, wintypes.UINT]
    k32.TerminateJobObject.restype = wintypes.BOOL
    k32.CloseHandle.argtypes = [wintypes.HANDLE]
    k32.CloseHandle.restype = wintypes.BOOL
    return k32


def _last_error() -> int:
    return ctypes.get_last_error()


def _attach_job_object_windows(proc, k32) -> int | None:
    proc_handle = getattr(proc, "_handle", None)
    if not proc_handle:
        return None
    job = k32.CreateJobObjectW(None, None)
    if not job:
        return None
    info = _JOBOBJECT_EXTENDED_LIMIT_INFORMATION()
    info.BasicLimitInformation.LimitFlags = _JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
    try:
        if not k32.SetInformationJobObject(
            job,
            _JOB_OBJECT_EXTENDED_LIMIT_INFORMATION,
            ctypes.byref(info),
            ctypes.sizeof(info),
        ):
            k32.CloseHandle(job)
            return None
        if not k32.AssignProcessToJobObject(job, int(proc_handle)):
            k32.CloseHandle(job)
            return None
    except OSError:
        k32.CloseHandle(job)
        return None
    proc._aftertake_job = job
    return job


def _terminate_job_object_windows(proc, k32) -> bool:
    job = getattr(proc, "_aftertake_job", None)
    if not job:
        return False
    proc._aftertake_job = None
    try:
        return bool(k32.TerminateJobObject(job, 1))
    finally:
        k32.CloseHandle(job)


def _close_job_object_windows(proc, k32) -> None:
    job = getattr(proc, "_aftertake_job", None)
    if job:
        proc._aftertake_job = None
        k32.CloseHandle(job)


def _pid_alive_windows(pid: int, k32, last_error) -> bool:
    handle = k32.OpenProcess(_QUERY_LIMITED, False, pid)
    if not handle:
        return last_error() == _ACCESS_DENIED       # there, but not ours to open
    try:
        code = ctypes.c_ulong(0)
        return bool(k32.GetExitCodeProcess(handle, ctypes.pointer(code))) and code.value == _STILL_ACTIVE
    finally:
        k32.CloseHandle(handle)


def pid_alive(pid: int) -> bool:
    """Whether a process with this id is running. On Windows `os.kill(pid, 0)` is no probe: signal 0 there
    is CTRL_C_EVENT, sent to the process group, so the process is opened and asked instead."""
    if type(pid) is not int or not 0 < pid <= 0xFFFFFFFF:
        return False
    if IS_WINDOWS:
        return _pid_alive_windows(pid, _kernel32(), _last_error)
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:           # there, and another user's
        return True
    except (OSError, OverflowError):
        return False


def run(cmd, *, text: bool = False, **kw) -> subprocess.CompletedProcess:
    """`subprocess.run` for the engine's helper programs (ffmpeg, afconvert, a compiler). On Windows no
    console window flashes up when a windowed app is the parent. `text=True` reads the output as UTF-8
    (what ffmpeg writes, paths included) with bad bytes replaced, never in the system's code page: a Korean
    Windows reads cp949 otherwise and fails on a Korean file name."""
    if IS_WINDOWS:
        kw.setdefault("creationflags", CREATE_NO_WINDOW)
    if text:
        kw.setdefault("encoding", "utf-8")
        kw.setdefault("errors", "replace")
    return subprocess.run(cmd, **kw)


def popen(cmd, **kw) -> subprocess.Popen:
    """`subprocess.Popen` for streaming helper I/O (same console suppression on Windows as `run`)."""
    if IS_WINDOWS:
        kw.setdefault("creationflags", CREATE_NO_WINDOW)
    return subprocess.Popen(cmd, **kw)


def popen_tree(cmd, **kw) -> subprocess.Popen:
    """`subprocess.Popen` in its own session / process group so the entire child tree can be reaped."""
    if IS_WINDOWS:
        new_group = getattr(subprocess, "CREATE_NEW_PROCESS_GROUP", 0)
        kw["creationflags"] = kw.get("creationflags", 0) | CREATE_NO_WINDOW | new_group
    else:
        kw.setdefault("start_new_session", True)
    proc = subprocess.Popen(cmd, **kw)
    if IS_WINDOWS:
        try:
            _attach_job_object_windows(proc, _kernel32())
        except OSError:
            pass
    return proc


def close_tree(proc) -> None:
    """Release any OS tree-tracking handle (e.g. a Windows Job Object) associated with `proc`."""
    if IS_WINDOWS:
        try:
            _close_job_object_windows(proc, _kernel32())
        except OSError:
            pass


def terminate_tree(proc, grace: float = 1.0, kill_wait: float = 2.0) -> None:
    """Terminate `proc` and any descendant processes started inside its process group/session."""
    if IS_WINDOWS:
        try:
            job_killed = _terminate_job_object_windows(proc, _kernel32())
        except OSError:
            job_killed = False
        if job_killed:
            try:
                proc.wait(timeout=min(0.5, kill_wait))
            except (OSError, subprocess.TimeoutExpired):
                pass
        if not job_killed or proc.poll() is None:
            try:
                subprocess.run(
                    ["taskkill", "/T", "/F", "/PID", str(proc.pid)],
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    creationflags=CREATE_NO_WINDOW,
                    timeout=kill_wait,
                )
            except (OSError, subprocess.SubprocessError):
                pass
            if proc.poll() is None:
                try:
                    proc.kill()
                except OSError:
                    pass
            try:
                proc.wait(timeout=kill_wait)
            except (OSError, subprocess.TimeoutExpired):
                pass
        return

    import signal

    alive = proc.poll() is None
    if alive:
        try:
            os.killpg(proc.pid, signal.SIGTERM)
            proc.wait(timeout=grace)
        except (OSError, subprocess.TimeoutExpired):
            pass
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except OSError:
        pass
    try:
        proc.wait(timeout=kill_wait)
    except (OSError, subprocess.TimeoutExpired):
        pass


# A SIGTERM that came while `defer_terminate` held it back: raised when the outermost block ends.
_terminate_defer_depth = 0
_terminate_pending = None


@contextlib.contextmanager
def defer_terminate():
    """Hold back the `stop_on_terminate` error for the length of the block, then raise it at its end. For steps
    that must not be cut in two: starting a child process and taking hold of it (a cancel in between would leave
    the child running with nothing to stop it), or writing two files that only mean something together."""
    global _terminate_defer_depth, _terminate_pending
    _terminate_defer_depth += 1
    try:
        yield
    finally:
        _terminate_defer_depth -= 1
        if _terminate_defer_depth == 0 and _terminate_pending is not None:
            make_error, _terminate_pending = _terminate_pending, None
            raise make_error()


@contextlib.contextmanager
def stop_on_terminate(make_error):
    """Inside the block a SIGTERM (the app's 취소 stops an engine job with one) raises `make_error()` in the
    main thread at its next Python step, so the code being stopped cleans up after itself (a half-written
    generation, a staged backup) instead of the process vanishing mid-write. Inside `defer_terminate` the error
    waits for that block's end. Outside the block, or off the main thread, nothing changes. Windows stops a
    process with TerminateProcess, which no handler sees."""
    import signal
    import threading

    if threading.current_thread() is not threading.main_thread() or not hasattr(signal, "SIGTERM"):
        yield
        return

    def handler(signum, frame):
        global _terminate_pending
        if _terminate_defer_depth > 0:
            _terminate_pending = make_error
            return
        raise make_error()

    try:
        previous = signal.signal(signal.SIGTERM, handler)
    except (ValueError, OSError):
        yield
        return
    try:
        yield
    finally:
        signal.signal(signal.SIGTERM, previous)


def utf8_stdio() -> None:
    """Make this process write UTF-8 to stdout and stderr whatever the system's code page (the app reads the
    engine's lines as UTF-8, and ✗ or a Japanese title cannot be written in cp949 at all)."""
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding="utf-8", errors="backslashreplace")
        except (AttributeError, ValueError, OSError):      # replaced by a test or a host that is not a TextIOWrapper
            pass


# -- native code ------------------------------------------------------------------------------------
def apple_silicon(platform: str | None = None, machine: str | None = None) -> bool:
    """Whether this is a Mac with Apple silicon, the one place MLX runs. An Intel Mac, a Python under Rosetta
    (it reports x86_64) and Windows have no MLX."""
    platform = sys.platform if platform is None else platform
    if machine is None:
        import platform as _platform

        machine = _platform.machine()
    return platform == "darwin" and machine.lower() in ("arm64", "aarch64")


_DRIVER_VERSION_RE = re.compile(r"^\d+(?:\.\d+)+$")


def detect_nvidia_gpu(platform: str | None = None, env=None, runner=None) -> dict[str, object] | None:
    """Return ``{"name", "driver_version", "memory_mb"}`` for the first NVIDIA GPU on Windows, or ``None``.

    Probes ``nvidia-smi`` without a shell and with a short timeout so CPU-only systems fail fast.
    Pass ``platform="win32"`` and ``runner=...`` in tests to verify parsing on macOS.
    """
    plat, environ, _ = _where(platform, env, Path.home())
    if plat != "win32":
        return None
    if runner is None:
        exe = shutil.which("nvidia-smi")
        if not exe:
            sysroot = environ.get("SystemRoot") or environ.get("WINDIR") or r"C:\Windows"
            cand = Path(sysroot) / "System32" / "nvidia-smi.exe"
            if _os_is_regular_file(cand):
                exe = str(cand)
        if not exe:
            return None
        run_fn = run
    else:
        exe = "nvidia-smi"
        run_fn = runner
    try:
        res = run_fn(
            [exe, "--query-gpu=name,driver_version,memory.total", "--format=csv,noheader,nounits"],
            capture_output=True,
            text=True,
            timeout=5,
            stdin=subprocess.DEVNULL,
        )
    except (OSError, subprocess.SubprocessError, ValueError):
        return None
    if getattr(res, "returncode", 1) != 0:
        return None
    for raw in (getattr(res, "stdout", "") or "").splitlines():
        line = raw.strip()
        if not line:
            continue
        parts = [p.strip() for p in line.split(",")]
        if len(parts) < 3:
            continue
        name = ", ".join(parts[:-2]).strip()
        driver = parts[-2]
        mem_raw = parts[-1]
        if not name or not _DRIVER_VERSION_RE.match(driver):
            continue
        memory_mb: int | None = None
        if mem_raw:
            try:
                mem_val = float(mem_raw)
                if math.isfinite(mem_val) and mem_val > 0:
                    memory_mb = int(mem_val)
            except (ValueError, OverflowError):
                memory_mb = None
        return {"name": name, "driver_version": driver, "memory_mb": memory_mb}
    return None


def _os_is_regular_file(path: Path) -> bool:
    try:
        return not is_link(path) and path.is_file()
    except OSError:
        return False


def shared_lib_suffix(platform: str | None = None) -> str:
    platform = sys.platform if platform is None else platform
    return ".dll" if platform == "win32" else ".dylib" if platform == "darwin" else ".so"


def mac_build_tools_ready() -> bool:
    """Whether a Mac can build a Python package from source (the Xcode Command Line Tools or Xcode itself: a C
    compiler). `/usr/bin/clang` is there on every Mac, but without the tools it only offers to install them, so ask
    `xcode-select -p` for the developer folder instead. Other systems: True (nothing to check here)."""
    if not IS_MAC:
        return True
    try:
        r = run(["/usr/bin/xcode-select", "-p"], capture_output=True, text=True, timeout=15)
    except (OSError, subprocess.SubprocessError):
        return False
    folder = (r.stdout or "").strip()
    return r.returncode == 0 and bool(folder) and Path(folder).is_dir()


def find_cxx() -> tuple[str, str] | None:
    """A C++ compiler for the native library: ("clang", path) or ("msvc", path), else None. macOS: Apple's
    clang++; Windows: cl when it is on PATH (a developer prompt, so it was asked for), else clang++. Windows
    users have neither and get the prebuilt library instead."""
    if IS_MAC:
        if os.access("/usr/bin/clang++", os.X_OK):
            return "clang", "/usr/bin/clang++"
        if os.access("/usr/bin/xcrun", os.X_OK):
            try:
                found = run(["/usr/bin/xcrun", "--find", "clang++"], capture_output=True, text=True,
                            check=True).stdout.strip()
            except (OSError, subprocess.CalledProcessError):
                return None
            if found and os.access(found, os.X_OK):
                return "clang", found
        return None
    wanted = (("msvc", "cl"), ("clang", "clang++")) if IS_WINDOWS else (("clang", "clang++"), ("clang", "g++"),
                                                                       ("clang", "c++"))
    for kind, name in wanted:
        if exe := shutil.which(name):
            return kind, exe
    return None
