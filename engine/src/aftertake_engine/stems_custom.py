"""User-configured external stem separation runners (CLI plugins).

Runners live in the user's global settings folder (`stem_runners.json`), never inside a project
directory or exposed via MCP. The engine passes the song's audio file and a temporary output directory
to the configured executable via argv (never `shell=True`), checks the input audio SHA-256 stayed
intact, and imports the generated stem files (with optional lossless sample-lock verification).
"""
from __future__ import annotations

import os
import queue
import re
import shutil
import subprocess
import tempfile
import threading
import time
from collections import deque
from pathlib import Path
from typing import Any, Callable

from . import _os, melody, stems
from .messages import t as tr
from .project import Project, ProjectError, ffmpeg, file_lock, read_json, write_json
from .stems_local import StemsCancelled

SCHEMA_VERSION = 1
SAMPLE_LOCKED_MODES = ("auto", "require", "off")
DEFAULT_TIMEOUT = 1800
MIN_TIMEOUT = 10
MAX_TIMEOUT = 7200
RUNNER_ID_RE = re.compile(r"^[a-z0-9][a-z0-9._-]{0,63}$")
PLACEHOLDER_RE = re.compile(r"\{(input|output_dir|sample_rate|channels)\}")
_RUNNER_TMP_PREFIX = "aftertake-runner-"
_STALE_RUNNER_TMP_AGE_S = 7200.0


def runners_path() -> Path:
    """User-global `stem_runners.json` (`AFTERTAKE_STEM_RUNNERS`, else user config dir)."""
    env = os.environ.get("AFTERTAKE_STEM_RUNNERS", "").strip()
    if env:
        return Path(env).expanduser()
    return _os.user_config_dir() / "stem_runners.json"


def _ensure_no_symlink(path: Path) -> None:
    if _os.is_link(path):
        raise ProjectError(tr("심볼릭 링크는 다룰 수 없어요: {path}", path=path))


def slugify_runner_id(name: str) -> str:
    raw = re.sub(r"[^a-z0-9._-]+", "-", name.strip().lower()).strip(".-_")[:64]
    if not raw or not RUNNER_ID_RE.match(raw):
        return "custom-runner"
    return raw


def _opt_str(raw: dict, key: str, message: str) -> str:
    val = raw.get(key)
    if val is None:
        return ""
    if not isinstance(val, str):
        raise ProjectError(message)
    return val.strip()


def validate_runner(raw: dict, *, existing_ids: set[str] | None = None) -> dict:
    if not isinstance(raw, dict):
        raise ProjectError(tr("러너 설정 형식이 올바르지 않아요."))

    name = _opt_str(raw, "name", tr("러너 이름은 1~80자의 비어 있지 않은 문자열이어야 해요."))
    if not name or "\x00" in name or "\r" in name or "\n" in name or len(name) > 80:
        raise ProjectError(tr("러너 이름은 1~80자의 비어 있지 않은 문자열이어야 해요."))

    rid = _opt_str(raw, "id", tr("러너 ID가 올바르지 않아요 (영문 소문자, 숫자, ., _, -): {id}", id=raw.get("id"))).lower()
    if not rid:
        rid = slugify_runner_id(name)
        if existing_ids:
            base = rid[:56]
            n = 2
            while rid in existing_ids:
                rid = f"{base}-{n}"
                n += 1
    if not RUNNER_ID_RE.match(rid):
        raise ProjectError(tr("러너 ID가 올바르지 않아요 (영문 소문자, 숫자, ., _, -): {id}", id=rid))

    exe = _opt_str(raw, "executable", tr("실행 파일 경로 또는 명령을 입력해 주세요."))
    if not exe or "\x00" in exe or "\r" in exe or "\n" in exe:
        raise ProjectError(tr("실행 파일 경로 또는 명령을 입력해 주세요."))

    raw_args = raw.get("args")
    if not isinstance(raw_args, list) or not raw_args:
        raise ProjectError(tr("실행 인자 목록이 비어 있어요. {{input}}과 {{output_dir}}이 필요해요."))
    args: list[str] = []
    for item in raw_args:
        if not isinstance(item, str) or "\x00" in item:
            raise ProjectError(tr("실행 인자에 올바르지 않은 값이 있어요."))
        args.append(item)
    joined = " ".join(args)
    if "{input}" not in joined or "{output_dir}" not in joined:
        raise ProjectError(tr("실행 인자에는 {{input}}과 {{output_dir}} 자리표시자가 모두 포함되어야 해요."))

    sl_raw = raw.get("sample_locked")
    if sl_raw is not None and not isinstance(sl_raw, str):
        raise ProjectError(tr("sample_locked는 auto, require 또는 off여야 해요: {value}", value=sl_raw))
    sl = (sl_raw or "auto").strip().lower() or "auto"
    if sl not in SAMPLE_LOCKED_MODES:
        raise ProjectError(tr("sample_locked는 auto, require 또는 off여야 해요: {value}", value=sl))

    terms_url = _opt_str(raw, "terms_url", tr("이용 약관 URL은 http:// 또는 https://로 시작해야 해요: {url}", url=raw.get("terms_url")))
    if terms_url and not (terms_url.startswith("http://") or terms_url.startswith("https://")):
        raise ProjectError(tr("이용 약관 URL은 http:// 또는 https://로 시작해야 해요: {url}", url=terms_url))

    cc_raw = raw.get("commercial_cleared", False)
    if cc_raw is None:
        commercial_cleared = False
    elif isinstance(cc_raw, bool):
        commercial_cleared = cc_raw
    else:
        raise ProjectError(tr("상업 사용 여부(commercial_cleared)는 true 또는 false여야 해요."))

    timeout_raw = raw.get("timeout_seconds", DEFAULT_TIMEOUT)
    if isinstance(timeout_raw, bool) or not isinstance(timeout_raw, (int, float)):
        raise ProjectError(tr("제한 시간은 {lo}~{hi}초 사이의 정수여야 해요.", lo=MIN_TIMEOUT, hi=MAX_TIMEOUT))
    timeout_seconds = int(timeout_raw)
    if not (MIN_TIMEOUT <= timeout_seconds <= MAX_TIMEOUT):
        raise ProjectError(tr("제한 시간은 {lo}~{hi}초 사이의 정수여야 해요.", lo=MIN_TIMEOUT, hi=MAX_TIMEOUT))

    return {
        "id": rid,
        "name": name,
        "executable": exe,
        "args": args,
        "sample_locked": sl,
        "terms_url": terms_url,
        "commercial_cleared": commercial_cleared,
        "timeout_seconds": timeout_seconds,
    }


def load_runners() -> list[dict]:
    path = runners_path()
    _ensure_no_symlink(path)
    if not path.exists():
        return []
    try:
        doc = read_json(path)
    except (ValueError, OSError) as exc:
        raise ProjectError(tr("커스텀 스템 러너 설정을 읽지 못했어요: {error}", error=exc)) from exc
    if not isinstance(doc, dict) or not isinstance(doc.get("runners"), list):
        raise ProjectError(tr("커스텀 스템 러너 설정 형식이 올바르지 않아요."))
    sv = doc.get("schema_version", SCHEMA_VERSION)
    if isinstance(sv, bool) or not isinstance(sv, int) or sv < 1 or sv > SCHEMA_VERSION:
        raise ProjectError(tr("이 버전이 지원하지 않는 커스텀 러너 설정 버전이에요: {version}", version=sv))
    seen: set[str] = set()
    out: list[dict] = []
    for entry in doc["runners"]:
        clean = validate_runner(entry)
        if clean["id"] in seen:
            raise ProjectError(tr("중복된 러너 ID가 있어요: {id}", id=clean["id"]))
        seen.add(clean["id"])
        out.append(clean)
    return out


def save_runners(runners: list[dict]) -> list[dict]:
    path = runners_path()
    _ensure_no_symlink(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    lock_path = path.parent / ".stem_runners.lock"
    _ensure_no_symlink(lock_path)
    clean_list: list[dict] = []
    seen: set[str] = set()
    for entry in runners:
        clean = validate_runner(entry)
        if clean["id"] in seen:
            raise ProjectError(tr("중복된 러너 ID가 있어요: {id}", id=clean["id"]))
        seen.add(clean["id"])
        clean_list.append(clean)
    with file_lock(lock_path):
        write_json(path, {"schema_version": SCHEMA_VERSION, "runners": clean_list})
    return clean_list


def upsert_runner(raw: dict) -> dict:
    path = runners_path()
    _ensure_no_symlink(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    lock_path = path.parent / ".stem_runners.lock"
    _ensure_no_symlink(lock_path)
    with file_lock(lock_path):
        current = load_runners()
        existing_ids = {r["id"] for r in current}
        clean = validate_runner(raw, existing_ids=existing_ids)
        replaced = False
        updated: list[dict] = []
        for item in current:
            if item["id"] == clean["id"]:
                updated.append(clean)
                replaced = True
            else:
                updated.append(item)
        if not replaced:
            updated.append(clean)
        write_json(path, {"schema_version": SCHEMA_VERSION, "runners": updated})
    return clean


def remove_runner(runner_id: str) -> bool:
    rid = (runner_id or "").strip().lower()
    if not rid:
        return False
    path = runners_path()
    _ensure_no_symlink(path)
    if not path.exists():
        return False
    path.parent.mkdir(parents=True, exist_ok=True)
    lock_path = path.parent / ".stem_runners.lock"
    _ensure_no_symlink(lock_path)
    with file_lock(lock_path):
        current = load_runners()
        remaining = [r for r in current if r["id"] != rid]
        if len(remaining) == len(current):
            return False
        write_json(path, {"schema_version": SCHEMA_VERSION, "runners": remaining})
    return True


def get_runner(runner_id: str) -> dict:
    rid = (runner_id or "").strip().lower()
    if not rid:
        raise ProjectError(tr("실행할 커스텀 스템 러너를 지정해 주세요."))
    for r in load_runners():
        if r["id"] == rid:
            return r
    raise ProjectError(tr("등록된 커스텀 스템 러너를 찾지 못했어요: {id}", id=runner_id))


def resolve_executable(executable: str) -> Path:
    exe = (executable or "").strip()
    if not exe or "\x00" in exe or "\r" in exe or "\n" in exe:
        raise ProjectError(tr("실행 파일 경로 또는 명령을 입력해 주세요."))
    candidate = Path(exe).expanduser()
    if "/" in exe or "\\" in exe or candidate.is_absolute():
        if not candidate.is_file():
            raise ProjectError(tr("외부 분리 실행 파일을 찾지 못했어요: {exe}", exe=executable))
        return candidate.resolve()
    found = shutil.which(exe)
    if not found:
        raise ProjectError(tr("외부 분리 실행 파일을 찾지 못했어요: {exe}", exe=executable))
    return Path(found).resolve()


def _expand_args(args: list[str], tokens: dict[str, str]) -> list[str]:
    return [PLACEHOLDER_RE.sub(lambda m: tokens[m.group(0)], arg) for arg in args]


def _inferred_restricted_tier(exe_path: Path, run_args: list[str]) -> str | None:
    """Direct Demucs (default/htdemucs/mdx weights) or DeFormer binaries stay author_restricted even if renamed."""
    stem = exe_path.stem.lower()
    if stem.startswith("deformer"):
        return "author_restricted"
    if stem == "demucs":
        model_name: str | None = None
        i = 0
        while i < len(run_args):
            tok = str(run_args[i])
            if tok in ("-n", "--name") and i + 1 < len(run_args):
                model_name = str(run_args[i + 1]).strip().lower()
                i += 2
                continue
            if tok.startswith("--name="):
                model_name = tok.split("=", 1)[1].strip().lower()
            elif tok.startswith("-n") and len(tok) > 2:
                model_name = tok[2:].strip().lower()
            i += 1
        if not model_name or model_name.startswith(("htdemucs", "mdx")):
            return "author_restricted"
    return None


def _collect_outputs(tmp_dir: Path) -> tuple[list[Path], list[Path]]:
    audio_files: list[Path] = []
    midi_files: list[Path] = []
    for root_str, dirs, files in os.walk(tmp_dir, topdown=True, followlinks=False):
        root_path = Path(root_str)
        dirs[:] = [d for d in sorted(dirs) if not _os.is_link(root_path / d)]
        for fname in sorted(files):
            fpath = root_path / fname
            if _os.is_link(fpath) or not fpath.is_file():
                continue
            ext = fpath.suffix.lower()
            if ext in stems.STEM_EXTENSIONS:
                audio_files.append(fpath)
            elif ext in (".mid", ".midi"):
                midi_files.append(fpath)
    return audio_files, midi_files


def _cleanup_stale_runner_temps(
    base_dir: Path | None = None,
    *,
    now: float | None = None,
    max_age_s: float = _STALE_RUNNER_TMP_AGE_S,
) -> int:
    """Remove leftover `aftertake-runner-*` scratch folders whose owning engine exited (e.g. Job kill on Windows)."""
    root = base_dir if base_dir is not None else Path(tempfile.gettempdir())
    if _os.is_link(root) or not root.is_dir():
        return 0
    now_ts = time.time() if now is None else float(now)
    removed = 0
    try:
        entries = list(root.iterdir())
    except OSError:
        return 0
    for entry in entries:
        if not entry.name.startswith(_RUNNER_TMP_PREFIX):
            continue
        if _os.is_link(entry) or not entry.is_dir():
            continue
        pid_file = entry / ".pid"
        should_remove = False
        if not _os.is_link(pid_file) and pid_file.is_file():
            try:
                pid = int(pid_file.read_text(encoding="utf-8").strip())
            except (OSError, ValueError):
                pid = 0
            should_remove = not _os.pid_alive(pid)
        else:
            try:
                age = now_ts - entry.stat().st_mtime
            except OSError:
                continue
            should_remove = age >= max_age_s
        if should_remove:
            shutil.rmtree(entry, ignore_errors=True)
            if not entry.exists():
                removed += 1
    return removed


def run_custom_stem_runner(
    project: Project,
    runner_id: str,
    *,
    sample_locked_override: str | None = None,
    log=print,
    cancel_check: Callable[[], bool] | None = None,
) -> dict:
    """Execute a registered external stem runner cleanly and import its stems into `project`."""
    runner = get_runner(runner_id)
    sl_mode = runner["sample_locked"]
    if sample_locked_override is not None:
        sl_mode = str(sample_locked_override).strip().lower()
        if sl_mode not in SAMPLE_LOCKED_MODES:
            raise ProjectError(tr("sample_locked는 auto, require 또는 off여야 해요: {value}", value=sl_mode))

    exe = resolve_executable(runner["executable"])
    audio_path = project.audio_path
    before_sha = stems._audio_sha256(audio_path)
    meta = project.meta
    sr = int(meta["sample_rate"])
    ch = int(meta["channels"])

    _cleanup_stale_runner_temps()
    with tempfile.TemporaryDirectory(prefix=_RUNNER_TMP_PREFIX, ignore_cleanup_errors=True) as tmp_out:
        tmp_dir = Path(tmp_out)
        (tmp_dir / ".pid").write_text(f"{os.getpid()}\n", encoding="utf-8", newline="\n")
        in_dir = tmp_dir / "input"
        out_dir = tmp_dir / "output"
        in_dir.mkdir(parents=True, exist_ok=True)
        out_dir.mkdir(parents=True, exist_ok=True)
        input_copy = in_dir / audio_path.name
        shutil.copy2(audio_path, input_copy)

        tokens = {
            "{input}": str(input_copy),
            "{output_dir}": str(out_dir),
            "{sample_rate}": str(sr),
            "{channels}": str(ch),
        }
        argv = [str(exe), *_expand_args(runner["args"], tokens)]
        log(f"커스텀 스템 러너 실행: {runner['name']} ({runner['id']})")

        env = dict(os.environ)
        # the engine's own Python settings never reach the runner's interpreter; PYTHONDONTWRITEBYTECODE (the
        # bundled engine sets it for itself) would stop a PyTorch runner caching its .pyc and slow every start
        for key in ("PYTHONPATH", "PYTHONHOME", "VIRTUAL_ENV", "PYTHONNOUSERSITE", "PYTHONDONTWRITEBYTECODE"):
            env.pop(key, None)
        # AfterTake's ffmpeg first (the DMG's LGPL build), then the runner's own folder: an ffmpeg that happens to
        # sit next to a runner (Homebrew's GPL one in /opt/homebrew/bin) never decodes or writes the stems
        prepend_dirs: list[str] = []
        try:
            prepend_dirs.append(str(Path(ffmpeg()).absolute().parent))
        except Exception:
            pass
        prepend_dirs.append(str(exe.parent))
        existing_path = env.get("PATH", "")
        seen_dirs: set[str] = set()
        merged_dirs: list[str] = []
        for entry in prepend_dirs + ([p for p in existing_path.split(os.pathsep) if p] if existing_path else []):
            if entry and entry not in seen_dirs:
                seen_dirs.add(entry)
                merged_dirs.append(entry)
        env["PATH"] = os.pathsep.join(merged_dirs)

        lines_q: queue.Queue[tuple[str, str | None]] = queue.Queue(maxsize=256)

        def _push_q(item: tuple[str, str | None]) -> None:
            while True:
                try:
                    lines_q.put(item, timeout=0.05)
                    return
                except queue.Full:
                    try:
                        lines_q.get_nowait()
                    except queue.Empty:
                        pass

        def _reader(stream) -> None:
            try:
                while raw_line := stream.readline(8192):
                    text_line = raw_line.decode("utf-8", errors="replace").rstrip("\r\n")
                    if text_line:
                        _push_q(("line", text_line))
            except (OSError, ValueError):
                pass
            finally:
                _push_q(("eof", None))

        tail: deque[str] = deque(maxlen=25)
        deadline = time.monotonic() + float(runner["timeout_seconds"])
        proc = None
        try:
            # a SIGTERM (취소) between the runner's start and the loop below taking charge of it would leave the
            # runner going unseen: it waits until the reader is running
            with _os.defer_terminate():
                proc = _os.popen_tree(
                    argv,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                    stdin=subprocess.DEVNULL,
                    cwd=str(out_dir),
                    env=env,
                )
                assert proc.stdout is not None
                reader = threading.Thread(target=_reader, args=(proc.stdout,), daemon=True)
                reader.start()
        except OSError as exc:
            raise ProjectError(tr("외부 분리 실행 파일을 실행하지 못했어요: {error}", error=exc)) from exc
        except BaseException:
            if proc is not None:
                _os.terminate_tree(proc)
                _os.close_tree(proc)
            raise

        try:
            try:
                eof = False
                rc: int | None = None
                while True:
                    if cancel_check is not None and cancel_check():
                        raise StemsCancelled()
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        raise ProjectError(
                            tr("커스텀 스템 러너 시간이 초과됐어요 ({sec}초): {name}", sec=runner["timeout_seconds"], name=runner["name"])
                        )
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
                raise ProjectError(tr("커스텀 스템 러너가 실패했어요 (종료 코드 {code}): {detail}", code=rc, detail=detail))
        finally:
            _os.close_tree(proc)
            if stems._audio_sha256(audio_path) != before_sha:
                raise ProjectError(tr("커스텀 스템 러너 실행 중 원본 오디오가 바뀌었어요."))

        audio_files, midi_files = _collect_outputs(out_dir)
        if not audio_files:
            raise ProjectError(tr("커스텀 스템 러너가 스템 오디오 파일을 만들지 않았어요."))

        source: dict = {
            "provider": "external",
            "tool": runner["name"],
            "runner_id": runner["id"],
        }
        if runner["terms_url"]:
            source["terms_url"] = runner["terms_url"]
        if runner["commercial_cleared"]:
            source["commercial_safe"] = True
        # a runner AfterTake installed (DeFormer, the Demucs CLI) — or a direct Demucs/DeFormer executable using
        # research-only weights — keeps its weights' terms whatever it is named or marked
        from .stems_runner_install import managed_tier_for_executable

        managed_tier = managed_tier_for_executable(exe) or _inferred_restricted_tier(exe, runner["args"])
        if managed_tier in ("author_restricted", "dataset_notice"):
            source["license_tier"] = managed_tier
            source.pop("commercial_safe", None)

        if sl_mode == "require":
            result = stems.import_stems(project, audio_files, source, sample_locked=True, expected_audio_sha256=before_sha, log=log)
        elif sl_mode == "off":
            result = stems.import_stems(project, audio_files, source, sample_locked=False, expected_audio_sha256=before_sha, log=log)
        else:
            try:
                result = stems.import_stems(project, audio_files, source, sample_locked=True, expected_audio_sha256=before_sha, log=log)
            except stems.SampleLockRefused as refused:
                log(str(refused))
                log(tr("무손실 샘플 동기화 조건을 만족하지 않아 일반 외부 스템으로 가져옵니다."))
                result = stems.import_stems(project, audio_files, source, sample_locked=False, expected_audio_sha256=before_sha, log=log)

        if midi_files:
            melody.import_midi(project, midi_files, log=log, skipped=result.get("skipped"))
        return result
