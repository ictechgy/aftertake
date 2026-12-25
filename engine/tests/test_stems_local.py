import re
import sys
from types import SimpleNamespace

import numpy as np
import pytest

from aftertake_engine import _os, chain, melody, models, stems, stems_local
from aftertake_engine.project import ProjectError, decode, encode, read_json, write_json
from test_engine import SR, _smf, _stem_project
from test_pitch_fix import NOTES, _band, _mark, _pitch, _sung

ONNX_ID = "kim-melband-roformer-onnx"
ONNX_NO_SIX = "6stems를 지원하지 않아요"


@pytest.fixture(autouse=True)
def mlx_backend(monkeypatch):
    """The injected runners below stand in for MLX, whichever runtime this machine has (CI runs without
    `[ml-mlx]`, and Windows has no MLX): the ONNX tests switch the backend themselves."""
    monkeypatch.setenv(stems_local.BACKEND_ENV, "mlx")


@pytest.fixture
def model_file(tmp_path, monkeypatch):
    path = tmp_path / "model.safetensors"
    path.write_bytes(b"synthetic checkpoint")
    monkeypatch.setenv("AFTERTAKE_MODEL_CACHE", str(tmp_path / "model-cache"))
    resolve = models.resolve_model

    def resolve_fixture(model_id, *, allow_download=True, accept_non_commercial_notice=False, log=None):
        if not models.get_spec(model_id).get("commercial_safe", True) and not accept_non_commercial_notice:
            return resolve(model_id, allow_download=allow_download,
                           accept_non_commercial_notice=accept_non_commercial_notice, log=log)
        return path

    monkeypatch.setattr(models, "resolve_model", resolve_fixture)
    return path


def _split(project, vocals, **kwargs):
    kwargs.setdefault("accept_research_weights", True)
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
    with pytest.raises(ProjectError, match="상업 사용 주의"):
        _split(project, vocals, accept_research_weights=False)
    result = _split(project, vocals)
    tracks = _tracks(project, result)
    assert result == read_json(project.root / "stems.json")
    assert result["source"]["provider"] == "local-mlx"
    assert result["source"]["model_sha"] == models.sha256_file(model_file)
    assert "MIT" in result["source"]["weights_license"]
    assert result["source"]["license_tier"] == "dataset_notice"
    assert result["source"]["commercial_safe"] is False
    assert result["source"]["remainder_folded"] is True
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
        stems_local.separate_local_stems(project, _runner=replace_audio, accept_research_weights=True,
                                         allow_download=False, log=lambda _: None)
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


# -- the ONNX Runtime backend (Windows, and a Mac without MLX) -------------------------------------------------
def _cfg(**over):
    return {**models.get_spec(ONNX_ID)["onnx"], **over}


class _Node:
    def __init__(self, name, shape):
        self.name, self.shape = name, shape


class _FakeOrt:
    """A stand-in for the registry's graph: a mask of `gain` on the spectrogram (or on the waveform when the
    STFT is inside). `fail` makes it an accelerator that breaks when it runs: "raise" or "nan"."""

    def __init__(self, cfg, *, gain=0.5, providers=("CPUExecutionProvider",), fail=None, names=None, shape=None):
        self.cfg, self.gain, self.providers, self.fail, self.calls = cfg, gain, list(providers), fail, 0
        chunk = cfg["chunk_size"]
        if cfg.get("stft") == "outside":
            want = [1, 2 * cfg["channels"], cfg["n_fft"] // 2 + 1, chunk // cfg["hop_length"] + 1]
        else:
            want = [1, cfg["channels"], chunk]
        self.shape = shape or want
        self.names = names or (cfg["input"], cfg["output"])

    def get_inputs(self):
        return [_Node(self.names[0], self.shape)]

    def get_outputs(self):
        return [_Node(self.names[1], self.shape)]

    def get_providers(self):
        return self.providers

    def run(self, names, feed):
        assert names == [self.cfg["output"]] and list(feed) == [self.cfg["input"]]
        x = feed[self.cfg["input"]]
        assert x.dtype == np.float32 and list(x.shape) == self.shape
        self.calls += 1
        if self.fail == "raise":
            raise RuntimeError("synthetic accelerator failure")
        return [np.full_like(x, np.nan) if self.fail == "nan" else x * np.float32(self.gain)]


@pytest.fixture
def onnx_backend(monkeypatch, model_file):
    """The ONNX backend on the fake graph: no onnxruntime needed, the registry's real config and STFT pair."""
    monkeypatch.setenv(stems_local.BACKEND_ENV, "onnx")
    monkeypatch.setattr(stems_local, "_require", lambda *a, **k: None)
    opened = []

    def open_session(path, cfg, *, cpu=False):
        assert path == model_file and cfg == _cfg()
        opened.append(_FakeOrt(cfg))
        return opened[-1]

    monkeypatch.setattr(stems_local, "_open_session", open_session)
    return opened


def test_backend_env_wins_then_mlx_where_it_imports(monkeypatch):
    monkeypatch.setattr(stems_local, "_mlx_importable", lambda: True)
    monkeypatch.setenv(stems_local.BACKEND_ENV, "onnx")
    assert stems_local._backend() == "onnx"
    monkeypatch.setattr(stems_local, "_mlx_importable", lambda: False)
    monkeypatch.setenv(stems_local.BACKEND_ENV, " MLX ")
    assert stems_local._backend() == "mlx"            # asked for by name, even where it cannot load
    monkeypatch.setenv(stems_local.BACKEND_ENV, "cuda")
    with pytest.raises(ProjectError, match="mlx 또는 onnx여야"):
        stems_local._backend()
    monkeypatch.delenv(stems_local.BACKEND_ENV)
    assert stems_local._backend() == "onnx"
    monkeypatch.setattr(stems_local, "_mlx_importable", lambda: True)
    assert stems_local._backend() == "mlx"            # an Apple silicon Mac with [ml-mlx]: as before


def test_mlx_is_only_tried_on_apple_silicon(monkeypatch):
    monkeypatch.setitem(sys.modules, "mlx.core", SimpleNamespace())
    monkeypatch.setattr(_os, "apple_silicon", lambda: False)
    assert stems_local._mlx_importable() is False     # Windows, an Intel Mac: ONNX
    monkeypatch.setattr(_os, "apple_silicon", lambda: True)
    assert stems_local._mlx_importable() is True
    monkeypatch.setitem(sys.modules, "mlx.core", None)   # Apple silicon without [ml-mlx]
    assert stems_local._mlx_importable() is False


@pytest.mark.parametrize(("platform", "machine", "want"), [
    ("darwin", "arm64", True), ("darwin", "x86_64", False), ("win32", "AMD64", False),
    ("win32", "ARM64", False), ("linux", "aarch64", False),
])
def test_apple_silicon_per_system(platform, machine, want):
    assert _os.apple_silicon(platform, machine) is want


def test_resample_ffmpeg_keeps_shape_length_and_time_zero():
    rng = np.random.default_rng(7)
    n = SR * 2
    t = np.arange(n) / SR
    tones = lambda: sum(rng.uniform(0.005, 0.02) * np.sin(2 * np.pi * rng.uniform(100, 15000) * t
                                                          + rng.uniform(0, 6.3)) for _ in range(40))
    x = np.stack([tones(), tones()], axis=1).astype(np.float32)
    y = stems_local._resample_ffmpeg(x, SR, 44100)
    assert y.dtype == np.float32 and y.shape == (n * 44100 // SR, 2) and np.isfinite(y).all()
    back = stems_local._resample_ffmpeg(y, 44100, SR)
    assert back.shape == x.shape and np.isfinite(back).all()
    inner = slice(SR // 10, -SR // 10)
    assert stems.db(back[inner] - x[inner]) - stems.db(x[inner]) < -60      # no delay, no level change
    lag = stems.global_lag(x, back, SR, band=(300, 4000), max_lag=0.02)
    assert lag["locked"] and lag["lag"] == 0 and not lag["flip"]
    assert stems_local._resample_ffmpeg(x[:, 0], SR, 44100).shape == (len(y), 1)
    np.testing.assert_array_equal(stems_local._resample_ffmpeg(x, SR, SR), x)
    assert stems_local._resample_ffmpeg(np.zeros((0, 2), np.float32), SR, 44100).shape == (0, 2)


def test_stft_pair_is_torchs_centred_reflect_stft_and_inverts():
    n_fft, hop = 2048, 441
    window = 0.5 - 0.5 * np.cos(2 * np.pi * np.arange(n_fft) / n_fft)      # torch.hann_window(2048): periodic
    x = np.random.default_rng(3).normal(0, 0.1, (2, 8820))
    spec = stems_local._stft(x, n_fft, hop, window)
    assert spec.shape == (2, n_fft // 2 + 1, 8820 // hop + 1)
    np.testing.assert_allclose(spec[:, :, 5], np.fft.rfft(x[:, 5 * hop - n_fft // 2:5 * hop + n_fft // 2] * window))
    reflected = np.concatenate([x[:, n_fft // 2:0:-1], x[:, :n_fft // 2]], axis=1)
    np.testing.assert_allclose(spec[:, :, 0], np.fft.rfft(reflected * window))
    np.testing.assert_allclose(stems_local._istft(spec, n_fft, hop, window, 8820), x, atol=1e-12)


@pytest.mark.parametrize("seconds", [0.03, 0.08, 0.15, 0.5])
def test_overlap_add_rebuilds_the_signal_through_the_chunks(seconds):
    cfg = {"chunk_size": 4410, "num_overlap": 2}         # an 8 s chunk scaled to 0.1 s: a 4.5 ms fade
    n = int(seconds * 44100)
    x = np.random.default_rng(1).normal(0, 0.1, (2, n)).astype(np.float32)
    seen = []

    def model(part):
        assert part.shape == (2, 4410) and part.dtype == np.float32
        seen.append(part)
        return part * 0.5

    y = stems_local._demix(x, cfg, model)
    assert y.shape == x.shape
    np.testing.assert_allclose(y, 0.5 * x, atol=1e-6)
    border = 4410 - 2205
    padded = n > 2 * border                             # a short take runs without the reflected border
    assert len(seen) == len(range(0, n + 2 * border * padded, 2205))


def test_both_graph_kinds_give_the_masked_waveform():
    part = np.random.default_rng(4).normal(0, 0.1, (2, 4410)).astype(np.float32)
    spectral = _cfg(chunk_size=4410)                     # spectrogram in and out ([1, 4, 1025, 11])
    np.testing.assert_allclose(stems_local._chunk_model(_FakeOrt(spectral), spectral)(part), 0.5 * part, atol=1e-6)
    wave = _cfg(chunk_size=4410, stft="inside", input="mix", output="vocals")
    session = _FakeOrt(wave)
    stems_local._check_graph(session, wave)
    np.testing.assert_allclose(stems_local._chunk_model(session, wave)(part), 0.5 * part, atol=1e-7)


@pytest.mark.parametrize("bad", [{"names": ("audio", "stems_spec")}, {"names": ("mix_spec", "vocals")},
                                 {"shape": [1, 4, 1025, 401]}, {"shape": [1, 2, 352800]}])
def test_onnx_graph_must_match_the_registry_config(bad):
    cfg = _cfg()
    stems_local._check_graph(_FakeOrt(cfg), cfg)
    with pytest.raises(ProjectError, match="입출력이 설정과 맞지 않아요"):
        stems_local._check_graph(_FakeOrt(cfg, **bad), cfg)


def test_onnx_split_is_local_onnx_sample_locked_and_nulls(tmp_path, model_file, onnx_backend):
    vocals, band = _sung(NOTES), _band()
    mix = vocals + band
    project, _ = _stem_project(tmp_path, mix, {})
    logs = []
    result = stems_local.separate_local_stems(project, accept_research_weights=True, allow_download=False, log=logs.append)
    src = result["source"]
    assert result == read_json(project.root / "stems.json")
    assert src["provider"] == "local-onnx" and src["model"] == stems_local.KIM and src["mode"] == "vocals"
    assert src["model_sha"] == models.sha256_file(model_file)
    assert src["weights_license"].startswith("MIT") and src["sample_locked"] is True
    assert src["license_tier"] == "dataset_notice" and src["commercial_safe"] is False
    assert result["leftover_db"] == src["residual_rms_db"] < -100
    assert all(p["pitch_ok"] and p["alignment"] == "aligned" and p["drift_ms"] == 0.0 for p in result["parts"])
    tracks = _tracks(project, result)
    np.testing.assert_allclose(tracks["vocals"] + tracks["instrumental"], mix, atol=3e-8)
    # the fake graph halves the spectrum: the vocal stem is half the mix, on the mix's own clock
    inner = slice(SR // 10, -SR // 10)
    assert stems.db(tracks["vocals"][inner] - 0.5 * mix[inner]) - stems.db(mix[inner]) < -40
    assert len(onnx_backend) == 1 and onnx_backend[0].calls == 2     # 6 s at 44.1 kHz: two 8 s chunks
    assert any(line.startswith("보컬 분리 중") for line in logs)
    assert stems.others_of(project, "vocals", SR, 2, len(mix)) is not None


def test_chain_moves_a_note_on_local_onnx_stems(tmp_path, model_file, onnx_backend):
    vocals, band = _sung(NOTES), _band()
    project, _ = _stem_project(tmp_path, vocals + band, {})
    mark = _mark(project, [_pitch(-50)])
    stems_local.separate_local_stems(project, accept_research_weights=True, allow_download=False, log=lambda _: None)
    assert chain.stem_pitchable(project, "vocals")
    result = chain.render(project, mark["id"])
    assert result["stem"]["pitch_ok"] and result["intended"][0]["cents"] == -50
    assert (project.root / result["file"]).is_file()


def test_local_onnx_counts_as_a_local_split_where_local_mlx_does():
    for provider in ("local-mlx", "local-onnx"):
        assert stems.local_split({"provider": provider})
        assert chain._pitchable({"source": {"provider": provider}}, {"part": "vocals"})
    assert not stems.local_split({"provider": "suno"}) and not stems.local_split(None)
    assert not chain._pitchable({"source": {"provider": "suno"}}, {"part": "vocals"})
    assert stems_local.PROVIDERS == {"mlx": "local-mlx", "onnx": "local-onnx"}


@pytest.mark.parametrize("mode", ["6stems"])     # 4stems on ONNX is the hybrid (test_stems_wave_b)
def test_onnx_refuses_six_stems_before_the_license_notice(tmp_path, model_file, monkeypatch, mode):
    monkeypatch.setenv(stems_local.BACKEND_ENV, "onnx")
    monkeypatch.setattr(stems_local, "_require", lambda *a, **k: pytest.fail("a runtime was loaded"))
    project, _ = _stem_project(tmp_path, np.zeros((SR // 4, 2), np.float32), {})
    for accept in (False, True):
        with pytest.raises(ProjectError, match=ONNX_NO_SIX):
            stems_local.separate_local_stems(project, mode, accept_research_weights=accept, allow_download=False,
                                             _runner=lambda *_: pytest.fail("ran"), log=lambda _: None)
    assert not models.has_consent(stems_local.MODES[mode][0])   # no #327 consent taken for weights it can't run
    assert not (project.root / "stems.json").exists()
    monkeypatch.setenv("AFTERTAKE_LANG", "en")
    with pytest.raises(ProjectError, match=r"does not support 6stems.*MLX on a Mac with Apple silicon"):
        stems_local.separate_local_stems(project, mode, allow_download=False, log=lambda _: None)


def test_onnx_without_the_runtime_names_the_extra(tmp_path, model_file, monkeypatch):
    monkeypatch.setenv(stems_local.BACKEND_ENV, "onnx")
    monkeypatch.setitem(sys.modules, "onnxruntime", None)
    project, _ = _stem_project(tmp_path, np.zeros((SR // 4, 2), np.float32), {})
    with pytest.raises(ProjectError, match=r"\[ml-onnx\].*ml-win"):
        stems_local.separate_local_stems(project, accept_research_weights=True, allow_download=False, log=lambda _: None)


@pytest.mark.parametrize("fail", ["raise", "nan"])
def test_onnx_accelerator_failure_goes_on_on_the_cpu(tmp_path, monkeypatch, fail):
    gpu = _FakeOrt(_cfg(), providers=["DmlExecutionProvider", "CPUExecutionProvider"], fail=fail)
    on_cpu = _FakeOrt(_cfg())
    opened = []

    def open_session(path, cfg, *, cpu=False):
        opened.append(cpu)
        return on_cpu if cpu else gpu

    monkeypatch.setattr(stems_local, "_open_session", open_session)
    t = np.arange(SR) / SR
    mix = (0.2 * np.sin(2 * np.pi * 330 * t))[:, None].astype(np.float32)     # one mono second
    logs = []
    out = stems_local._run_onnx(mix, SR, tmp_path / "m.onnx", ONNX_ID, log=logs.append)["vocals"]
    assert out.shape == mix.shape and np.isfinite(out).all()
    assert opened == [False, True] and gpu.calls == 1 and on_cpu.calls == 1
    assert any("CPU로 이어서" in line for line in logs)
    inner = slice(SR // 10, -SR // 10)
    assert stems.db(out[inner] - 0.5 * mix[inner]) - stems.db(mix[inner]) < -60


def test_the_shared_onnx_session_skips_what_this_graph_fails_on(tmp_path, monkeypatch):
    made = []

    class Session:
        def __init__(self, path, providers, sess_options=None):
            made.append(providers)

    fake = SimpleNamespace(InferenceSession=Session,
                           get_available_providers=lambda: ["CoreMLExecutionProvider", "CPUExecutionProvider"])
    monkeypatch.setitem(sys.modules, "onnxruntime", fake)
    cfg, path = _cfg(), tmp_path / "m.onnx"
    stems_local._open_session(path, cfg)
    assert made[-1] == ["CPUExecutionProvider"]          # Core ML compiles this graph for ~36 s, then refuses it
    melody.open_ort_session(path)
    assert made[-1] == ["CoreMLExecutionProvider", "CPUExecutionProvider"]    # other models: as before
    fake.get_available_providers = lambda: ["DmlExecutionProvider", "CPUExecutionProvider"]
    stems_local._open_session(path, cfg)
    assert made[-1] == ["DmlExecutionProvider", "CPUExecutionProvider"]       # Windows [ml-win]: DirectML first
    stems_local._open_session(path, cfg, cpu=True)
    assert made[-1] == ["CPUExecutionProvider"]


DML, CPU = "DmlExecutionProvider", "CPUExecutionProvider"


@pytest.fixture
def runtime(monkeypatch, model_file):
    """A stand-in for onnxruntime itself, with the real sessions code over it: `offers` is what it has, and `gpu`
    how its accelerator behaves ("ok"; "start": the session opens on the CPU instead, as onnxruntime does by
    itself; "refuse": it raises on the graph; "raise" / "nan" on a chunk; "slip": onnxruntime goes over to the
    CPU inside a run and gives good samples)."""
    monkeypatch.setenv(stems_local.BACKEND_ENV, "onnx")
    monkeypatch.setattr(stems_local, "_require", lambda *a, **k: None)
    state = SimpleNamespace(offers=[DML, CPU], gpu="ok", opened=[])

    class Session(_FakeOrt):
        def __init__(self, path, providers, sess_options=None):
            on_gpu = providers[0] != CPU
            if on_gpu and state.gpu == "refuse":
                raise RuntimeError("synthetic: the accelerator refused the graph")
            super().__init__(_cfg(), providers=[CPU] if on_gpu and state.gpu == "start" else list(providers),
                             fail=state.gpu if on_gpu and state.gpu in ("raise", "nan") else None)
            state.opened.append(self)

        def run(self, names, feed):
            if self.providers[0] != CPU and state.gpu == "slip":
                self.providers = [CPU]
            return super().run(names, feed)

    monkeypatch.setitem(sys.modules, "onnxruntime", SimpleNamespace(
        InferenceSession=Session, get_available_providers=lambda: list(state.offers)))
    return state


def _split_source(tmp_path):
    t = np.arange(SR) / SR
    mix = (0.2 * np.sin(2 * np.pi * 330 * t))[:, None].repeat(2, axis=1).astype(np.float32)
    project, _ = _stem_project(tmp_path, mix, {})
    data = stems_local.separate_local_stems(project, accept_research_weights=True, allow_download=False,
                                            log=lambda _: None)
    assert data == read_json(project.root / "stems.json")
    return data["source"]


@pytest.mark.parametrize("gpu, provider, fallback", [
    ("ok", DML, False),
    ("start", CPU, True),       # onnxruntime opened it on the CPU and only printed so
    ("refuse", CPU, True),
    ("raise", CPU, True),
    ("nan", CPU, True),
    ("slip", CPU, True),        # onnxruntime went over to the CPU inside a run, with no error to catch
])
def test_a_split_names_the_provider_that_really_ran(tmp_path, runtime, gpu, provider, fallback):
    runtime.gpu = gpu
    source = _split_source(tmp_path)
    assert source["provider"] == "local-onnx"
    assert (source["execution_provider"], source["cpu_fallback"]) == (provider, fallback)


def test_a_computer_with_no_accelerator_ran_on_the_cpu_and_fell_back_from_nothing(tmp_path, runtime):
    runtime.offers = [CPU]
    source = _split_source(tmp_path)
    assert (source["execution_provider"], source["cpu_fallback"]) == (CPU, False)


def test_an_excluded_accelerator_is_no_fallback(tmp_path, runtime):
    runtime.offers = ["CoreMLExecutionProvider", CPU]        # Kim's config leaves Core ML out
    source = _split_source(tmp_path)
    assert (source["execution_provider"], source["cpu_fallback"]) == (CPU, False)


def test_a_split_without_onnxruntime_names_no_provider(tmp_path, model_file, monkeypatch):
    monkeypatch.setenv(stems_local.BACKEND_ENV, "mlx")
    mix = np.random.default_rng(5).normal(0, 0.1, (SR, 2)).astype(np.float32)
    project, _ = _stem_project(tmp_path, mix, {})
    data = stems_local.separate_local_stems(project, accept_research_weights=True, allow_download=False,
                                            _runner=lambda m, sr, path: {"vocals": 0.5 * m}, log=lambda _: None)
    assert data["source"]["provider"] == "local-mlx"
    assert (data["source"]["execution_provider"], data["source"]["cpu_fallback"]) == (None, False)


def test_one_graph_on_the_cpu_makes_the_whole_split_the_cpus():
    def ran(provider, fallback=False):
        graph = stems_local._Execution({"ort_exclude": list(melody.ORT_PROVIDERS)})
        graph.provider, graph.cpu_fallback = provider, fallback
        return graph
    assert stems_local._executed([ran(DML), ran(DML)]) == {"execution_provider": DML, "cpu_fallback": False}
    assert stems_local._executed([ran(DML), ran(CPU)]) == {"execution_provider": CPU, "cpu_fallback": False}
    assert stems_local._executed([ran(CPU, True), ran(DML)]) == {"execution_provider": CPU, "cpu_fallback": True}
    assert stems_local._executed([]) == {"execution_provider": None, "cpu_fallback": False}


def test_the_onnx_export_is_pinned_and_described(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_MODEL_CACHE", str(tmp_path / "model-cache"))
    spec = models.get_spec(ONNX_ID)
    assert re.fullmatch(r"[0-9a-f]{40}", spec["revision"]) and re.fullmatch(r"[0-9a-f]{64}", spec["sha256"])
    assert set(spec["extra_files"]) == set(spec["extra_sha256"]) == {"LICENSE"}
    assert spec["weights_license"] == models.get_spec(stems_local.KIM)["weights_license"]   # one checkpoint
    assert spec["runtime"] == "ml-onnx" and stems_local.ONNX_MODELS == {stems_local.KIM: ONNX_ID}
    cfg = spec["onnx"]
    assert cfg["stft"] == "outside" and cfg["chunk_size"] // cfg["hop_length"] + 1 == 801
    assert cfg["n_fft"] // 2 + 1 == 1025 and cfg["sample_rate"] == 44100 and cfg["num_overlap"] == 2
    status = models.model_status(ONNX_ID)
    assert status["commercial_safe"] is False and status["license_tier"] == "dataset_notice" and status["consented"] is False
    models.record_consent(ONNX_ID)
    assert models.model_status(ONNX_ID)["consented"] is True


@pytest.mark.parametrize("sources, expected_prefix, shifts, bagged", [
    (("drums", "bass", "other", "vocals"), "4스템 분리 중…", 0, False),
    (("drums", "bass", "other", "vocals", "guitar", "piano"), "6스템 분리 중…", 2, True),
])
def test_mlx_demucs_emits_batch_progress_and_checks_cancel(tmp_path, monkeypatch, sources, expected_prefix, shifts, bagged):
    import random
    import types

    sr = 44100
    seg_sec = 2.0
    mix = np.zeros((int(sr * 5.0), 2), dtype=np.float32)

    class _FakeArray:
        def __init__(self, data):
            self.data = np.asarray(data, dtype=np.float32)
            self.shape = self.data.shape

        def astype(self, dtype):
            return _FakeArray(self.data.astype(dtype))

        def __getitem__(self, item):
            return _FakeArray(self.data[item])

        def __array__(self, dtype=None):
            return np.asarray(self.data, dtype=dtype)

    class _SubModel:
        def __init__(self):
            self.samplerate = sr
            self.segment = seg_sec
            self.sources = sources

    class _BagModel:
        def __init__(self):
            self.samplerate = sr
            self.segment = seg_sec
            self.sources = sources
            self.models = [_SubModel(), _SubModel()]

    fake_model = _BagModel() if bagged else _SubModel()

    def _fake_apply(model, x, shifts=0, seed=None, _check_cancel=None):
        if _check_cancel is not None:
            _check_cancel()
        rng = random.Random(seed) if seed is not None else random.Random(0)
        if hasattr(model, "models"):
            for sub in model.models:
                _fake_apply_sub(sub, x.shape[-1], shifts, rng, _check_cancel)
        else:
            _fake_apply_sub(model, x.shape[-1], shifts, rng, _check_cancel)
        out = np.zeros((1, len(sources), x.shape[1], x.shape[2]), dtype=np.float32)
        return _FakeArray(out)

    def _fake_apply_sub(sub, length, shifts_n, rng, _check_cancel):
        if _check_cancel is not None:
            _check_cancel()
        if shifts_n:
            max_shift = int(0.5 * sub.samplerate)
            for _ in range(shifts_n):
                offset = rng.randint(0, max_shift)
                _fake_apply_sub(sub, length + max_shift - offset, 0, rng, _check_cancel)
            return
        seg_len = max(1, int(sub.samplerate * sub.segment))
        stride = max(1, int(0.75 * seg_len))
        offsets = list(range(0, max(1, length), stride))
        batch = 2
        for idx in range(0, len(offsets), batch):
            if _check_cancel is not None:
                _check_cancel()

    fake_mx = types.ModuleType("mlx.core")
    fake_mx.float32 = np.float32
    fake_mx.array = lambda a: _FakeArray(a)
    fake_mlx = types.ModuleType("mlx")
    fake_mlx.core = fake_mx

    fake_dm = types.ModuleType("demucs_mlx")
    fake_apply_mod = types.ModuleType("demucs_mlx.apply_mlx")
    fake_apply_mod.apply_model = _fake_apply
    fake_defaults = types.ModuleType("demucs_mlx.defaults")
    fake_defaults.DEFAULT_BATCH_SIZE = 2
    fake_ht = types.ModuleType("demucs_mlx.mlx_htdemucs")
    fake_ht.HTDemucsMLX = _SubModel

    monkeypatch.setitem(sys.modules, "mlx", fake_mlx)
    monkeypatch.setitem(sys.modules, "mlx.core", fake_mx)
    monkeypatch.setitem(sys.modules, "demucs_mlx", fake_dm)
    monkeypatch.setitem(sys.modules, "demucs_mlx.apply_mlx", fake_apply_mod)
    monkeypatch.setitem(sys.modules, "demucs_mlx.defaults", fake_defaults)
    monkeypatch.setitem(sys.modules, "demucs_mlx.mlx_htdemucs", fake_ht)
    monkeypatch.setattr(stems_local, "_load_demucs", lambda path, mid: fake_model)
    monkeypatch.setattr(stems_local, "_resample", lambda a, s, t: np.asarray(a, dtype=np.float32))
    monkeypatch.setattr(stems_local, "PROGRESS_SECONDS", 0.0)
    monkeypatch.setitem(stems_local.QUALITIES, "test_q", {"shifts": shifts, "num_overlap": 2})

    logs: list[str] = []
    out = stems_local._run_mlx(mix, sr, tmp_path / "htdemucs.safetensors", "htdemucs", log=logs.append, quality="test_q")
    assert set(out.keys()) == set(sources)
    assert logs[0].startswith(f"{expected_prefix} 0% (0/")
    assert any("% (" in line and not line.startswith(f"{expected_prefix} 0%") and "100%" not in line for line in logs)
    assert logs[-1].startswith(f"{expected_prefix} 100% (")

    # Verify cancel_check fires inside apply_model ticks even with batch progress active.
    cancel_calls = 0

    def _cancel_after_two() -> bool:
        nonlocal cancel_calls
        cancel_calls += 1
        return cancel_calls >= 3

    with pytest.raises(stems_local.StemsCancelled):
        stems_local._run_mlx(
            mix, sr, tmp_path / "htdemucs.safetensors", "htdemucs",
            log=lambda _: None, quality="test_q", cancel_check=_cancel_after_two,
        )
    assert cancel_calls >= 3


def test_demucs_tick_schedule_resets_seed_per_channel_pair(monkeypatch):
    import random
    import types

    sr = 44100
    seg_sec = 7.8
    length = 2_054_880

    class _SubModel:
        def __init__(self):
            self.samplerate = sr
            self.segment = seg_sec
            self.sources = ("drums", "bass", "other", "vocals")

    fake_dm = types.ModuleType("demucs_mlx")
    fake_defaults = types.ModuleType("demucs_mlx.defaults")
    fake_defaults.DEFAULT_BATCH_SIZE = 8
    fake_ht = types.ModuleType("demucs_mlx.mlx_htdemucs")
    fake_ht.HTDemucsMLX = _SubModel
    monkeypatch.setitem(sys.modules, "demucs_mlx", fake_dm)
    monkeypatch.setitem(sys.modules, "demucs_mlx.defaults", fake_defaults)
    monkeypatch.setitem(sys.modules, "demucs_mlx.mlx_htdemucs", fake_ht)

    model = _SubModel()
    total, ticks_by_pair, pair_end_batches = stems_local._demucs_tick_schedule(model, [length, length], shifts=1)
    assert pair_end_batches == [2, 4]
    assert total == 4

    # Verify each channel pair independently matches apply_model(..., seed=0).
    for pair_idx in range(2):
        rng = random.Random(0)
        max_shift = int(0.5 * sr)
        offset = rng.randint(0, max_shift)
        shifted_len = length + max_shift - offset
        seg_len = int(sr * seg_sec)
        stride = int(0.75 * seg_len)
        offsets = list(range(0, shifted_len, stride))
        n_batches = (len(offsets) + 8 - 1) // 8
        assert n_batches == 2
        assert ticks_by_pair[pair_idx] == [False, False, False, True]
