"""User-configured external stem separation runners (CLI plugins).

Runners live in the user's global settings folder (`stem_runners.json`), never inside a project
directory or exposed via MCP. The engine passes the song's audio file and a temporary output directory
to the configured executable via argv (never `shell=True`), checks the input audio SHA-256 stayed
intact, and imports the generated stem files (with optional lossless sample-lock verification).
"""
from __future__ import annotations

import math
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
_PROGRESS_INTERVAL_S = 0.4
_IDLE_CR_FLUSH_S = 0.03
_MAX_STREAM_LINE_BYTES = 65_536
_MAX_STREAM_EVENTS = 512
_ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")
_TQDM_BAR_RE = re.compile(r"^\s*(?:(?P<prefix>[^|\r\n]{1,48}?):\s*)?(?P<pct>100|\d{1,2})%\|[^|]*\|\s*(?P<rest>.*)$")
_PROGRESS_PCT_RE = re.compile(
    r"(?<![0-9A-Za-z_,./\\-])(100|\d{1,2}(?:\.\d+)?)\s*%(?![0-9A-Za-z_/\\-]|,[0-9]|\.[0-9A-Za-z_])"
)
_ERROR_MARKER_RE = re.compile(
    r"(?:^|\b)(?:Traceback|[A-Za-z_]*(?:Error|Exception)|CRITICAL|FATAL|failed)\b",
    re.IGNORECASE,
)

_DEFORMER_PROGRESS_WRAPPER = """import sys
import time
from pathlib import Path

for _stream in (sys.stdout, sys.stderr):
    try:
        if hasattr(_stream, "reconfigure"):
            _stream.reconfigure(encoding="utf-8", errors="replace")
    except Exception:
        pass

_script_dir = str(Path(__file__).resolve().parent)
sys.path = [p for p in sys.path if not p or str(Path(p).resolve()) != _script_dir]

import deformer.cli as _dcli

try:
    import deformer.inference as _dinf
except Exception:
    _dinf = None

try:
    import torch as _torch
except Exception:
    _torch = None

try:
    import torch.nn.functional as _F
except Exception:
    _F = None

try:
    import deformer.model.layers as _dlayers
    from deformer.model.blocks import PerSlotReadout as _PerSlotReadout
except Exception:
    _dlayers = None
    _PerSlotReadout = None

_exe = _EXE
_loading_label = _LOADING_LABEL
_sep_label = _SEP_LABEL
_save_label = _SAVE_LABEL
_DEFAULT_OVERLAP = 0.25
_CLI_LONG_OPTS = ("--ckpt", "--out", "--stems", "--overlap", "--batch-size", "--device", "--format", "--help")
sys.argv[0] = _exe


def _scan_cli_overrides(raw_argv):
    user_set_device = False
    user_set_overlap = False
    i = 0
    args = list(raw_argv)
    while i < len(args):
        tok = str(args[i])
        if tok == "--":
            break
        if tok == "-o":
            i += 2
            continue
        if tok.startswith("-o") and not tok.startswith("--") and len(tok) > 2:
            i += 1
            continue
        if tok in ("-h", "--help"):
            i += 1
            continue
        if tok.startswith("--") and len(tok) > 2:
            has_eq = "=" in tok
            name = tok.split("=", 1)[0] if has_eq else tok
            matches = [opt for opt in _CLI_LONG_OPTS if opt.startswith(name)]
            if len(matches) == 1:
                canon = matches[0]
                if canon == "--device":
                    user_set_device = True
                elif canon == "--overlap":
                    user_set_overlap = True
                if canon != "--help" and not has_eq:
                    i += 2
                    continue
        i += 1
    return user_set_device, user_set_overlap


def _install_deformer_accel():
    if _torch is None or _F is None or _dlayers is None or _PerSlotReadout is None or _dinf is None:
        return
    deformer_cls = getattr(_dinf, "DeFormer", None)
    if deformer_cls is None or not hasattr(deformer_cls, "forward"):
        return

    _accel_scope = {"depth": 0}

    if hasattr(_dlayers, "RMSNorm") and hasattr(_dlayers.RMSNorm, "forward"):
        _orig_rmsnorm_forward = _dlayers.RMSNorm.forward

        def _safe_rmsnorm(self, x):
            dev_t = getattr(getattr(x, "device", None), "type", None)
            if _accel_scope["depth"] <= 0 or dev_t not in ("mps", "cpu"):
                return _orig_rmsnorm_forward(self, x)
            xf = x.float()
            xf = xf * _torch.rsqrt(xf.pow(2).mean(dim=-1, keepdim=True) + self.eps)
            return (xf * self.scale.float()).to(x.dtype)

        _dlayers.RMSNorm.forward = _safe_rmsnorm

    if hasattr(_dlayers, "JointAttention") and hasattr(_dlayers.JointAttention, "forward"):
        _orig_attn_forward = _dlayers.JointAttention.forward

        def _safe_sdpa(q, k, v):
            B, H, L, _D = q.shape
            if q.device.type == "mps" and q.dtype in (_torch.float16, _torch.bfloat16):
                step = 256
            else:
                max_mat = 8 * 1024 * 1024
                step = max(1, max_mat // max(1, H * L * L))
            if step >= B:
                return _F.scaled_dot_product_attention(q, k, v)
            out = _torch.empty_like(q)
            for i in range(0, B, step):
                out[i:i + step] = _F.scaled_dot_product_attention(
                    q[i:i + step], k[i:i + step], v[i:i + step]
                )
            return out

        def _patched_attn_forward(self, x, ids):
            dev_t = getattr(getattr(x, "device", None), "type", None)
            if _accel_scope["depth"] <= 0 or dev_t not in ("mps", "cpu"):
                return _orig_attn_forward(self, x, ids)
            B, L, C = x.shape
            H, D = self.num_heads, self.head_dim
            q, k, v = self.qkv(x).chunk(3, dim=-1)
            q = q.view(B, L, H, D).transpose(1, 2)
            k = k.view(B, L, H, D).transpose(1, 2)
            v = v.view(B, L, H, D).transpose(1, 2)
            dt = v.dtype
            cache = getattr(self, "_at_rope_cache", None)
            if cache is None or cache[0] != L or cache[1].device != x.device or cache[1].dtype != dt:
                cos, sin = self.rope(ids)
                cos = cos.to(dtype=dt, device=x.device)
                sin = sin.to(dtype=dt, device=x.device)
                self._at_rope_cache = (L, cos, sin)
            else:
                _, cos, sin = cache
            q = self.rope.rotate(self.q_norm(q).to(dt), cos, sin)
            k = self.rope.rotate(self.k_norm(k).to(dt), cos, sin)
            o = _safe_sdpa(q, k, v)
            return self.out(o.transpose(1, 2).reshape(B, L, C))

        _dlayers.JointAttention.forward = _patched_attn_forward

    _orig_deformer_forward = deformer_cls.forward
    _required_attrs = ("_stft", "_istft", "_encode", "bottleneck", "fusions", "upsamplers", "_body_autocast", "cfg", "n_slots")

    def _patched_deformer_forward(self, mix_in, additivity_mask=None):
        if additivity_mask is not None or not all(hasattr(self, attr) for attr in _required_attrs):
            return _orig_deformer_forward(self, mix_in, additivity_mask)
        if len(self.fusions) != len(self.upsamplers):
            return _orig_deformer_forward(self, mix_in, additivity_mask)
        params = next(self.parameters(), None)
        if params is None or params.device.type not in ("mps", "cpu"):
            return _orig_deformer_forward(self, mix_in, additivity_mask)

        dev = params.device
        B, _, L = mix_in.shape
        pad = self.cfg.stft_padding()
        spec = self._stft(_F.pad(mix_in.float().cpu(), (0, pad))).to(device=dev)

        def _decode_chunked(slots_5d, levels, slot_chunk):
            b_outs = []
            for b in range(B):
                for k0 in range(0, self.n_slots, slot_chunk):
                    k1 = min(self.n_slots, k0 + slot_chunk)
                    r = k1 - k0
                    xk = slots_5d[b, k0:k1].permute(0, 3, 1, 2).contiguous()
                    for fusion, upsample, (skip, sizes, sizes_in) in zip(
                        self.fusions, self.upsamplers, reversed(levels)
                    ):
                        xk = fusion(xk, skip[b:b + 1].expand(r, -1, -1, -1))
                        if (
                            isinstance(upsample, _PerSlotReadout)
                            and hasattr(upsample, "slots")
                            and len(upsample.slots) == self.n_slots
                        ):
                            xk = _torch.stack(
                                [upsample.slots[k0 + j](xk[j:j + 1], sizes, sizes_in)[0] for j in range(r)],
                                dim=0,
                            )
                        else:
                            xk = upsample(xk, sizes, sizes_in)
                    b_outs.append(xk)
            return _torch.cat(b_outs, dim=0)

        def _run_once(ac_ctx, slot_chunk):
            _accel_scope["depth"] += 1
            try:
                with ac_ctx:
                    latent, levels = self._encode(spec)
                    slots = self.bottleneck(latent)
                    stems_spec = _decode_chunked(slots, levels, slot_chunk)
                return self._istft(stems_spec.float().cpu(), B)[..., :L]
            finally:
                _accel_scope["depth"] -= 1

        if dev.type == "mps":
            stems = _run_once(_torch.autocast("mps", dtype=_torch.float16, enabled=True), 4)
            if not bool(_torch.isfinite(stems).all()):
                stems = _run_once(_torch.autocast("mps", dtype=_torch.bfloat16, enabled=True), 4)
            if not bool(_torch.isfinite(stems).all()):
                stems = _run_once(_torch.autocast("mps", enabled=False), 4)
            if not bool(_torch.isfinite(stems).all()):
                raise RuntimeError("DeFormer produced non-finite samples on MPS")
            return stems
        stems = _run_once(_torch.autocast("cpu", enabled=False), 2)
        if not bool(_torch.isfinite(stems).all()):
            raise RuntimeError("DeFormer produced non-finite samples on CPU")
        return stems

    deformer_cls.forward = _patched_deformer_forward


_install_deformer_accel()

_has_hooks = (
    _dinf is not None
    and hasattr(_dcli, "main")
    and hasattr(_dinf, "Separator")
    and hasattr(_dinf.Separator, "separate_tensor")
    and hasattr(_dinf.Separator, "_window_starts")
)

if _has_hooks:
    print(_loading_label, flush=True)
    _state = {"index": 0, "total_inputs": 1, "saved_for": None, "auto_mps": False, "auto_cuda": False}
    _orig_parse_args = getattr(_dcli, "parse_args", None)
    if callable(_orig_parse_args):
        def _patched_parse_args(argv=None):
            raw_argv = list(sys.argv[1:] if argv is None else argv)
            user_set_device, user_set_overlap = _scan_cli_overrides(raw_argv)
            parsed = _orig_parse_args(argv)
            inputs = getattr(parsed, "inputs", None) or []
            _state["total_inputs"] = max(1, len(inputs))
            if not user_set_overlap and hasattr(parsed, "overlap"):
                parsed.overlap = _DEFAULT_OVERLAP
            _state["auto_mps"] = False
            _state["auto_cuda"] = False
            if not user_set_device and hasattr(parsed, "device") and _torch is not None:
                cuda_ok = False
                try:
                    cuda_ok = bool(_torch.cuda.is_available())
                except Exception:
                    cuda_ok = False
                if cuda_ok:
                    parsed.device = "cuda"
                    _state["auto_cuda"] = True
                else:
                    mps_bk = getattr(getattr(_torch, "backends", None), "mps", None)
                    mps_ok = False
                    if mps_bk is not None and callable(getattr(mps_bk, "is_available", None)):
                        try:
                            mps_ok = bool(mps_bk.is_available())
                        except Exception:
                            mps_ok = False
                    if mps_ok:
                        parsed.device = "mps"
                        _state["auto_mps"] = True
            return parsed
        _dcli.parse_args = _patched_parse_args

    _orig_load_model = getattr(_dinf, "load_model", None) or getattr(_dcli, "load_model", None)
    if callable(_orig_load_model):
        def _patched_load_model(checkpoint, device="cpu"):
            dev = str(device)
            if _state.get("auto_cuda") and dev == "cuda":
                try:
                    return _orig_load_model(checkpoint, device)
                except Exception:
                    _state["auto_cuda"] = False
                    return _orig_load_model(checkpoint, "cpu")
            if _state.get("auto_mps") and dev == "mps":
                try:
                    return _orig_load_model(checkpoint, device)
                except Exception:
                    _state["auto_mps"] = False
                    return _orig_load_model(checkpoint, "cpu")
            return _orig_load_model(checkpoint, device)
        if hasattr(_dinf, "load_model") and callable(_dinf.load_model):
            _dinf.load_model = _patched_load_model
        if hasattr(_dcli, "load_model") and callable(_dcli.load_model):
            _dcli.load_model = _patched_load_model

    _orig_separate_tensor = _dinf.Separator.separate_tensor

    def _patched_separate_tensor(self, wav):
        handle = None
        instrumented = False
        total = 1
        start_pct = 0.0
        end_pct = 100.0
        progress = {"done": 0, "last": None}

        def _emit(force=False):
            now = time.monotonic()
            done = min(progress["done"], total)
            if force or done >= total or progress["last"] is None or now - progress["last"] >= 0.4:
                progress["last"] = now
                pct = int(round(start_pct + (end_pct - start_pct) * done / total))
                print(f"{_sep_label} {pct}% ({done}/{total})", flush=True)

        try:
            idx = _state["index"]
            n_inputs = max(1, _state["total_inputs"])
            _state["index"] = idx + 1
            start_pct = (100 * idx) / n_inputs
            end_pct = (100 * (idx + 1)) / n_inputs
            seg = int(self.cfg.segment_samples)
            n = int(wav.shape[-1])
            starts = self._window_starts(max(n, seg))
            total = max(1, len(starts))
            model = getattr(self, "model", None)
            if model is not None and hasattr(model, "register_forward_hook"):
                def _hook(_mod, inp, _out):
                    try:
                        batch_n = int(inp[0].shape[0]) if inp else 1
                    except Exception:
                        batch_n = 1
                    progress["done"] = min(total, progress["done"] + max(1, batch_n))
                    _emit(force=(progress["done"] == 1 or progress["done"] >= total))
                handle = model.register_forward_hook(_hook)
            _emit(force=True)
            instrumented = True
        except Exception:
            if handle is not None:
                try:
                    handle.remove()
                except Exception:
                    pass
                handle = None
            instrumented = False

        def _assert_finite_tensor(res):
            if _torch is None or not hasattr(_torch, "isfinite") or res is None:
                return
            is_t = _torch.is_tensor(res) if hasattr(_torch, "is_tensor") else hasattr(res, "dtype")
            if not is_t:
                return
            if not bool(_torch.isfinite(res).all()):
                raise RuntimeError("DeFormer produced non-finite samples")

        try:
            try:
                result = _orig_separate_tensor(self, wav)
                _assert_finite_tensor(result)
            except RuntimeError:
                model_obj = getattr(self, "model", None)
                p0 = (
                    next(model_obj.parameters(), None)
                    if (model_obj is not None and hasattr(model_obj, "parameters"))
                    else None
                )
                if _state.get("auto_cuda") and p0 is not None and p0.device.type == "cuda":
                    _state["auto_cuda"] = False
                    model_obj.float().to("cpu")
                    if _torch is not None and hasattr(_torch, "cuda") and hasattr(_torch.cuda, "empty_cache"):
                        try:
                            _torch.cuda.empty_cache()
                        except Exception:
                            pass
                elif _state.get("auto_mps") and p0 is not None and p0.device.type == "mps":
                    _state["auto_mps"] = False
                    model_obj.float().to("cpu")
                    if _torch is not None and hasattr(_torch, "mps") and hasattr(_torch.mps, "empty_cache"):
                        try:
                            _torch.mps.empty_cache()
                        except Exception:
                            pass
                else:
                    raise
                progress["done"] = 0
                progress["last"] = None
                if instrumented:
                    _emit(force=True)
                result = _orig_separate_tensor(self, wav)
                _assert_finite_tensor(result)
        finally:
            if handle is not None:
                try:
                    handle.remove()
                except Exception:
                    pass
        if instrumented:
            if progress["done"] < total:
                progress["done"] = total
            _emit(force=True)
        return result

    _dinf.Separator.separate_tensor = _patched_separate_tensor

    _orig_write_audio = getattr(_dcli, "write_audio", None)
    if callable(_orig_write_audio):
        def _patched_write_audio(path, wav, sample_rate, subtype="FLOAT"):
            parent = str(Path(path).parent)
            if _state["saved_for"] != parent:
                _state["saved_for"] = parent
                print(_save_label, flush=True)
            return _orig_write_audio(path, wav, sample_rate, subtype=subtype)
        _dcli.write_audio = _patched_write_audio

raise SystemExit(_dcli.main())
"""


def _clean_runner_line(raw: str) -> str:
    """Strip ANSI codes and turn verbose tqdm bars into compact localized percentage text."""
    text = _ANSI_RE.sub("", raw).strip()
    if not text:
        return ""
    m = _TQDM_BAR_RE.match(text)
    if not m:
        return text
    pct = int(m.group("pct"))
    prefix = (m.group("prefix") or "").strip()
    rest = (m.group("rest") or "").strip()
    cm = re.match(r"^(\d+(?:\.\d+)?/\d+(?:\.\d+)?)", rest)
    counter = cm.group(1) if cm else ""
    if prefix:
        return f"{prefix}: {pct}% ({counter})" if counter else f"{prefix}: {pct}%"
    if counter:
        return tr("분리 진행 중… {pct}% ({detail})", pct=pct, detail=counter)
    return tr("분리 진행 중… {pct}%", pct=pct)


def _is_progress_line(text: str) -> bool:
    if not text:
        return False
    if text.startswith("✗") or "실패" in text or "오류" in text:
        return False
    if _ERROR_MARKER_RE.search(text):
        return False
    return bool(_PROGRESS_PCT_RE.search(text))


def _venv_has_deformer(exe: Path) -> bool:
    venv_dir = exe.parent.parent
    try:
        if (venv_dir / "Lib" / "site-packages" / "deformer" / "cli.py").is_file():
            return True
        lib_dir = venv_dir / "lib"
        if lib_dir.is_dir():
            return any((lib_dir).glob("python*/site-packages/deformer/cli.py"))
    except OSError:
        return False
    return False


def _prepare_runner_argv_and_env(
    exe: Path,
    expanded_args: list[str],
    tmp_dir: Path,
    env: dict[str, str],
) -> list[str]:
    """Ensure unbuffered UTF-8 runner output and inject a progress hook for managed DeFormer installs."""
    env["PYTHONUNBUFFERED"] = "1"
    env["PYTHONIOENCODING"] = "utf-8"
    env["PYTHONUTF8"] = "1"
    if exe.stem.lower() == "deformer-separate":
        from .stems_runner_install import managed_tier_for_executable

        if managed_tier_for_executable(exe) is not None:
            if _os.IS_MAC:
                env.setdefault("PYTORCH_ENABLE_MPS_FALLBACK", "1")
            py_name = "python.exe" if _os.IS_WINDOWS else "python"
            venv_py = exe.with_name(py_name)
            if venv_py.is_file() and _venv_has_deformer(exe):
                wrapper = tmp_dir / "_aftertake_deformer_run.py"
                _ensure_no_symlink(wrapper)
                header = (
                    f"_EXE = {str(exe)!r}\n"
                    f"_LOADING_LABEL = {tr('12스템 모델 불러오는 중…')!r}\n"
                    f"_SEP_LABEL = {tr('12스템 분리 중…')!r}\n"
                    f"_SAVE_LABEL = {tr('12스템 파일 저장 중…')!r}\n"
                )
                wrapper.write_text(header + _DEFORMER_PROGRESS_WRAPPER, encoding="utf-8", newline="\n")
                return [str(venv_py), "-s", "-u", str(wrapper), *expanded_args]
    return [str(exe), *expanded_args]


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
    if (
        isinstance(timeout_raw, bool)
        or not isinstance(timeout_raw, (int, float))
        or (isinstance(timeout_raw, float) and (not math.isfinite(timeout_raw) or not timeout_raw.is_integer()))
        or not (MIN_TIMEOUT <= timeout_raw <= MAX_TIMEOUT)
    ):
        raise ProjectError(tr("제한 시간은 {lo}~{hi}초 사이의 정수여야 해요.", lo=MIN_TIMEOUT, hi=MAX_TIMEOUT))
    timeout_seconds = int(timeout_raw)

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
    kind = _os.probe_path(path)
    if kind == "link":
        raise ProjectError(tr("심볼릭 링크는 다룰 수 없어요: {path}", path=path))
    if kind == "missing":
        return []
    if kind != "file":
        raise ProjectError(tr("커스텀 스템 러너 설정을 읽지 못했어요: {error}", error=path))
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


def upsert_managed_runner(
    default_raw: dict,
    *,
    prior_id: str | None,
    prior_executable: str | None,
    candidate_ids: list[str],
    before_commit: Callable[[dict, dict | None, str], None] | None = None,
) -> tuple[dict, dict | None]:
    """Atomically register or refresh a managed runner while preserving user edits when still owned.

    Returns ``(runner, previous_entry)``: ``previous_entry`` is the prior dict when an existing owned entry
    was updated (so rollback can restore exact previous fields/executable), or ``None`` when newly inserted.
    When ``before_commit`` is supplied, it runs under ``.stem_runners.lock`` with
    ``(clean, previous_entry, mode)`` where ``mode`` is ``"none"``, ``"update"``, or ``"insert"``,
    before writing ``stem_runners.json``.
    """
    path = runners_path()
    _ensure_no_symlink(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    lock_path = path.parent / ".stem_runners.lock"
    _ensure_no_symlink(lock_path)
    with file_lock(lock_path):
        current = load_runners()
        by_id = {r["id"]: r for r in current}
        pid = (prior_id or "").strip().lower()
        pexe = (prior_executable or "").strip()
        existing = by_id.get(pid) if pid else None
        if existing is not None and pexe and str(existing.get("executable") or "").strip() == pexe:
            previous = dict(existing)
            merged = dict(existing)
            merged["executable"] = default_raw["executable"]
            clean = validate_runner(merged, existing_ids=set(by_id))
            mutated = clean != previous
            mode = "update" if mutated else "none"
            if before_commit is not None:
                before_commit(clean, previous, mode)
            if mutated:
                updated = [clean if item["id"] == clean["id"] else item for item in current]
                write_json(path, {"schema_version": SCHEMA_VERSION, "runners": updated})
            return clean, previous
        chosen_id = next((c for c in candidate_ids if c not in by_id), None)
        if chosen_id is None:
            raise ProjectError(tr("외부 러너를 등록할 빈 ID를 찾지 못했어요: {id}", id=candidate_ids[0] if candidate_ids else ""))
        payload = {**default_raw, "id": chosen_id}
        clean = validate_runner(payload, existing_ids=set(by_id))
        if before_commit is not None:
            before_commit(clean, None, "insert")
        updated = [*current, clean]
        write_json(path, {"schema_version": SCHEMA_VERSION, "runners": updated})
        return clean, None


def rollback_managed_runner(expected_current: dict, previous_entry: dict | None) -> bool:
    """Atomically revert a managed runner commit only if the full entry still equals ``expected_current``.

    Never overwrites or deletes concurrent edits made by another window after the upsert returned.
    """
    rid = str(expected_current.get("id") or "").strip().lower()
    if not rid:
        return False
    if previous_entry is not None and previous_entry == expected_current:
        return True
    path = runners_path()
    kind = _os.probe_path(path)
    if kind == "link":
        raise ProjectError(tr("심볼릭 링크는 다룰 수 없어요: {path}", path=path))
    if kind == "missing":
        return False
    if kind != "file":
        raise ProjectError(tr("커스텀 스템 러너 설정을 읽지 못했어요: {error}", error=path))
    lock_path = path.parent / ".stem_runners.lock"
    _ensure_no_symlink(lock_path)
    with file_lock(lock_path):
        current = load_runners()
        idx = next((i for i, r in enumerate(current) if r["id"] == rid), None)
        if idx is None or current[idx] != expected_current:
            return False
        if previous_entry is None:
            updated = [r for i, r in enumerate(current) if i != idx]
        else:
            updated = [previous_entry if i == idx else r for i, r in enumerate(current)]
        write_json(path, {"schema_version": SCHEMA_VERSION, "runners": updated})
        return True


def remove_runner(runner_id: str) -> bool:
    rid = (runner_id or "").strip().lower()
    if not rid:
        return False
    path = runners_path()
    kind = _os.probe_path(path)
    if kind == "link":
        raise ProjectError(tr("심볼릭 링크는 다룰 수 없어요: {path}", path=path))
    if kind == "missing":
        return False
    if kind != "file":
        raise ProjectError(tr("커스텀 스템 러너 설정을 읽지 못했어요: {error}", error=path))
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


def remove_runner_if_matches(runner_id: str, *, expected_executable: str) -> tuple[bool, bool]:
    """Atomically remove `runner_id` under the registry lock only if its executable still matches.

    Returns `(removed, kept_different)`.
    """
    rid = (runner_id or "").strip().lower()
    want_exe = (expected_executable or "").strip()
    if not rid or not want_exe:
        return False, False
    path = runners_path()
    kind = _os.probe_path(path)
    if kind == "link":
        raise ProjectError(tr("심볼릭 링크는 다룰 수 없어요: {path}", path=path))
    if kind == "missing":
        return False, False
    if kind != "file":
        raise ProjectError(tr("커스텀 스템 러너 설정을 읽지 못했어요: {error}", error=path))
    path.parent.mkdir(parents=True, exist_ok=True)
    lock_path = path.parent / ".stem_runners.lock"
    _ensure_no_symlink(lock_path)
    with file_lock(lock_path):
        current = load_runners()
        match = next((r for r in current if r["id"] == rid), None)
        if match is None:
            return False, False
        if str(match.get("executable") or "").strip() != want_exe:
            return False, True
        remaining = [r for r in current if r["id"] != rid]
        write_json(path, {"schema_version": SCHEMA_VERSION, "runners": remaining})
    return True, False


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
    from .stems_runner_install import (
        assert_runner_not_blocked_by_switch,
        blocked_all_switch_statuses,
        recover_interrupted_runner_switches,
    )

    try:
        switch_statuses = recover_interrupted_runner_switches()
    except (OSError, ProjectError):
        switch_statuses = blocked_all_switch_statuses()
    try:
        runner = get_runner(runner_id)
    except ProjectError:
        assert_runner_not_blocked_by_switch(switch_statuses, runner_id, runner_missing=True)
        raise
    raw_exe = str(runner["executable"]).strip()
    assert_runner_not_blocked_by_switch(switch_statuses, runner["id"], executable=raw_exe)
    sl_mode = runner["sample_locked"]
    if sample_locked_override is not None:
        sl_mode = str(sample_locked_override).strip().lower()
        if sl_mode not in SAMPLE_LOCKED_MODES:
            raise ProjectError(tr("sample_locked는 auto, require 또는 off여야 해요: {value}", value=sl_mode))

    try:
        exe = resolve_executable(raw_exe)
    except ProjectError:
        assert_runner_not_blocked_by_switch(switch_statuses, runner["id"], executable=raw_exe)
        raise
    assert_runner_not_blocked_by_switch(
        switch_statuses,
        runner["id"],
        executable=raw_exe,
        resolved_executable=str(exe),
    )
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
        expanded_args = _expand_args(runner["args"], tokens)
        log(tr("커스텀 스템 러너 실행: {name} ({id})", name=runner["name"], id=runner["id"]))

        env = dict(os.environ)
        # the engine's own Python settings never reach the runner's interpreter; PYTHONDONTWRITEBYTECODE (the
        # bundled engine sets it for itself) would stop a PyTorch runner caching its .pyc and slow every start
        for key in ("PYTHONPATH", "PYTHONHOME", "VIRTUAL_ENV", "PYTHONNOUSERSITE", "PYTHONDONTWRITEBYTECODE"):
            env.pop(key, None)
        argv = _prepare_runner_argv_and_env(exe, expanded_args, tmp_dir, env)
        # AfterTake's ffmpeg first (the DMG's LGPL build), then the runner's own folder: an ffmpeg that happens to
        # sit next to a runner (Homebrew's GPL one in /opt/homebrew/bin) never decodes or writes the stems
        prepend_dirs: list[str] = []
        try:
            ffmpeg_exe = Path(ffmpeg()).absolute()
            prepend_dirs.append(str(ffmpeg_exe.parent))
            # by its path too: imageio-ffmpeg's is named `ffmpeg-macos-aarch64-v7.1`, which no PATH lookup finds
            env["AFTERTAKE_FFMPEG"] = str(ffmpeg_exe)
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

        stream_lock = threading.Lock()
        wake_q: queue.Queue[None] = queue.Queue(maxsize=1)
        buf = bytearray()
        pending_cr_bytes: bytes | None = None
        saw_cr_since_nl = False
        idle_preview_raw: bytes | None = None
        last_byte_ts = time.monotonic()
        reader_eof = False
        diag_tail: deque[str] = deque(maxlen=25)
        last_diag_progress: str | None = None
        events: deque[tuple[str, str]] = deque()
        last_progress_log: float | None = None

        def _nudge() -> None:
            try:
                wake_q.put_nowait(None)
            except queue.Full:
                pass

        def _record_decoded(kind: str, raw_bytes: bytes) -> None:
            nonlocal last_diag_progress
            if not raw_bytes:
                return
            decoded = raw_bytes.decode("utf-8", errors="replace")
            cleaned = _clean_runner_line(decoded)
            if not cleaned:
                return
            if kind == "cr" and _is_progress_line(cleaned):
                last_diag_progress = cleaned
                if (
                    events
                    and events[-1][0] == "cr"
                    and _is_progress_line(events[-1][1])
                    and "100%" not in events[-1][1]
                    and "100%" not in cleaned
                ):
                    events[-1] = ("cr", cleaned)
                else:
                    events.append(("cr", cleaned))
            else:
                diag_tail.append(cleaned)
                events.append(("line", cleaned))
            while len(events) > _MAX_STREAM_EVENTS:
                events.popleft()

        def _flush_idle_under_lock(now: float) -> None:
            nonlocal pending_cr_bytes, saw_cr_since_nl, idle_preview_raw
            if reader_eof or (now - last_byte_ts) < _IDLE_CR_FLUSH_S:
                return
            if pending_cr_bytes is not None:
                if pending_cr_bytes != idle_preview_raw:
                    _record_decoded("cr", pending_cr_bytes)
                pending_cr_bytes = None
                idle_preview_raw = None
                saw_cr_since_nl = True
            if saw_cr_since_nl and buf:
                raw = bytes(buf)
                if raw == idle_preview_raw:
                    return
                try:
                    decoded = raw.decode("utf-8")
                except UnicodeDecodeError:
                    return
                cleaned = _clean_runner_line(decoded)
                if cleaned and _is_progress_line(cleaned):
                    idle_preview_raw = raw
                    _record_decoded("cr", raw)

        def _emit_batch(batch: list[tuple[str, str]]) -> None:
            nonlocal last_progress_log
            for kind, text in batch:
                if cancel_check is not None and cancel_check():
                    raise StemsCancelled()
                if kind == "cr" and _is_progress_line(text):
                    now = time.monotonic()
                    if last_progress_log is None or "100%" in text or now - last_progress_log >= _PROGRESS_INTERVAL_S:
                        last_progress_log = now
                        log(text)
                    continue
                log(text)

        def _reader(stream) -> None:
            nonlocal pending_cr_bytes, saw_cr_since_nl, idle_preview_raw, last_byte_ts, reader_eof
            read_chunk = getattr(stream, "read1", None) or stream.read
            try:
                while True:
                    chunk = read_chunk(4096)
                    if not chunk:
                        break
                    with stream_lock:
                        last_byte_ts = time.monotonic()
                        for byte in chunk:
                            if pending_cr_bytes is not None:
                                if byte == 0x0A:
                                    if pending_cr_bytes != idle_preview_raw:
                                        _record_decoded("line", pending_cr_bytes)
                                    pending_cr_bytes = None
                                    idle_preview_raw = None
                                    saw_cr_since_nl = False
                                    continue
                                if pending_cr_bytes != idle_preview_raw:
                                    _record_decoded("cr", pending_cr_bytes)
                                pending_cr_bytes = None
                                idle_preview_raw = None
                                saw_cr_since_nl = True
                            if byte == 0x0A:
                                raw = bytes(buf)
                                buf.clear()
                                if raw != idle_preview_raw:
                                    _record_decoded("line", raw)
                                idle_preview_raw = None
                                saw_cr_since_nl = False
                            elif byte == 0x0D:
                                pending_cr_bytes = bytes(buf)
                                buf.clear()
                            else:
                                buf.append(byte)
                                if len(buf) > _MAX_STREAM_LINE_BYTES:
                                    del buf[:-_MAX_STREAM_LINE_BYTES]
                    _nudge()
            except (OSError, ValueError):
                pass
            finally:
                with stream_lock:
                    if pending_cr_bytes is not None:
                        if pending_cr_bytes != idle_preview_raw:
                            _record_decoded("cr", pending_cr_bytes)
                        pending_cr_bytes = None
                    if buf:
                        raw = bytes(buf)
                        buf.clear()
                        if raw != idle_preview_raw:
                            _record_decoded("line", raw)
                    idle_preview_raw = None
                    saw_cr_since_nl = False
                    reader_eof = True
                _nudge()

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
                        wake_q.get(timeout=min(_IDLE_CR_FLUSH_S, remaining))
                    except queue.Empty:
                        pass
                    with stream_lock:
                        _flush_idle_under_lock(time.monotonic())
                        batch = list(events)
                        events.clear()
                        eof = reader_eof
                    if batch:
                        _emit_batch(batch)
                    if rc is None:
                        rc = proc.poll()
                    if rc is not None and eof:
                        break
                    if rc is not None and not eof:
                        reader.join(timeout=0.2)
                        if reader.is_alive():
                            _os.terminate_tree(proc)
                            reader.join(timeout=1.0)
                        with stream_lock:
                            batch = list(events)
                            events.clear()
                        if batch:
                            _emit_batch(batch)
                        break
                reader.join(timeout=1.0)
                with stream_lock:
                    batch = list(events)
                    events.clear()
                if batch:
                    _emit_batch(batch)
            except BaseException:
                _os.terminate_tree(proc)
                reader.join(timeout=1.0)
                raise

            if rc != 0:
                with stream_lock:
                    detail = next((line for line in reversed(diag_tail) if line.strip()), None) or last_diag_progress or f"exit {rc}"
                raise ProjectError(tr("커스텀 스템 러너가 실패했어요 (종료 코드 {code}): {detail}", code=rc, detail=detail))
        finally:
            _os.close_tree(proc)
            if stems._audio_sha256(audio_path) != before_sha:
                raise ProjectError(tr("커스텀 스템 러너 실행 중 원본 오디오가 바뀌었어요."))

        if cancel_check is not None and cancel_check():
            raise StemsCancelled()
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
