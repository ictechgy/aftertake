"""Isolated on-demand installer for optional external stem separation CLI runners.

Runners install strictly outside the signed AfterTake app bundle into the user's application-data
folder (`~/Library/Application Support/AfterTake/runners/` on macOS, or `AFTERTAKE_RUNNER_ROOT`).
Nothing here is bundled in the DMG or exposed through MCP. Each runner requires explicit consent
to its license terms; non-commercial runners (`DeFormer`, `CC-BY-NC-4.0`) additionally require
`accept_noncommercial=True` and are hidden/refused when `AFTERTAKE_DISABLE_NC_RUNNER_INSTALL=1`.
"""
from __future__ import annotations

import hashlib
import os
import platform
import queue
import shutil
import stat
import subprocess
import tarfile
import tempfile
import threading
import time
import urllib.error
import urllib.request
from collections import deque
from pathlib import Path
from typing import Any, Callable

from . import _os, stems_custom
from .messages import t as tr
from .project import ProjectError, file_lock, now_iso, read_json, write_json
from .stems_local import StemsCancelled

UV_VERSION = "0.12.1"
UV_MAC_ARM64_URL = f"https://github.com/astral-sh/uv/releases/download/{UV_VERSION}/uv-aarch64-apple-darwin.tar.gz"
UV_MAC_ARM64_SHA256 = "77d2906988e8074fd43f2f329ec452ebbf9b0c257ba1c66451c71de70a6baf42"

DEFORMER_COMMIT = "5adac7a7b51dab825457565a207fcfaae3d838cd"
DEFORMER_ARCHIVE_URL = f"https://github.com/facebookresearch/DeFormer/archive/{DEFORMER_COMMIT}.tar.gz"
DEFORMER_ARCHIVE_SHA256 = "b46f5d045de78e1b101bfde8de7de17fcce034faabae09d7a63a9c2928515c68"
DEFORMER_HF_REPO = "facebook/DeFormer"
DEFORMER_HF_REV = "5e8783ca563f997dc697bc10c0241a1e42d63ee7"
DEFORMER_M_SHA256 = "71e7349625f591af13ecfb2a6dee3411f80609be7066bb278826ef0952d6f7ae"
DEFORMER_S_SHA256 = "b29e871046261030f0d8a589d7d5f6db57b5779897cd9c0c4ede0c9f18dd2718"

MANAGED_RUNNERS: tuple[dict[str, Any], ...] = (
    {
        "id": "deformer-m",
        "name": "DeFormer-M 12스템 (비상업·연구용)",
        "stems_label": "12스템 · 고품질",
        "code_license": "CC-BY-NC-4.0",
        "weights_license": "CC-BY-NC-4.0",
        "license_tier": "author_restricted",
        "non_commercial_only": True,
        "approx_size_mb": 2400,
        "venv_group": "deformer",
        "entrypoint": "deformer-separate",
        "kind": "deformer",
        "checkpoint": ("deformer_m.pt", DEFORMER_M_SHA256),
        "terms_url": "https://huggingface.co/facebook/DeFormer",
        "source_url": "https://github.com/facebookresearch/DeFormer",
        "summary": "드럼·베이스·보컬·피아노·어쿠스틱/일렉 기타·관악·건반·현악 등 12스템으로 나눕니다. 코드와 가중치 모두 CC-BY-NC-4.0 비상업·연구용입니다.",
    },
    {
        "id": "deformer-s",
        "name": "DeFormer-S 12스템 (비상업·경량)",
        "stems_label": "12스템 · 경량",
        "code_license": "CC-BY-NC-4.0",
        "weights_license": "CC-BY-NC-4.0",
        "license_tier": "author_restricted",
        "non_commercial_only": True,
        "approx_size_mb": 1800,
        "venv_group": "deformer",
        "entrypoint": "deformer-separate",
        "kind": "deformer",
        "checkpoint": ("deformer_s.pt", DEFORMER_S_SHA256),
        "terms_url": "https://huggingface.co/facebook/DeFormer",
        "source_url": "https://github.com/facebookresearch/DeFormer",
        "summary": "DeFormer의 경량 12스템 모델(46M)입니다. M 모델과 같은 가상환경을 공유합니다. 코드와 가중치 모두 CC-BY-NC-4.0 비상업·연구용입니다.",
    },
    {
        "id": "audio-separator",
        "name": "audio-separator (MIT · 다중 모델)",
        "stems_label": "2~6+ 스템 · RoFormer/MDX",
        "code_license": "MIT",
        "weights_license": "모델별 상이 (실행 시 확인)",
        "license_tier": "unverified",
        "non_commercial_only": False,
        "approx_size_mb": 1600,
        "venv_group": "audio-separator",
        "entrypoint": "audio-separator",
        "kind": "pypi",
        "pypi_spec": "audio-separator[cpu]",
        "terms_url": "https://github.com/nomadkaraoke/python-audio-separator",
        "source_url": "https://github.com/nomadkaraoke/python-audio-separator",
        "summary": "MIT 라이선스 외부 CLI입니다. RoFormer·MDX 등 다양한 체크포인트를 쓸 수 있으며, 각 가중치 라이선스는 모델별로 직접 확인해야 합니다.",
    },
    {
        "id": "demucs-cli",
        "name": "Demucs CLI (파생 모델 · 연구용)",
        "stems_label": "4·6스템 · htdemucs_ft 등",
        "code_license": "MIT",
        "weights_license": "Research / MUSDB18 (#327)",
        "license_tier": "author_restricted",
        "non_commercial_only": False,
        "approx_size_mb": 1600,
        "venv_group": "demucs-cli",
        "entrypoint": "demucs",
        "kind": "pypi",
        "pypi_spec": "demucs",
        "terms_url": "https://github.com/facebookresearch/demucs",
        "source_url": "https://github.com/facebookresearch/demucs",
        "summary": "PyTorch 기반 Demucs CLI입니다. htdemucs_ft 등 파생 모델이 필요할 때 쓰고, 가중치는 연구·과학 목적 전용(#327)입니다.",
    },
)

_RUNNERS_BY_ID: dict[str, dict[str, Any]] = {entry["id"]: entry for entry in MANAGED_RUNNERS}
_CHUNK_BYTES = 262_144
_MAX_UV_BYTES = 80 * 1024 * 1024
_MAX_DEFORMER_SRC_BYTES = 100 * 1024 * 1024


def nc_runner_install_enabled() -> bool:
    """Central feature flag to disable non-commercial runner installation in commercial builds."""
    return os.environ.get("AFTERTAKE_DISABLE_NC_RUNNER_INSTALL", "").strip() != "1"


def _ensure_no_symlink(path: Path) -> None:
    if _os.is_link(path):
        raise ProjectError(tr("심볼릭 링크는 다룰 수 없어요: {path}", path=path))


def runners_root() -> Path:
    """User-global isolated directory for managed external runners (never inside AfterTake.app)."""
    env = os.environ.get("AFTERTAKE_RUNNER_ROOT", "").strip()
    root = Path(env).expanduser() if env else _os.user_config_dir() / "runners"
    _ensure_no_symlink(root)
    return root


def tools_root() -> Path:
    """User-global directory holding bootstrapped `uv` and its managed Python interpreters."""
    root = runners_root().parent / "tools"
    _ensure_no_symlink(root)
    return root


def _venvs_dir() -> Path:
    p = runners_root() / "_venvs"
    _ensure_no_symlink(p)
    return p


def _checkpoints_dir() -> Path:
    p = runners_root() / "checkpoints"
    _ensure_no_symlink(p)
    return p


def _receipts_dir() -> Path:
    p = runners_root() / "receipts"
    _ensure_no_symlink(p)
    return p


def _receipt_path(runner_id: str) -> Path:
    p = _receipts_dir() / f"{runner_id}.json"
    _ensure_no_symlink(p)
    return p


def _venv_bin_dir(venv_dir: Path) -> Path:
    return venv_dir / ("Scripts" if os.name == "nt" else "bin")


def _venv_python(venv_dir: Path) -> Path:
    return _venv_bin_dir(venv_dir) / ("python.exe" if os.name == "nt" else "python")


def _venv_entrypoint(venv_dir: Path, entrypoint: str) -> Path:
    name = f"{entrypoint}.exe" if os.name == "nt" else entrypoint
    return _venv_bin_dir(venv_dir) / name


def _spec(runner_id: str) -> dict[str, Any]:
    rid = (runner_id or "").strip().lower()
    if rid not in _RUNNERS_BY_ID:
        raise ProjectError(tr("알 수 없는 외부 러너예요: {id}", id=runner_id))
    return _RUNNERS_BY_ID[rid]


def _default_args(spec: dict[str, Any], checkpoint_path: Path | None) -> list[str]:
    if spec["kind"] == "deformer":
        assert checkpoint_path is not None
        return ["--ckpt", str(checkpoint_path), "--format", "wav", "{input}", "-o", "{output_dir}"]
    if spec["id"] == "audio-separator":
        return ["--output_format", "WAV", "--output_dir", "{output_dir}", "{input}"]
    return ["-o", "{output_dir}", "{input}"]


def _dir_size(path: Path) -> int:
    if _os.is_link(path) or not path.exists():
        return 0
    if path.is_file():
        try:
            return path.stat().st_size
        except OSError:
            return 0
    total = 0
    for root_str, dirs, files in os.walk(path, topdown=True, followlinks=False):
        root_p = Path(root_str)
        dirs[:] = [d for d in dirs if not _os.is_link(root_p / d)]
        for fname in files:
            fpath = root_p / fname
            if _os.is_link(fpath):
                continue
            try:
                total += fpath.stat().st_size
            except OSError:
                continue
    return total


def _read_receipt(runner_id: str) -> dict[str, Any] | None:
    path = _receipt_path(runner_id)
    if not path.is_file():
        return None
    try:
        data = read_json(path)
        return data if isinstance(data, dict) else None
    except (OSError, ValueError):
        return None


def _detect_system_executable(entrypoint: str) -> str | None:
    found = shutil.which(entrypoint)
    if found:
        return found
    home = Path.home()
    for base in (home / ".local" / "bin", Path("/opt/homebrew/bin"), Path("/usr/local/bin")):
        cand = base / entrypoint
        if not _os.is_link(cand) and cand.is_file() and os.access(cand, os.X_OK):
            return str(cand)
    return None


def _is_macos_arm64() -> bool:
    return os.name == "posix" and os.uname().sysname == "Darwin" and platform.machine().lower() in ("arm64", "aarch64")


def _check_cancel(cancel_check: Callable[[], bool] | None) -> None:
    if cancel_check is not None and cancel_check():
        raise StemsCancelled()


def _download_verified(
    url: str,
    dest: Path,
    *,
    expected_sha256: str | None = None,
    max_bytes: int | None = None,
    log: Callable[[str], None] = print,
    cancel_check: Callable[[], bool] | None = None,
) -> Path:
    if not url.startswith("https://"):
        raise ProjectError(tr("보안되지 않은 다운로드 주소는 사용할 수 없어요: {url}", url=url))
    _ensure_no_symlink(dest)
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_name(f".{dest.name}.{os.getpid()}.tmp")
    _ensure_no_symlink(tmp)
    digest = hashlib.sha256()
    received = 0
    last_reported = 0.0
    req = urllib.request.Request(url, headers={"User-Agent": "AfterTake/0.1"})
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            total_hdr = resp.headers.get("Content-Length")
            total = int(total_hdr) if total_hdr and total_hdr.isdigit() else 0
            with open(tmp, "wb") as out:
                while True:
                    _check_cancel(cancel_check)
                    chunk = resp.read(_CHUNK_BYTES)
                    if not chunk:
                        break
                    received += len(chunk)
                    if max_bytes is not None and received > max_bytes:
                        raise ProjectError(tr("내려받은 파일이 허용 크기를 넘었어요: {name}", name=dest.name))
                    out.write(chunk)
                    digest.update(chunk)
                    now = time.monotonic()
                    if now - last_reported >= 0.6:
                        mb = received / (1024 * 1024)
                        if total > 0:
                            pct = min(100, int(received * 100 / total))
                            log(f"{dest.name} 내려받는 중… {pct}% ({mb:.1f} MB)")
                        else:
                            log(f"{dest.name} 내려받는 중… {mb:.1f} MB")
                        last_reported = now
        actual = digest.hexdigest()
        if expected_sha256 is not None and actual != expected_sha256.lower():
            raise ProjectError(
                tr("파일 무결성 검사에 실패했어요 ({name}): 예상 {exp}, 실제 {got}",
                   name=dest.name, exp=expected_sha256[:12], got=actual[:12])
            )
        _os.replace(tmp, dest)
        return dest
    except BaseException:
        tmp.unlink(missing_ok=True)
        raise


def _safe_extract_tar(archive_path: Path, dest_dir: Path) -> Path:
    """Safely extract a tar archive, rejecting absolute paths, traversal, links, and special files."""
    _ensure_no_symlink(archive_path)
    _ensure_no_symlink(dest_dir)
    dest_dir.mkdir(parents=True, exist_ok=True)
    dest_resolved = dest_dir.resolve()
    with tarfile.open(archive_path, mode="r:*") as tf:
        members = tf.getmembers()
        if not members:
            raise ProjectError(tr("압축 파일이 비어 있어요: {name}", name=archive_path.name))
        for member in members:
            if member.issym() or member.islnk() or member.isdev() or member.isfifo():
                raise ProjectError(tr("압축 파일에 허용되지 않는 항목이 있어요: {name}", name=member.name))
            name = member.name
            if not name or name.startswith("/") or "\\" in name or ":" in name:
                raise ProjectError(tr("압축 파일에 안전하지 않은 경로가 있어요: {name}", name=name))
            parts = Path(name).parts
            if ".." in parts:
                raise ProjectError(tr("압축 파일에 안전하지 않은 경로가 있어요: {name}", name=name))
            target = (dest_dir / name).resolve()
            if target != dest_resolved and not target.is_relative_to(dest_resolved):
                raise ProjectError(tr("압축 파일에 안전하지 않은 경로가 있어요: {name}", name=name))
        for member in members:
            if member.isdir():
                target = dest_dir / member.name
                target.mkdir(parents=True, exist_ok=True)
            elif member.isfile():
                target = dest_dir / member.name
                target.parent.mkdir(parents=True, exist_ok=True)
                src = tf.extractfile(member)
                if src is None:
                    raise ProjectError(tr("압축 파일을 읽지 못했어요: {name}", name=member.name))
                with src, open(target, "wb") as out:
                    shutil.copyfileobj(src, out, length=_CHUNK_BYTES)
                mode = stat.S_IMODE(member.mode) & 0o755
                _os.publish_mode(target, mode or 0o644)
    return dest_dir


def _run_streaming(
    argv: list[str],
    *,
    env: dict[str, str],
    cwd: Path | None = None,
    log: Callable[[str], None] = print,
    cancel_check: Callable[[], bool] | None = None,
    timeout_s: float = 1800.0,
) -> None:
    proc = _os.popen_tree(
        argv,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        stdin=subprocess.DEVNULL,
        cwd=str(cwd) if cwd is not None else None,
        env=env,
    )
    assert proc.stdout is not None
    lines_q: queue.Queue[tuple[str, str | None]] = queue.Queue(maxsize=256)

    def _push(item: tuple[str, str | None]) -> None:
        while True:
            try:
                lines_q.put(item, timeout=0.05)
                return
            except queue.Full:
                try:
                    lines_q.get_nowait()
                except queue.Empty:
                    pass

    def _reader() -> None:
        assert proc.stdout is not None
        try:
            while raw := proc.stdout.readline(8192):
                line = raw.decode("utf-8", errors="replace").rstrip("\r\n")
                if line:
                    _push(("line", line))
        finally:
            _push(("eof", None))

    reader = threading.Thread(target=_reader, daemon=True)
    reader.start()
    tail: deque[str] = deque(maxlen=25)
    deadline = time.monotonic() + timeout_s
    rc: int | None = None
    eof = False
    try:
        try:
            while True:
                _check_cancel(cancel_check)
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise ProjectError(tr("설치 작업 시간이 초과됐어요 ({cmd})", cmd=Path(argv[0]).name))
                try:
                    kind, text = lines_q.get(timeout=min(0.1, remaining))
                    if kind == "eof":
                        eof = True
                    elif text:
                        tail.append(text)
                        log(text)
                except queue.Empty:
                    pass
                if rc is None:
                    rc = proc.poll()
                if rc is not None and eof:
                    break
                if rc is not None and not eof:
                    drain_until = time.monotonic() + 0.2
                    while time.monotonic() < drain_until:
                        try:
                            kind, text = lines_q.get(timeout=0.05)
                            if kind == "eof":
                                eof = True
                                break
                            if text:
                                tail.append(text)
                                log(text)
                        except queue.Empty:
                            break
                    _os.terminate_tree(proc)
                    break
            reader.join(timeout=1.0)
        except BaseException:
            _os.terminate_tree(proc)
            reader.join(timeout=1.0)
            raise
        if rc != 0:
            detail = next((line for line in reversed(tail) if line.strip()), f"exit {rc}")
            raise ProjectError(tr("외부 러너 설치 명령이 실패했어요 (종료 코드 {code}): {detail}", code=rc, detail=detail))
    finally:
        _os.close_tree(proc)


def _clean_installer_env() -> dict[str, str]:
    env = dict(os.environ)
    for key in ("PYTHONPATH", "PYTHONHOME", "VIRTUAL_ENV", "PYTHONNOUSERSITE", "PYTHONDONTWRITEBYTECODE"):
        env.pop(key, None)
    tdir = tools_root()
    py_dir = tdir / "python"
    cache_dir = _os.user_cache_dir() / "uv-cache"
    _ensure_no_symlink(py_dir)
    _ensure_no_symlink(cache_dir)
    env["UV_PYTHON_INSTALL_DIR"] = str(py_dir)
    env["UV_CACHE_DIR"] = str(cache_dir)
    env["PYTHONUTF8"] = "1"
    return env


def ensure_uv(*, log: Callable[[str], None] = print, cancel_check: Callable[[], bool] | None = None) -> Path:
    """Return a working `uv` binary, downloading the pinned macOS arm64 release into `tools_root()` if needed."""
    env_uv = os.environ.get("AFTERTAKE_UV", "").strip()
    if env_uv:
        cand = Path(env_uv).expanduser()
        if cand.is_file() and os.access(cand, os.X_OK):
            return cand
    found = shutil.which("uv")
    if found:
        return Path(found)
    home = Path.home()
    local_tool = tools_root() / "uv"
    for cand in (home / ".local" / "bin" / "uv", Path("/opt/homebrew/bin/uv"), Path("/usr/local/bin/uv"), local_tool):
        if not _os.is_link(cand) and cand.is_file() and os.access(cand, os.X_OK):
            return cand
    if not _is_macos_arm64():
        raise ProjectError(tr("uv를 찾지 못했어요. 먼저 uv를 설치한 뒤 다시 시도해 주세요."))
    log(f"uv {UV_VERSION} 도구를 내려받는 중…")
    tools_root().mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="aftertake-uv-", ignore_cleanup_errors=True) as tmp_s:
        tmp_dir = Path(tmp_s)
        tarball = tmp_dir / "uv.tar.gz"
        _download_verified(
            UV_MAC_ARM64_URL,
            tarball,
            expected_sha256=UV_MAC_ARM64_SHA256,
            max_bytes=_MAX_UV_BYTES,
            log=log,
            cancel_check=cancel_check,
        )
        extracted = _safe_extract_tar(tarball, tmp_dir / "extract")
        hits = list(extracted.rglob("uv"))
        uv_bin = next((p for p in hits if p.is_file() and not _os.is_link(p)), None)
        if uv_bin is None:
            raise ProjectError(tr("내려받은 uv 압축 파일에서 실행 파일을 찾지 못했어요."))
        tmp_dst = local_tool.with_name(f".uv.{os.getpid()}.tmp")
        _ensure_no_symlink(tmp_dst)
        shutil.copy2(uv_bin, tmp_dst)
        _os.publish_mode(tmp_dst, 0o755)
        _os.replace(tmp_dst, local_tool)
    return local_tool


def list_managed_runners() -> list[dict[str, Any]]:
    """Return managed external runner catalog entries with current install/registration status."""
    allow_nc = nc_runner_install_enabled()
    try:
        registered_by_id = {r["id"]: r for r in stems_custom.load_runners()}
    except ProjectError:
        registered_by_id = {}
    out: list[dict[str, Any]] = []
    for spec in MANAGED_RUNNERS:
        if spec["non_commercial_only"] and not allow_nc:
            continue
        rid = spec["id"]
        receipt = _read_receipt(rid)
        venv_dir = _venvs_dir() / spec["venv_group"]
        exe_path = _venv_entrypoint(venv_dir, spec["entrypoint"])
        ckpt_path: Path | None = None
        ckpt_ok = True
        if spec["kind"] == "deformer":
            ckpt_name, _ = spec["checkpoint"]
            ckpt_path = _checkpoints_dir() / ckpt_name
            ckpt_ok = not _os.is_link(ckpt_path) and ckpt_path.is_file()
        installed = receipt is not None and not _os.is_link(exe_path) and exe_path.is_file() and ckpt_ok
        installed_bytes = 0
        if installed:
            installed_bytes += _dir_size(venv_dir)
            if ckpt_path is not None:
                installed_bytes += _dir_size(ckpt_path)
        reg = registered_by_id.get(rid)
        sys_exe = _detect_system_executable(spec["entrypoint"])
        out.append({
            "id": rid,
            "name": spec["name"],
            "stems_label": spec["stems_label"],
            "code_license": spec["code_license"],
            "weights_license": spec["weights_license"],
            "license_tier": spec["license_tier"],
            "non_commercial_only": bool(spec["non_commercial_only"]),
            "approx_size_mb": int(spec["approx_size_mb"]),
            "venv_group": spec["venv_group"],
            "entrypoint": spec["entrypoint"],
            "terms_url": spec["terms_url"],
            "source_url": spec["source_url"],
            "summary": spec["summary"],
            "installed": installed,
            "registered": reg is not None,
            "executable": str(exe_path) if installed else (reg["executable"] if reg else None),
            "checkpoint_path": str(ckpt_path) if (installed and ckpt_path is not None) else None,
            "default_args": _default_args(spec, ckpt_path),
            "installed_bytes": installed_bytes,
            "installed_at": receipt.get("installed_at") if (installed and receipt) else None,
            "system_executable": sys_exe,
        })
    return out


def install_managed_runner(
    runner_id: str,
    *,
    accept_terms: bool,
    accept_noncommercial: bool = False,
    log: Callable[[str], None] = print,
    cancel_check: Callable[[], bool] | None = None,
) -> dict[str, Any]:
    """Install a managed external runner into `runners_root()` and register it in `stem_runners.json`."""
    spec = _spec(runner_id)
    rid = spec["id"]
    if not accept_terms:
        raise ProjectError(tr("외부 러너의 이용 약관과 라이선스 안내에 동의해야 설치할 수 있어요."))
    if spec["non_commercial_only"]:
        if not nc_runner_install_enabled():
            raise ProjectError(tr("이 빌드에서는 비상업 전용 외부 러너 설치가 비활성화되어 있어요."))
        if not accept_noncommercial:
            raise ProjectError(tr("비상업·연구 전용(CC-BY-NC-4.0) 조건에 동의해야 설치할 수 있어요: {id}", id=rid))

    root = runners_root()
    root.mkdir(parents=True, exist_ok=True)
    lock_path = root / ".install.lock"
    _ensure_no_symlink(lock_path)
    with file_lock(lock_path):
        _check_cancel(cancel_check)
        uv = ensure_uv(log=log, cancel_check=cancel_check)
        env = _clean_installer_env()
        venv_dir = _venvs_dir() / spec["venv_group"]
        _ensure_no_symlink(venv_dir)
        venv_py = _venv_python(venv_dir)
        exe_path = _venv_entrypoint(venv_dir, spec["entrypoint"])

        if not venv_py.is_file():
            log(f"격리 가상환경 만드는 중… ({spec['venv_group']})")
            venv_dir.parent.mkdir(parents=True, exist_ok=True)
            _run_streaming(
                [str(uv), "venv", "--python", "3.12", "--python-preference", "managed", str(venv_dir)],
                env=env,
                log=log,
                cancel_check=cancel_check,
            )

        ckpt_path: Path | None = None
        if spec["kind"] == "deformer":
            if not exe_path.is_file():
                log("DeFormer 공식 소스 내려받는 중…")
                with tempfile.TemporaryDirectory(prefix="aftertake-deformer-", ignore_cleanup_errors=True) as tmp_s:
                    tmp_dir = Path(tmp_s)
                    archive = tmp_dir / "deformer.tar.gz"
                    _download_verified(
                        DEFORMER_ARCHIVE_URL,
                        archive,
                        expected_sha256=DEFORMER_ARCHIVE_SHA256,
                        max_bytes=_MAX_DEFORMER_SRC_BYTES,
                        log=log,
                        cancel_check=cancel_check,
                    )
                    extracted = _safe_extract_tar(archive, tmp_dir / "src")
                    roots = [p for p in extracted.iterdir() if p.is_dir()]
                    if len(roots) != 1 or not (roots[0] / "pyproject.toml").is_file():
                        raise ProjectError(tr("DeFormer 소스 압축 구조가 예상과 달라요."))
                    log("DeFormer 패키지 설치 중… (PyTorch 포함으로 몇 분 걸릴 수 있어요)")
                    _run_streaming(
                        [str(uv), "pip", "install", "--python", str(venv_py), str(roots[0])],
                        env=env,
                        log=log,
                        cancel_check=cancel_check,
                    )
            ckpt_name, ckpt_sha = spec["checkpoint"]
            ckpt_dir = _checkpoints_dir()
            ckpt_dir.mkdir(parents=True, exist_ok=True)
            ckpt_path = ckpt_dir / ckpt_name
            _ensure_no_symlink(ckpt_path)
            if not ckpt_path.is_file():
                url = f"https://huggingface.co/{DEFORMER_HF_REPO}/resolve/{DEFORMER_HF_REV}/{ckpt_name}"
                log(f"DeFormer 체크포인트 내려받는 중… ({ckpt_name})")
                _download_verified(
                    url,
                    ckpt_path,
                    expected_sha256=ckpt_sha,
                    log=log,
                    cancel_check=cancel_check,
                )
            lic_path = ckpt_dir / "DeFormer-LICENSE"
            if not lic_path.exists():
                try:
                    lic_url = f"https://huggingface.co/{DEFORMER_HF_REPO}/resolve/{DEFORMER_HF_REV}/LICENSE"
                    _download_verified(lic_url, lic_path, max_bytes=2 * 1024 * 1024, log=lambda _: None, cancel_check=cancel_check)
                except (urllib.error.URLError, OSError, ProjectError):
                    pass
        else:
            log(f"{spec['name']} 설치 중… (몇 분 걸릴 수 있어요)")
            _run_streaming(
                [str(uv), "pip", "install", "--python", str(venv_py), spec["pypi_spec"]],
                env=env,
                log=log,
                cancel_check=cancel_check,
            )

        if not exe_path.is_file():
            raise ProjectError(tr("설치는 끝났지만 실행 파일을 찾지 못했어요: {path}", path=exe_path))

        args = _default_args(spec, ckpt_path)
        registered = stems_custom.upsert_runner({
            "id": rid,
            "name": spec["name"],
            "executable": str(exe_path),
            "args": args,
            "sample_locked": "auto",
            "terms_url": spec["terms_url"],
            "commercial_cleared": False,
            "timeout_seconds": stems_custom.DEFAULT_TIMEOUT,
        })
        receipt = {
            "schema_version": 1,
            "id": rid,
            "venv_group": spec["venv_group"],
            "executable": str(exe_path),
            "checkpoint_path": str(ckpt_path) if ckpt_path is not None else None,
            "source_commit": DEFORMER_COMMIT if spec["kind"] == "deformer" else None,
            "hf_revision": DEFORMER_HF_REV if spec["kind"] == "deformer" else None,
            "accepted_terms": True,
            "accepted_noncommercial": bool(accept_noncommercial) if spec["non_commercial_only"] else False,
            "installed_at": now_iso(),
        }
        _receipts_dir().mkdir(parents=True, exist_ok=True)
        write_json(_receipt_path(rid), receipt)
        log(f"설치 완료: {spec['name']}")
        return {"runner": registered, "receipt": receipt}


def uninstall_managed_runner(runner_id: str, *, log: Callable[[str], None] = print) -> dict[str, Any]:
    """Uninstall a managed runner, keeping shared venvs while another receipt still uses them."""
    spec = _spec(runner_id)
    rid = spec["id"]
    root = runners_root()
    root.mkdir(parents=True, exist_ok=True)
    lock_path = root / ".install.lock"
    _ensure_no_symlink(lock_path)
    with file_lock(lock_path):
        receipt_p = _receipt_path(rid)
        if receipt_p.exists():
            receipt_p.unlink()
        removed_ckpt = False
        if spec["kind"] == "deformer":
            ckpt_name, _ = spec["checkpoint"]
            ckpt_p = _checkpoints_dir() / ckpt_name
            _ensure_no_symlink(ckpt_p)
            if ckpt_p.is_file():
                ckpt_p.unlink()
                removed_ckpt = True
        stems_custom.remove_runner(rid)
        # Keep the shared venv if another installed runner receipt still references the same venv_group.
        venv_group = spec["venv_group"]
        still_used = False
        if _receipts_dir().is_dir():
            for p in _receipts_dir().glob("*.json"):
                if _os.is_link(p):
                    continue
                try:
                    data = read_json(p)
                except (OSError, ValueError):
                    continue
                if isinstance(data, dict) and data.get("venv_group") == venv_group:
                    still_used = True
                    break
        removed_venv = False
        if not still_used:
            venv_dir = _venvs_dir() / venv_group
            _ensure_no_symlink(venv_dir)
            if venv_dir.is_dir():
                shutil.rmtree(venv_dir)
                removed_venv = True
        log(f"제거 완료: {spec['name']}")
        return {
            "id": rid,
            "removed_checkpoint": removed_ckpt,
            "removed_venv": removed_venv,
        }
