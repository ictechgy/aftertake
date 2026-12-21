"""On-demand AI model registry and cache (outside projects/), tracking code vs weights licenses and SHA-256."""
from __future__ import annotations

import contextlib
import hashlib
import os
import re
import shutil
import tempfile
import urllib.request
from collections.abc import Callable, Iterable
from pathlib import Path

os.environ.setdefault("HF_HUB_VERBOSITY", "error")
os.environ.setdefault("HF_HUB_DISABLE_PROGRESS_BARS", "1")
os.environ.setdefault("HF_HUB_DISABLE_TELEMETRY", "1")

from . import _os
from .messages import t as tr
from .project import ProjectError, file_lock, now_iso, read_json, write_json

SCHEMA_VERSION = 1

LICENSE_TIERS: tuple[str, ...] = ("cleared", "unverified", "dataset_notice", "author_restricted")
_TIER_SEVERITY: dict[str, int] = {tier: idx for idx, tier in enumerate(LICENSE_TIERS)}
_RESTRICTED_MARKERS: tuple[str, ...] = (
    "#327",
    "research",
    "non-commercial",
    "noncommercial",
    "non commercial",
    "cc-by-nc",
    "cc by-nc",
    "연구용",
    "비상업",
)
_DATASET_NOTICE_MARKERS: tuple[str, ...] = (
    "musdb18",
    "moisesdb",
    "dataset_notice",
)
_RESTRICTED_MODEL_IDS: frozenset[str] = frozenset(
    {
        "htdemucs",
        "htdemucs_6s",
        "deformer",
        "deformer_s",
        "deformer_m",
        "deformer_paper",
        "deformer_paper_adv",
        "deformer-s",
        "deformer-m",
        "deformer-paper",
        "deformer-paper-adv",
        # the managed runners' registry IDs (stems_runner_install): the Demucs CLI's public weights are #327
        # research-only like htdemucs; a managed install beside a hand-made entry registers as managed-<id>
        "demucs-cli",
        "managed-demucs-cli",
        "managed-deformer-m",
        "managed-deformer-s",
    }
)
# A runner ID that starts with one of these is a managed or system DeFormer / Demucs CLI install
# (managed-deformer-m-2, system-demucs-cli …): author_restricted whatever its name says or how it is marked.
_RESTRICTED_RUNNER_PREFIXES: tuple[str, ...] = (
    "managed-deformer",
    "managed-demucs",
    "system-deformer",
    "system-demucs",
    "deformer-",
    "demucs-cli",
)


def _restricted_runner_id(runner_id: str) -> bool:
    rid = runner_id.strip().lower()
    return bool(rid) and (rid in _RESTRICTED_MODEL_IDS or rid.startswith(_RESTRICTED_RUNNER_PREFIXES))
_DEFORMER_RE = re.compile(r"(?<![a-z0-9])deformer(?:[_-](?:s|m|paper(?:[_-]adv)?))?(?![a-z0-9])")


def _mentions_deformer(text: str) -> bool:
    return (
        "facebook/deformer" in text
        or "facebookresearch/deformer" in text
        or bool(_DEFORMER_RE.search(text))
    )
_DATASET_NOTICE_MODEL_IDS: frozenset[str] = frozenset(
    {
        "kim-melband-roformer",
        "kim-melband-roformer-onnx",
        "mel-roformer-kim-vocal-2",
        "scnet",
        "scnet-onnx",
        "scnet-large",
        "scnet-large-onnx",
        "kim-melband-roformer+scnet-large",
        "subroformer",
    }
)


def most_restrictive_tier(tiers: Iterable[str], *, default: str = "cleared") -> str:
    """Return the strictest canonical license tier among `tiers`."""
    best: str | None = None
    for tier in tiers:
        if tier in _TIER_SEVERITY and (best is None or _TIER_SEVERITY[tier] > _TIER_SEVERITY[best]):
            best = tier
    return best if best is not None else default


def classify_license(source: dict | str | None) -> str:
    """Classify a stem source dict, model spec, or license string into a canonical 4-state tier."""
    if isinstance(source, str):
        text = source.strip().lower()
        if (
            any(m in text for m in _RESTRICTED_MARKERS)
            or any(m in text for m in _RESTRICTED_MODEL_IDS)
            or "htdemucs" in text
            or _mentions_deformer(text)
        ):
            return "author_restricted"
        if any(m in text for m in _DATASET_NOTICE_MARKERS) or any(m in text for m in _DATASET_NOTICE_MODEL_IDS):
            return "dataset_notice"
        return "unverified"
    if not isinstance(source, dict):
        return "unverified"

    explicit = str(source.get("license_tier") or "").strip().lower()
    if explicit in _TIER_SEVERITY:
        return explicit

    text = " ".join(
        (
            str(source.get("weights_license") or ""),
            str(source.get("license") or ""),
            str(source.get("notice") or ""),
            str(source.get("tool") or ""),
            str(source.get("runner_id") or ""),
            str(source.get("terms_url") or ""),
        )
    ).lower()
    model_name = str(source.get("model") or source.get("model_id") or "").strip().lower()
    model_tokens = {tok.strip() for tok in model_name.replace("+", ",").split(",") if tok.strip()}

    tiers: list[str] = []
    if isinstance(source.get("pipeline"), list):
        tiers.extend(classify_license(stage) for stage in source["pipeline"] if isinstance(stage, dict))

    if (
        any(m in text for m in _RESTRICTED_MARKERS)
        or bool(model_tokens & _RESTRICTED_MODEL_IDS)
        or "htdemucs" in model_name
        or _mentions_deformer(model_name)
        or _mentions_deformer(text)
        or _restricted_runner_id(str(source.get("runner_id") or ""))
    ):
        tiers.append("author_restricted")
    elif any(m in text for m in _DATASET_NOTICE_MARKERS) or bool(model_tokens & _DATASET_NOTICE_MODEL_IDS):
        tiers.append("dataset_notice")

    if tiers:
        return most_restrictive_tier(tiers, default="unverified")

    provider = str(source.get("provider") or "").strip().lower()
    if provider == "aftertake-beat" or source.get("commercial_safe") is True:
        return "cleared"
    return "unverified"

MODELS: dict[str, dict] = {
    "rmvpe-onnx": {
        "name": "RMVPE (ONNX)",
        "repo_id": "Scicom-intl/rmvpe-onnx",
        "filename": "rmvpe.onnx",
        "revision": "df25b8a1296f183d0bd8ddabeb616f0dcbf26d54",
        "sha256": "648e1a7bf3795f39498841d35c2a100ab4997c045e7d5ed555b02aef0f3dfa32",
        "code_license": "Apache-2.0",
        "weights_license": "MIT",
        "license_tier": "cleared",
        "commercial_safe": True,
        "runtime": "ml-onnx",
        "size_mb": 177,
        "notice": "Dream-High/RMVPE (Apache-2.0) / RVC rmvpe.pt (MIT)",
    },
    "basic-pitch-onnx": {
        "name": "Spotify Basic Pitch (nmp.onnx)",
        "repo_id": "spotify/basic-pitch",
        "filename": "nmp.onnx",
        "url": "https://raw.githubusercontent.com/spotify/basic-pitch/dfb20ef559dff1792e11e022f3f0c7008c1dee6d/basic_pitch/saved_models/icassp_2022/nmp.onnx",
        "revision": "dfb20ef559dff1792e11e022f3f0c7008c1dee6d",
        "sha256": "2c3c1d144bfa61ad236e92e169c13535c880469a12a047d4e73451f2c059a0ec",
        "code_license": "Apache-2.0",
        "weights_license": "Apache-2.0",
        "license_tier": "cleared",
        "commercial_safe": True,
        "runtime": "ml-onnx",
        "size_mb": 0.23,
        "notice": "Copyright 2022 Spotify AB (Apache-2.0)",
    },
    "beat-this-onnx": {
        "name": "Beat This! (ONNX)",
        "repo_id": "musetric/beat-this-onnx",
        "filename": "beat_this.onnx",
        "extra_files": ["mel-filterbank.bin", "config.json"],
        "extra_sha256": {
            "mel-filterbank.bin": "1ee975d96f44ccf2c3bfe37825c1c1f0b089f5703c7a12a84b1f0a3bce004533",
            "config.json": "966f271e9a44c8f1b9e438622b34165ecdf6df9adedc8a9c0a6f7fd9d3458cc2",
        },
        "revision": "25308706dda545c0d5950065bb0604ad71bcf1f5",
        "sha256": "1337dc6c21257ed6b803418efc320df42b5d8eb296ef16648ef60457cd4b9e55",
        "code_license": "MIT",
        "weights_license": "MIT",
        "license_tier": "cleared",
        "commercial_safe": True,
        "runtime": "ml-onnx",
        "size_mb": 182,
        "notice": "CPJKU/beat_this (MIT) / musetric/beat-this-onnx (MIT)",
    },
    "clap-onnx": {
        "name": "LAION CLAP Audio/Text ONNX",
        "repo_id": "Xenova/clap-htsat-unfused",
        "filename": "onnx/model.onnx",
        "extra_files": ["tokenizer.json", "config.json"],
        "extra_sha256": {
            "tokenizer.json": "dc239041d98de27ffc3975473a1a23e3db4c937b23c138c38bbc66588bd247e5",
            "config.json": "39c6d90fe29cf2cce650dd5c92c38a1e35b130d9ce0bb98585222ad687ad979b",
        },
        "revision": "c28f2883575e590e04d3146ff0713c2448d691ba",
        "sha256": "a8cbfb96dda10259964e678c1557466f925001f66b8cd1b24c84bd88b0f84345",
        "code_license": "CC0-1.0 / MIT",
        "weights_license": "Apache-2.0",
        "license_tier": "cleared",
        "commercial_safe": True,
        "runtime": "ml-onnx",
        "size_mb": 590,
        "notice": "LAION-AI/CLAP weights (Apache-2.0)",
    },
    # KimberleyJSN/melbandroformer @ac9b061 was GPL-3.0 originally and relicensed to MIT on 2026-04-22 (#18),
    # while on 2024-08-17 (#3) the author disclosed ~1,400 training tracks including MUSDB18 and MoisesDB
    # (academic/non-commercial datasets). Keep dataset_notice and commercial_safe=False until clean-trained weights exist.
    "kim-melband-roformer": {
        "name": "Kim MelBand RoFormer Vocal 2 (MLX)",
        "repo_id": "mlx-community/mel-roformer-kim-vocal-2-mlx",
        "filename": "model.safetensors",
        "extra_files": ["config.json"],
        "extra_sha256": {
            "config.json": "3300eacac960ab46933ef6df6b838eb35de1f0321db9242c1b06e6d2a6a62b58",
        },
        "revision": "64cbfcb004e39430e5f584552c05949440ec39ce",
        "sha256": "312c38e5b698f8dfaa4d6064e8f79010744825828917871a9d22673a43eb7fe5",
        "code_license": "MIT",
        "weights_license": "MIT (KimberleyJSN #18) / MUSDB18+MoisesDB trained (#3)",
        "license_tier": "dataset_notice",
        "commercial_safe": False,
        "runtime": "ml-mlx",
        "size_mb": 435,
        "notice": (
            "KimberleyJSN/melbandroformer @ac9b061 (가중치 2026-04-22 MIT 재라이선스, #18). "
            "단, 원저자가 MUSDB18·MoisesDB(비상업·연구용) 포함 ~1,400곡 학습을 밝혀(#3, 2024-08-17) "
            "상업 발매곡 기본 사용 전 안내 확인이 필요합니다."
        ),
    },
    # The same checkpoint (MelBandRoformer.ckpt, SHA-256 87201f4d…, KimberleyJSN/melbandroformer at ac9b061) as
    # audiojs exported it to ONNX: the network between the STFT and the iSTFT, float16 weights computed in
    # float32. The STFT pair and the overlap-add run in stems_local, as `onnx` says. LICENSE is the export's
    # MIT notice (Copyright (c) Kimberley Jensen), kept beside the weights.
    "kim-melband-roformer-onnx": {
        "name": "Kim MelBand RoFormer Vocal (ONNX)",
        "repo_id": "audiojs/mel-roformer",
        "filename": "mel-roformer.fp16.onnx",
        "extra_files": ["LICENSE"],
        "extra_sha256": {
            "LICENSE": "cf8a86f9160cb60c80306403757806d09127d0cfa67cfec5f99fbcc4f7e3ec85",
        },
        "revision": "c1aba02c00a0bee852d6754fe6ede8164f90a4b3",
        "sha256": "adcbbb826f12453fbb86652b503242d565a9c81cdef1bca2fe0e54752eba91ef",
        "code_license": "MIT",
        "weights_license": "MIT (KimberleyJSN #18) / MUSDB18+MoisesDB trained (#3)",
        "license_tier": "dataset_notice",
        "commercial_safe": False,
        "runtime": "ml-onnx",
        "size_mb": 464,
        "notice": (
            "KimberleyJSN/melbandroformer @ac9b061 (가중치 2026-04-22 MIT 재라이선스, #18) / "
            "audiojs/mel-roformer ONNX export (MIT). 단, 원저자가 MUSDB18·MoisesDB(비상업·연구용) 포함 "
            "학습을 밝혀(#3, 2024-08-17) 상업 발매곡 기본 사용 전 안내 확인이 필요합니다."
        ),
        "onnx": {
            "stft": "outside",
            "input": "mix_spec",
            "output": "stems_spec",
            "sample_rate": 44100,
            "channels": 2,
            "chunk_size": 352800,
            "num_overlap": 2,
            "n_fft": 2048,
            "hop_length": 441,
            "win_length": 2048,
            # Core ML (onnxruntime 1.32, macOS) spends ~36 s compiling this graph and then refuses it ("Invalid
            # blob shape": a broadcast in the band split); the CPU runs an 8 s chunk in ~2.4 s on Apple silicon.
            "ort_exclude": ["CoreMLExecutionProvider"],
        },
    },
    # SCNet-large (starrytong/SCNet, ICASSP 2024) as audiojs exported it to ONNX: the network between its STFT
    # and iSTFT, int8 weights (83 of 88; the five layers ending the decoder in float16) computed in float32.
    # The weights' author confirmed MIT for the released checkpoints and their ONNX exports (starrytong/SCNet#35,
    # 2026-07-17); they were trained on MUSDB18-HQ alone, whose terms are educational, so the research notice
    # stays (commercial_safe False). stems_local runs it as the second stage of the hybrid 4-stem split: on the
    # instrumental Kim leaves (mix - vocals), for drums and bass. LICENSE is the export's MIT notice
    # (Copyright (c) 2024 starrytong), kept beside the weights.
    "scnet-large-onnx": {
        "name": "SCNet-large 4-Stem (ONNX)",
        "repo_id": "audiojs/scnet-large",
        "filename": "scnet-large.int8.onnx",
        "extra_files": ["LICENSE"],
        "extra_sha256": {
            "LICENSE": "0bdf1b69335198118ab16cfc50d337b496b8c6d90e83beeaba4643781ab62513",
        },
        "revision": "95f22d9e68f6cab78aef358f1a0de248d4edf805",
        "sha256": "b2dc586a1e0e6c0afe4915e9057ea29111397b7bbf589edc3d85de91de79cd72",
        "code_license": "MIT",
        "weights_license": "MIT (starrytong/SCNet#35) / MUSDB18-HQ trained",
        "license_tier": "dataset_notice",
        "commercial_safe": False,
        "runtime": "ml-onnx",
        "size_mb": 45,
        "notice": (
            "starrytong/SCNet SCNet-large (MIT; weights MIT per the author, starrytong/SCNet#35) / audiojs/scnet-large "
            "ONNX export (MIT). 가중치는 MUSDB18-HQ(교육·비상업 조건)로만 학습해 상업 발매곡 기본 사용에 주의가 필요합니다."
        ),
        "onnx": {
            "stft": "outside",
            "input": "mix_spec",
            "output": "stems_spec",
            # [1, 16, 2049, 476]: each source in this order, then its channel, then re and im
            "stems": ["drums", "bass", "other", "vocals"],
            "sample_rate": 44100,
            "channels": 2,
            # one 11 s segment, zero-padded at its end to 476 frames as SCNet.forward pads it (1300 samples)
            "chunk_size": 485100,
            "frames": 476,
            # upstream's demix(): every sample in four segments; the quality's own (fast 2, precise 4) wins
            "num_overlap": 4,
            "n_fft": 4096,
            "hop_length": 1024,
            "win_length": 4096,
            # torch.stft(window=None, normalized=True): a rectangular window, scaled by 1/sqrt(n_fft)
            "window": "ones",
            "normalized": True,
            # Music-Source-Separation-Training's normalize: the input over its mono mean and deviation, the
            # stems scaled back (the mean to no stem: the remainder's fold takes the DC)
            "standardize": True,
            # Core ML (onnxruntime 1.32, macOS 27, Apple silicon) takes 993 of the 1050 nodes in 33 partitions,
            # spends ~674 s building the session and then runs one 11 s segment in ~5.3 s, against ~0.1 s and
            # ~3.0 s on the CPU (2026-12-14, agreeing to 52.5 dB): the CPU is faster from the first segment.
            # DirectML failed to initialize this INT8 graph on an RTX 5090 (Windows 11), then retried on CPU.
            "ort_exclude": ["CoreMLExecutionProvider", "DmlExecutionProvider"],
        },
    },
    # SCNet Base (starrytong/SCNet, ICASSP 2024) as audiojs exported it to int8 ONNX: same STFT/iSTFT and tensor
    # shapes ([1, 4, 2049, 476] -> [1, 16, 2049, 476]) as SCNet-large at ~1/3 the size and ~3x the speed.
    # Weights are MIT per starrytong/SCNet#35 (2026-07-17) and trained on MUSDB18-HQ alone (dataset_notice).
    "scnet-onnx": {
        "name": "SCNet Base 4-Stem (ONNX)",
        "repo_id": "audiojs/scnet",
        "filename": "scnet.int8.onnx",
        "extra_files": ["LICENSE"],
        "extra_sha256": {
            "LICENSE": "0bdf1b69335198118ab16cfc50d337b496b8c6d90e83beeaba4643781ab62513",
        },
        "revision": "e71bcdb42bce1d62b7fae25ba90fcbcf90f73f46",
        "sha256": "98228931494151762a1c4ab1ec7899a894b1f81fd4a509921a9d2f9bacc50845",
        "code_license": "MIT",
        "weights_license": "MIT (starrytong/SCNet#35) / MUSDB18-HQ trained",
        "license_tier": "dataset_notice",
        "commercial_safe": False,
        "runtime": "ml-onnx",
        "size_mb": 13,
        "notice": (
            "starrytong/SCNet Base (MIT; weights MIT per the author, starrytong/SCNet#35) / audiojs/scnet "
            "ONNX export (MIT). 가중치는 MUSDB18-HQ(교육·비상업 조건)로만 학습해 상업 발매곡 기본 사용 전 안내 확인이 필요합니다."
        ),
        "onnx": {
            "stft": "outside",
            "input": "mix_spec",
            "output": "stems_spec",
            "stems": ["drums", "bass", "other", "vocals"],
            "sample_rate": 44100,
            "channels": 2,
            "chunk_size": 485100,
            "frames": 476,
            "num_overlap": 4,
            "n_fft": 4096,
            "hop_length": 1024,
            "win_length": 4096,
            "window": "ones",
            "normalized": True,
            "standardize": True,
            # As with SCNet-large, DirectML session creation failed on the Windows 11 RTX 5090.
            "ort_exclude": ["CoreMLExecutionProvider", "DmlExecutionProvider"],
        },
    },
    # SubRoformer (ArchiMickey/SubRoformer, arXiv:2611.08130): 48 kHz native subband time-domain 4-stem model.
    # Upstream releases code and FP16 checkpoint under MIT (docs/checkpoints.md), trained on 100 MUSDB18-HQ
    # songs + 500 internal songs (dataset_notice). Runs natively via MLX on Apple silicon and via a pure-Python
    # opset-17 ONNX builder referencing the safetensors weights externally on ONNX Runtime / DirectML.
    "subroformer": {
        "name": "SubRoformer 4-Stem 48kHz",
        "repo_id": "archimickey/SubRoformer",
        "filename": "checkpoints/subroformer_base_4stem_1400000_ema_perceptual_finetuned_200000_fp16.safetensors",
        "extra_files": ["LICENSE"],
        "extra_sha256": {
            "LICENSE": "97701d1f07fe51066881d92e0e79b93aa547768387c8389b82b53ec5f1468366",
        },
        "revision": "52aec5eb034f06b897421de603b09622d83a9548",
        "sha256": "c0ac06e4a16ce7e765ea6622b7d58bfa58957a03cab0fc42b15387a399c6c177",
        "code_license": "MIT",
        "weights_license": "MIT (ArchiMickey/SubRoformer) / MUSDB18-HQ + 500 internal songs trained",
        "license_tier": "dataset_notice",
        "commercial_safe": False,
        "runtime": "ml-onnx",
        "size_mb": 207,
        "notice": (
            "ArchiMickey/SubRoformer Perceptual EMA FP16 (arXiv:2611.08130, 48 kHz 네이티브, 코드·가중치 MIT). "
            "MUSDB18-HQ 100곡과 내부 500곡으로 학습되어 상업 발매곡 사용 전 데이터셋 안내 확인이 필요합니다."
        ),
    },
    "htdemucs": {
        "name": "HTDemucs 4-Stem (MLX)",
        "repo_id": "ssmall256/demucs-mlx",
        "filename": "htdemucs.safetensors",
        "extra_files": ["htdemucs_config.json"],
        "extra_sha256": {
            "htdemucs_config.json": "23657b19db14771aecf366ceedbf846c1386836c10043c97f4569acf05526b78",
        },
        "revision": "35ecb1a906ec420b1a28069db575ad070d35860e",
        "sha256": "339d267a7a6983a11eedbdc00413c602a65e9b9103f695fb5c2b2a481cd9d297",
        "code_license": "MIT",
        "weights_license": "Research / MUSDB18 (#327)",
        "license_tier": "author_restricted",
        "commercial_safe": False,
        "runtime": "ml-mlx",
        "size_mb": 160,
        "notice": (
            "demucs-mlx 코드는 MIT이지만, Meta HTDemucs 가중치는 연구·과학 목적 전용(#327 · MUSDB18 · sigsep#87)이라 "
            "상업 발매곡 기본 사용이 제한됩니다."
        ),
    },
    "htdemucs_6s": {
        "name": "HTDemucs 6-Stem (MLX)",
        "repo_id": "ssmall256/demucs-mlx",
        "filename": "htdemucs_6s.safetensors",
        "extra_files": ["htdemucs_6s_config.json"],
        "extra_sha256": {
            "htdemucs_6s_config.json": "d5e18c0209be583027d6eb5ec3013a02cd7ef55bc3096e644d8d3577d92e9bd0",
        },
        "revision": "35ecb1a906ec420b1a28069db575ad070d35860e",
        "sha256": "d298f7f746bf53c21baad44fb08e88807ef47feb551dd22f1601a546c85b8e02",
        "code_license": "MIT",
        "weights_license": "Research / MUSDB18 + CC-BY-NC (#327)",
        "license_tier": "author_restricted",
        "commercial_safe": False,
        "runtime": "ml-mlx",
        "size_mb": 105,
        "notice": (
            "demucs-mlx 코드는 MIT이지만, HTDemucs 6-stem 가중치는 연구·과학 목적 전용(#327 · MUSDB18)이며 "
            "기타·피아노 학습에 Meta 내부 CC-BY-NC 데이터가 포함되어 상업 발매곡 사용이 제한됩니다."
        ),
    },
}


def cache_root() -> Path:
    """Global on-demand AI model cache (kept strictly outside song projects/): `AFTERTAKE_MODEL_CACHE`, else
    `models/` in this user's cache folder (`_os.user_cache_dir`)."""
    env = os.environ.get("AFTERTAKE_MODEL_CACHE")
    root = Path(env).expanduser() if env else _os.user_cache_dir() / "models"
    return _os.extended_path(root, reserve=40)  # manifest, its atomic-write suffix and the lock


def manifest_path() -> Path:
    return cache_root() / "models_manifest.json"


@contextlib.contextmanager
def _manifest_lock():
    root = cache_root()
    root.mkdir(parents=True, exist_ok=True)
    with file_lock(root / ".models.lock"):
        yield


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while chunk := f.read(1 << 20):
            h.update(chunk)
    return h.hexdigest()


def _load_manifest() -> dict:
    data = read_json(manifest_path(), None)
    if not isinstance(data, dict) or not isinstance(data.get("models"), dict):
        return {"schema_version": SCHEMA_VERSION, "models": {}, "consents": {}}
    if not isinstance(data.get("consents"), dict):
        data["consents"] = {}
    return data


def has_consent(model_id: str) -> bool:
    """Return whether explicit user-side consent is persisted in `models_manifest.json`."""
    consents = _load_manifest().get("consents")
    entry = consents.get(model_id) if isinstance(consents, dict) else None
    return isinstance(entry, dict) and bool(entry.get("consent_at"))


def record_consent(model_id: str) -> dict:
    """Persist user acknowledgment for a non-commercial/research model in `models_manifest.json`."""
    spec = get_spec(model_id)
    with _manifest_lock():
        man = _load_manifest()
        entry = {
            "consent_at": now_iso(),
            "weights_license": spec["weights_license"],
            "license_tier": classify_license(spec),
        }
        man["consents"][model_id] = entry
        write_json(manifest_path(), man)
        return dict(entry)


def _record_manifest_entry(
    man: dict,
    model_id: str,
    spec: dict,
    *,
    repo_id: str,
    revision: str,
    target: Path,
    actual_sha: str,
) -> None:
    """Populate a verified model's manifest entry in-place."""
    man["models"][model_id] = {
        "repo_id": repo_id,
        "revision": revision,
        "filename": spec["filename"],
        "file": str(_os.plain_path(target)),
        "sha256": actual_sha,
        "code_license": spec["code_license"],
        "weights_license": spec["weights_license"],
        "license_tier": classify_license(spec),
        "commercial_safe": spec["commercial_safe"],
        "recorded_at": now_iso(),
    }


def check_commercial_gate(
    model_id: str,
    *,
    accept_non_commercial_notice: bool = False,
    require_stored_consent: bool = False,
) -> None:
    """Enforce research/non-commercial notice acknowledgment and optional persisted user consent."""
    spec = get_spec(model_id)
    if spec.get("commercial_safe", True):
        return
    if not accept_non_commercial_notice:
        raise ProjectError(
            tr(
                "{name} 모델({license})은 상업 사용 주의가 필요합니다. 주의 안내를 확인한 뒤 다시 실행해 주세요.",
                name=spec["name"],
                license=spec["weights_license"],
            )
        )
    if require_stored_consent:
        if not has_consent(model_id):
            raise ProjectError(
                tr(
                    "{name} 모델({license})은 앱의 스템/가중치 라이선스 안내 또는 CLI(aftertake-engine models --download {id} --accept-non-commercial-notice)에서 사용자가 먼저 동의해야 MCP에서 실행할 수 있어요.",
                    name=spec["name"],
                    license=spec["weights_license"],
                    id=model_id,
                )
            )
    else:
        record_consent(model_id)


def _local_candidate(model_id: str, spec: dict) -> Path:
    return _os.extended_path(cache_root() / model_id / Path(spec["filename"]).name, reserve=16)


def _copy_atomic(src: Path, dst: Path) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".at-", suffix=".tmp", dir=dst.parent)
    os.close(fd)
    tmp_p = Path(tmp)
    try:
        shutil.copy2(src, tmp_p)
        _os.publish_mode(tmp_p)
        _os.replace(tmp_p, dst)
    except BaseException:
        tmp_p.unlink(missing_ok=True)
        raise


def _drop_hub_copy(repo: str) -> None:
    """Remove Hugging Face's own copy of a repo once its files are in our cache. Where links need a
    privilege (Windows without developer mode) the hub cache copies instead, so a 590 MB model would sit on
    the disk two or three times over."""
    hub = cache_root() / "_hf"
    folder = "models--" + repo.replace("/", "--")
    for path in (hub / folder, hub / ".locks" / folder):
        shutil.rmtree(path, ignore_errors=True)


def get_spec(model_id: str) -> dict:
    if model_id not in MODELS:
        raise ProjectError(tr("알 수 없는 모델입니다: {id}", id=model_id))
    return dict(MODELS[model_id])


_HEX64_RE = re.compile(r"^[0-9a-f]{64}$")


def _require_sha256(sha: str | None, *, label: str) -> str:
    val = (sha or "").strip().lower()
    if not _HEX64_RE.match(val):
        raise ProjectError(tr("모델 체크섬(SHA-256)이 지정되지 않았어요: {name}", name=label))
    return val


@contextlib.contextmanager
def _isolated_hf_dir():
    # The Hub extends long blob and lock paths, but its snapshots/<revision>/checkpoints/... can
    # still exceed MAX_PATH. Allow 200 characters under TEMP for the unique dir and SubRoformer.
    staging = None
    if _os.IS_WINDOWS:
        try:
            parent = _os.extended_path(Path(tempfile.gettempdir()), reserve=200)
            staging = tempfile.mkdtemp(prefix="athf", dir=parent)
        except OSError:
            pass  # TEMP may no longer be writable. Use our own cache below.
    if staging is None:
        parent = _os.extended_path(cache_root() / "_hf_tmp", reserve=200)
        parent.mkdir(parents=True, exist_ok=True)
        staging = tempfile.mkdtemp(prefix="dl-", dir=parent)
    try:
        yield Path(staging)
    finally:
        _os.remove_tree(staging)


def _download_url(url: str, dst: Path, expected_sha: str | None = None, name: str = "") -> str:
    if not url.startswith("https://"):
        raise ProjectError(tr("안전한 HTTPS 모델 주소만 지원합니다: {url}", url=url))
    pinned = _require_sha256(expected_sha, label=name or dst.name)
    dst.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=f".{dst.name}.", suffix=".tmp", dir=dst.parent)
    os.close(fd)
    tmp_p = Path(tmp)
    try:
        req = urllib.request.Request(url, headers={"User-Agent": "aftertake-engine"})
        with urllib.request.urlopen(req, timeout=60) as resp, open(tmp_p, "wb") as out:
            shutil.copyfileobj(resp, out)
        actual = sha256_file(tmp_p)
        if actual != pinned:
            raise ProjectError(
                tr("내려받은 {name} 모델의 SHA-256 체크섬이 일치하지 않아요.", name=name or dst.name)
            )
        _os.publish_mode(tmp_p)
        _os.replace(tmp_p, dst)
        return actual
    except BaseException:
        tmp_p.unlink(missing_ok=True)
        raise


def _verify_or_fetch_extras(
    repo: str,
    revision: str,
    target: Path,
    extra_files: list[str] | tuple[str, ...],
    extra_sha256: dict[str, str],
    spec: dict,
    *,
    allow_download: bool,
    model_id: str = "",
    dl_cache_dir: Path | None = None,
) -> None:
    label_prefix = model_id or target.parent.name
    for extra_name in extra_files:
        basename = Path(extra_name).name
        dest = target.parent / basename
        expected = _require_sha256(
            extra_sha256.get(extra_name) or extra_sha256.get(basename),
            label=f"{label_prefix}/{basename}",
        )
        if dest.exists():
            if sha256_file(dest) != expected:
                raise ProjectError(
                    tr("모델 부속 파일 체크섬이 맞지 않습니다({id}/{file}).", id=target.parent.name, file=basename)
                )
            continue
        if not allow_download:
            raise ProjectError(
                tr("모델 부속 파일이 없습니다({id}/{file}). 모델을 다시 내려받아 주세요.", id=target.parent.name, file=basename)
            )
        if not (revision or "").strip():
            raise ProjectError(tr("모델 리비전이 지정되지 않았어요: {id}", id=label_prefix))
        from huggingface_hub import hf_hub_download

        ctx = contextlib.nullcontext(dl_cache_dir) if dl_cache_dir is not None else _isolated_hf_dir()
        with ctx as tmp_dl:
            edl = hf_hub_download(
                repo_id=repo,
                filename=extra_name,
                revision=revision,
                cache_dir=str(tmp_dl),
            )
            edl_p = Path(edl)
            if sha256_file(edl_p) != expected:
                raise ProjectError(
                    tr("내려받은 {name} 모델의 SHA-256 체크섬이 일치하지 않아요.", name=f"{spec['name']} ({basename})")
                )
            _copy_atomic(edl_p, dest)


def resolve_model(
    model_id: str,
    *,
    allow_download: bool = True,
    accept_non_commercial_notice: bool = False,
    require_stored_consent: bool = False,
    log: Callable[[str], None] | None = None,
) -> Path:
    """Resolve (or download) a pinned AI model file into the global cache and verify its SHA-256.

    Research/non-commercial-flagged models refuse both download AND loading unless
    `accept_non_commercial_notice=True` is explicitly provided (and, when `require_stored_consent=True`,
    explicit user consent was already persisted in `models_manifest.json`).
    """
    spec = get_spec(model_id)
    check_commercial_gate(
        model_id,
        accept_non_commercial_notice=accept_non_commercial_notice,
        require_stored_consent=require_stored_consent,
    )
    target = _local_candidate(model_id, spec)
    expected_sha = _require_sha256(spec.get("sha256"), label=model_id)
    extra_files = list(spec.get("extra_files") or ())
    extra_sha256 = dict(spec.get("extra_sha256") or {})
    revision = str(spec.get("revision") or "").strip()
    with _manifest_lock():
        man = _load_manifest()
        entry = man["models"].get(model_id)
        if target.exists():
            actual = sha256_file(target)
            if actual != expected_sha:
                raise ProjectError(
                    tr("모델 파일 체크섬이 맞지 않습니다({id}). 캐시를 지운 뒤 다시 받아 주세요.", id=model_id)
                )
            if extra_files:
                repo_for_extra = (entry or {}).get("repo_id") if isinstance(entry, dict) else None
                _verify_or_fetch_extras(
                    repo_for_extra or spec["repo_id"],
                    revision,
                    target,
                    extra_files,
                    extra_sha256,
                    spec,
                    allow_download=allow_download,
                    model_id=model_id,
                )
                if allow_download:
                    _drop_hub_copy(repo_for_extra or spec["repo_id"])
            if not entry:
                _record_manifest_entry(
                    man,
                    model_id,
                    spec,
                    repo_id=spec["repo_id"],
                    revision=revision,
                    target=target,
                    actual_sha=actual,
                )
                write_json(manifest_path(), man)
            return target
    if not allow_download:
        raise ProjectError(
            tr(
                "모델 파일이 아직 내려받아져 있지 않습니다({id}, 약 {mb} MB). 먼저 모델을 받아 주세요.",
                id=model_id,
                mb=spec["size_mb"],
            )
        )

    if spec.get("url"):
        if log is not None:
            log(tr("모델 내려받는 중… ({name}, 약 {mb} MB)", name=spec["name"], mb=spec["size_mb"]))
        actual = _download_url(spec["url"], target, expected_sha=expected_sha, name=spec["name"])
        used_repo = spec["repo_id"]
    else:
        if not revision:
            raise ProjectError(tr("모델 리비전이 지정되지 않았어요: {id}", id=model_id))
        if log is not None:
            log(tr("모델 내려받는 중… ({name}, 약 {mb} MB)", name=spec["name"], mb=spec["size_mb"]))
        try:
            from huggingface_hub import hf_hub_download
        except ImportError as e:
            raise ProjectError(
                tr(
                    "선택 의존성({extra})이 설치되어 있지 않아 {name} 모델을 내려받을 수 없어요.",
                    extra=spec["runtime"],
                    name=spec["name"],
                )
            ) from e

        repos = [spec["repo_id"], *spec.get("fallback_repos", ())]
        last_err: Exception | None = None
        actual = ""
        used_repo = spec["repo_id"]
        copied = False
        for repo in repos:
            try:
                with _isolated_hf_dir() as dl_dir:
                    dl = hf_hub_download(
                        repo_id=repo,
                        filename=spec["filename"],
                        revision=revision,
                        cache_dir=str(dl_dir),
                    )
                    dl_path = Path(dl)
                    actual = sha256_file(dl_path)
                    if actual != expected_sha:
                        raise ProjectError(
                            tr("내려받은 {name} 모델의 SHA-256 체크섬이 일치하지 않아요.", name=spec["name"])
                        )
                    _verify_or_fetch_extras(
                        repo,
                        revision,
                        target,
                        extra_files,
                        extra_sha256,
                        spec,
                        allow_download=True,
                        model_id=model_id,
                        dl_cache_dir=dl_dir,
                    )
                    _copy_atomic(dl_path, target)
                    used_repo = repo
                    copied = True
                    break
            except ProjectError:
                raise
            except Exception as e:  # noqa: BLE001
                last_err = e
        if not copied or not target.exists():
            raise ProjectError(tr("{name} 모델을 내려받지 못했어요: {err}", name=spec["name"], err=last_err))
        _drop_hub_copy(used_repo)

    with _manifest_lock():
        man = _load_manifest()
        _record_manifest_entry(
            man,
            model_id,
            spec,
            repo_id=used_repo,
            revision=revision,
            target=target,
            actual_sha=actual,
        )
        write_json(manifest_path(), man)
    return target


def list_models() -> list[dict]:
    """List every registered on-demand model with cache and license status."""
    man = _load_manifest()
    models_map = man.get("models", {})
    consents = man.get("consents", {})
    out = []
    for mid, spec in MODELS.items():
        local = _local_candidate(mid, spec)
        extras_ok = all((local.parent / Path(ef).name).exists() for ef in (spec.get("extra_files") or ()))
        ready = local.exists() and extras_ok
        entry = models_map.get(mid) if isinstance(models_map.get(mid), dict) else None
        consent = consents.get(mid) if isinstance(consents, dict) else None
        tier = classify_license(spec)
        out.append({
            "id": mid,
            "name": spec["name"],
            "repo_id": spec["repo_id"],
            "revision": spec["revision"],
            "code_license": spec["code_license"],
            "weights_license": spec["weights_license"],
            "license_tier": tier,
            "commercial_safe": spec["commercial_safe"],
            "consented": True if spec.get("commercial_safe", True) else bool(isinstance(consent, dict) and consent.get("consent_at")),
            "runtime": spec["runtime"],
            "size_mb": spec["size_mb"],
            "notice": spec.get("notice"),
            "cached": ready,
            "file": str(_os.plain_path(local)) if ready else None,
            "sha256": (entry or {}).get("sha256") or spec.get("sha256"),
        })
    return out


def model_status(model_id: str) -> dict:
    get_spec(model_id)
    return next(item for item in list_models() if item["id"] == model_id)
