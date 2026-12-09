import re

import numpy as np
import pytest

from aftertake_engine import chain, models, stems, stems_local
from aftertake_engine.project import ProjectError, decode, encode, read_json, write_json
from test_engine import SR, _smf, _stem_project
from test_pitch_fix import NOTES, _band, _mark, _pitch, _sung


@pytest.fixture
def model_file(tmp_path, monkeypatch):
    path = tmp_path / "model.safetensors"
    path.write_bytes(b"synthetic checkpoint")
    monkeypatch.setenv("AFTERTAKE_MODEL_CACHE", str(tmp_path / "model-cache"))
    resolve = models.resolve_model

    def resolve_fixture(model_id, *, allow_download=True, accept_non_commercial_notice=False):
        if model_id.startswith("htdemucs") and not accept_non_commercial_notice:
            return resolve(model_id, allow_download=allow_download,
                           accept_non_commercial_notice=accept_non_commercial_notice)
        return path

    monkeypatch.setattr(models, "resolve_model", resolve_fixture)
    return path


def _split(project, vocals, **kwargs):
    return stems_local.separate_local_stems(project, allow_download=False,
                                            _runner=lambda *_: {"vocals": vocals}, log=lambda _: None, **kwargs)


def _tracks(project, result):
    meta = project.meta
    return {p["part"]: decode(project.root / p["file"], meta["sample_rate"], meta["channels"])
            for p in result["parts"] if p.get("file")}


def test_kim_vocals_and_residual_are_sample_locked(tmp_path, model_file):
    vocals, band = _sung(NOTES), _band()
    mix = vocals + band
    project, _ = _stem_project(tmp_path, mix, {})
    result = _split(project, vocals)
    tracks = _tracks(project, result)
    assert result == read_json(project.root / "stems.json")
    assert result["source"]["provider"] == "local-mlx"
    assert result["source"]["model_sha"] == models.sha256_file(model_file)
    assert "MIT" in result["source"]["weights_license"]
    assert result["source"]["sample_locked"] is True
    assert result["source"]["raw_residual_rms_db"] == round(stems.db(mix - vocals) - stems.db(mix), 2)
    assert result["leftover_db"] == result["source"]["residual_rms_db"] < -100
    for p in result["parts"]:
        assert p["pitch_ok"] and p["fix"] and p["drift_ms"] == 0.0
        assert re.fullmatch(rf"stems/{p['part']}-[0-9a-f]{{6}}\.wav", p["file"])
    np.testing.assert_array_equal(tracks["vocals"], vocals)
    np.testing.assert_array_equal(tracks["instrumental"], mix - vocals)
    np.testing.assert_allclose(tracks["vocals"] + tracks["instrumental"], mix, atol=3e-8)


@pytest.mark.parametrize("mode", ["4stems", "6stems"])
def test_demucs_gates_before_runtime_and_puts_residual_in_other(tmp_path, model_file, monkeypatch, mode):
    rng = np.random.default_rng(6)
    mix = rng.normal(0, 0.02, (SR // 3, 2)).astype(np.float32)
    project, _ = _stem_project(tmp_path, mix, {})

    def forbidden(_):
        pytest.fail("MLX was loaded before the Demucs license check")

    monkeypatch.setattr(stems_local, "_require", forbidden)
    with pytest.raises(ProjectError, match="#327"):
        stems_local.separate_local_stems(project, mode)
    assert not (project.root / "stems.json").exists()

    names = ["vocals", "drums", "bass", "other"]
    if mode == "6stems":
        names.extend(("piano", "guitar"))
    # The model returned short tracks and a sum at half the mix level.
    raw = {part: mix[:-11] * np.float32(0.5 / len(names)) for part in names}
    result = stems_local.separate_local_stems(project, mode, accept_research_weights=True, allow_download=False,
                                             _runner=lambda *_: raw, log=lambda _: None)
    tracks = _tracks(project, result)
    assert set(tracks) == {stems._canonical_part(p) for p in names}
    assert result["source"]["model"] == ("htdemucs" if mode == "4stems" else "htdemucs_6s")
    assert "#327" in result["source"]["weights_license"]
    assert result["source"]["raw_residual_rms_db"] == pytest.approx(-6.0, abs=0.05)
    assert result["source"]["residual_rms_db"] < -100
    assert all(x.shape == mix.shape for x in tracks.values())
    np.testing.assert_array_equal(tracks["other"][-11:], mix[-11:])
    np.testing.assert_allclose(sum(tracks.values()), mix, atol=2e-8)


def test_generations_preserve_midi_and_old_manifest_on_failure(tmp_path, model_file, monkeypatch):
    vocals, band = _sung(NOTES), _band()
    project, _ = _stem_project(tmp_path, vocals + band, {})
    midi = _smf([[(0, b"\x90\x45\x64"), (480, b"\x80\x45\x00")]])
    manifest = {"schema_version": 1, "files": {"vocals.mid": {"clock": "song", "source": "midi"}}}
    write_json(project.root / "midi/manifest.json", manifest)
    mid = project.root / "midi/vocals.mid"
    mid.write_bytes(midi)
    old = _split(project, vocals)
    old_wavs = set((project.root / "stems").glob("*.wav"))
    assert mid.read_bytes() == midi and read_json(project.root / "midi/manifest.json") == manifest
    assert read_json(project.root / "melody.json")["tracks"][0]["source"] == "midi"

    # Reject invalid samples even if they fall just outside the target length.
    bad = np.vstack([vocals, [np.nan, np.inf]])
    with pytest.raises(ProjectError, match="NaN"):
        _split(project, bad)
    assert old == read_json(project.root / "stems.json")

    def replace_audio(*_):
        encode(vocals + band * 0.8, project.audio_path, SR, float32=True)
        return {"vocals": vocals}

    with pytest.raises(ProjectError, match="원곡 파일이 바뀌었어요"):
        stems_local.separate_local_stems(project, _runner=replace_audio, allow_download=False, log=lambda _: None)
    assert old == read_json(project.root / "stems.json")

    def broken_encode(audio, path, sr, **kwargs):
        if path.name.startswith("instrumental-"):
            raise OSError("synthetic write failure")
        encode(audio, path, sr, **kwargs)

    with monkeypatch.context() as patch:
        patch.setattr(stems, "encode", broken_encode)
        with pytest.raises(OSError, match="synthetic write failure"):
            _split(project, vocals, replace_midi=True)
    assert old == read_json(project.root / "stems.json")
    assert set((project.root / "stems").glob("*.wav")) == old_wavs
    assert mid.exists() and (project.root / "midi/manifest.json").exists()

    new = _split(project, vocals, replace_midi=True)
    assert new["at"] != old["at"]
    assert set((project.root / "stems").glob("*.wav")).isdisjoint(old_wavs)
    assert not mid.exists() and not (project.root / "midi/manifest.json").exists()


@pytest.mark.parametrize("index", range(3))
def test_others_of_sums_only_complete_active_sets(tmp_path, index):
    parts = sorted(stems.COMPLETE_SETS[index])
    if "keyboard" in parts:
        parts[parts.index("keyboard")] = "piano"
    project, _ = _stem_project(tmp_path, np.zeros((SR // 5, 2), dtype=np.float32), {})
    entries, tracks = [], {}
    for i, part in enumerate(parts):
        rel = f"stems/{part}-012abc.wav"
        length = 65 if i % 2 == 0 else 133
        tracks[part] = np.full((length, 2), (i + 1) / 16, dtype=np.float32)
        encode(tracks[part], project.root / rel, SR, float32=True)
        entries.append({"part": part, "file": rel})
    excluded = "keyboard" if index == 2 else "vocals"
    total = np.zeros((100, 2), dtype=np.float32)
    for part, track in tracks.items():
        if stems._canonical_part(part) != excluded:
            total[:min(len(track), len(total))] += track[:len(total)]
    data = {"parts": entries}
    write_json(project.root / "stems.json", data)
    np.testing.assert_array_equal(stems.others_of(project, excluded, SR, 2, 100), total)
    if index == 2:
        np.testing.assert_array_equal(stems.others_of(project, "piano", SR, 2, 100), total)
    data["parts"][0]["silent"] = True
    write_json(project.root / "stems.json", data)
    assert stems.others_of(project, excluded, SR, 2, 100) is None


def test_chain_renders_pitch_on_local_stems_and_refuses_suno(tmp_path, model_file):
    vocals, band = _sung(NOTES), _band()
    project, raw = _stem_project(tmp_path, vocals + band, {"vocals": vocals, "instrumental": band})
    mark = _mark(project, [_pitch(-50)])
    _split(project, vocals)
    result = chain.render(project, mark["id"])
    assert result["stem"]["pitch_ok"]
    assert result["intended"][0]["cents"] == -50
    assert (project.root / result["file"]).is_file()

    write_json(project.root / "midi/manifest.json", {"files": {}})
    suno = stems.import_stems(project, raw, log=lambda _: None)
    assert all(p["pitch_ok"] is False for p in suno["parts"])
    assert not (project.root / "midi/manifest.json").exists()
    with pytest.raises(ProjectError, match="Suno 스템"):
        chain.render(project, mark["id"])


def test_local_stems_lag_alignment_and_silent_handling(tmp_path, model_file):
    vocals, band = _sung(NOTES), _band()
    mix = vocals + band
    project, _ = _stem_project(tmp_path, mix, {})

    # 1. Small resampler-like delay (<= 10 ms, 6 samples at 48 kHz) is detected and aligned back to pitch_ok=True
    res_small = _split(project, np.roll(vocals, 6, axis=0))
    voc_part = next(p for p in res_small["parts"] if p["part"] == "vocals")
    assert voc_part["pitch_ok"] is True and voc_part["drift_ms"] == 0.0 and voc_part["fix"] is True

    # 2. Large unaligned delay (> 10 ms, 16 ms at 48 kHz) marks drift_ms > 0, pitch_ok=False, sample_locked=False
    bad_delay = int(0.016 * SR)
    res_bad = _split(project, np.roll(vocals, bad_delay, axis=0))
    assert res_bad["source"]["sample_locked"] is False
    bad_voc = next(p for p in res_bad["parts"] if p["part"] == "vocals")
    assert bad_voc["pitch_ok"] is False and bad_voc["drift_ms"] > 10.0

    # 3. 6-stem local split with a silent stem sets fix=False on silent part AND still keeps others_of complete
    raw_6 = {
        "vocals": vocals,
        "drums": band * 0.4,
        "bass": band * 0.3,
        "guitar": np.zeros_like(vocals),
        "piano": band * 0.2,
        "other": band * 0.1,
    }
    res_6 = stems_local.separate_local_stems(
        project, "6stems", accept_research_weights=True, allow_download=False,
        _runner=lambda *_: raw_6, log=lambda _: None,
    )
    guitar = next(p for p in res_6["parts"] if p["part"] == "guitar")
    assert guitar["silent"] is True and guitar["fix"] is False and guitar["pitch_ok"] is False
    assert stems.others_of(project, "vocals", SR, 2, len(mix)) is not None


def test_local_stems_unverifiable_and_flipped_stems_block_pitch_ok(tmp_path, model_file):
    vocals, band = _sung(NOTES), _band()
    mix = vocals + band
    project, _ = _stem_project(tmp_path, mix, {})
    mark = _mark(project, [_pitch(-50.0)])

    # 1. Uncorrelated noise vocal stem cannot be lag-verified (alignment="unknown", pitch_ok=False)
    rng = np.random.default_rng(99)
    uncorr = rng.normal(0, 0.12, vocals.shape).astype(np.float32)
    res_unknown = _split(project, uncorr)
    voc_u = next(p for p in res_unknown["parts"] if p["part"] == "vocals")
    assert voc_u["alignment"] == "unknown"
    assert voc_u["pitch_ok"] is False
    assert voc_u["drift_ms"] is None
    assert res_unknown["source"]["sample_locked"] is False
    with pytest.raises(ProjectError, match="Suno 스템"):
        chain.render(project, mark["id"])

    # 2. Polarity-flipped vocal stem is rejected as unaligned and cannot shift pitch
    res_flip = _split(project, -vocals)
    voc_f = next(p for p in res_flip["parts"] if p["part"] == "vocals")
    assert voc_f["alignment"] == "unaligned"
    assert voc_f["pitch_ok"] is False
    assert res_flip["source"]["sample_locked"] is False
    with pytest.raises(ProjectError, match="Suno 스템"):
        chain.render(project, mark["id"])
