"""Separate the project mix with verified MLX weights and keep its sample clock."""
from __future__ import annotations

import importlib
from pathlib import Path

import numpy as np

from . import models, stems
from .messages import t as tr
from .project import Project, ProjectError, decode, read_json

KIM = "kim-melband-roformer"
MODES = {
    "vocals": (KIM, stems.VOCAL_SPLIT),
    "4stems": ("htdemucs", stems.FOUR_STEM_SPLIT),
    "6stems": ("htdemucs_6s", stems.SIX_STEM_SPLIT),
}
EXTRA = "로컬 스템 분리를 쓰려면 [ml-mlx] 선택 패키지가 필요합니다: uv sync --extra ml-mlx"


def _require(package: str) -> None:
    try:
        importlib.import_module(package)
    except ImportError as exc:
        raise ProjectError(tr(EXTRA)) from exc


def _resample(audio, sr: int, target: int):
    if sr == target:
        return audio
    from mlx_audio_io import resample

    return resample(audio, sr, target, quality="high", layout="channels_first")


def _load_kim(path: Path):
    import mlx.core as mx
    from mlx.nn import Identity
    from mlx.utils import tree_flatten
    from mlx_audio_separator.separator.models.roformer.loader import convert_torch_to_mlx_weights
    from mlx_audio_separator.separator.models.roformer.mel_band_roformer import MelBandRoformerMLX

    config = read_json(path.with_name("config.json"))
    if not config or config.get("checkpoint_family") != "kim_vocal_2":
        raise ProjectError(tr("Kim MelBand RoFormer 모델 설정 파일(config.json)이 필요해요."))
    rate = config["sample_rate"]
    chunk = config["chunk_size"] / rate
    model = MelBandRoformerMLX(
        config["dim"], depth=config["depth"], stereo=True, num_stems=1,
        time_transformer_depth=1, freq_transformer_depth=1,
        num_bands=config["num_bands"], heads=config["heads"], dim_head=config["dim_head"],
        mlp_expansion_factor=config["mlp_expansion_factor"], mask_estimator_depth=config["mask_estimator_depth"] + 1,
        sample_rate=rate, stft_n_fft=config["n_fft"], stft_hop_length=config["hop_length"],
        stft_win_length=config["win_length"], chunk_seconds=chunk,
        overlap_seconds=chunk * (1 - 1 / config["num_overlap"]), match_input_audio_length=True,
    )
    model.final_norm = Identity()
    weights = mx.load(str(path))
    # The published MLX weights store separate Q, K and V; mlx-audio-separator packs them in one projection.
    for name in list(weights):
        if name.endswith(".to_q.weight"):
            prefix = name.removesuffix("to_q.weight")
            weights[prefix + "to_qkv.weight"] = mx.concatenate(
                [weights.pop(prefix + f"to_{axis}.weight") for axis in "qkv"], axis=0,
            )
    # This name mapper also accepts MLX arrays. Cast BF16 before its NumPy conversion.
    mapped = convert_torch_to_mlx_weights({k: v.astype(mx.float32) for k, v in weights.items()})
    params = dict(tree_flatten(model.parameters()))
    buffers = {"freq_indices", "num_freqs_per_band", "num_bands_per_freq"}
    if mapped.keys() != params.keys() - buffers or any(v.shape != params[k].shape for k, v in mapped.items()):
        raise ProjectError(tr("Kim MelBand RoFormer의 가중치가 모델 설정과 맞지 않아요."))
    model.load_weights(list(mapped.items()), strict=False)
    model.eval()
    return model


def _load_demucs(path: Path, model_id: str):
    from demucs_mlx.mlx_convert import load_mlx_model_from_safetensors

    # Load only the registry artifact, even when Demucs has a separate global cache.
    if path.name != f"{model_id}.safetensors":
        raise ProjectError(tr("Demucs 모델 파일 이름이 맞지 않아요: {name}", name=path.name))
    model = load_mlx_model_from_safetensors(model_id, cache_dir=str(path.parent))
    model.eval()
    return model


def _run_mlx(mix: np.ndarray, sr: int, model_path: Path, model_id: str) -> dict[str, np.ndarray]:
    import mlx.core as mx

    if model_id == KIM:
        model = _load_kim(model_path)
        rate = model.sample_rate

        def separate(audio):
            return {"vocals": model.separate(audio, sr=rate)}
    else:
        from demucs_mlx.apply_mlx import apply_model

        model = _load_demucs(model_path, model_id)
        rate = model.samplerate

        def separate(audio):
            separated = apply_model(model, audio[None], shifts=0)[0]
            return dict(zip(model.sources, separated, strict=True))

    # The models take stereo. Process each channel pair, duplicating a lone channel at the input.
    parts: dict[str, list[np.ndarray]] = {}
    for start in range(0, mix.shape[1], 2):
        pair = mix[:, start:start + 2].T
        mono = len(pair) == 1
        stereo = np.repeat(pair, 2, axis=0) if mono else pair
        audio = _resample(mx.array(stereo), sr, rate)
        for part, track in separate(audio).items():
            samples = np.asarray(_resample(track.astype(mx.float32), rate, sr)).T
            parts.setdefault(part, []).append(samples.mean(axis=1, keepdims=True) if mono else samples)
    return {part: np.concatenate(tracks, axis=1) for part, tracks in parts.items()}


def _fit(samples, mix: np.ndarray) -> np.ndarray:
    x = np.asarray(samples, dtype=np.float32)
    if not np.isfinite(x).all():
        raise ProjectError(tr("로컬 스템에 NaN 또는 Inf 샘플이 있어요."))
    ch = mix.shape[1]
    if x.ndim == 1:
        x = x[:, None]
    if x.ndim != 2:
        raise ProjectError(tr("로컬 스템의 채널 형식이 올바르지 않아요."))
    if x.shape[1] == 1 and ch > 1:
        x = np.repeat(x, ch, axis=1)
    elif ch == 1 and x.shape[1] == 2:
        x = x.mean(axis=1, keepdims=True)
    if x.shape[1] != ch:
        raise ProjectError(tr("로컬 스템의 채널 수가 원곡과 달라요."))
    return x if len(x) == len(mix) else stems.shift(x, 0, len(mix))


def _measure_part_lag(mix: np.ndarray, track: np.ndarray, sr: int, band) -> dict:
    """Measure lag on band-limited mid, verifying per-channel alignment when Mid cancels out."""
    m_lag = stems.global_lag(mix, track, sr, band=band, max_lag=0.02)
    if m_lag["locked"] or mix.shape[1] != 2:
        return m_lag
    db_l = stems.db(track[:, 0:1])
    db_r = stems.db(track[:, 1:2])
    if db_l <= -100 and db_r <= -100:
        return m_lag
    m_l = stems.global_lag(mix[:, 0:1], track[:, 0:1], sr, band=band, max_lag=0.02)
    m_r = stems.global_lag(mix[:, 1:2], track[:, 1:2], sr, band=band, max_lag=0.02)
    if abs(db_l - db_r) <= 20.0 and db_l > -100 and db_r > -100:
        if (m_l["locked"] and m_r["locked"] and not m_l["flip"] and not m_r["flip"]
                and abs(int(m_l["lag"]) - int(m_r["lag"])) <= 1):
            lag = int(round(0.5 * (int(m_l["lag"]) + int(m_r["lag"]))))
            return {**m_lag, "lag": lag, "locked": True, "flip": False}
        return m_lag
    dominant = m_l if db_l > db_r else m_r
    if dominant["locked"] and not dominant["flip"]:
        return {**m_lag, "lag": int(dominant["lag"]), "locked": True, "flip": False}
    return m_lag


def separate_local_stems(project: Project, mode: str = "vocals", *, accept_research_weights: bool = False,
                         replace_midi: bool = False, allow_download: bool = True,
                         require_stored_consent: bool = False, _runner=None, log=print) -> dict:
    """Publish float WAVs whose sum reconstructs the decoded mix on its original sample clock.

    An injected runner receives (mix, sample_rate, model_path) and returns time-major stems at that rate.
    """
    if mode not in MODES:
        raise ProjectError(tr("로컬 스템 모드는 vocals, 4stems, 6stems 중 하나여야 해요."))
    model_id, expected = MODES[mode]
    models.check_commercial_gate(
        model_id,
        accept_non_commercial_notice=accept_research_weights,
        require_stored_consent=require_stored_consent,
    )
    if _runner is None:
        _require("mlx_audio_separator" if mode == "vocals" else "demucs_mlx")
    spec = models.get_spec(model_id)
    log(f"모델 확인 중: {spec['name']} (최초 실행 시 약 {spec['size_mb']} MB)")
    path = (
        models.resolve_model(model_id, allow_download=allow_download)
        if mode == "vocals"
        else models.resolve_model(
            model_id, allow_download=allow_download, accept_non_commercial_notice=accept_research_weights,
        )
    )
    model_sha = models.sha256_file(path)
    meta = project.meta
    sr, ch = int(meta["sample_rate"]), int(meta["channels"])
    source_version = stems._source_version(project)
    mix = decode(source_version[0], sr, ch)
    if not len(mix) or not np.isfinite(mix).all():
        raise ProjectError(tr("분리할 수 있는 원곡 샘플이 없어요."))
    if _runner is None:
        log("이 컴퓨터에서 오디오 분리 중…")
        try:
            raw = _run_mlx(mix, sr, path, model_id)
        except (OSError, RuntimeError, ValueError, KeyError, ImportError, TypeError, AttributeError) as exc:
            if isinstance(exc, ProjectError):
                raise
            raise ProjectError(tr("로컬 스템 분리에 실패했어요: {error}", error=exc)) from exc
    else:
        raw = _runner(mix, sr, path)
    audio = {stems._canonical_part(part.lower()): _fit(track, mix) for part, track in raw.items()}
    if mode == "vocals" and "vocals" in audio:
        audio = {"vocals": audio["vocals"]}
    required = expected - {"instrumental"} if mode == "vocals" else expected - {"other"}
    if not required <= audio.keys() <= expected:
        raise ProjectError(tr("로컬 모델이 이 모드에 필요한 스템을 반환하지 않았어요."))

    mix_db = stems.db(mix)
    remainder = "instrumental" if mode == "vocals" else "other"
    raw_residual_sq = float(np.sum((mix.astype(np.float64) - sum(
        (t.astype(np.float64) for t in audio.values()), np.zeros_like(mix, dtype=np.float64)
    )) ** 2))
    drift_ms_by_part: dict[str, float | None] = {}
    pitch_ok_by_part: dict[str, bool] = {}
    alignment_by_part: dict[str, str] = {}
    all_aligned = True
    any_aligned = False
    max_unaligned_ms = 0.0
    for part, track in list(audio.items()):
        if part == remainder:
            continue
        track_db = stems.db(track)
        if track_db <= -100 or (track_db - mix_db) < stems.SILENT_DB:
            drift_ms_by_part[part] = 0.0
            pitch_ok_by_part[part] = False
            alignment_by_part[part] = "silent"
            continue
        band = stems.BANDS.get(part, stems.DEFAULT_BAND)
        m_lag = _measure_part_lag(mix, track, sr, band)
        if not m_lag["locked"]:
            drift_ms_by_part[part] = None
            pitch_ok_by_part[part] = False
            alignment_by_part[part] = "unknown"
            all_aligned = False
            continue
        lag = int(m_lag["lag"])
        if m_lag["flip"]:
            ms = round(abs(lag) * 1000 / sr, 2)
            drift_ms_by_part[part] = ms
            pitch_ok_by_part[part] = False
            alignment_by_part[part] = "unaligned"
            all_aligned = False
            max_unaligned_ms = max(max_unaligned_ms, ms)
            continue
        if lag != 0:
            aligned = False
            if abs(lag) <= int(0.01 * sr):
                shifted = stems.shift(track, lag, len(mix))
                cand_audio = {**audio, part: shifted}
                cand_sq = float(np.sum((mix.astype(np.float64) - sum(
                    (t.astype(np.float64) for t in cand_audio.values()), np.zeros_like(mix, dtype=np.float64)
                )) ** 2))
                recheck = _measure_part_lag(mix, shifted, sr, band)
                if cand_sq < raw_residual_sq and recheck["locked"] and not recheck["flip"] and abs(int(recheck["lag"])) <= 1:
                    audio[part] = shifted
                    raw_residual_sq = cand_sq
                    drift_ms_by_part[part] = 0.0
                    pitch_ok_by_part[part] = True
                    alignment_by_part[part] = "aligned"
                    aligned = True
                    any_aligned = True
            if not aligned:
                ms = round(abs(lag) * 1000 / sr, 2)
                drift_ms_by_part[part] = ms
                pitch_ok_by_part[part] = False
                alignment_by_part[part] = "unaligned"
                all_aligned = False
                max_unaligned_ms = max(max_unaligned_ms, ms)
        else:
            drift_ms_by_part[part] = 0.0
            pitch_ok_by_part[part] = True
            alignment_by_part[part] = "aligned"
            any_aligned = True

    # Accumulate in float64 so the measured null reflects the float files and not summation roundoff.
    residual = mix.astype(np.float64)
    for track in audio.values():
        residual -= track
    raw_db = round(stems.db(residual) - mix_db, 2)
    if remainder in audio:
        residual += audio[remainder]
    audio[remainder] = residual.astype(np.float32)
    residual -= audio[remainder]
    rms = np.sqrt(np.einsum("ij,ij->", mix, mix, dtype=np.float64) / mix.size)
    if rms:
        residual /= rms
    residual_db = round(stems.db(residual), 2)
    if not np.isfinite(residual_db) or residual_db >= -100:
        raise ProjectError(tr("로컬 스템을 합한 결과가 원곡과 일치하지 않아요."))

    sample_locked = all_aligned and any_aligned
    parts = []
    for part in sorted(audio, key=stems.ORDER.index):
        track = audio[part]
        track_db = stems.db(track)
        level = track_db - mix_db
        silent = track_db <= -100 or level < stems.SILENT_DB
        shape = None if silent else stems.mag_r(mix, track, sr, stems.BANDS.get(part, stems.DEFAULT_BAND))
        if part == remainder:
            if silent:
                p_drift: float | None = 0.0
                p_ok = False
                p_align = "silent"
            elif sample_locked:
                p_drift = 0.0
                p_ok = True
                p_align = "aligned"
            else:
                p_drift = round(max_unaligned_ms, 2) if max_unaligned_ms > 0 else None
                p_ok = False
                p_align = "unaligned" if max_unaligned_ms > 0 else "unknown"
        else:
            p_drift = drift_ms_by_part.get(part, 0.0)
            p_ok = (not silent) and pitch_ok_by_part.get(part, False)
            p_align = "silent" if silent else alignment_by_part.get(part, "unknown")
        parts.append({"part": part, "name": stems.PARTS[part], "fix": not silent, "pitch_ok": p_ok,
                      "alignment": p_align, "mag_r": None if shape is None else round(shape, 3),
                      "drift_ms": p_drift, "level_db": round(level, 1), "silent": silent})
    data = {"schema_version": 1, "parts": parts, "leftover_db": residual_db, "source": {
        "provider": "local-mlx", "mode": mode, "model": model_id, "model_sha": model_sha,
        "weights_license": models.get_spec(model_id)["weights_license"], "sample_locked": sample_locked,
        "raw_residual_rms_db": raw_db, "residual_rms_db": residual_db,
    }}
    log("스템 저장 및 음표 분석 중…")
    stems._publish(project, sr, data, audio, source_version, replace_midi=replace_midi, log=log)
    log(f"로컬 스템 {len(audio)}개, 합친 것과 원본의 차이 {residual_db}dB")
    return data
