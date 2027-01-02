"""Isolated on-demand installer for optional external stem separation CLI runners.

Runners install strictly outside the signed AfterTake app bundle into the user's application-data
folder (`~/Library/Application Support/AfterTake/runners/` on macOS, or `AFTERTAKE_RUNNER_ROOT`).
Nothing here is bundled in the DMG or exposed through MCP. Each runner requires explicit consent
to its license terms; runners whose code or weights are non-commercial / research-only (DeFormer
`CC-BY-NC-4.0`, the Demucs CLI's research weights) additionally require `accept_noncommercial=True` and are
hidden/refused when `AFTERTAKE_DISABLE_NC_RUNNER_INSTALL=1`. Meta Stem Fission (MIT code and weights, training
audio undisclosed: `unverified`) is two runners sharing one environment and one folder of checkpoints.

Installs are reproducible: the pinned `uv` (SHA-256), CPython `RUNNER_PYTHON`, exact PyPI versions and
`--exclude-newer PYPI_EXCLUDE_NEWER` for every `uv pip install`; the receipt records what was resolved.
A registry entry the user made by hand (`stem_runners.json`) is never overwritten or removed: a managed
install that would collide takes `managed-<id>` instead, and uninstall removes only an entry it still owns.
"""
from __future__ import annotations

import base64
import contextlib
import errno
import hashlib
import http.client
import os
import platform
import queue
import re
import shutil
import socket
import ssl
import stat
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import urllib.error
import urllib.request
import zipfile
from collections import deque
from pathlib import Path
from typing import Any, Callable

from . import _os, messages as _messages, stems_custom
from .messages import t as tr
from .project import ProjectError, file_lock, now_iso, read_json, write_json
from .stems_local import StemsCancelled

UV_VERSION = "0.12.1"
UV_MAC_ARM64_URL = f"https://github.com/astral-sh/uv/releases/download/{UV_VERSION}/uv-aarch64-apple-darwin.tar.gz"
UV_MAC_ARM64_SHA256 = "77d2906988e8074fd43f2f329ec452ebbf9b0c257ba1c66451c71de70a6baf42"
UV_WIN_X64_URL = f"https://github.com/astral-sh/uv/releases/download/{UV_VERSION}/uv-x86_64-pc-windows-msvc.zip"
UV_WIN_X64_SHA256 = "8fcb0cb46e1229065e344758980924e569bef5882ef45f46fada8fb24e06b74a"
_MAX_UV_EXTRACT_BYTES = 200 * 1024 * 1024

# The bundled engine's CPython (scripts/bundle-mac-engine.py takes uv's 3.12, 3.12.13 for 0.1.0): runners get
# the same interpreter, uv-managed only, so an install resolves the same wheels on every Mac.
RUNNER_PYTHON = "3.12.13"
# Every `uv pip install` ignores packages published after this instant (UTC, so the cutoff does not move with
# the Mac's time zone): the pinned runners and all their dependencies resolve as they did when this was tested.
PYPI_EXCLUDE_NEWER = "2026-12-19T00:00:00Z"
PYTORCH_CUDA_TAG = "cu128"
# PyTorch cu128 wheel index metadata omits PEP 700 upload timestamps, so uv drops +cu128 wheels under
# --exclude-newer unless torch/torchaudio/torchvision are explicitly exempted.
_CUDA_EXCLUDE_OVERRIDES = (
    "--exclude-newer-package", "torch=false",
    "--exclude-newer-package", "torchaudio=false",
    "--exclude-newer-package", "torchvision=false",
)
_CUDA_APPROX_SIZE_MB: dict[str, int] = {
    "deformer-m": 4100,
    "deformer-s": 3650,
    "audio-separator": 4400,
    "demucs-cli": 4300,
    "stem-fission-small": 5600,
    "stem-fission-large-vocals": 7500,
}
# Checked with `uv pip compile --python-version 3.12 --python-platform aarch64-apple-darwin` (macOS 15) under
# the cutoff: demucs 4.1.0 installs from wheels only (4.0.1 is an sdist on the old torchaudio I/O);
# audio-separator 0.49.1 needs diffq built from source (no cp312 macOS wheel), so the Xcode Command Line Tools.
AUDIO_SEPARATOR_VERSION = "0.49.1"
DEMUCS_VERSION = "4.1.0"

DEFORMER_COMMIT = "5adac7a7b51dab825457565a207fcfaae3d838cd"
DEFORMER_ARCHIVE_URL = f"https://github.com/facebookresearch/DeFormer/archive/{DEFORMER_COMMIT}.tar.gz"
DEFORMER_ARCHIVE_SHA256 = "b46f5d045de78e1b101bfde8de7de17fcce034faabae09d7a63a9c2928515c68"
DEFORMER_HF_REPO = "facebook/DeFormer"
DEFORMER_HF_REV = "5e8783ca563f997dc697bc10c0241a1e42d63ee7"
DEFORMER_M_SHA256 = "71e7349625f591af13ecfb2a6dee3411f80609be7066bb278826ef0952d6f7ae"
DEFORMER_S_SHA256 = "b29e871046261030f0d8a589d7d5f6db57b5779897cd9c0c4ede0c9f18dd2718"

STEM_FISSION_COMMIT = "5f4ab8b5a12427bba01634497e80f1692f2d6693"
STEM_FISSION_ARCHIVE_URL = f"https://github.com/facebookresearch/stem-fission/archive/{STEM_FISSION_COMMIT}.tar.gz"
STEM_FISSION_ARCHIVE_SHA256 = "ec4326c80c79a13fe0f0f42c395b2378ca3c6278ad38b9d0641999c5706ebb8c"
STEM_FISSION_LICENSE_SHA256 = "da6d3703ed11cbe42bd212c725957c98da23cbff1998c05fa4b3d976d1a58e93"
STEM_FISSION_PUPUM2D_LICENSE_SHA256 = "70572f35d4aefaf0132cbb0e3a697cfa54498a955a0b1583657e61b034ba3c0d"
STEM_FISSION_HF_REPO = "facebook/stem-fission"
STEM_FISSION_HF_REV = "42d524af9997186360cc6a5dcc227c6100ac178a"
# Both notices stay beside the weights for as long as either runner is installed.
_STEM_FISSION_LICENSES: tuple[tuple[str, str], ...] = (
    ("LICENSE", STEM_FISSION_LICENSE_SHA256),
    ("LICENSE_PupuM2D", STEM_FISSION_PUPUM2D_LICENSE_SHA256),
)
# Installed in place of the package's own dependency list, which also asks for torchcodec>=1.0: no Windows cu128
# wheel, no macOS 13 arm64 wheel, and StemSeparator never imports it (our wrapper decodes with soundfile / ffmpeg).
_STEM_FISSION_REQUIREMENTS: tuple[str, ...] = ("torch>=2.11", "torchaudio>=2.11", "soundfile", "numpy")
_STEM_FISSION_WRAPPER_VERSION = "1.0.0"

# Korean is the key; list_managed_runners() hands the app the text in its language (messages.TABLE).
# DeFormer: 12 separated sounds come in as at most 10 lanes (stems.py folds electric + acoustic guitar into
# guitar, piano + keys into keyboard, sitar into other) with no remainder part, so the set is never one of
# stems.COMPLETE_SETS: sample_locked "off" (no retake / pitch edit on them), and the upstream CLI runs on CPU.
MANAGED_RUNNERS: tuple[dict[str, Any], ...] = (
    {
        "id": "deformer-m",
        "name": "DeFormer-M 12스템 (비상업·연구용)",
        "stems_label": "12스템 → 최대 10레인 · 고품질",
        "code_license": "CC-BY-NC-4.0",
        "weights_license": "CC-BY-NC-4.0",
        "license_tier": "author_restricted",
        "non_commercial_only": True,
        "approx_size_mb": 1350,
        "venv_group": "deformer",
        "entrypoint": "deformer-separate",
        "kind": "deformer",
        "sample_locked": "off",
        "checkpoint": ("deformer_m.pt", DEFORMER_M_SHA256),
        "default_timeout_seconds": stems_custom.MAX_TIMEOUT,
        "terms_url": "https://huggingface.co/facebook/DeFormer",
        "source_url": "https://github.com/facebookresearch/DeFormer",
        "summary": "드럼·베이스·보컬·피아노·어쿠스틱/일렉 기타·관악·건반·현악 등 12개 소리로 나누고, AfterTake에는 최대 10개 레인으로 들어와요(기타·건반 세부 파트는 한 레인으로 합쳐요). 샘플 단위로 맞춰지지 않아 리테이크·음정 수정에는 쓸 수 없고, Apple Silicon에서는 Metal(MPS) GPU 가속으로 실행돼요. 코드와 가중치 모두 CC-BY-NC-4.0 비상업·연구용입니다.",
    },
    {
        "id": "deformer-s",
        "name": "DeFormer-S 12스템 (비상업·경량)",
        "stems_label": "12스템 → 최대 10레인 · 경량",
        "code_license": "CC-BY-NC-4.0",
        "weights_license": "CC-BY-NC-4.0",
        "license_tier": "author_restricted",
        "non_commercial_only": True,
        "approx_size_mb": 900,
        "venv_group": "deformer",
        "entrypoint": "deformer-separate",
        "kind": "deformer",
        "sample_locked": "off",
        "checkpoint": ("deformer_s.pt", DEFORMER_S_SHA256),
        "default_timeout_seconds": stems_custom.MAX_TIMEOUT,
        "terms_url": "https://huggingface.co/facebook/DeFormer",
        "source_url": "https://github.com/facebookresearch/DeFormer",
        "summary": "DeFormer의 경량 모델(46M)이에요. M 모델과 같은 가상환경을 함께 쓰고, 12개 소리를 최대 10개 레인으로 가져와요. 리테이크·음정 수정에는 쓸 수 없고 Apple Silicon에서는 Metal(MPS) GPU 가속으로 실행돼요. 코드와 가중치 모두 CC-BY-NC-4.0 비상업·연구용입니다.",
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
        "sample_locked": "auto",
        "pypi_spec": f"audio-separator[cpu]=={AUDIO_SEPARATOR_VERSION}",
        "needs_build_tools": True,
        "terms_url": "https://github.com/nomadkaraoke/python-audio-separator",
        "source_url": "https://github.com/nomadkaraoke/python-audio-separator",
        "summary": "MIT 라이선스 외부 CLI예요. RoFormer·MDX 등 여러 체크포인트를 쓸 수 있고, 각 가중치의 라이선스는 모델마다 직접 확인해야 해요. 설치 중 diffq를 소스에서 빌드하므로 Xcode Command Line Tools가 필요해요.",
    },
    {
        "id": "demucs-cli",
        "name": "Demucs CLI (연구용 가중치 · 비상업)",
        "stems_label": "4·6스템 · htdemucs",
        "code_license": "MIT",
        "weights_license": "Research / MUSDB18 (#327)",
        "license_tier": "author_restricted",
        "non_commercial_only": True,
        "approx_size_mb": 1600,
        "venv_group": "demucs-cli",
        "entrypoint": "demucs",
        "kind": "pypi",
        "sample_locked": "auto",
        "pypi_spec": f"demucs=={DEMUCS_VERSION}",
        "terms_url": "https://github.com/facebookresearch/demucs",
        "source_url": "https://github.com/adefossez/demucs",
        "summary": "PyTorch 기반 Demucs CLI예요. 코드는 MIT지만 htdemucs 등 공개 가중치는 연구·비상업 목적 전용(#327, MUSDB18)이라 상업 발매곡에는 쓸 수 없어요.",
    },
    # Stem Fission: models.classify_license reads name, weights_license, terms_url and runner ID for words such as
    # "research", so terms_url is the Hugging Face card, not the GitHub organisation's address.
    {
        "id": "stem-fission-small",
        "name": "Stem Fission v1-Small 4스템 (MIT)",
        "stems_label": "4스템 · 보컬/드럼/베이스/그 밖",
        "code_license": "MIT",
        "weights_license": "MIT (Meta / PupuM2D 고지 포함 · 학습 음원 미확인)",
        "license_tier": "unverified",
        "non_commercial_only": False,
        "approx_size_mb": 2900,
        "venv_group": "stem-fission",
        "entrypoint": "aftertake-stem-fission",
        "kind": "stem-fission",
        "sf_model": "v1-Small",
        "sf_mode": "four",
        "sf_quality": "medium",
        "sample_locked": "require",
        "checkpoints": (
            ("stem-fission-v1-Small-encoder-da2aaa09.pt", 1612655987,
             "da2aaa09c546e89a4cb7329797e0dc8c7430befb42652e62fe184f6b71b3ceee"),
            ("stem-fission-v1-Small-separator-967e9642.pt", 161745483,
             "967e9642af28005e741453542be00846cccb0dbd58bff67c0164514f60ebcef3"),
        ),
        "default_timeout_seconds": 3600,
        "terms_url": "https://huggingface.co/facebook/stem-fission",
        "source_url": "https://github.com/facebookresearch/stem-fission",
        "summary": "Meta가 MIT로 공개한 Stem Fission의 작은 모델로 보컬·드럼·베이스·그 밖 4개로 나눠요. 합이 원곡과 샘플 단위로 맞는지 확인한 뒤에만 가져와요. 학습에 쓴 음원은 공개되지 않아 확인되지 않았고, Meta의 공식 제품이 아니에요.",
    },
    {
        "id": "stem-fission-large-vocals",
        "name": "Stem Fission v1-Large 보컬 전용 2스템 (MIT)",
        "stems_label": "2스템 · 보컬/반주",
        "code_license": "MIT",
        "weights_license": "MIT (Meta / PupuM2D 고지 포함 · 학습 음원 미확인)",
        "license_tier": "unverified",
        "non_commercial_only": False,
        "approx_size_mb": 4800,
        "venv_group": "stem-fission",
        "entrypoint": "aftertake-stem-fission",
        "kind": "stem-fission",
        "sf_model": "v1-Large",
        "sf_mode": "pair",
        "sf_quality": "medium",
        "sample_locked": "require",
        "checkpoints": (
            ("stem-fission-v1-Large-encoder-8045edcd.pt", 3358700595,
             "8045edcdb23bb2c459b9a8ffc6d4654a3938d0bc255d7e64f1b551ba56318269"),
            ("stem-fission-v1-Large-vocals-9b7b98a7.pt", 259305076,
             "9b7b98a72ad7f755ece33f4487fbeaedb1675a5706ea5548097a0d4332ce6331"),
        ),
        "default_timeout_seconds": stems_custom.MAX_TIMEOUT,
        "terms_url": "https://huggingface.co/facebook/stem-fission",
        "source_url": "https://github.com/facebookresearch/stem-fission",
        "summary": "Stem Fission의 큰 모델로 보컬만 뽑고, 원곡에서 보컬을 뺀 나머지를 반주로 만들어요. 작은 모델과 가상환경을 함께 쓰고, CPU에서는 오래 걸려요. 학습에 쓴 음원은 공개되지 않아 확인되지 않았고, Meta의 공식 제품이 아니에요.",
    },
)

_RUNNERS_BY_ID: dict[str, dict[str, Any]] = {entry["id"]: entry for entry in MANAGED_RUNNERS}
_MANAGED_VENV_GROUPS: frozenset[str] = frozenset(entry["venv_group"] for entry in MANAGED_RUNNERS)
_MANAGED_RUNNER_IDS_BY_GROUP: dict[str, frozenset[str]] = {
    g: frozenset(e["id"] for e in MANAGED_RUNNERS if e["venv_group"] == g)
    for g in _MANAGED_VENV_GROUPS
}
_SWITCH_BLOCKED_MSG = "이전 러너 전환 복구가 끝나지 않았어요 ({group}). 실행 중인 작업이나 디스크 공간을 확인한 뒤 다시 시도해 주세요."
_SWITCH_CLEANUP_PENDING_MSG = "설치는 저장됐지만 이전 가상환경 정리가 끝나지 않았어요 ({group}). 실행 중인 작업이나 폴더 점유를 확인한 뒤 다시 시도해 주세요."
_SWITCH_JOURNAL_SCHEMA = 3
_SWITCH_JOURNAL_KEYS = frozenset({
    "schema_version", "venv_group", "tx_id", "pid",
    "committed", "backup_name", "receipts", "registry_mode", "registry",
})
_SWITCH_REGISTRY_MODES = frozenset({"none", "insert", "update"})
_SWITCH_RECEIPT_KEYS = frozenset({"runner_id", "existed", "pre_name", "pre_sha256"})
_SWITCH_REGISTRY_KEYS = frozenset({"expected", "previous"})
_TX_ID_RE = re.compile(r"[0-9a-f]{32}")
_SHA256_HEX_RE = re.compile(r"[0-9a-f]{64}")


def blocked_all_switch_statuses() -> dict[str, str]:
    """Return a fail-closed switch status map marking every managed venv group blocked."""
    return {g: "blocked" for g in sorted(_MANAGED_VENV_GROUPS)}
_CHUNK_BYTES = 262_144
_MAX_UV_BYTES = 80 * 1024 * 1024
_MAX_DEFORMER_SRC_BYTES = 100 * 1024 * 1024
_MAX_STEM_FISSION_SRC_BYTES = 10 * 1024 * 1024
_UV_META = "uv.json"
_DOWNLOAD_TIMEOUT_S = 120.0
_DOWNLOAD_MAX_STALLED_ATTEMPTS = 4
_DOWNLOAD_MAX_TOTAL_ATTEMPTS = 16
_DOWNLOAD_RETRY_BACKOFF_S: tuple[float, ...] = (1.0, 2.0, 4.0, 8.0)
_RETRYABLE_HTTP_CODES = frozenset({408, 425, 429, 500, 502, 503, 504})
_CONTENT_RANGE_RE = re.compile(r"^bytes\s+(\d+)-(\d+)/(\d+|\*)$", re.IGNORECASE)


class _RetryFromZeroError(Exception):
    """Internal signal to discard a partial download and restart cleanly from byte 0."""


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


def _pinned_checkpoints(spec: dict[str, Any]) -> list[tuple[Path, int | None, str]]:
    """(path, published size when pinned, SHA-256) of every weights file this runner needs."""
    if spec["kind"] == "deformer":
        name, sha = spec["checkpoint"]
        return [(_checkpoints_dir() / name, None, sha)]
    if spec["kind"] == "stem-fission":
        return [(_checkpoints_dir() / spec["venv_group"] / name, size, sha) for name, size, sha in spec["checkpoints"]]
    return []


def _checkpoint_arg(spec: dict[str, Any]) -> Path | None:
    """What the runner's command line names: DeFormer's one file, or the folder holding Stem Fission's files."""
    files = _pinned_checkpoints(spec)
    if not files:
        return None
    return files[0][0].parent if spec["kind"] == "stem-fission" else files[0][0]


def _checkpoint_file_ok(path: Path, size: int | None) -> bool:
    if _os.is_link(path.parent) or _os.is_link(path) or not path.is_file():
        return False
    return size is None or path.stat().st_size == size


def _default_args(spec: dict[str, Any], checkpoint_path: Path | None) -> list[str]:
    if spec["kind"] == "deformer":
        assert checkpoint_path is not None
        return ["--ckpt", str(checkpoint_path), "--format", "wav", "{input}", "-o", "{output_dir}"]
    if spec["kind"] == "stem-fission":
        assert checkpoint_path is not None
        return ["--weights-dir", str(checkpoint_path), "--model", spec["sf_model"], "--mode", spec["sf_mode"],
                "--quality", spec["sf_quality"], "--channels", "{channels}", "--sample-rate", "{sample_rate}",
                "--device", "auto", "{input}", "--output-dir", "{output_dir}"]
    if spec["id"] == "audio-separator":
        return ["--output_format", "WAV", "--output_dir", "{output_dir}", "{input}"]
    if spec["id"] == "demucs-cli":
        # the model named, not left to the CLI's default: the weights' terms (#327) are the ones shown here
        return ["-n", "htdemucs", "-o", "{output_dir}", "{input}"]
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


def _owned_receipt(runner_id: str, data: Any) -> dict[str, Any] | None:
    """Return ``data`` only if it is a receipt dict matching ``runner_id`` and its managed ``venv_group``."""
    spec = _RUNNERS_BY_ID.get(runner_id)
    if spec is None or not isinstance(data, dict):
        return None
    if data.get("id") != runner_id or data.get("venv_group") != spec["venv_group"]:
        return None
    return data


def _read_receipt(runner_id: str) -> dict[str, Any] | None:
    path = _receipt_path(runner_id)
    if _os.probe_path(path) != "file":
        return None
    try:
        data = read_json(path)
    except (OSError, ValueError):
        return None
    return _owned_receipt(runner_id, data)


def _read_owned_receipt_strict(runner_id: str, *, group: str) -> dict[str, Any] | None:
    """Strict receipt read for install/switch: return None only when genuinely missing, corrupt JSON,
    or clearly owned by another runner; raise ProjectError on link or filesystem probe/read errors."""
    path = _receipt_path(runner_id)
    kind = _os.probe_path(path)
    if kind == "missing":
        return None
    if kind == "link":
        raise ProjectError(tr("심볼릭 링크는 다룰 수 없어요: {path}", path=path))
    if kind != "file":
        raise ProjectError(tr(_SWITCH_BLOCKED_MSG, group=group))
    try:
        data = read_json(path)
    except ValueError:
        return None
    except OSError as exc:
        raise ProjectError(tr(_SWITCH_BLOCKED_MSG, group=group)) from exc
    return _owned_receipt(runner_id, data)


def _group_accelerators_strict(group: str) -> set[str]:
    """Return normalized installed accelerators recorded by readable receipts sharing ``group``;
    raise ProjectError if any managed receipt in ``group`` is a link or cannot be probed/read."""
    accels: set[str] = set()
    for mrid in sorted(_MANAGED_RUNNER_IDS_BY_GROUP[group]):
        data = _read_owned_receipt_strict(mrid, group=group)
        if data is not None:
            raw = str(data.get("accelerator") or "").strip().lower()
            accels.add(raw or "cpu")
    return accels


def _path_inside(path: Path, root: Path) -> bool:
    try:
        return path.expanduser().resolve(strict=False).is_relative_to(root.resolve(strict=False))
    except (OSError, RuntimeError, ValueError):
        return False


def _is_managed_entry(entry: dict[str, Any] | None, receipt: dict[str, Any] | None) -> bool:
    """A registry entry AfterTake's installer owns: it has a receipt recording the exact executable this entry runs.
    Anything else in `stem_runners.json` — even another path inside `runners_root()` — is preserved."""
    if not isinstance(entry, dict) or not isinstance(receipt, dict):
        return False
    exe = str(entry.get("executable") or "").strip()
    rec_exe = str(receipt.get("executable") or "").strip()
    return bool(exe and rec_exe and exe == rec_exe)


def _registry_by_id() -> dict[str, dict[str, Any]]:
    try:
        return {r["id"]: r for r in stems_custom.load_runners()}
    except ProjectError:
        return {}


def _choose_registered_id(rid: str, receipt: dict[str, Any] | None, registry: dict[str, dict[str, Any]]) -> str:
    """The registry ID a managed install writes: the receipt's earlier one or `rid` when that entry is free or
    already ours, else `managed-<rid>` (then `-2`, `-3`, …) so a preset the user registered by hand survives."""
    candidates: list[str] = []
    prior = str(receipt.get("registered_id") or "").strip().lower() if isinstance(receipt, dict) else ""
    if prior and stems_custom.RUNNER_ID_RE.match(prior):
        candidates.append(prior)
    candidates.append(rid)
    base = f"managed-{rid}"[:56]
    candidates.append(base)
    candidates.extend(f"{base}-{n}" for n in range(2, 100))
    for cand in candidates:
        entry = registry.get(cand)
        if entry is None or _is_managed_entry(entry, receipt):
            return cand
    raise ProjectError(tr("외부 러너를 등록할 빈 ID를 찾지 못했어요: {id}", id=rid))


def managed_tier_for_executable(executable: str | Path) -> str | None:
    """The licence tier of the managed runner whose isolated environment holds `executable` (its entrypoint or
    the venv's own Python), or None. A runner renamed or re-registered under another ID still carries its
    weights' terms: stems_custom records this tier explicitly, so `commercial_cleared` cannot lift it."""
    try:
        venvs = _venvs_dir()
    except ProjectError:
        return None
    path = Path(executable)
    tiers = [spec["license_tier"] for spec in MANAGED_RUNNERS if _path_inside(path, venvs / spec["venv_group"])]
    if not tiers:
        return None
    from .models import most_restrictive_tier

    return most_restrictive_tier(tiers, default="unverified")


def _detect_system_executable(entrypoint: str) -> str | None:
    found = shutil.which(entrypoint)
    if found:
        return found
    home = Path.home()
    if os.name == "nt":
        cand = home / ".local" / "bin" / f"{entrypoint}.exe"
        if not _os.is_link(cand) and cand.is_file():
            return str(cand)
        return None
    for base in (home / ".local" / "bin", Path("/opt/homebrew/bin"), Path("/usr/local/bin")):
        cand = base / entrypoint
        if not _os.is_link(cand) and cand.is_file() and os.access(cand, os.X_OK):
            return str(cand)
    return None


def _is_macos_arm64() -> bool:
    return os.name == "posix" and os.uname().sysname == "Darwin" and platform.machine().lower() in ("arm64", "aarch64")


def _is_windows_x64() -> bool:
    return os.name == "nt" and platform.machine().lower() in ("amd64", "x86_64")


def _pinned_uv_spec() -> tuple[str, str, str, str] | None:
    if _is_macos_arm64():
        return (UV_MAC_ARM64_URL, UV_MAC_ARM64_SHA256, "tar", "uv")
    if _is_windows_x64():
        return (UV_WIN_X64_URL, UV_WIN_X64_SHA256, "zip", "uv.exe")
    return None


def _remove_file(path: Path) -> None:
    if not _os.unlink(path, tries=20, wait=0.05):
        path.unlink()


def _check_cancel(cancel_check: Callable[[], bool] | None) -> None:
    if cancel_check is not None and cancel_check():
        raise StemsCancelled()


def _sweep_stale_tmps(folder: Path, prefix: str) -> int:
    """Remove `<prefix><pid>.tmp` files a stopped download or copy left behind (its process gone, or this one)."""
    if _os.is_link(folder) or not folder.is_dir():
        return 0
    removed = 0
    try:
        entries = list(folder.iterdir())
    except OSError:
        return 0
    for entry in entries:
        name = entry.name
        if not (name.startswith(prefix) and name.endswith(".tmp")):
            continue
        middle = name[len(prefix):-len(".tmp")]
        try:
            pid = int(middle)
        except ValueError:
            pid = 0
        if pid > 0 and pid != os.getpid() and _os.pid_alive(pid):
            continue
        if _os.is_link(entry) or entry.is_file():
            try:
                if _os.unlink(entry):
                    removed += 1
            except OSError:
                pass
    return removed


def _sha256_file(path: Path, cancel_check: Callable[[], bool] | None = None) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as f:
        while chunk := f.read(4 * _CHUNK_BYTES):
            _check_cancel(cancel_check)
            digest.update(chunk)
    return digest.hexdigest()


def _wait_before_retry(
    delay_s: float,
    cancel_check: Callable[[], bool] | None,
    sleep_fn: Callable[[float], None] = time.sleep,
) -> None:
    remaining = max(0.0, delay_s)
    while remaining > 0:
        _check_cancel(cancel_check)
        step = min(0.1, remaining)
        sleep_fn(step)
        _check_cancel(cancel_check)
        remaining -= step


def _iter_causes(exc: BaseException):
    seen: set[int] = set()
    stack: list[BaseException] = [exc]
    while stack:
        cur = stack.pop()
        cid = id(cur)
        if cid in seen:
            continue
        seen.add(cid)
        yield cur
        if isinstance(cur, urllib.error.URLError) and isinstance(cur.reason, BaseException):
            stack.append(cur.reason)
        if isinstance(cur.__cause__, BaseException):
            stack.append(cur.__cause__)
        if isinstance(cur.__context__, BaseException):
            stack.append(cur.__context__)


def _is_disk_full(exc: BaseException) -> bool:
    return any(
        isinstance(e, OSError)
        and (getattr(e, "errno", None) == errno.ENOSPC or getattr(e, "winerror", None) in (112, 39))
        for e in _iter_causes(exc)
    )


def _is_ssl_cert_error(exc: BaseException) -> bool:
    return any(
        isinstance(e, ssl.SSLCertVerificationError)
        or (isinstance(e, ssl.SSLError) and "CERTIFICATE_VERIFY_FAILED" in str(e).upper())
        for e in _iter_causes(exc)
    )


def _is_timeout_error(exc: BaseException) -> bool:
    return (
        any(
            isinstance(e, (TimeoutError, socket.timeout))
            or (isinstance(e, ssl.SSLError) and "timed out" in str(e).lower())
            for e in _iter_causes(exc)
        )
        or "timed out" in str(exc).lower()
    )


def _is_dns_error(exc: BaseException) -> bool:
    return any(isinstance(e, socket.gaierror) for e in _iter_causes(exc))


def _parse_retry_after(headers: Any) -> float | None:
    if headers is None or not hasattr(headers, "get"):
        return None
    raw = headers.get("Retry-After")
    if not raw:
        return None
    try:
        secs = float(str(raw).strip())
    except ValueError:
        return None
    if secs <= 0:
        return None
    return min(15.0, max(0.5, secs))


def _friendly_download_error(exc: BaseException, name: str, *, disk_phase: bool = False) -> ProjectError:
    if _is_disk_full(exc):
        return ProjectError(
            tr("저장 공간이 부족해 {name} 파일을 내려받지 못했어요. 디스크 여유 공간을 확보한 뒤 다시 시도해 주세요.", name=name)
        )
    if disk_phase:
        return ProjectError(tr("{name} 파일을 저장하지 못했어요. 폴더 권한이나 저장 공간을 확인해 주세요.", name=name))
    if _is_ssl_cert_error(exc):
        return ProjectError(
            tr("보안 연결(SSL) 인증서를 확인하지 못해 {name} 파일을 내려받지 못했어요. 시스템 날짜·시간이나 네트워크 보안 설정을 확인해 주세요.", name=name)
        )
    if isinstance(exc, urllib.error.HTTPError):
        if exc.code in (408, 504):
            return ProjectError(
                tr("{name} 내려받기가 시간 초과로 중단됐어요. 네트워크 상태를 확인한 뒤 다시 시도해 주세요.", name=name)
            )
        if exc.code == 429:
            return ProjectError(
                tr("다운로드 서버 요청이 몰려 {name} 파일을 잠시 받을 수 없어요 (HTTP {code}). 잠시 후 다시 시도해 주세요.", name=name, code=exc.code)
            )
        if exc.code in _RETRYABLE_HTTP_CODES:
            return ProjectError(
                tr("다운로드 서버 응답이 불안정해 {name} 파일을 받지 못했어요 (HTTP {code}). 잠시 후 다시 시도해 주세요.", name=name, code=exc.code)
            )
        return ProjectError(
            tr("다운로드 서버에서 {name} 파일을 찾거나 접근할 수 없어요 (HTTP {code}). 잠시 후 다시 시도해 주세요.", name=name, code=exc.code)
        )
    if _is_timeout_error(exc):
        return ProjectError(
            tr("{name} 내려받기가 시간 초과로 중단됐어요. 네트워크 상태를 확인한 뒤 다시 시도해 주세요.", name=name)
        )
    if _is_dns_error(exc):
        return ProjectError(
            tr("다운로드 서버 주소를 찾지 못해 {name} 파일을 내려받지 못했어요. 인터넷 연결이나 DNS 설정을 확인해 주세요.", name=name)
        )
    return ProjectError(
        tr("네트워크 연결이 끊겨 {name} 파일을 끝까지 내려받지 못했어요. 인터넷 연결을 확인한 뒤 다시 시도해 주세요.", name=name)
    )


def _unlink_disk(path: Path, name: str) -> None:
    try:
        _os.unlink(path)
    except OSError as exc:
        raise _friendly_download_error(exc, name, disk_phase=True) from exc


_ANSI_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
_UV_PKG_RE = re.compile(r"^(?:downloading|downloaded)\s+([A-Za-z0-9._-]+)", re.IGNORECASE)
_HTTP_CODE_RE = re.compile(
    r"(?:\bhttp(?:\s+status(?:\s+client|\s+server)?\s+error)?\s*(?:\(|:\s*)?|\bstatus(?:\s+code)?\s*:?\s*)([45]\d{2})\b",
    re.IGNORECASE,
)


def _localized_uv_progress(line: str) -> str | None:
    """Return a friendly localized progress message for recognized installer output, or None for raw diagnostics."""
    stripped = _ANSI_RE.sub("", line).strip()
    if not stripped:
        return None
    low = stripped.lower()
    if "retrying" in low or (
        low.startswith("warning:")
        and any(m in low for m in ("timed out", "timeout", "failed to", "connection", "network"))
    ):
        return tr("패키지 다운로드 응답이 지연돼 다시 시도하고 있어요…")
    if low.startswith(("error:", "caused by:", "traceback")) or "timed out" in low:
        return None
    pkg_match = _UV_PKG_RE.match(stripped)
    if pkg_match:
        return tr("패키지 내려받는 중… ({pkg})", pkg=pkg_match.group(1))
    if low.startswith(("downloading ", "downloaded ")):
        return tr("패키지 내려받는 중…")
    if low.startswith(("resolving ", "resolved ")):
        return tr("필요한 패키지 버전을 확인하는 중…")
    if low.startswith(("building ", "built ", "preparing ")):
        return tr("패키지를 이 컴퓨터에 맞게 빌드하는 중…")
    if low.startswith(("installing ", "installed ")):
        return tr("격리 가상환경에 패키지 설치하는 중…")
    return None


def _classify_uv_failure(tail: deque[str], rc: int) -> ProjectError:
    """Classify terminal subprocess output into a localized, actionable error without leaking raw English."""
    lines = [_ANSI_RE.sub("", ln).strip() for ln in tail if ln.strip()]
    error_idx = -1
    for idx, ln in enumerate(lines):
        low = ln.lower()
        if low.startswith(("error:", "× ")):
            error_idx = idx
    focus = lines[error_idx:] if error_idx >= 0 else lines
    joined = "\n".join(focus).lower()
    if any(m in joined for m in ("no space left on device", "not enough space on the disk", "os error 28", "os error 112", "errno 28")):
        return ProjectError(
            tr("저장 공간이 부족해 외부 러너 패키지를 설치하지 못했어요. 디스크 여유 공간을 확보한 뒤 다시 시도해 주세요.")
        )
    if any(m in joined for m in ("invalid active developer path", "xcode-select --install", 'unable to find utility "clang"', "cc: command not found")):
        return ProjectError(
            tr("패키지 빌드에 필요한 Xcode Command Line Tools를 찾지 못했어요. 터미널에서 xcode-select --install을 실행한 뒤 다시 시도해 주세요.")
        )
    if any(m in joined for m in ("certificate_verify_failed", "certificate verify failed", "invalid peer certificate", "unknownissuer", "certificateerror", "ssl:")):
        return ProjectError(
            tr("보안 연결(SSL) 인증서를 확인하지 못해 외부 러너 패키지를 설치하지 못했어요. 시스템 날짜·시간이나 네트워크 보안 설정을 확인해 주세요.")
        )
    if any(m in joined for m in ("permission denied", "access is denied", "operation not permitted", "read-only file system", "os error 13", "os error 5", "os error 30")):
        return ProjectError(
            tr("파일 접근 권한이 없거나 읽기 전용 폴더여서 외부 러너 패키지를 설치하지 못했어요. 폴더 권한을 확인한 뒤 다시 시도해 주세요.")
        )
    code_match = _HTTP_CODE_RE.search(joined)
    if code_match:
        code = int(code_match.group(1))
        if code == 429:
            return ProjectError(
                tr("패키지 서버 요청이 몰려 잠시 설치할 수 없어요 (HTTP {code}). 잠시 후 다시 시도해 주세요.", code=code)
            )
        if code in (401, 403, 404, 410):
            return ProjectError(
                tr("패키지 서버에서 파일을 찾거나 접근할 수 없어요 (HTTP {code}). 잠시 후 다시 시도해 주세요.", code=code)
            )
        return ProjectError(
            tr("패키지 서버 응답이 불안정해 설치하지 못했어요 (HTTP {code}). 잠시 후 다시 시도해 주세요.", code=code)
        )
    if any(m in joined for m in ("temporary failure in name resolution", "nodename nor servname", "name or service not known", "dns error", "failed to lookup address", "getaddrinfo")):
        return ProjectError(
            tr("패키지 서버 주소를 찾지 못해 설치하지 못했어요. 인터넷 연결이나 DNS 설정을 확인해 주세요.")
        )
    if any(m in joined for m in ("operation timed out", "network timeout", "timed out", "deadline has elapsed", "connection reset", "connection refused", "connection aborted", "network is unreachable", "broken pipe", "unexpected eof", "incomplete message")):
        return ProjectError(
            tr("패키지를 내려받는 중 네트워크 연결이 불안정하거나 시간이 초과됐어요. 인터넷 연결을 확인한 뒤 다시 시도해 주세요.")
        )
    if any(m in joined for m in ("failed to build", "build backend")):
        return ProjectError(
            tr("외부 러너 패키지를 빌드하지 못했어요. 개발 도구와 네트워크 상태를 확인한 뒤 다시 시도해 주세요.")
        )
    return ProjectError(
        tr("외부 러너 패키지를 설치하지 못했어요 (종료 코드 {code}). 네트워크와 저장 공간을 확인한 뒤 다시 시도해 주세요.", code=rc)
    )


def _download_verified(
    url: str,
    dest: Path,
    *,
    expected_sha256: str | None = None,
    max_bytes: int | None = None,
    log: Callable[[str], None] = print,
    cancel_check: Callable[[], bool] | None = None,
    timeout_s: float = _DOWNLOAD_TIMEOUT_S,
    max_attempts: int = _DOWNLOAD_MAX_STALLED_ATTEMPTS,
    retry_sleep: Callable[[float], None] = time.sleep,
) -> Path:
    if not url.startswith("https://"):
        raise ProjectError(tr("보안되지 않은 다운로드 주소는 사용할 수 없어요: {url}", url=url))
    _ensure_no_symlink(dest)
    try:
        dest.parent.mkdir(parents=True, exist_ok=True)
    except OSError as exc:
        raise _friendly_download_error(exc, dest.name, disk_phase=True) from exc
    _sweep_stale_tmps(dest.parent, f".{dest.name}.")
    tmp = dest.with_name(f".{dest.name}.{os.getpid()}.tmp")
    _ensure_no_symlink(tmp)
    _unlink_disk(tmp, dest.name)

    max_total = _DOWNLOAD_MAX_TOTAL_ATTEMPTS
    max_stalled = min(max_total, max(1, int(max_attempts)))
    stalled_attempts = 0
    total_attempts = 0
    known_total = 0
    last_reported = 0.0

    try:
        while True:
            _check_cancel(cancel_check)
            _ensure_no_symlink(dest)
            _ensure_no_symlink(tmp)
            total_attempts += 1
            try:
                offset = tmp.stat().st_size if tmp.is_file() else 0
            except OSError as exc:
                raise _friendly_download_error(exc, dest.name, disk_phase=True) from exc
            attempt_start = offset
            headers = {"User-Agent": "AfterTake/0.2"}
            if offset > 0:
                headers["Range"] = f"bytes={offset}-"
            req = urllib.request.Request(url, headers=headers)
            retry_exc: BaseException | None = None
            retry_after: float | None = None
            completed = False

            try:
                with urllib.request.urlopen(req, timeout=timeout_s) as resp:
                    status = getattr(resp, "status", None) or (resp.getcode() if hasattr(resp, "getcode") else 200) or 200
                    if offset == 0 and status == 206:
                        known_total = 0
                        raise _RetryFromZeroError("Unsolicited 206 response")
                    if offset > 0 and status == 206:
                        content_range = str(resp.headers.get("Content-Range") or "").strip()
                        match = _CONTENT_RANGE_RE.match(content_range)
                        if not match or int(match.group(1)) != offset or int(match.group(2)) < offset:
                            _unlink_disk(tmp, dest.name)
                            known_total = 0
                            raise _RetryFromZeroError("Content-Range mismatch")
                        range_start = int(match.group(1))
                        range_end = int(match.group(2))
                        range_len = range_end - range_start + 1
                        range_end_total = range_end + 1
                        cl = resp.headers.get("Content-Length")
                        if cl is not None:
                            cl_s = str(cl).strip()
                            if not cl_s.isdigit() or int(cl_s) != range_len:
                                _unlink_disk(tmp, dest.name)
                                known_total = 0
                                raise _RetryFromZeroError("206 Content-Length mismatch")
                        total_str = match.group(3)
                        if total_str == "*":
                            if (known_total == 0 and expected_sha256 is None) or (known_total > 0 and range_end_total > known_total):
                                _unlink_disk(tmp, dest.name)
                                known_total = 0
                                raise _RetryFromZeroError("Unverifiable or oversized 206/*")
                            expected_total = known_total
                        else:
                            total_val = int(total_str)
                            if total_val < range_end_total or (known_total > 0 and total_val != known_total):
                                _unlink_disk(tmp, dest.name)
                                known_total = 0
                                raise _RetryFromZeroError("Contradictory 206 total")
                            known_total = total_val
                            expected_total = total_val
                        slice_target = range_end_total
                        file_mode = "ab"
                        received = offset
                    else:
                        file_mode = "wb"
                        received = 0
                        cl = resp.headers.get("Content-Length")
                        cl_s = str(cl).strip() if cl is not None else ""
                        expected_total = int(cl_s) if cl_s.isdigit() else 0
                        known_total = expected_total
                        slice_target = expected_total

                    if max_bytes is not None and max(expected_total, slice_target) > max_bytes:
                        raise ProjectError(tr("내려받은 파일이 허용 크기를 넘었어요: {name}", name=dest.name))

                    out = None
                    try:
                        out = open(tmp, file_mode)
                    except OSError as exc:
                        raise _friendly_download_error(exc, dest.name, disk_phase=True) from exc
                    try:
                        while True:
                            _check_cancel(cancel_check)
                            chunk = resp.read(_CHUNK_BYTES)
                            if not chunk:
                                break
                            received += len(chunk)
                            if max_bytes is not None and received > max_bytes:
                                raise ProjectError(tr("내려받은 파일이 허용 크기를 넘었어요: {name}", name=dest.name))
                            if (offset > 0 and status == 206 and received > slice_target) or (
                                known_total > 0 and received > known_total
                            ):
                                with contextlib.suppress(OSError):
                                    out.close()
                                out = None
                                _unlink_disk(tmp, dest.name)
                                known_total = 0
                                raise _RetryFromZeroError("206 body exceeded Content-Range")
                            try:
                                out.write(chunk)
                            except OSError as exc:
                                raise _friendly_download_error(exc, dest.name, disk_phase=True) from exc
                            now = time.monotonic()
                            if now - last_reported >= 0.6:
                                mb = f"{received / (1024 * 1024):.1f}"
                                if expected_total > 0:
                                    pct = min(100, int(received * 100 / expected_total))
                                    log(tr("{name} 내려받는 중… {pct}% ({mb} MB)", name=dest.name, pct=pct, mb=mb))
                                else:
                                    log(tr("{name} 내려받는 중… {mb} MB", name=dest.name, mb=mb))
                                last_reported = now
                        try:
                            out.flush()
                            out.close()
                        except OSError as exc:
                            out = None
                            raise _friendly_download_error(exc, dest.name, disk_phase=True) from exc
                        out = None
                    finally:
                        if out is not None:
                            with contextlib.suppress(OSError):
                                out.close()
                    if slice_target > 0 and received < slice_target:
                        raise http.client.IncompleteRead(b"", slice_target - received)
                    if expected_total > 0 and received < expected_total:
                        raise http.client.IncompleteRead(b"", expected_total - received)
                    completed = True
            except (StemsCancelled, ProjectError):
                raise
            except urllib.error.HTTPError as exc:
                try:
                    if exc.code == 416 and offset > 0:
                        try:
                            complete_match = (
                                expected_sha256 is not None
                                and (max_bytes is None or offset <= max_bytes)
                                and tmp.is_file()
                                and _sha256_file(tmp, cancel_check) == expected_sha256.lower()
                            )
                        except OSError as disk_exc:
                            raise _friendly_download_error(disk_exc, dest.name, disk_phase=True) from disk_exc
                        if complete_match:
                            try:
                                _os.replace(tmp, dest)
                            except OSError as disk_exc:
                                raise _friendly_download_error(disk_exc, dest.name, disk_phase=True) from disk_exc
                            return dest
                        _unlink_disk(tmp, dest.name)
                        known_total = 0
                        retry_exc = _RetryFromZeroError("HTTP 416 Range Not Satisfiable")
                    elif exc.code not in _RETRYABLE_HTTP_CODES:
                        raise _friendly_download_error(exc, dest.name) from exc
                    else:
                        retry_after = _parse_retry_after(exc.headers)
                        retry_exc = exc
                finally:
                    with contextlib.suppress(Exception):
                        exc.close()
            except (urllib.error.URLError, http.client.HTTPException, ssl.SSLError, TimeoutError, OSError, _RetryFromZeroError) as exc:
                if _is_disk_full(exc) or _is_ssl_cert_error(exc):
                    raise _friendly_download_error(exc, dest.name) from exc
                retry_exc = exc

            if completed:
                try:
                    actual = _sha256_file(tmp, cancel_check)
                except OSError as exc:
                    raise _friendly_download_error(exc, dest.name, disk_phase=True) from exc
                if expected_sha256 is not None and actual != expected_sha256.lower():
                    raise ProjectError(
                        tr("파일 무결성 검사에 실패했어요 ({name}): 예상 {exp}, 실제 {got}",
                           name=dest.name, exp=expected_sha256[:12], got=actual[:12])
                    )
                try:
                    _os.replace(tmp, dest)
                except OSError as exc:
                    raise _friendly_download_error(exc, dest.name, disk_phase=True) from exc
                return dest

            assert retry_exc is not None
            try:
                now_size = tmp.stat().st_size if tmp.is_file() else 0
            except OSError as exc:
                raise _friendly_download_error(exc, dest.name, disk_phase=True) from exc
            made_progress = now_size > attempt_start and not isinstance(retry_exc, _RetryFromZeroError)
            if made_progress:
                stalled_attempts = 0
            else:
                stalled_attempts += 1
            if stalled_attempts >= max_stalled or total_attempts >= max_total:
                raise _friendly_download_error(retry_exc, dest.name) from retry_exc

            backoff_idx = min(max(0, stalled_attempts - 1), len(_DOWNLOAD_RETRY_BACKOFF_S) - 1)
            delay = retry_after if retry_after is not None else _DOWNLOAD_RETRY_BACKOFF_S[backoff_idx]
            if now_size > 0:
                mb = f"{now_size / (1024 * 1024):.1f}"
                log(tr("{name} 연결이 끊겨 이어서 다시 받아요… ({mb} MB 받음)", name=dest.name, mb=mb))
            else:
                log(tr("{name} 응답이 지연돼 다시 시도해요… ({attempt}/{total})",
                       name=dest.name, attempt=stalled_attempts + 1, total=max_stalled))
            _wait_before_retry(delay, cancel_check, retry_sleep)
    except BaseException:
        with contextlib.suppress(OSError):
            _os.unlink(tmp)
        raise


def _safe_extract_tar(archive_path: Path, dest_dir: Path) -> Path:
    """Safely extract a tar archive, rejecting absolute paths, traversal, links, and special files."""
    _ensure_no_symlink(archive_path)
    _ensure_no_symlink(dest_dir)
    try:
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
    except ProjectError:
        raise
    except OSError as exc:
        if _is_disk_full(exc):
            raise ProjectError(
                tr("저장 공간이 부족해 압축 파일을 풀지 못했어요 ({name}). 디스크 여유 공간을 확보한 뒤 다시 시도해 주세요.",
                   name=archive_path.name)
            ) from exc
        raise ProjectError(tr("압축 파일을 풀지 못했어요 ({name}). 다시 시도해 주세요.", name=archive_path.name)) from exc
    except (tarfile.TarError, EOFError) as exc:
        raise ProjectError(tr("압축 파일을 풀지 못했어요 ({name}). 다시 시도해 주세요.", name=archive_path.name)) from exc
    return dest_dir


def _safe_extract_zip(
    archive_path: Path,
    dest_dir: Path,
    *,
    max_uncompressed_bytes: int = _MAX_UV_EXTRACT_BYTES,
) -> Path:
    """Safely extract a zip archive, rejecting absolute paths, drive letters, traversal, links, and zip bombs."""
    _ensure_no_symlink(archive_path)
    _ensure_no_symlink(dest_dir)
    try:
        dest_dir.mkdir(parents=True, exist_ok=True)
        dest_resolved = dest_dir.resolve()
        with zipfile.ZipFile(archive_path, mode="r") as zf:
            members = zf.infolist()
            if not members:
                raise ProjectError(tr("압축 파일이 비어 있어요: {name}", name=archive_path.name))
            declared_total = 0
            for info in members:
                unix_mode = (info.external_attr >> 16) & 0xFFFF
                if unix_mode and (
                    stat.S_ISLNK(unix_mode)
                    or stat.S_ISCHR(unix_mode)
                    or stat.S_ISBLK(unix_mode)
                    or stat.S_ISFIFO(unix_mode)
                    or stat.S_ISSOCK(unix_mode)
                ):
                    raise ProjectError(tr("압축 파일에 허용되지 않는 항목이 있어요: {name}", name=info.filename))
                raw_name = getattr(info, "orig_filename", info.filename)
                name = info.filename
                if (
                    not name
                    or not raw_name
                    or "\x00" in raw_name
                    or name.startswith("/")
                    or raw_name.startswith("/")
                    or "\\" in raw_name
                    or "\\" in name
                    or ":" in raw_name
                    or ":" in name
                ):
                    raise ProjectError(tr("압축 파일에 안전하지 않은 경로가 있어요: {name}", name=raw_name or name))
                parts = Path(name).parts
                if ".." in parts:
                    raise ProjectError(tr("압축 파일에 안전하지 않은 경로가 있어요: {name}", name=name))
                target = (dest_dir / name).resolve()
                if target != dest_resolved and not target.is_relative_to(dest_resolved):
                    raise ProjectError(tr("압축 파일에 안전하지 않은 경로가 있어요: {name}", name=name))
                if not info.is_dir():
                    declared_total += max(0, int(info.file_size))
                    if declared_total > max_uncompressed_bytes:
                        raise ProjectError(tr("내려받은 파일이 허용 크기를 넘었어요: {name}", name=archive_path.name))
            written_bytes = 0
            for info in members:
                target = dest_dir / info.filename
                if info.is_dir():
                    target.mkdir(parents=True, exist_ok=True)
                else:
                    target.parent.mkdir(parents=True, exist_ok=True)
                    with zf.open(info, "r") as src, open(target, "wb") as out:
                        while chunk := src.read(_CHUNK_BYTES):
                            written_bytes += len(chunk)
                            if written_bytes > max_uncompressed_bytes:
                                raise ProjectError(
                                    tr("내려받은 파일이 허용 크기를 넘었어요: {name}", name=archive_path.name)
                                )
                            out.write(chunk)
                    unix_mode = (info.external_attr >> 16) & 0xFFFF
                    mode = 0o755 if (target.suffix.lower() == ".exe" or (unix_mode & 0o111)) else 0o644
                    _os.publish_mode(target, mode)
    except ProjectError:
        raise
    except OSError as exc:
        if _is_disk_full(exc):
            raise ProjectError(
                tr("저장 공간이 부족해 압축 파일을 풀지 못했어요 ({name}). 디스크 여유 공간을 확보한 뒤 다시 시도해 주세요.",
                   name=archive_path.name)
            ) from exc
        raise ProjectError(tr("압축 파일을 풀지 못했어요 ({name}). 다시 시도해 주세요.", name=archive_path.name)) from exc
    except (zipfile.BadZipFile, zipfile.LargeZipFile, EOFError, RuntimeError) as exc:
        raise ProjectError(tr("압축 파일을 풀지 못했어요 ({name}). 다시 시도해 주세요.", name=archive_path.name)) from exc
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
    """Run one installer step in its own process group, streaming its lines to `log`. Any way out of here but a
    normal exit (a cancel, the app's SIGTERM raising StemsCancelled, a timeout) stops and reaps the whole tree."""
    proc = None
    reader: threading.Thread | None = None
    tail: deque[str] = deque(maxlen=60)
    last_logged: str | None = None
    rc: int | None = None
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

    def _reader(stream) -> None:
        try:
            while raw := stream.readline(8192):
                line = raw.decode("utf-8", errors="replace").rstrip("\r\n")
                if line:
                    _push(("line", line))
        except (OSError, ValueError):
            pass
        finally:
            _push(("eof", None))

    try:
        # a SIGTERM between the child's start and `proc` being set would leave the child with nothing to stop it
        with _os.defer_terminate():
            proc = _os.popen_tree(
                argv,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                stdin=subprocess.DEVNULL,
                cwd=str(cwd) if cwd is not None else None,
                env=env,
            )
        assert proc.stdout is not None
        reader = threading.Thread(target=_reader, args=(proc.stdout,), daemon=True)
        reader.start()
        deadline = time.monotonic() + timeout_s
        eof = False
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
                    msg = _localized_uv_progress(text)
                    if msg is not None and msg != last_logged:
                        last_logged = msg
                        log(msg)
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
                            msg = _localized_uv_progress(text)
                            if msg is not None and msg != last_logged:
                                last_logged = msg
                                log(msg)
                    except queue.Empty:
                        break
                _os.terminate_tree(proc)   # a grandchild still holding the pipe
                break
        reader.join(timeout=1.0)
    except BaseException:
        if proc is not None:
            _os.terminate_tree(proc)
        if reader is not None:
            reader.join(timeout=1.0)
        raise
    finally:
        if proc is not None:
            _os.close_tree(proc)
            if proc.stdout is not None:
                try:
                    proc.stdout.close()
                except OSError:
                    pass
    if rc != 0:
        raise _classify_uv_failure(tail, rc)


def _clean_installer_env() -> dict[str, str]:
    env = dict(os.environ)
    for key in ("PYTHONPATH", "PYTHONHOME", "VIRTUAL_ENV", "PYTHONNOUSERSITE", "PYTHONDONTWRITEBYTECODE"):
        env.pop(key, None)
    tdir = tools_root()
    py_dir = tdir / "python"
    cache_dir = (tdir / "uv-cache") if os.environ.get("AFTERTAKE_RUNNER_ROOT", "").strip() else (_os.user_cache_dir() / "uv-cache")
    _ensure_no_symlink(py_dir)
    _ensure_no_symlink(cache_dir)
    env["UV_PYTHON_INSTALL_DIR"] = str(py_dir)
    env["UV_CACHE_DIR"] = str(cache_dir)
    env["PYTHONUTF8"] = "1"
    env.setdefault("UV_HTTP_TIMEOUT", "120")
    env.setdefault("UV_HTTP_RETRIES", "5")
    # the pins and the cutoff are in the command line: no uv.toml and no setting that changes what resolves may
    # move them (a package index the user's network needs, UV_INDEX_URL and the like, is left as it is)
    env["UV_NO_CONFIG"] = "1"
    for key in ("UV_EXCLUDE_NEWER", "UV_PYTHON", "UV_PRERELEASE", "UV_RESOLUTION", "UV_OVERRIDE",
                "UV_CONSTRAINT", "UV_PYTHON_PREFERENCE", "UV_SYSTEM_PYTHON", "UV_PYTHON_DOWNLOADS",
                "UV_TORCH_BACKEND"):
        env.pop(key, None)
    return env


def runner_accelerator_info(
    *,
    platform: str | None = None,
    env=None,
    gpu_detector: Callable[[], dict[str, Any] | None] | None = None,
) -> dict[str, Any]:
    """Select the accelerator backend for managed stem runners on this machine.

    Respects ``AFTERTAKE_RUNNER_DEVICE=cpu|cuda`` overrides. On Windows, detects NVIDIA GPUs via
    ``_os.detect_nvidia_gpu`` so installs pick PyTorch ``cu128`` wheels automatically when available.
    """
    plat = sys.platform if platform is None else platform
    environ = os.environ if env is None else env
    override = str(environ.get("AFTERTAKE_RUNNER_DEVICE") or "").strip().lower()
    if override == "cpu":
        return {"accelerator": "cpu", "cuda_tag": None, "gpu_name": None}
    if plat == "win32":
        gpu = _os.detect_nvidia_gpu(platform=plat, env=environ) if gpu_detector is None else gpu_detector()
        if gpu is not None:
            return {
                "accelerator": "cuda",
                "cuda_tag": PYTORCH_CUDA_TAG,
                "gpu_name": str(gpu.get("name") or "") or None,
            }
        if override == "cuda":
            return {
                "accelerator": "cuda",
                "cuda_tag": PYTORCH_CUDA_TAG,
                "gpu_name": None,
            }
        return {"accelerator": "cpu", "cuda_tag": None, "gpu_name": None}
    if plat == "darwin" and _os.apple_silicon(plat):
        return {"accelerator": "mps", "cuda_tag": None, "gpu_name": None}
    return {"accelerator": "cpu", "cuda_tag": None, "gpu_name": None}


def _uv_torch_flags(accel: dict[str, Any]) -> list[str]:
    if accel.get("accelerator") != "cuda":
        return []
    tag = str(accel.get("cuda_tag") or PYTORCH_CUDA_TAG)
    return ["--torch-backend", tag, *_CUDA_EXCLUDE_OVERRIDES]


def _runner_pypi_spec(spec: dict[str, Any], accel: dict[str, Any]) -> str:
    if spec["id"] == "audio-separator" and accel.get("accelerator") == "cuda":
        return f"audio-separator[gpu]=={AUDIO_SEPARATOR_VERSION}"
    return str(spec["pypi_spec"])


_TORCH_CUDA_LOCAL_RE = re.compile(r"^cu\d+$", re.IGNORECASE)


def _parse_torch_accel(version: str | None) -> str | None:
    """Classify a PEP 440 torch version as ``"cpu"``, ``"cuda:<tag>"``, or ``None`` (missing/unrecognized)."""
    if not isinstance(version, str):
        return None
    raw = version.strip()
    if not raw:
        return None
    if "+" not in raw:
        return "cpu"
    pub, _, local = raw.partition("+")
    if not pub or "+" in local:
        return None
    low = local.lower()
    if low == "cpu":
        return "cpu"
    if _TORCH_CUDA_LOCAL_RE.fullmatch(low):
        return f"cuda:{low}"
    return None


def _detect_venv_torch_accel(uv: Path, venv_py: Path, env: dict[str, str]) -> str | None:
    """Inspect the installed ``torch`` version in ``venv_py``; returns ``"cuda:<tag>"``, ``"cpu"``, or ``None``."""
    freeze = _capture([str(uv), "pip", "freeze", "--python", str(venv_py)], env)
    if not freeze:
        return None
    for line in freeze.splitlines():
        name, sep, version = line.strip().partition("==")
        if sep and name.lower() == "torch" and version:
            return _parse_torch_accel(version)
    return None


def _switch_journal_path(group: str) -> Path:
    return _venvs_dir() / f".{group}.switch.json"


def _strict_unlink(path: Path) -> bool:
    """Return True only when ``path`` is confirmed missing via ``_os.probe_path`` after ``_os.unlink``."""
    try:
        if not _os.unlink(path):
            return False
    except OSError:
        return False
    return _os.probe_path(path) == "missing"


def _parse_switch_journal(group: str, data: Any) -> dict[str, Any] | None:
    """Strictly validate a schema v2 switch transaction journal for a known managed venv group."""
    if group not in _MANAGED_VENV_GROUPS or not isinstance(data, dict):
        return None
    if set(data.keys()) != _SWITCH_JOURNAL_KEYS:
        return None
    if type(data.get("schema_version")) is not int or data.get("schema_version") != _SWITCH_JOURNAL_SCHEMA:
        return None
    if data.get("venv_group") != group:
        return None
    tx_id = data.get("tx_id")
    if not isinstance(tx_id, str) or not _TX_ID_RE.fullmatch(tx_id):
        return None
    pid = data.get("pid")
    if type(pid) is not int or pid <= 0:
        return None
    committed = data.get("committed")
    if type(committed) is not bool:
        return None
    backup_name = data.get("backup_name")
    if backup_name is not None:
        if (
            not isinstance(backup_name, str)
            or not re.fullmatch(rf"\.{re.escape(group)}\.bak-{pid}-{re.escape(tx_id)}", backup_name)
        ):
            return None
    raw_receipts = data.get("receipts")
    if not isinstance(raw_receipts, list):
        return None
    allowed_rids = _MANAGED_RUNNER_IDS_BY_GROUP[group]
    seen_rids: set[str] = set()
    parsed_receipts: list[dict[str, Any]] = []
    for idx, item in enumerate(raw_receipts):
        if not isinstance(item, dict) or set(item.keys()) != _SWITCH_RECEIPT_KEYS:
            return None
        item_rid = item.get("runner_id")
        if not isinstance(item_rid, str) or item_rid not in allowed_rids or item_rid in seen_rids:
            return None
        seen_rids.add(item_rid)
        existed = item.get("existed")
        if type(existed) is not bool:
            return None
        if idx >= 1 and not existed:
            return None
        pre_name = item.get("pre_name")
        pre_sha = item.get("pre_sha256")
        if existed:
            if (
                not isinstance(pre_name, str)
                or not re.fullmatch(rf"\.{re.escape(item_rid)}\.json\.pre-{pid}-{re.escape(tx_id)}\.tmp", pre_name)
                or not isinstance(pre_sha, str)
                or not _SHA256_HEX_RE.fullmatch(pre_sha)
            ):
                return None
        elif pre_name is not None or pre_sha is not None:
            return None
        parsed_receipts.append({
            "runner_id": item_rid,
            "existed": existed,
            "pre_name": pre_name,
            "pre_sha256": pre_sha,
        })
    reg_mode = data.get("registry_mode")
    if not isinstance(reg_mode, str) or reg_mode not in _SWITCH_REGISTRY_MODES:
        return None
    raw_registry = data.get("registry")
    if committed and (reg_mode != "none" or raw_registry is not None or len(parsed_receipts) < 1):
        return None
    if not committed and not parsed_receipts and (reg_mode != "none" or raw_registry is not None or backup_name is None):
        return None
    if not committed and len(parsed_receipts) >= 1:
        if reg_mode == "none" and (raw_registry is not None or not parsed_receipts[0]["existed"]):
            return None
        if reg_mode in ("insert", "update") and raw_registry is None:
            return None
    parsed_registry: dict[str, Any] | None = None
    if raw_registry is not None:
        if not isinstance(raw_registry, dict) or set(raw_registry.keys()) != _SWITCH_REGISTRY_KEYS:
            return None
        expected_raw = raw_registry.get("expected")
        prev_raw = raw_registry.get("previous")
        if not isinstance(expected_raw, dict):
            return None
        try:
            expected_clean = stems_custom.validate_runner(expected_raw)
        except (ProjectError, ValueError, TypeError, OverflowError):
            return None
        if expected_clean != expected_raw:
            return None
        prev_clean: dict[str, Any] | None = None
        if prev_raw is not None:
            if not isinstance(prev_raw, dict):
                return None
            try:
                prev_clean = stems_custom.validate_runner(prev_raw)
            except (ProjectError, ValueError, TypeError, OverflowError):
                return None
            if (
                prev_clean != prev_raw
                or prev_clean["id"] != expected_clean["id"]
                or expected_clean == prev_clean
            ):
                return None
        if reg_mode == "insert" and prev_clean is not None:
            return None
        if reg_mode == "update" and (prev_clean is None or not parsed_receipts[0]["existed"]):
            return None
        parsed_registry = {"expected": expected_clean, "previous": prev_clean}
    return {
        "schema_version": _SWITCH_JOURNAL_SCHEMA,
        "venv_group": group,
        "tx_id": tx_id,
        "pid": pid,
        "committed": committed,
        "backup_name": backup_name,
        "receipts": parsed_receipts,
        "registry_mode": reg_mode,
        "registry": parsed_registry,
    }


def _recover_interrupted_switch_locked(group: str) -> str:
    """Recover an interrupted venv switch for ``group`` (caller holds ``.install.lock``).

    Returns ``"none"``, ``"recovered"``, or ``"blocked"``. Never checks PID liveness because holding
    ``.install.lock`` guarantees exclusive ownership (eliminating PID reuse races).
    """
    if group not in _MANAGED_VENV_GROUPS:
        return "none"
    try:
        vdir = _venvs_dir()
    except (OSError, ProjectError):
        return "blocked"
    vdir_kind = _os.probe_path(vdir)
    if vdir_kind == "missing":
        return "none"
    if vdir_kind != "dir":
        return "blocked"
    journal_p = _switch_journal_path(group)
    jkind = _os.probe_path(journal_p)
    if jkind == "missing":
        return "none"
    if jkind != "file":
        return "blocked"
    try:
        raw = read_json(journal_p)
    except (OSError, ValueError):
        return "blocked"
    parsed = _parse_switch_journal(group, raw)
    if parsed is None:
        return "blocked"

    # Preflight every referenced path, backup checksum, and registry ownership BEFORE any mutation.
    backup_name = parsed["backup_name"]
    bak = (vdir / backup_name) if backup_name is not None else None
    venv_dir = vdir / group
    if bak is not None:
        if _os.probe_path(bak) not in ("dir", "missing"):
            return "blocked"
        if _os.probe_path(venv_dir) in ("link", "error"):
            return "blocked"

    receipts = parsed["receipts"]
    rdir: Path | None = None
    if receipts:
        try:
            rdir = _receipts_dir()
        except (OSError, ProjectError):
            return "blocked"
        rdir_kind = _os.probe_path(rdir)
        if rdir_kind not in ("dir", "missing"):
            return "blocked"
        if rdir_kind == "missing" and not parsed["committed"] and any(item["existed"] for item in receipts):
            return "blocked"
        for item in receipts:
            target_p = rdir / f"{item['runner_id']}.json"
            target_kind = _os.probe_path(target_p)
            if target_kind not in ("file", "missing"):
                return "blocked"
            if item["existed"]:
                pre_p = rdir / item["pre_name"]
                pre_kind = _os.probe_path(pre_p)
                if pre_kind not in ("file", "missing"):
                    return "blocked"
                if pre_kind == "file":
                    try:
                        if _sha256_file(pre_p) != item["pre_sha256"]:
                            return "blocked"
                    except OSError:
                        return "blocked"
                elif not parsed["committed"]:
                    if target_kind != "file":
                        return "blocked"
                    try:
                        if _sha256_file(target_p) != item["pre_sha256"]:
                            return "blocked"
                    except OSError:
                        return "blocked"

    reg = parsed["registry"]
    reg_mode = parsed["registry_mode"]
    if not parsed["committed"] and receipts:
        assert rdir is not None
        primary_rcpt = receipts[0]
        primary_rid = primary_rcpt["runner_id"]
        primary_spec = _RUNNERS_BY_ID[primary_rid]
        want_exe = str(_venv_entrypoint(vdir / group, primary_spec["entrypoint"]))
        prior_rec: dict[str, Any] | None = None
        if primary_rcpt["existed"]:
            pre_primary = rdir / primary_rcpt["pre_name"]
            prior_src = pre_primary if _os.probe_path(pre_primary) == "file" else (rdir / f"{primary_rid}.json")
            try:
                loaded = read_json(prior_src)
            except (OSError, ValueError):
                loaded = None
            prior_rec = _owned_receipt(primary_rid, loaded)
        if reg_mode == "none":
            if (
                not primary_rcpt["existed"]
                or prior_rec is None
                or str(prior_rec.get("executable") or "").strip() != want_exe
            ):
                return "blocked"
        elif reg_mode == "update":
            if reg is None or reg["previous"] is None or not primary_rcpt["existed"] or prior_rec is None:
                return "blocked"
            reg_expected = reg["expected"]
            reg_prev = reg["previous"]
            prior_reg_id = str(prior_rec.get("registered_id") or primary_rid).strip().lower()
            prior_exe = str(prior_rec.get("executable") or "").strip()
            if (
                not prior_exe
                or prior_exe == want_exe
                or reg_prev["id"] != prior_reg_id
                or reg_expected["id"] != prior_reg_id
                or str(reg_prev.get("executable") or "").strip() != prior_exe
                or {**reg_prev, "executable": want_exe} != reg_expected
            ):
                return "blocked"
        elif reg_mode == "insert":
            if reg is None or reg["previous"] is not None:
                return "blocked"
            reg_expected = reg["expected"]
            if str(reg_expected.get("executable") or "").strip() != want_exe:
                return "blocked"
            if reg_expected["id"] not in _candidate_registered_ids(primary_rid, prior_rec):
                return "blocked"
            try:
                want_ckpt = _checkpoint_arg(primary_spec)
            except (OSError, ProjectError):
                return "blocked"
            allowed_names = {primary_spec["name"], *_messages.TABLE.get(primary_spec["name"], {}).values()}
            if (
                reg_expected.get("name") not in allowed_names
                or reg_expected.get("args") != _default_args(primary_spec, want_ckpt)
                or reg_expected.get("commercial_cleared") is not False
                or reg_expected.get("terms_url") != primary_spec["terms_url"]
                or reg_expected.get("sample_locked") != primary_spec["sample_locked"]
                or reg_expected.get("timeout_seconds") != int(primary_spec.get("default_timeout_seconds", stems_custom.DEFAULT_TIMEOUT))
            ):
                return "blocked"
        else:
            return "blocked"

    if parsed["committed"]:
        if rdir is not None:
            for item in receipts:
                if item["existed"]:
                    pre_p = rdir / item["pre_name"]
                    pk = _os.probe_path(pre_p)
                    if pk == "error" or (pk != "missing" and not _strict_unlink(pre_p)):
                        return "blocked"
        if bak is not None:
            bk = _os.probe_path(bak)
            if bk == "dir":
                try:
                    _os.remove_tree(bak)
                except OSError:
                    return "blocked"
                if _os.probe_path(bak) != "missing":
                    return "blocked"
            elif bk != "missing":
                return "blocked"
        jk = _os.probe_path(journal_p)
        if jk == "error" or (jk != "missing" and not _strict_unlink(journal_p)):
            return "blocked"
        return "recovered"

    # Uncommitted transaction: roll back receipts (zero extra writes), registry, then venv, then unlink journal.
    if rdir is not None:
        for item in reversed(receipts):
            target_p = rdir / f"{item['runner_id']}.json"
            if item["existed"]:
                pre_p = rdir / item["pre_name"]
                pk = _os.probe_path(pre_p)
                if pk == "file":
                    try:
                        _os.replace(pre_p, target_p)
                    except OSError:
                        return "blocked"
                    if _os.probe_path(pre_p) != "missing" or _os.probe_path(target_p) != "file":
                        return "blocked"
                elif pk != "missing":
                    return "blocked"
            else:
                tk = _os.probe_path(target_p)
                if tk == "error" or (tk != "missing" and not _strict_unlink(target_p)):
                    return "blocked"

    if reg is not None:
        try:
            stems_custom.rollback_managed_runner(reg["expected"], reg["previous"])
        except (OSError, ProjectError):
            return "blocked"

    if bak is not None:
        bk = _os.probe_path(bak)
        if bk == "dir":
            vk = _os.probe_path(venv_dir)
            try:
                if vk == "dir":
                    _os.remove_tree(venv_dir)
                    if _os.probe_path(venv_dir) != "missing":
                        return "blocked"
                elif vk in ("file", "other"):
                    if not _strict_unlink(venv_dir):
                        return "blocked"
                elif vk != "missing":
                    return "blocked"
                _os.rename(bak, venv_dir)
            except OSError:
                return "blocked"
            if _os.probe_path(bak) != "missing" or _os.probe_path(venv_dir) != "dir":
                return "blocked"
        elif bk != "missing":
            return "blocked"

    jk = _os.probe_path(journal_p)
    if jk == "error" or (jk != "missing" and not _strict_unlink(journal_p)):
        return "blocked"
    return "recovered"


def recover_interrupted_runner_switches() -> dict[str, str]:
    """Check and recover switch journals strictly for known managed venv groups."""
    groups = sorted(_MANAGED_VENV_GROUPS)
    try:
        vdir = _venvs_dir()
    except (OSError, ProjectError):
        return blocked_all_switch_statuses()
    vdir_kind = _os.probe_path(vdir)
    if vdir_kind == "missing":
        return {g: "none" for g in groups}
    if vdir_kind != "dir":
        return blocked_all_switch_statuses()
    pending = [
        g for g in groups
        if _os.probe_path(_switch_journal_path(g)) != "missing"
    ]
    if not pending:
        return {g: "none" for g in groups}
    pending_set = set(pending)
    try:
        root = runners_root()
        lock_path = root / ".install.lock"
        _ensure_no_symlink(lock_path)
        with file_lock(lock_path):
            return {g: _recover_interrupted_switch_locked(g) for g in groups}
    except (OSError, ProjectError):
        return {g: ("blocked" if g in pending_set else "none") for g in groups}


def assert_runner_not_blocked_by_switch(
    statuses: dict[str, str],
    runner_id: str,
    *,
    executable: str | None = None,
    resolved_executable: str | None = None,
    runner_missing: bool = False,
) -> None:
    """Refuse running a runner tied to a managed venv group whose interrupted switch is still blocked."""
    blocked = [g for g, st in statuses.items() if st == "blocked"]
    if not blocked:
        return
    rid = (runner_id or "").strip().lower()
    if runner_missing:
        for group in blocked:
            if rid in _MANAGED_RUNNER_IDS_BY_GROUP[group]:
                raise ProjectError(tr(_SWITCH_BLOCKED_MSG, group=group))
            for mrid in _MANAGED_RUNNER_IDS_BY_GROUP[group]:
                try:
                    rec = _read_receipt(mrid)
                except (OSError, ProjectError):
                    continue
                if isinstance(rec, dict) and str(rec.get("registered_id") or "").strip().lower() == rid:
                    raise ProjectError(tr(_SWITCH_BLOCKED_MSG, group=group))
            try:
                jp = _switch_journal_path(group)
                if _os.probe_path(jp) == "file":
                    jdata = read_json(jp)
                    if isinstance(jdata, dict) and isinstance(jdata.get("registry"), dict):
                        jreg = jdata["registry"]
                        for key in ("expected", "previous"):
                            ent = jreg.get(key)
                            if isinstance(ent, dict) and str(ent.get("id") or "").strip().lower() == rid:
                                raise ProjectError(tr(_SWITCH_BLOCKED_MSG, group=group))
            except (OSError, ValueError, ProjectError) as exc:
                if str(exc) == tr(_SWITCH_BLOCKED_MSG, group=group):
                    raise
        return

    exe_candidates = [e.strip() for e in (executable, resolved_executable) if e and e.strip()]
    for group in blocked:
        try:
            group_dir = _venvs_dir() / group
        except ProjectError:
            if rid in _MANAGED_RUNNER_IDS_BY_GROUP[group]:
                raise ProjectError(tr(_SWITCH_BLOCKED_MSG, group=group))
            group_dir = None
        if group_dir is not None:
            for cand in exe_candidates:
                if _path_inside(Path(cand), group_dir):
                    raise ProjectError(tr(_SWITCH_BLOCKED_MSG, group=group))
        try:
            jp = _switch_journal_path(group)
            if _os.probe_path(jp) == "file":
                jdata = read_json(jp)
                if isinstance(jdata, dict) and isinstance(jdata.get("registry"), dict):
                    jreg = jdata["registry"]
                    for key in ("expected", "previous"):
                        ent = jreg.get(key)
                        if (
                            isinstance(ent, dict)
                            and str(ent.get("id") or "").strip().lower() == rid
                            and str(ent.get("executable") or "").strip() in exe_candidates
                        ):
                            raise ProjectError(tr(_SWITCH_BLOCKED_MSG, group=group))
        except (OSError, ValueError, ProjectError) as exc:
            if str(exc) == tr(_SWITCH_BLOCKED_MSG, group=group):
                raise
        for mrid in _MANAGED_RUNNER_IDS_BY_GROUP[group]:
            try:
                rec = _read_receipt(mrid)
            except (OSError, ProjectError):
                continue
            if (
                isinstance(rec, dict)
                and str(rec.get("registered_id") or "").strip().lower() == rid
                and str(rec.get("executable") or "").strip() in exe_candidates
            ):
                raise ProjectError(tr(_SWITCH_BLOCKED_MSG, group=group))


def _candidate_registered_ids(rid: str, receipt: dict[str, Any] | None) -> list[str]:
    candidates: list[str] = []
    prior = str(receipt.get("registered_id") or "").strip().lower() if isinstance(receipt, dict) else ""
    if prior and stems_custom.RUNNER_ID_RE.match(prior):
        candidates.append(prior)
    if rid not in candidates:
        candidates.append(rid)
    base = f"managed-{rid}"[:56]
    if base not in candidates:
        candidates.append(base)
    candidates.extend(f"{base}-{n}" for n in range(2, 100) if f"{base}-{n}" not in candidates)
    return candidates


def _group_accelerators(group: str) -> set[str]:
    """Return normalized installed accelerators recorded by readable receipts sharing ``group``."""
    accels: set[str] = set()
    try:
        rdir = _receipts_dir()
    except ProjectError:
        return accels
    if not rdir.is_dir():
        return accels
    for p in rdir.glob("*.json"):
        if _os.is_link(p):
            continue
        try:
            data = read_json(p)
        except (OSError, ValueError):
            continue
        if isinstance(data, dict) and data.get("venv_group") == group:
            raw = str(data.get("accelerator") or "").strip().lower()
            accels.add(raw or "cpu")
    return accels


def _managed_uv_ok(local_tool: Path, *, expected_archive_sha256: str | None = None) -> bool:
    """`tools/uv` (or `tools/uv.exe`) is the pinned release this installer put there: the version, archive hash,
    and binary SHA-256 recorded beside it when it was unpacked from the checked archive still match."""
    meta_path = local_tool.with_name(_UV_META)
    if _os.is_link(local_tool) or _os.is_link(meta_path) or not local_tool.is_file() or not meta_path.is_file():
        return False
    try:
        meta = read_json(meta_path)
    except (OSError, ValueError):
        return False
    if not isinstance(meta, dict) or meta.get("version") != UV_VERSION or not os.access(local_tool, os.X_OK):
        return False
    if expected_archive_sha256 is not None and meta.get("archive_sha256") != expected_archive_sha256:
        return False
    try:
        return _sha256_file(local_tool) == str(meta.get("sha256") or "")
    except OSError:
        return False


def ensure_uv(*, log: Callable[[str], None] = print, cancel_check: Callable[[], bool] | None = None) -> Path:
    """The `uv` that installs runners. `AFTERTAKE_UV` when set; on Apple silicon and Windows x64 always the pinned
    release in `tools_root()` (downloaded and SHA-256 checked when missing or changed), never an ambient PATH /
    Homebrew uv of another version; elsewhere (no pinned build) the uv found on PATH."""
    env_uv = os.environ.get("AFTERTAKE_UV", "").strip()
    if env_uv:
        cand = Path(env_uv).expanduser()
        if cand.is_file() and os.access(cand, os.X_OK):
            return cand
        raise ProjectError(tr("AFTERTAKE_UV가 가리키는 uv 실행 파일이 없어요: {path}", path=cand))
    tdir = tools_root()
    pinned = _pinned_uv_spec()
    if pinned is None:
        uv_name = "uv.exe" if os.name == "nt" else "uv"
        local_tool = tdir / uv_name
        _ensure_no_symlink(local_tool)
        found = shutil.which("uv")
        if found:
            return Path(found)
        home = Path.home()
        for cand in (home / ".local" / "bin" / uv_name, local_tool):
            if not _os.is_link(cand) and cand.is_file() and os.access(cand, os.X_OK):
                return cand
        raise ProjectError(tr("uv를 찾지 못했어요. 먼저 uv를 설치한 뒤 다시 시도해 주세요."))
    url, archive_sha, archive_kind, bin_name = pinned
    local_tool = tdir / bin_name
    _ensure_no_symlink(local_tool)
    if _managed_uv_ok(local_tool, expected_archive_sha256=archive_sha):
        return local_tool
    log(tr("uv {version} 도구를 내려받는 중…", version=UV_VERSION))
    tdir.mkdir(parents=True, exist_ok=True)
    _sweep_stale_tmps(tdir, f".{bin_name}.")
    with tempfile.TemporaryDirectory(prefix="aftertake-uv-", ignore_cleanup_errors=True) as tmp_s:
        tmp_dir = Path(tmp_s)
        archive = tmp_dir / ("uv.zip" if archive_kind == "zip" else "uv.tar.gz")
        _download_verified(
            url,
            archive,
            expected_sha256=archive_sha,
            max_bytes=_MAX_UV_BYTES,
            log=log,
            cancel_check=cancel_check,
        )
        extract_dir = tmp_dir / "extract"
        extracted = _safe_extract_zip(archive, extract_dir) if archive_kind == "zip" else _safe_extract_tar(archive, extract_dir)
        uv_bin = next(
            (p for p in extracted.rglob("*") if p.name.lower() == bin_name.lower() and p.is_file() and not _os.is_link(p)),
            None,
        )
        if uv_bin is None:
            raise ProjectError(tr("내려받은 uv 압축 파일에서 실행 파일을 찾지 못했어요."))
        tmp_dst = local_tool.with_name(f".{bin_name}.{os.getpid()}.tmp")
        _ensure_no_symlink(tmp_dst)
        try:
            shutil.copy2(uv_bin, tmp_dst)
            _os.publish_mode(tmp_dst, 0o755)
            with _os.defer_terminate():
                _os.replace(tmp_dst, local_tool)
                write_json(local_tool.with_name(_UV_META), {
                    "version": UV_VERSION,
                    "archive_sha256": archive_sha,
                    "sha256": _sha256_file(local_tool),
                })
        except BaseException:
            _os.unlink(tmp_dst)
            raise
    return local_tool


def _capture(argv: list[str], env: dict[str, str]) -> str | None:
    """A short command's output (a version, a freeze), or None when it cannot be had: for the receipt only."""
    try:
        r = _os.run(argv, capture_output=True, text=True, timeout=60, env=env, stdin=subprocess.DEVNULL)
    except (OSError, subprocess.SubprocessError, ValueError):
        return None
    if r.returncode != 0:
        return None
    return (r.stdout or "").strip()


def _resolved_versions(uv: Path, venv_py: Path, env: dict[str, str]) -> dict[str, Any]:
    out: dict[str, Any] = {}
    uv_out = _capture([str(uv), "--version"], env)
    if uv_out:
        out["uv_version"] = uv_out.split()[1] if uv_out.startswith("uv ") and len(uv_out.split()) > 1 else uv_out
    py_out = _capture([str(venv_py), "-c", "import platform; print(platform.python_version())"], env)
    if py_out:
        out["python_version"] = py_out.splitlines()[-1].strip()
    freeze = _capture([str(uv), "pip", "freeze", "--python", str(venv_py)], env)
    if freeze:
        pkgs: dict[str, str] = {}
        for line in freeze.splitlines():
            name, sep, version = line.strip().partition("==")
            if sep and name and version:
                pkgs[name.lower()] = version
        if pkgs:
            out["packages"] = pkgs
    return out


def _group_owners(group: str, *, exclude: str | None = None) -> tuple[bool, bool]:
    """(another runner's readable receipt uses the venv group, a receipt that may use it is unreadable)."""
    used = False
    unsure = False
    try:
        rdir = _receipts_dir()
    except ProjectError:
        return False, True
    if not rdir.is_dir():
        return False, False
    for p in rdir.glob("*.json"):
        if p.stem == exclude:
            continue
        known = _RUNNERS_BY_ID.get(p.stem)
        if _os.is_link(p):
            unsure = unsure or known is None or known["venv_group"] == group
            continue
        try:
            data = read_json(p)
        except (OSError, ValueError):
            data = None
        if isinstance(data, dict) and isinstance(data.get("venv_group"), str):
            used = used or data["venv_group"] == group
        elif known is None or known["venv_group"] == group:
            unsure = True   # a corrupt or foreign receipt: assume it still needs the shared venv
    return used, unsure


def _checkpoint_leftovers(ckpt_path: Path) -> bool:
    cdir = ckpt_path.parent
    if _os.is_link(cdir) or not cdir.is_dir():
        return False
    prefix = f".{ckpt_path.name}."
    return any(p.name.startswith(prefix) and p.name.endswith(".tmp") for p in cdir.iterdir())


def list_managed_runners() -> list[dict[str, Any]]:
    """Return managed external runner catalog entries with current install/registration status.

    `partial`: something of this runner is on disk (its venv, checkpoint, a half-downloaded `.tmp`, a broken
    receipt) without a complete install: the app offers 복구·재설치 / 잔여 파일 정리 for it.
    """
    try:
        switch_statuses = recover_interrupted_runner_switches()
    except (OSError, ProjectError):
        switch_statuses = blocked_all_switch_statuses()
    allow_nc = nc_runner_install_enabled()
    registry = _registry_by_id()
    avail = runner_accelerator_info()
    out: list[dict[str, Any]] = []
    for spec in MANAGED_RUNNERS:
        if spec["non_commercial_only"] and not allow_nc:
            continue
        rid = spec["id"]
        receipt_path = _receipt_path(rid)
        receipt_present = receipt_path.exists() or _os.is_link(receipt_path)
        receipt = _read_receipt(rid)
        venv_dir = _venvs_dir() / spec["venv_group"]
        exe_path = _venv_entrypoint(venv_dir, spec["entrypoint"])
        exe_ok = not _os.is_link(venv_dir) and not _os.is_link(exe_path) and exe_path.is_file()
        ckpt_path = _checkpoint_arg(spec)
        ckpts = _pinned_checkpoints(spec)
        ckpt_ok = all(_checkpoint_file_ok(p, size) for p, size, _ in ckpts)
        ckpt_present = any(p.exists() or _os.is_link(p) for p, _, _ in ckpts)
        tmp_left = any(_checkpoint_leftovers(p) for p, _, _ in ckpts)
        installed = receipt is not None and exe_ok and ckpt_ok
        partial = False
        if switch_statuses.get(spec["venv_group"]) == "blocked":
            installed = False
            partial = True
        elif not installed:
            other_owner, _ = _group_owners(spec["venv_group"], exclude=rid)
            venv_left = (venv_dir.exists() or _os.is_link(venv_dir)) and not other_owner
            partial = receipt_present or ckpt_present or tmp_left or venv_left
        installed_bytes = 0
        if installed:
            installed_bytes += _dir_size(venv_dir) + sum(_dir_size(p) for p, _, _ in ckpts)
        registered_id: str | None = None
        if receipt is not None:
            reg_id = str(receipt.get("registered_id") or rid)
            if _is_managed_entry(registry.get(reg_id), receipt):
                registered_id = reg_id
        sys_exe = _detect_system_executable(spec["entrypoint"])
        installed_accel = (
            (str(receipt.get("accelerator") or "").strip().lower() or ("mps" if _os.apple_silicon() else "cpu"))
            if (installed and receipt is not None)
            else None
        )
        gpu_name = (
            (receipt.get("gpu_name") if (installed and receipt and receipt.get("gpu_name")) else None)
            or avail["gpu_name"]
        )
        approx_size_mb = (
            _CUDA_APPROX_SIZE_MB.get(rid, spec["approx_size_mb"])
            if avail["accelerator"] == "cuda"
            else spec["approx_size_mb"]
        )
        out.append({
            "id": rid,
            "name": tr(spec["name"]),
            "stems_label": tr(spec["stems_label"]),
            "code_license": spec["code_license"],
            "weights_license": tr(spec["weights_license"]),
            "license_tier": spec["license_tier"],
            "non_commercial_only": bool(spec["non_commercial_only"]),
            "approx_size_mb": int(approx_size_mb),
            "venv_group": spec["venv_group"],
            "entrypoint": spec["entrypoint"],
            "terms_url": spec["terms_url"],
            "source_url": spec["source_url"],
            "summary": tr(spec["summary"]),
            "sample_locked": spec["sample_locked"],
            "installed": installed,
            "partial": partial,
            "registered": registered_id is not None,
            "registered_id": registered_id,
            "executable": str(exe_path) if installed else None,
            "checkpoint_path": str(ckpt_path) if (installed and ckpt_path is not None) else None,
            "checkpoints": [str(p) for p, _, _ in ckpts] if installed else [],
            "default_args": _default_args(spec, ckpt_path),
            "installed_bytes": installed_bytes,
            "installed_at": receipt.get("installed_at") if (installed and receipt) else None,
            "system_executable": sys_exe,
            "accelerator": installed_accel,
            "available_accelerator": avail["accelerator"],
            "gpu_name": gpu_name,
        })
    return out


def build_stem_fission_wrapper_wheel(dest_dir: Path) -> Path:
    """Pack `_stem_fission_wrapper.py` as the one-module wheel `aftertake_stem_fission` (PEP 427).

    Written here by hand, so installing it needs no build backend and no network, on macOS and Windows alike.
    """
    dist = f"aftertake_stem_fission-{_STEM_FISSION_WRAPPER_VERSION}"
    info = f"{dist}.dist-info"
    files: list[tuple[str, bytes]] = [
        ("aftertake_stem_fission.py", Path(__file__).with_name("_stem_fission_wrapper.py").read_bytes()),
        (f"{info}/METADATA", (
            "Metadata-Version: 2.1\n"
            "Name: aftertake-stem-fission\n"
            f"Version: {_STEM_FISSION_WRAPPER_VERSION}\n"
            "Summary: AfterTake's offline command line around Stem Fission\n"
            "License: MIT\n"
            "Requires-Python: >=3.12\n"
        ).encode("utf-8")),
        (f"{info}/WHEEL", (
            "Wheel-Version: 1.0\nGenerator: aftertake\nRoot-Is-Purelib: true\nTag: py3-none-any\n"
        ).encode("utf-8")),
        (f"{info}/entry_points.txt", b"[console_scripts]\naftertake-stem-fission = aftertake_stem_fission:main\n"),
    ]
    record = "".join(
        f"{name},sha256={base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b'=').decode('ascii')},{len(data)}\n"
        for name, data in files
    )
    files.append((f"{info}/RECORD", f"{record}{info}/RECORD,,\n".encode("utf-8")))
    wheel = dest_dir / f"{dist}-py3-none-any.whl"
    with zipfile.ZipFile(wheel, "w", zipfile.ZIP_DEFLATED) as zf:
        for name, data in files:
            entry = zipfile.ZipInfo(name)                # its fixed 1980 date keeps the wheel the same every time
            entry.compress_type = zipfile.ZIP_DEFLATED
            entry.external_attr = (stat.S_IFREG | 0o644) << 16
            zf.writestr(entry, data)
    return wheel


def _install_stem_fission(
    spec: dict[str, Any],
    *,
    uv: Path,
    venv_py: Path,
    uv_flags: list[str],
    env: dict[str, str],
    log: Callable[[str], None],
    cancel_check: Callable[[], bool] | None,
) -> Path:
    """Install Stem Fission, our wrapper, the two licence notices and this runner's checkpoints; the weights folder.

    The packages are installed again even when the sibling runner already put them there: that repairs a damaged
    environment and brings both runners to this version's wrapper (uv keeps the PyTorch that already fits).
    """
    pip_install = [str(uv), "pip", "install", "--python", str(venv_py)]
    weights_dir = _checkpoints_dir() / spec["venv_group"]
    _ensure_no_symlink(weights_dir)
    weights_dir.mkdir(parents=True, exist_ok=True)

    def run(args: list[str]) -> None:
        _run_streaming([*pip_install, *args], env=env, log=log, cancel_check=cancel_check)

    log(tr("Stem Fission 실행에 필요한 패키지 설치 중… (PyTorch 포함으로 몇 분 걸릴 수 있어요)"))
    run([*uv_flags, *_STEM_FISSION_REQUIREMENTS])
    with tempfile.TemporaryDirectory(prefix="aftertake-stem-fission-", ignore_cleanup_errors=True) as tmp_s:
        tmp_dir = Path(tmp_s)
        log(tr("Stem Fission 공식 소스 내려받는 중…"))
        archive = tmp_dir / "stem-fission.tar.gz"
        _download_verified(
            STEM_FISSION_ARCHIVE_URL,
            archive,
            expected_sha256=STEM_FISSION_ARCHIVE_SHA256,
            max_bytes=_MAX_STEM_FISSION_SRC_BYTES,
            log=log,
            cancel_check=cancel_check,
        )
        roots = [p for p in _safe_extract_tar(archive, tmp_dir / "src").iterdir() if p.is_dir()]
        if len(roots) != 1 or not (roots[0] / "pyproject.toml").is_file():
            raise ProjectError(tr("Stem Fission 소스 압축 구조가 예상과 달라요."))
        for name, sha in _STEM_FISSION_LICENSES:
            notice = roots[0] / name
            if not notice.is_file() or _sha256_file(notice) != sha:
                raise ProjectError(tr("Stem Fission 라이선스 고지 파일이 예상과 달라요: {name}", name=name))
            _copy_notice(notice, weights_dir / name)
        # --exclude-newer also holds the build backend (setuptools) to the cutoff
        run(["--exclude-newer", PYPI_EXCLUDE_NEWER, "--no-deps", str(roots[0])])
        run(["--exclude-newer", PYPI_EXCLUDE_NEWER, "--no-deps", str(build_stem_fission_wrapper_wheel(tmp_dir))])

    for path, size, sha in _pinned_checkpoints(spec):
        _ensure_no_symlink(path)
        if path.is_file() and (not _checkpoint_file_ok(path, size) or _sha256_file(path, cancel_check) != sha):
            log(tr("체크포인트 무결성이 맞지 않아 다시 내려받아요: {name}", name=path.name))
            _remove_file(path)
        if not path.is_file():
            log(tr("Stem Fission 체크포인트 내려받는 중… ({name})", name=path.name))
            _download_verified(
                f"https://huggingface.co/{STEM_FISSION_HF_REPO}/resolve/{STEM_FISSION_HF_REV}/{path.name}",
                path,
                expected_sha256=sha,
                max_bytes=size,
                log=log,
                cancel_check=cancel_check,
            )
            if not _checkpoint_file_ok(path, size):
                raise ProjectError(tr("내려받은 체크포인트의 크기가 예상과 달라요: {name}", name=path.name))
    return weights_dir


def _copy_notice(src: Path, dest: Path) -> None:
    _ensure_no_symlink(dest)
    _sweep_stale_tmps(dest.parent, f".{dest.name}.")
    tmp = dest.with_name(f".{dest.name}.{os.getpid()}.tmp")
    try:
        shutil.copyfile(src, tmp)
        _os.replace(tmp, dest)
    except BaseException:
        _os.unlink(tmp)
        raise


def _remove_stem_fission_licenses(weights_dir: Path) -> None:
    """The last Stem Fission runner is gone: its notices go too, and the folder if nothing else is in it."""
    if _os.is_link(weights_dir) or not weights_dir.is_dir():
        return
    for name, _ in _STEM_FISSION_LICENSES:
        path = weights_dir / name
        if _os.is_link(path) or path.is_file():
            _remove_file(path)
        _sweep_stale_tmps(weights_dir, f".{name}.")
    with contextlib.suppress(OSError):
        weights_dir.rmdir()


def install_managed_runner(
    runner_id: str,
    *,
    accept_terms: bool,
    accept_noncommercial: bool = False,
    log: Callable[[str], None] = print,
    cancel_check: Callable[[], bool] | None = None,
) -> dict[str, Any]:
    """Install (or repair) a managed external runner into `runners_root()` and register it in `stem_runners.json`."""
    spec = _spec(runner_id)
    rid = spec["id"]
    shown_name = tr(spec["name"])
    if not accept_terms:
        raise ProjectError(tr("외부 러너의 이용 약관과 라이선스 안내에 동의해야 설치할 수 있어요."))
    if spec["non_commercial_only"]:
        if not nc_runner_install_enabled():
            raise ProjectError(tr("이 빌드에서는 비상업 전용 외부 러너 설치가 비활성화되어 있어요."))
        if not accept_noncommercial:
            raise ProjectError(tr("비상업·연구 전용 조건에 동의해야 설치할 수 있어요: {id}", id=rid))
    if spec.get("needs_build_tools") and not _os.mac_build_tools_ready():
        raise ProjectError(tr("{name}는 설치 중 일부 패키지를 소스에서 빌드해야 해요. 터미널에서 xcode-select --install로 Xcode Command Line Tools를 설치한 뒤 다시 시도해 주세요.", name=shown_name))

    root = runners_root()
    root.mkdir(parents=True, exist_ok=True)
    lock_path = root / ".install.lock"
    _ensure_no_symlink(lock_path)
    with file_lock(lock_path):
        _check_cancel(cancel_check)
        if _recover_interrupted_switch_locked(spec["venv_group"]) == "blocked":
            raise ProjectError(tr(_SWITCH_BLOCKED_MSG, group=spec["venv_group"]))
        accel = runner_accelerator_info()
        torch_flags = _uv_torch_flags(accel)
        uv = ensure_uv(log=log, cancel_check=cancel_check)
        env = _clean_installer_env()
        venv_dir = _venvs_dir() / spec["venv_group"]
        venv_dir_kind = _os.probe_path(venv_dir)
        if venv_dir_kind == "link":
            raise ProjectError(tr("심볼릭 링크는 다룰 수 없어요: {path}", path=venv_dir))
        if venv_dir_kind not in ("dir", "missing"):
            raise ProjectError(tr(_SWITCH_BLOCKED_MSG, group=spec["venv_group"]))
        venv_py = _venv_python(venv_dir)
        exe_path = _venv_entrypoint(venv_dir, spec["entrypoint"])
        _ensure_no_symlink(exe_path)
        exclude = ["--exclude-newer", PYPI_EXCLUDE_NEWER]

        prior = _read_owned_receipt_strict(rid, group=spec["venv_group"])
        prior_accels = _group_accelerators_strict(spec["venv_group"])
        target_accel = accel["accelerator"]
        want_cuda_tag = str(accel.get("cuda_tag") or PYTORCH_CUDA_TAG).lower() if target_accel == "cuda" else None
        venv_py_present = venv_dir_kind == "dir" and venv_py.is_file()
        actual_accel = _detect_venv_torch_accel(uv, venv_py, env) if venv_py_present else None
        if venv_py_present:
            if actual_accel is not None:
                if want_cuda_tag is not None:
                    needs_venv_rebuild = actual_accel != f"cuda:{want_cuda_tag}"
                else:
                    needs_venv_rebuild = actual_accel.startswith("cuda:")
            else:
                needs_venv_rebuild = bool(
                    (target_accel == "cuda" and (not prior_accels or any(a != "cuda" for a in prior_accels)))
                    or (target_accel != "cuda" and "cuda" in prior_accels)
                )
        else:
            needs_venv_rebuild = False
        venv_recreated = (not venv_py_present) or needs_venv_rebuild

        journal_p = _switch_journal_path(spec["venv_group"])
        tx_id = os.urandom(16).hex()
        tx_pid = os.getpid()
        backup_venv: Path | None = None
        journal_written = False
        pre_files_recorded_in_journal = False
        receipt_p = _receipt_path(rid)
        pre_files: list[Path] = []
        succeeded = False

        try:
            if venv_recreated:
                log(tr("격리 가상환경 만드는 중… ({group})", group=spec["venv_group"]))
                venv_dir.parent.mkdir(parents=True, exist_ok=True)
                cur_venv_kind = _os.probe_path(venv_dir)
                if cur_venv_kind == "link":
                    raise ProjectError(tr("심볼릭 링크는 다룰 수 없어요: {path}", path=venv_dir))
                if cur_venv_kind == "dir":
                    backup_name = f".{spec['venv_group']}.bak-{tx_pid}-{tx_id}"
                    candidate_bak = venv_dir.with_name(backup_name)
                    if _os.probe_path(candidate_bak) != "missing":
                        raise ProjectError(tr(_SWITCH_BLOCKED_MSG, group=spec["venv_group"]))
                    write_json(journal_p, {
                        "schema_version": _SWITCH_JOURNAL_SCHEMA,
                        "venv_group": spec["venv_group"],
                        "tx_id": tx_id,
                        "pid": tx_pid,
                        "committed": False,
                        "backup_name": backup_name,
                        "receipts": [],
                        "registry_mode": "none",
                        "registry": None,
                    })
                    journal_written = True
                    _os.rename(venv_dir, candidate_bak)
                    backup_venv = candidate_bak
                    if _os.probe_path(venv_dir) != "missing":
                        raise ProjectError(tr(_SWITCH_BLOCKED_MSG, group=spec["venv_group"]))
                elif cur_venv_kind != "missing":
                    raise ProjectError(tr(_SWITCH_BLOCKED_MSG, group=spec["venv_group"]))
                _run_streaming(
                    [str(uv), "venv", "--clear", "--python", RUNNER_PYTHON, "--python-preference", "only-managed",
                     str(venv_dir)],
                    env=env,
                    log=log,
                    cancel_check=cancel_check,
                )

            ckpt_path: Path | None = None
            ckpt_sha: str | None = None
            source_commit: str | None = None
            hf_revision: str | None = None
            if spec["kind"] == "stem-fission":
                package_spec = f"stem-fission@{STEM_FISSION_COMMIT}"
                source_commit, hf_revision = STEM_FISSION_COMMIT, STEM_FISSION_HF_REV
                ckpt_path = _install_stem_fission(
                    spec, uv=uv, venv_py=venv_py, uv_flags=[*exclude, *torch_flags], env=env,
                    log=log, cancel_check=cancel_check,
                )
            elif spec["kind"] == "deformer":
                package_spec = f"DeFormer@{DEFORMER_COMMIT}"
                source_commit, hf_revision = DEFORMER_COMMIT, DEFORMER_HF_REV
                if not exe_path.is_file():
                    log(tr("DeFormer 공식 소스 내려받는 중…"))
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
                        log(tr("DeFormer 패키지 설치 중… (PyTorch 포함으로 몇 분 걸릴 수 있어요)"))
                        _run_streaming(
                            [str(uv), "pip", "install", "--python", str(venv_py), *exclude, *torch_flags, str(roots[0])],
                            env=env,
                            log=log,
                            cancel_check=cancel_check,
                        )
                ckpt_name, ckpt_sha = spec["checkpoint"]
                ckpt_dir = _checkpoints_dir()
                ckpt_dir.mkdir(parents=True, exist_ok=True)
                ckpt_path = ckpt_dir / ckpt_name
                _ensure_no_symlink(ckpt_path)
                if ckpt_path.is_file() and _sha256_file(ckpt_path, cancel_check) != ckpt_sha:
                    log(tr("체크포인트 무결성이 맞지 않아 다시 내려받아요: {name}", name=ckpt_name))
                    _remove_file(ckpt_path)
                if not ckpt_path.is_file():
                    url = f"https://huggingface.co/{DEFORMER_HF_REPO}/resolve/{DEFORMER_HF_REV}/{ckpt_name}"
                    log(tr("DeFormer 체크포인트 내려받는 중… ({name})", name=ckpt_name))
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
                package_spec = _runner_pypi_spec(spec, accel)
                log(tr("{name} 설치 중… (몇 분 걸릴 수 있어요)", name=shown_name))
                _run_streaming(
                    [str(uv), "pip", "install", "--python", str(venv_py), *exclude, *torch_flags, package_spec],
                    env=env,
                    log=log,
                    cancel_check=cancel_check,
                )

            _ensure_no_symlink(venv_dir)
            _ensure_no_symlink(exe_path)
            if not exe_path.is_file():
                raise ProjectError(tr("설치는 끝났지만 실행 파일을 찾지 못했어요: {path}", path=exe_path))
            resolved = _resolved_versions(uv, venv_py, env)
            pkgs = resolved.get("packages") if isinstance(resolved.get("packages"), dict) else {}
            torch_ver = pkgs.get("torch")
            parsed_torch = _parse_torch_accel(torch_ver) if isinstance(torch_ver, str) else None
            if want_cuda_tag is not None:
                if parsed_torch != f"cuda:{want_cuda_tag}":
                    raise ProjectError(
                        tr("CUDA 가속 PyTorch 패키지를 확인하지 못했어요 ({ver}). 네트워크 상태를 확인한 뒤 다시 시도해 주세요.", ver=torch_ver or "missing")
                    )
            elif torch_ver is not None and parsed_torch != "cpu":
                raise ProjectError(
                    tr("CUDA 가속 PyTorch 패키지를 확인하지 못했어요 ({ver}). 네트워크 상태를 확인한 뒤 다시 시도해 주세요.", ver=torch_ver)
                )

            args = _default_args(spec, ckpt_path)
            default_raw = {
                "name": shown_name,
                "executable": str(exe_path),
                "args": args,
                "sample_locked": spec["sample_locked"],
                "terms_url": spec["terms_url"],
                "commercial_cleared": False,
                "timeout_seconds": int(spec.get("default_timeout_seconds", stems_custom.DEFAULT_TIMEOUT)),
            }
            candidate_ids = _candidate_registered_ids(rid, prior)
            prior_reg_id = str(prior.get("registered_id") or rid).strip().lower() if isinstance(prior, dict) else None
            prior_exe = str(prior.get("executable") or "").strip() if isinstance(prior, dict) else None

            # B1 / C1: pre-allocate receipt backup copies with SHA-256 BEFORE mutating any live file
            # so crash recovery and persistent-ENOSPC rollback only need os.replace() / os.unlink().
            rdir = _receipts_dir()
            rdir.mkdir(parents=True, exist_ok=True)
            _ensure_no_symlink(receipt_p)
            receipt_entries: list[dict[str, Any]] = []
            rec_kind = _os.probe_path(receipt_p)
            if rec_kind not in ("file", "missing"):
                raise ProjectError(tr(_SWITCH_BLOCKED_MSG, group=spec["venv_group"]))
            if rec_kind == "file":
                pre_primary = receipt_p.with_name(f".{rid}.json.pre-{tx_pid}-{tx_id}.tmp")
                if _os.probe_path(pre_primary) != "missing":
                    raise ProjectError(tr(_SWITCH_BLOCKED_MSG, group=spec["venv_group"]))
                shutil.copy2(receipt_p, pre_primary)
                pre_files.append(pre_primary)
                receipt_entries.append({
                    "runner_id": rid,
                    "existed": True,
                    "pre_name": pre_primary.name,
                    "pre_sha256": _sha256_file(pre_primary),
                })
            else:
                receipt_entries.append({
                    "runner_id": rid,
                    "existed": False,
                    "pre_name": None,
                    "pre_sha256": None,
                })
            sibling_plan: list[tuple[Path, Path]] = []
            if venv_recreated and _os.probe_path(rdir) == "dir":
                for sib_rid in sorted(_MANAGED_RUNNER_IDS_BY_GROUP[spec["venv_group"]]):
                    if sib_rid == rid:
                        continue
                    sib_data = _read_owned_receipt_strict(sib_rid, group=spec["venv_group"])
                    if sib_data is not None:
                        sib = _receipt_path(sib_rid)
                        pre_sib = sib.with_name(f".{sib_rid}.json.pre-{tx_pid}-{tx_id}.tmp")
                        if _os.probe_path(pre_sib) != "missing":
                            raise ProjectError(tr(_SWITCH_BLOCKED_MSG, group=spec["venv_group"]))
                        shutil.copy2(sib, pre_sib)
                        pre_files.append(pre_sib)
                        sibling_plan.append((sib, pre_sib))
                        receipt_entries.append({
                            "runner_id": sib_rid,
                            "existed": True,
                            "pre_name": pre_sib.name,
                            "pre_sha256": _sha256_file(pre_sib),
                        })

            def _record_publish_journal(clean: dict[str, Any], previous: dict[str, Any] | None, mode: str) -> None:
                nonlocal journal_written, pre_files_recorded_in_journal
                journal_p.parent.mkdir(parents=True, exist_ok=True)
                write_json(journal_p, {
                    "schema_version": _SWITCH_JOURNAL_SCHEMA,
                    "venv_group": spec["venv_group"],
                    "tx_id": tx_id,
                    "pid": tx_pid,
                    "committed": False,
                    "backup_name": backup_venv.name if backup_venv is not None else None,
                    "receipts": receipt_entries,
                    "registry_mode": mode,
                    "registry": {"expected": clean, "previous": previous} if mode != "none" else None,
                })
                journal_written = True
                pre_files_recorded_in_journal = True

            _check_cancel(cancel_check)
            with _os.defer_terminate():
                registered, previous_entry = stems_custom.upsert_managed_runner(
                    default_raw,
                    prior_id=prior_reg_id,
                    prior_executable=prior_exe,
                    candidate_ids=candidate_ids,
                    before_commit=_record_publish_journal,
                )
                if registered["id"] != rid and previous_entry is None:
                    log(tr("직접 등록한 러너 ‘{id}’는 그대로 두고 ‘{new}’로 등록해요.", id=rid, new=registered["id"]))
                receipt = {
                    "schema_version": 1,
                    "id": rid,
                    "registered_id": registered["id"],
                    "venv_group": spec["venv_group"],
                    "executable": str(exe_path),
                    "checkpoint_path": str(ckpt_path) if ckpt_path is not None else None,
                    "checkpoint_sha256": ckpt_sha,
                    "source_commit": source_commit,
                    "hf_revision": hf_revision,
                    "package_spec": package_spec,
                    "accelerator": accel["accelerator"],
                    "cuda_tag": accel["cuda_tag"],
                    "gpu_name": accel["gpu_name"],
                    "exclude_newer": PYPI_EXCLUDE_NEWER,
                    "python_request": RUNNER_PYTHON,
                    "uv_pinned": UV_VERSION,
                    **resolved,
                    "accepted_terms": True,
                    "accepted_noncommercial": bool(accept_noncommercial) if spec["non_commercial_only"] else False,
                    "installed_at": now_iso(),
                }
                if spec["kind"] == "stem-fission":
                    receipt["checkpoints"] = [
                        {"filename": name, "bytes": size, "sha256": sha} for name, size, sha in spec["checkpoints"]
                    ]
                write_json(receipt_p, receipt)
                for sib, _pre_sib in sibling_plan:
                    sib_data = read_json(sib)
                    if isinstance(sib_data, dict) and sib_data.get("venv_group") == spec["venv_group"]:
                        sib_data["accelerator"] = accel["accelerator"]
                        sib_data["cuda_tag"] = accel["cuda_tag"]
                        sib_data["gpu_name"] = accel["gpu_name"]
                        for k in ("uv_version", "python_version", "packages"):
                            if k in resolved:
                                sib_data[k] = resolved[k]
                            else:
                                sib_data.pop(k, None)
                        write_json(sib, sib_data)
                if journal_written:
                    write_json(journal_p, {
                        "schema_version": _SWITCH_JOURNAL_SCHEMA,
                        "venv_group": spec["venv_group"],
                        "tx_id": tx_id,
                        "pid": tx_pid,
                        "committed": True,
                        "backup_name": backup_venv.name if backup_venv is not None else None,
                        "receipts": receipt_entries,
                        "registry_mode": "none",
                        "registry": None,
                    })
                succeeded = True
        except BaseException:
            with _os.defer_terminate():
                if not pre_files_recorded_in_journal:
                    for pre_p in pre_files:
                        try:
                            _os.unlink(pre_p)
                        except OSError:
                            pass
                if journal_written:
                    _recover_interrupted_switch_locked(spec["venv_group"])
            raise

        if succeeded and journal_written:
            if _recover_interrupted_switch_locked(spec["venv_group"]) == "blocked":
                raise ProjectError(tr(_SWITCH_CLEANUP_PENDING_MSG, group=spec["venv_group"]))
        log(tr("설치 완료: {name}", name=shown_name))
        return {"runner": registered, "receipt": receipt}


def uninstall_managed_runner(runner_id: str, *, log: Callable[[str], None] = print) -> dict[str, Any]:
    """Uninstall a managed runner or clear a partial one: its receipt, checkpoint, leftover `.tmp` files and the
    registry entry it still owns. A shared venv stays while another receipt (or one that cannot be read) may use
    it; a registry entry the user pointed elsewhere stays too."""
    spec = _spec(runner_id)
    rid = spec["id"]
    shown_name = tr(spec["name"])
    root = runners_root()
    root.mkdir(parents=True, exist_ok=True)
    lock_path = root / ".install.lock"
    _ensure_no_symlink(lock_path)
    with file_lock(lock_path):
        if _recover_interrupted_switch_locked(spec["venv_group"]) == "blocked":
            raise ProjectError(tr(_SWITCH_BLOCKED_MSG, group=spec["venv_group"]))
        rdir = _receipts_dir()
        receipt = _read_receipt(rid)
        receipt_p = _receipt_path(rid)
        venv_group = spec["venv_group"]
        venv_dir = _venvs_dir() / venv_group
        _ensure_no_symlink(venv_dir)
        for ckpt_p, _, _ in _pinned_checkpoints(spec):
            _ensure_no_symlink(ckpt_p.parent)

        # the registry first, re-checking exact ID and executable inside the registry lock;
        # without a readable receipt, only leftover files are cleaned (never a manual registration)
        removed_registration = False
        kept_registration: str | None = None
        if receipt is not None:
            reg_id = str(receipt.get("registered_id") or rid).strip().lower()
            rec_exe = str(receipt.get("executable") or "").strip()
            if reg_id and rec_exe:
                removed_registration, kept_different = stems_custom.remove_runner_if_matches(
                    reg_id, expected_executable=rec_exe
                )
                if kept_different:
                    kept_registration = reg_id
        if kept_registration:
            log(tr("직접 고친 러너 ‘{id}’ 등록은 그대로 남겨요.", id=kept_registration))

        if receipt_p.exists() or _os.is_link(receipt_p):
            _remove_file(receipt_p)
        removed_ckpt = False
        removed_tmp = 0
        # keep the shared venv while another runner's receipt uses it, or one that cannot be read might
        still_used, unsure = _group_owners(venv_group, exclude=rid)
        # likewise the weights a sibling shares: a linked or unreadable receipt counts, and is never followed or refused
        # here, where this runner's own receipt and registration are already gone
        sibling_ckpts = {
            p for sib in _MANAGED_RUNNER_IDS_BY_GROUP[venv_group] - {rid}
            if _os.probe_path(rdir / f"{sib}.json") != "missing" for p, _, _ in _pinned_checkpoints(_RUNNERS_BY_ID[sib])
        }
        for ckpt_p, _, _ in _pinned_checkpoints(spec):
            if ckpt_p in sibling_ckpts:
                continue
            if _os.is_link(ckpt_p):
                _remove_file(ckpt_p)
            elif ckpt_p.is_file():
                _remove_file(ckpt_p)
                removed_ckpt = True
            removed_tmp += _sweep_stale_tmps(ckpt_p.parent, f".{ckpt_p.name}.")
        if spec["kind"] == "stem-fission" and not still_used and not unsure:
            _remove_stem_fission_licenses(_checkpoints_dir() / venv_group)

        removed_venv = False
        if not still_used and not unsure:
            if venv_dir.is_dir():
                _os.remove_tree(venv_dir)
                removed_venv = True
        log(tr("제거 완료: {name}", name=shown_name))
        return {
            "id": rid,
            "removed_checkpoint": removed_ckpt,
            "removed_venv": removed_venv,
            "removed_registration": removed_registration,
            "kept_registration": kept_registration,
            "removed_tmp": removed_tmp,
            "kept_venv_unreadable_receipt": bool(unsure and not still_used),
        }
