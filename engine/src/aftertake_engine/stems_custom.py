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
from .project import Project, ProjectError, file_lock, read_json, write_json
from .stems_local import StemsCancelled

SCHEMA_VERSION = 1
SAMPLE_LOCKED_MODES = ("auto", "require", "off")
DEFAULT_TIMEOUT = 1800
MIN_TIMEOUT = 10
MAX_TIMEOUT = 7200
RUNNER_ID_RE = re.compile(r"^[a-z0-9][a-z0-9._-]{0,63}$")
PLACEHOLDER_RE = re.compile(r"\{(input|output_dir|sample_rate|channels)\}")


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
    raw = re.sub(r"[^a-z0-9._-]+", "-", name.strip().lower()).strip(".-_")
    if not raw or not RUNNER_ID_RE.match(raw):
        return "custom-runner"
    return raw[:64]


def validate_runner(raw: dict, *, existing_ids: set[str] | None = None) -> dict:
    if not isinstance(raw, dict):
        raise ProjectError(tr("러너 설정 형식이 올바르지 않아요."))

    name = str(raw.get("name") or "").strip()
    if not name or "\x00" in name or "\r" in name or "\n" in name or len(name) > 80:
        raise ProjectError(tr("러너 이름은 1~80자의 비어 있지 않은 문자열이어야 해요."))

    rid = str(raw.get("id") or "").strip().lower()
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

    exe = str(raw.get("executable") or "").strip()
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

    sl = str(raw.get("sample_locked") or "auto").strip().lower()
    if sl not in SAMPLE_LOCKED_MODES:
        raise ProjectError(tr("sample_locked는 auto, require 또는 off여야 해요: {value}", value=sl))

    terms_url = str(raw.get("terms_url") or "").strip()
    if terms_url and not (terms_url.startswith("http://") or terms_url.startswith("https://")):
        raise ProjectError(tr("이용 약관 URL은 http:// 또는 https://로 시작해야 해요: {url}", url=terms_url))

    commercial_cleared = bool(raw.get("commercial_cleared", False))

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
        return candidate
    found = shutil.which(exe)
    if not found:
        raise ProjectError(tr("외부 분리 실행 파일을 찾지 못했어요: {exe}", exe=executable))
    return Path(found)


def _expand_args(args: list[str], tokens: dict[str, str]) -> list[str]:
    return [PLACEHOLDER_RE.sub(lambda m: tokens[m.group(0)], arg) for arg in args]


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


def _terminate_process(proc: Any) -> None:
    if proc.poll() is not None:
        return
    try:
        proc.terminate()
        proc.wait(timeout=1.0)
    except (OSError, subprocess.TimeoutExpired):
        try:
            proc.kill()
            proc.wait(timeout=2.0)
        except (OSError, subprocess.TimeoutExpired):
            pass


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

    with tempfile.TemporaryDirectory(prefix="aftertake-runner-", ignore_cleanup_errors=True) as tmp_out:
        tmp_dir = Path(tmp_out)
        tokens = {
            "{input}": str(audio_path),
            "{output_dir}": str(tmp_dir),
            "{sample_rate}": str(sr),
            "{channels}": str(ch),
        }
        argv = [str(exe), *_expand_args(runner["args"], tokens)]
        log(f"커스텀 스템 러너 실행: {runner['name']} ({runner['id']})")

        proc = _os.popen(
            argv,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            stdin=subprocess.DEVNULL,
            cwd=str(tmp_dir),
        )
        assert proc.stdout is not None
        lines_q: queue.Queue[tuple[str, str | None]] = queue.Queue()

        def _reader() -> None:
            assert proc.stdout is not None
            try:
                while raw_line := proc.stdout.readline():
                    lines_q.put(("line", raw_line.decode("utf-8", errors="replace").rstrip("\r\n")))
            finally:
                lines_q.put(("eof", None))

        reader = threading.Thread(target=_reader, daemon=True)
        reader.start()
        tail: deque[str] = deque(maxlen=25)
        deadline = time.monotonic() + float(runner["timeout_seconds"])

        try:
            eof = False
            while not eof:
                if cancel_check is not None and cancel_check():
                    raise StemsCancelled()
                if time.monotonic() >= deadline:
                    raise ProjectError(
                        tr("커스텀 스템 러너 시간이 초과됐어요 ({sec}초): {name}", sec=runner["timeout_seconds"], name=runner["name"])
                    )
                try:
                    kind, text = lines_q.get(timeout=0.1)
                except queue.Empty:
                    continue
                if kind == "eof":
                    eof = True
                elif text:
                    tail.append(text)
                    log(text)
            rc = proc.wait()
            reader.join(timeout=1.0)
        except BaseException:
            _terminate_process(proc)
            reader.join(timeout=1.0)
            raise

        if rc != 0:
            detail = next((line for line in reversed(tail) if line.strip()), f"exit {rc}")
            raise ProjectError(tr("커스텀 스템 러너가 실패했어요 (종료 코드 {code}): {detail}", code=rc, detail=detail))

        if stems._audio_sha256(audio_path) != before_sha:
            raise ProjectError(tr("커스텀 스템 러너 실행 중 원본 오디오가 바뀌었어요."))

        audio_files, midi_files = _collect_outputs(tmp_dir)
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

        if sl_mode == "require":
            result = stems.import_stems(project, audio_files, source, sample_locked=True, log=log)
        elif sl_mode == "off":
            result = stems.import_stems(project, audio_files, source, sample_locked=False, log=log)
        else:
            try:
                result = stems.import_stems(project, audio_files, source, sample_locked=True, log=log)
            except stems.SampleLockRefused:
                log(tr("무손실 샘플 동기화 조건을 만족하지 않아 일반 외부 스템으로 가져옵니다."))
                result = stems.import_stems(project, audio_files, source, sample_locked=False, log=log)

        if midi_files:
            melody.import_midi(project, midi_files, log=log, skipped=result.get("skipped"))
        return result
