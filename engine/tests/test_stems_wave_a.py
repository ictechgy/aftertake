"""The local split's Wave A: one resampler for both runtimes, the top band above the model's 44.1 kHz shared
out on a 48 kHz project, the raised-cosine overlap-add (the song reflected at both ends, also on MLX), chunk
progress and cancel, the fast / precise quality, and the stems a split replaces kept in stems/.backup and
put back. All synthetic: no weights, no network."""
import hashlib
import shutil
import signal
import sys
from pathlib import Path

import numpy as np
import pytest

from aftertake_engine import _os, cli, mcp_server, stems, stems_local
from aftertake_engine.project import ProjectError, encode, read_json, write_json
from test_engine import SR, _stem_project
from test_pitch_fix import NOTES, _band, _sung
from test_stems_local import _tracks, mlx_backend, model_file, onnx_backend  # noqa: F401  (fixtures)

KIM_CFG = {"chunk_size": 4410, "num_overlap": 2}


def _quiet(*_a, **_k):
    return None


def _energy(x: np.ndarray, sr: int, lo: float, hi: float) -> float:
    """Energy in [lo, hi) of a Hann-windowed slice (no leakage from a strong band below into a weak one)."""
    x = np.asarray(x, np.float64)
    win = np.hanning(len(x)).reshape(-1, *([1] * (x.ndim - 1)))
    spec = np.fft.rfft(x * win, axis=0)
    f = np.fft.rfftfreq(len(x), 1 / sr)
    pick = (f >= lo) & (f < hi)
    return float(np.sum(np.abs(spec[pick]) ** 2))


# -- resampler ------------------------------------------------------------------------------------------------
def test_both_runtimes_resample_through_ffmpeg_flat_to_21k_with_no_delay():
    rng = np.random.default_rng(11)
    x = rng.normal(0, 0.1, (SR * 4, 2)).astype(np.float32)
    down = stems_local._resample_ffmpeg(x, SR, 44100)
    back = stems_local._resample_ffmpeg(down, 44100, SR)
    assert back.shape == x.shape
    inner = slice(SR // 2, -SR // 2)
    for lo, hi in ((1000, 18000), (18000, 20000), (20000, 20500), (20500, 21000)):
        change = 10 * np.log10(_energy(back[inner, 0], SR, lo, hi) / _energy(x[inner, 0], SR, lo, hi))
        assert abs(change) < 0.2, (lo, hi, change)
    a, b = x[inner, 0].astype(np.float64), back[inner, 0].astype(np.float64)
    corr = np.fft.irfft(np.fft.rfft(a) * np.conj(np.fft.rfft(b)))
    assert int(np.argmax(np.abs(corr))) == 0                              # no delay, at full band
    # MLX's channels-first wrapper is the very same resampler (mlx_audio_io's rolled off from 18.5 kHz)
    np.testing.assert_array_equal(stems_local._resample(x.T, SR, 44100), down.T)
    assert "filter_size=256" in stems_local.SWR and "cutoff=0.985" in stems_local.SWR
    assert "phase_shift=10" in stems_local.SWR and stems_local.RESAMPLER == "ffmpeg-swr"


# -- overlap-add -------------------------------------------------------------------------------------------
@pytest.mark.parametrize("overlap", [2, 4])
@pytest.mark.parametrize("seconds", [0.03, 0.15, 0.5])
def test_raised_cosine_overlap_add_gives_the_input_back(overlap, seconds):
    rng = np.random.default_rng(3)
    x = rng.normal(0, 0.1, (2, int(seconds * 44100)))
    calls = []

    def model(part):
        calls.append(part.shape)
        return part

    out = stems_local._demix(x, KIM_CFG, model, num_overlap=overlap)
    assert out.shape == x.shape
    assert np.max(np.abs(out - x)) < 1e-6
    assert len(calls) == stems_local._chunks(x.shape[1], 4410, overlap)
    assert all(shape == (2, 4410) for shape in calls)


def test_neighbouring_chunks_hand_over_on_a_raised_cosine():
    x = np.zeros((2, 44100))
    count = {"k": 0}

    def model(part):                              # chunk k gives k % 2: the output shows chunk 1's weight
        value = count["k"] % 2
        count["k"] += 1
        return np.full_like(part, value)

    out = stems_local._demix(x, KIM_CFG, model, num_overlap=2)
    fade = 2205
    ramp = 0.5 * (1 - np.cos(np.pi * (np.arange(fade) + 0.5) / fade))
    np.testing.assert_allclose(out[0, :fade], ramp, atol=1e-12)           # not the old linear corner
    assert np.all(np.diff(out[0, :fade]) >= 0)


def test_progress_lines_are_throttled_and_end_at_100():
    lines, now = [], {"t": 0.0}

    def clock():
        now["t"] += 0.1
        return now["t"]

    progress = stems_local._Progress(lines.append, 50, clock=clock)
    for _ in range(50):
        progress.step()
    assert lines[0] == "보컬 분리 중… 2% (1/50)"
    assert lines[-1] == "보컬 분리 중… 100% (50/50)"
    assert len(lines) <= 50 * 0.1 / stems_local.PROGRESS_SECONDS + 2     # about one a second, plus first and last


def test_demix_reports_chunks_and_stops_between_them():
    x = np.random.default_rng(4).normal(0, 0.1, (2, 22050))
    lines = []
    stems_local._demix(x, KIM_CFG, lambda p: p, log=lines.append)
    total = stems_local._chunks(22050, 4410, 2)
    assert lines[-1] == f"보컬 분리 중… 100% ({total}/{total})"
    seen = []

    def model(part):
        seen.append(1)
        return part

    with pytest.raises(stems_local.StemsCancelled):
        stems_local._demix(x, KIM_CFG, model, cancel_check=lambda: len(seen) >= 3)
    assert len(seen) == 3


def test_mlx_kim_goes_through_the_same_overlap_add_with_the_song_reflected(monkeypatch):
    mx = pytest.importorskip("mlx.core")

    class FakeKim:
        sample_rate = 44100
        chunk_seconds = 0.1

        def __init__(self):
            self.seen, self.overlap = [], None

        def __call__(self, x):
            assert tuple(x.shape) == (1, 2, 4410)
            self.seen.append(np.asarray(x)[0])
            return x * mx.array(0.5)

    fakes = []

    def load(path, num_overlap=None):
        fakes.append(FakeKim())
        fakes[-1].overlap = num_overlap
        return fakes[-1]

    monkeypatch.setattr(stems_local, "_load_kim", load)
    rng = np.random.default_rng(5)
    spec = np.fft.rfft(rng.normal(0, 0.1, (SR // 2, 2)), axis=0)
    spec[np.fft.rfftfreq(SR // 2, 1 / SR) > 18000] = 0         # what a 44.1 kHz round trip keeps whole
    mix = np.fft.irfft(spec, SR // 2, axis=0).astype(np.float32)
    lines = []
    out = stems_local._run_mlx(mix, SR, Path("model.safetensors"), stems_local.KIM, log=lines.append)
    vocals, fake = out["vocals"], fakes[-1]
    assert vocals.shape == mix.shape and fake.overlap == 2
    inner = slice(SR // 20, -SR // 20)
    assert stems.db(vocals[inner] - 0.5 * mix[inner]) - stems.db(mix[inner]) < -40
    audio = stems_local._resample(mix.T, SR, 44100)
    border = 4410 - 2205
    np.testing.assert_allclose(fake.seen[0][:, :border], audio[:, border:0:-1], atol=1e-6)   # the song's start, reflected
    assert len(fake.seen) == stems_local._chunks(audio.shape[1], 4410, 2)
    assert lines[-1] == f"보컬 분리 중… 100% ({len(fake.seen)}/{len(fake.seen)})"
    stems_local._run_mlx(mix, SR, Path("model.safetensors"), stems_local.KIM, quality="precise")
    assert fakes[-1].overlap == 4 and len(fakes[-1].seen) == stems_local._chunks(audio.shape[1], 4410, 4)


def test_demucs_gets_the_qualitys_shifts_a_seed_and_the_cancel_check():
    def apply_model(model, mix, shifts=1, split=True, seed=None, *, _check_cancel=None):
        return None

    options = stems_local._demucs_options(apply_model, 1, lambda: True)
    assert options["shifts"] == 1 and options["seed"] == 0
    with pytest.raises(stems_local.StemsCancelled):
        options["_check_cancel"]()
    assert stems_local._demucs_options(apply_model, 0, None) == {"shifts": 0}

    def older(model, mix, shifts=1):
        return None

    assert stems_local._demucs_options(older, 1, lambda: False) == {"shifts": 1}


def test_the_installed_demucs_takes_a_seed_and_a_cancel_check():
    apply_mlx = pytest.importorskip("demucs_mlx.apply_mlx")
    options = stems_local._demucs_options(apply_mlx.apply_model, 1, lambda: False)
    assert set(options) == {"shifts", "seed", "_check_cancel"}


# -- quality and cancel through the whole split ------------------------------------------------------------
def test_precise_quality_runs_more_chunks_and_is_recorded(tmp_path, model_file, onnx_backend):
    vocals, band = _sung(NOTES), _band()
    mix = vocals + band
    project, _ = _stem_project(tmp_path, mix, {})
    fast = stems_local.separate_local_stems(project, accept_research_weights=True, allow_download=False, log=_quiet)
    n_rate = int(round(len(mix) * 44100 / SR))
    assert onnx_backend[-1].calls == stems_local._chunks(n_rate, 352800, 2)
    assert {k: fast["source"][k] for k in ("quality", "num_overlap", "resampler")} == {
        "quality": "fast", "num_overlap": 2, "resampler": "ffmpeg-swr"}
    precise = stems_local.separate_local_stems(project, quality="precise", accept_research_weights=True, allow_download=False, log=_quiet)
    assert onnx_backend[-1].calls == stems_local._chunks(n_rate, 352800, 4) > stems_local._chunks(n_rate, 352800, 2)
    assert precise["source"]["quality"] == "precise" and precise["source"]["num_overlap"] == 4
    assert "shifts" not in precise["source"] and precise["leftover_db"] < -100
    with pytest.raises(ProjectError, match="fast"):
        stems_local.separate_local_stems(project, quality="best", accept_research_weights=True, allow_download=False, log=_quiet)


def test_demucs_split_records_its_shifts(tmp_path, model_file, monkeypatch):
    rng = np.random.default_rng(8)
    parts = {name: rng.normal(0, 0.02, (SR // 2, 2)).astype(np.float32) for name in ("vocals", "drums", "bass")}
    mix = sum(parts.values()) + rng.normal(0, 0.01, (SR // 2, 2)).astype(np.float32)
    project, _ = _stem_project(tmp_path, mix, {})
    monkeypatch.setattr(stems_local.models, "check_commercial_gate", lambda *a, **k: None)
    data = stems_local.separate_local_stems(project, "4stems", quality="precise", accept_research_weights=True,
                                            allow_download=False, _runner=lambda *_: parts, log=_quiet)
    assert data["source"]["shifts"] == 1 and "num_overlap" not in data["source"]


def test_a_cancelled_split_publishes_nothing(tmp_path, model_file, onnx_backend):
    vocals, band = _sung(NOTES), _band()
    project, _ = _stem_project(tmp_path, vocals + band, {})
    with pytest.raises(stems_local.StemsCancelled, match="취소"):
        stems_local.separate_local_stems(project, accept_research_weights=True, allow_download=False, log=_quiet,
                                         cancel_check=lambda: bool(onnx_backend) and onnx_backend[-1].calls >= 1)
    assert onnx_backend[-1].calls == 1
    assert not (project.root / "stems.json").exists()
    assert not list((project.root / "stems").glob("*.wav")) if (project.root / "stems").exists() else True


@pytest.mark.skipif(sys.platform == "win32", reason="Windows stops a process without a signal")
def test_a_terminate_signal_becomes_the_cancel_inside_the_block():
    before = signal.getsignal(signal.SIGTERM)
    with pytest.raises(stems_local.StemsCancelled):
        with _os.stop_on_terminate(stems_local.StemsCancelled):
            signal.raise_signal(signal.SIGTERM)
    assert signal.getsignal(signal.SIGTERM) is before


def test_cli_and_mcp_take_the_quality(monkeypatch):
    seen = {}
    monkeypatch.setattr(cli, "_song", lambda name: name)
    monkeypatch.setattr(stems_local, "separate_local_stems", lambda project, **kw: seen.update(kw) or {})
    monkeypatch.setattr(sys, "argv", ["aftertake-engine", "stems-local", "p", "--quality", "precise"])
    cli.main()
    assert seen["quality"] == "precise"
    import inspect
    assert inspect.signature(mcp_server.separate_local_stems).parameters["quality"].default == "fast"
    assert "restore_stems_backup" in mcp_server.PROFILES["studio"]


# -- the top band on a 48 kHz project ------------------------------------------------------------------------
def _hiss(rng, n, lo=8000.0):
    x = rng.normal(0, 1, (n, 2))
    spec = np.fft.rfft(x, axis=0)
    spec[np.fft.rfftfreq(n, 1 / SR) < lo] = 0
    return np.fft.irfft(spec, n, axis=0)


def test_the_top_band_goes_to_the_part_that_holds_the_band_below_it(tmp_path, model_file):
    rng = np.random.default_rng(9)
    n = 2 * SR
    t = np.arange(n) / SR
    vocals = np.stack([sum(0.05 / k * np.sin(2 * np.pi * 220 * k * t) for k in range(1, 12))] * 2, axis=1)
    s0, s1 = int(0.5 * SR), int(0.7 * SR)                 # a sibilant: hiss up to 24 kHz, in the voice
    vocals[s0:s1] += 0.05 * _hiss(rng, s1 - s0)
    band = np.stack([0.1 * np.sin(2 * np.pi * 55 * t)] * 2, axis=1)
    h0, h1 = int(1.2 * SR), int(1.3 * SR)                 # a hi-hat: hiss in the band
    band[h0:h1] += 0.05 * _hiss(rng, h1 - h0)
    vocals, band = vocals.astype(np.float32), band.astype(np.float32)
    mix = vocals + band
    project, _ = _stem_project(tmp_path, mix, {})
    # what a 44.1 kHz model gives at best: the true voice, through the round trip
    heard = stems_local._resample_ffmpeg(stems_local._resample_ffmpeg(vocals, SR, 44100), 44100, SR)
    data = stems_local.separate_local_stems(project, accept_research_weights=True, allow_download=False,
                                            _runner=lambda *_: {"vocals": heard}, _runner_rate=44100, log=_quiet)
    tracks = _tracks(project, data)
    assert data["leftover_db"] < -120
    np.testing.assert_allclose(tracks["vocals"] + tracks["instrumental"], mix, atol=3e-8)
    air = lambda x: _energy(x, SR, 22500, 23900)           # noqa: E731
    sib, hat = slice(s0 + SR // 50, s1 - SR // 50), slice(h0 + SR // 50, h1 - SR // 50)
    assert air(heard[sib]) < 1e-3 * air(vocals[sib])       # the model's own: nothing up there
    assert abs(10 * np.log10(air(tracks["vocals"][sib]) / air(vocals[sib]))) < 1.0
    assert air(tracks["vocals"][hat]) < 1e-3 * air(band[hat])
    assert abs(10 * np.log10(air(tracks["instrumental"][hat]) / air(band[hat]))) < 1.0
    # an injected runner at the project's rate is left alone
    plain = stems_local.separate_local_stems(project, accept_research_weights=True, allow_download=False,
                                             _runner=lambda *_: {"vocals": heard}, log=_quiet)
    assert air(_tracks(project, plain)["vocals"][sib]) < 1e-3 * air(vocals[sib])


def test_silent_frames_leave_the_top_band_with_the_remainder():
    mix = np.zeros((SR // 2, 2))
    audio = {"vocals": np.zeros((SR // 2, 2), np.float32)}
    weights = stems_local._air_weights(mix, audio, ["vocals"], SR)
    assert np.all(weights["vocals"] == 0)
    assert not stems_local._share_air(mix, dict(audio), "instrumental", 32000)   # no band above 21.5 kHz there


# -- stems/.backup -----------------------------------------------------------------------------------------
def _sha(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def _suno(tmp_path):
    vocals, band = _sung(NOTES), _band()
    mix = vocals + band
    project, raw = _stem_project(tmp_path, mix, {"vocals-1": vocals, "instrumental-1": band})
    stems.import_stems(project, raw, {"clip_id": "clip-1", "mode": "two"}, log=_quiet)
    return project, vocals, mix


def _local(project, vocals, **kwargs):
    kwargs.setdefault("accept_research_weights", True)
    return stems_local.separate_local_stems(project, allow_download=False, _runner=lambda *_: {"vocals": vocals},
                                            log=_quiet, **kwargs)


def test_a_local_split_keeps_the_suno_stems_and_restore_brings_them_back(tmp_path, model_file):
    project, vocals, _ = _suno(tmp_path)
    suno = read_json(project.root / "stems.json")
    hashes = {p["file"]: _sha(project.root / p["file"]) for p in suno["parts"] if p.get("file")}
    assert len(hashes) == 2 and "backup" not in suno
    lines = []
    data = stems_local.separate_local_stems(project, accept_research_weights=True, allow_download=False,
                                            _runner=lambda *_: {"vocals": vocals}, log=lines.append)
    assert data["backup"] == {"provider": "suno", "mode": "two", "part_count": 2, "license_tier": "unverified", "at": suno["at"]}
    assert read_json(project.root / "stems.json")["backup"] == data["backup"]
    assert any("stems/.backup" in line for line in lines)
    slot = project.root / "stems" / ".backup"
    assert read_json(slot / "stems.json") == suno
    for rel, digest in hashes.items():
        assert not (project.root / rel).exists() and _sha(slot / Path(rel).name) == digest
    # a second local split (the same parts) keeps the slot and says so again
    again = _local(project, vocals, quality="precise")
    assert again["backup"] == data["backup"] and read_json(slot / "stems.json") == suno
    local_files = [project.root / p["file"] for p in again["parts"] if p.get("file")]

    lines = []
    restored = stems.restore_stems_backup(project, log=lines.append)
    assert restored == suno == read_json(project.root / "stems.json")
    for rel, digest in hashes.items():
        assert _sha(project.root / rel) == digest
    assert not any(path.exists() for path in local_files)
    assert not slot.exists() and (project.root / "melody.json").is_file()
    assert lines[0] == "이전 스템 2개를 되돌렸어요."
    with pytest.raises(ProjectError, match="되돌릴 이전 스템이 없어요"):
        stems.restore_stems_backup(project, log=_quiet)


def test_a_split_with_fewer_parts_keeps_the_local_set_it_replaces(tmp_path, model_file):
    vocals, band = _sung(NOTES), _band()
    mix = vocals + band
    project, _ = _stem_project(tmp_path, mix, {})
    four = {"vocals": vocals, "drums": 0.5 * band, "bass": 0.25 * band, "other": 0.25 * band}
    data = {"schema_version": 1, "leftover_db": -150.0, "parts": [
        {"part": part, "name": stems.PARTS[part], "fix": True} for part in four],
        "source": {"provider": "local-mlx", "mode": "4stems", "model": "htdemucs",
                   "weights_license": "Research / MUSDB18 (#327)", "sample_locked": True}}
    stems._publish(project, SR, data, four, stems._source_version(project), replace_midi=False, log=_quiet)
    split = _local(project, vocals)
    assert split["backup"] == {"provider": "local-mlx", "mode": "4stems", "part_count": 4,
                               "license_tier": "author_restricted",
                               "at": data["at"], "weights_license": "Research / MUSDB18 (#327)"}
    # the same count from the same runtime keeps nothing new
    project2, _ = _stem_project(tmp_path / "b", mix, {})
    first = _local(project2, vocals)
    assert "backup" not in first and "backup" not in _local(project2, vocals)
    assert not (project2.root / "stems" / ".backup").exists()


def test_legacy_other_stem_label_normalizes_to_current_part_name():
    from aftertake_engine import stems as st

    assert st.PARTS["other"] == "그 밖"
    legacy = {"part": "other", "name": "기타 음원"}
    assert st.PARTS.get(legacy["part"], legacy["name"]) == "그 밖"


def test_restore_refuses_other_audio_and_paths_outside_stems(tmp_path, model_file):
    project, vocals, mix = _suno(tmp_path)
    _local(project, vocals)
    now = read_json(project.root / "stems.json")
    slot = project.root / "stems" / ".backup"
    original = (project.root / "audio.wav").read_bytes()
    encode((0.5 * mix).astype(np.float32), project.root / "audio.wav", SR, float32=True)
    with pytest.raises(ProjectError, match="다른 원곡"):
        stems.restore_stems_backup(project, log=_quiet)
    assert read_json(project.root / "stems.json") == now and slot.is_dir()
    (project.root / "audio.wav").write_bytes(original)
    kept = read_json(slot / "stems.json")
    for bad in ("stems/../audio.wav", "audio.wav", "stems/.backup/x.wav", "stems/a\\b.wav"):
        broken = {**kept, "parts": [{**kept["parts"][0], "file": bad}, *kept["parts"][1:]]}
        write_json(slot / "stems.json", broken)
        with pytest.raises(ProjectError):
            stems.restore_stems_backup(project, log=_quiet)
        assert read_json(project.root / "stems.json") == now
    write_json(slot / "stems.json", kept)
    (slot / Path(kept["parts"][0]["file"]).name).unlink()
    with pytest.raises(ProjectError, match="파일이 없어요"):
        stems.restore_stems_backup(project, log=_quiet)
    assert read_json(project.root / "stems.json") == now


def test_the_backup_copies_where_hard_links_are_refused(tmp_path, model_file, monkeypatch):
    project, vocals, _ = _suno(tmp_path)
    suno = read_json(project.root / "stems.json")
    hashes = {p["file"]: _sha(project.root / p["file"]) for p in suno["parts"] if p.get("file")}

    def no_links(src, dst):
        raise OSError("this volume has no hard links")

    monkeypatch.setattr(stems.os, "link", no_links)
    _local(project, vocals)
    stems.restore_stems_backup(project, log=_quiet)
    assert {rel: _sha(project.root / rel) for rel in hashes} == hashes


def test_publish_failure_after_backup_swap_restores_previous_backup(tmp_path, model_file, monkeypatch):
    project, vocals, _ = _suno(tmp_path)
    _local(project, vocals)
    slot = project.root / "stems" / ".backup"
    prior_manifest = read_json(slot / "stems.json")
    prior_files = {p.name: p.read_bytes() for p in slot.iterdir() if p.is_file()}
    # Replace current stems with a new 4-stem generation so the next local publish replaces .backup.
    suno_again = dict(prior_manifest)
    suno_again["source"] = {"provider": "suno", "mode": "split"}
    stems.write_json(project.root / "stems.json", suno_again)
    for name, content in prior_files.items():
        if name.endswith(".wav"):
            (project.root / "stems" / name).write_bytes(content)
    data = {"schema_version": 1, "parts": [{"part": "vocals", "name": "보컬", "fix": True}],
            "source": {"provider": "local-mlx", "mode": "vocals"}}

    real_write = stems.write_json

    def intercept_write(path, payload):
        if Path(path).name == "stems.json" and Path(path).parent == project.root:
            raise OSError("disk full writing stems.json")
        return real_write(path, payload)

    monkeypatch.setattr(stems, "write_json", intercept_write)
    with pytest.raises(OSError, match="disk full writing stems.json"):
        stems._publish(project, SR, data, {"vocals": vocals}, stems._source_version(project), replace_midi=False,
                       log=_quiet)
    assert read_json(slot / "stems.json") == prior_manifest
    assert {p.name: p.read_bytes() for p in slot.iterdir() if p.is_file()} == prior_files
    assert not list((project.root / "stems").glob(".backup-old-*"))
    assert not list((project.root / "stems").glob(".recovery-backup-*"))


def test_publish_backup_rollback_edge_cases_preserve_recovery_and_clean_wavs(tmp_path, model_file, monkeypatch):
    project, vocals, _ = _suno(tmp_path)
    stem_dir = project.root / "stems"
    data_local = {"schema_version": 1, "parts": [{"part": "vocals", "name": "보컬", "fix": True}],
                  "source": {"provider": "local-mlx", "mode": "vocals"}}

    # 1. No prior .backup: publish failure removes newly installed .backup and cleans new WAVs.
    real_write = stems.write_json
    monkeypatch.setattr(stems, "write_json", lambda p, d: (_ for _ in ()).throw(OSError("write failed"))
                        if Path(p) == project.root / "stems.json" else real_write(p, d))
    before_wavs = {p.name for p in stem_dir.glob("*.wav")}
    with pytest.raises(OSError, match="write failed"):
        stems._publish(project, SR, data_local, {"vocals": vocals}, stems._source_version(project), replace_midi=False,
                       log=_quiet)
    assert not (stem_dir / ".backup").exists()
    assert {p.name for p in stem_dir.glob("*.wav")} == before_wavs

    # 2. Failed restore rename preserves .recovery-backup-* across a subsequent _publish, and cleans new WAVs.
    monkeypatch.setattr(stems, "write_json", real_write)
    _local(project, vocals)
    slot = stem_dir / ".backup"
    prior_manifest = read_json(slot / "stems.json")
    prior_files = {p.name: p.read_bytes() for p in slot.iterdir() if p.is_file()}
    suno_again = dict(prior_manifest)
    suno_again["source"] = {"provider": "suno", "mode": "split"}
    stems.write_json(project.root / "stems.json", suno_again)
    for name, content in prior_files.items():
        if name.endswith(".wav"):
            (stem_dir / name).write_bytes(content)

    real_rename = stems._os.rename
    def fail_restore(src, dst):
        if Path(src).name.startswith(".recovery-backup-") and Path(dst).name == ".backup":
            raise OSError("restore rename denied")
        return real_rename(src, dst)

    monkeypatch.setattr(stems, "write_json", lambda p, d: (_ for _ in ()).throw(OSError("manifest fail"))
                        if Path(p) == project.root / "stems.json" else real_write(p, d))
    monkeypatch.setattr(stems._os, "rename", fail_restore)
    wavs_before = {p.name for p in stem_dir.glob("*.wav")}
    with pytest.raises(OSError, match="manifest fail") as exc_info:
        stems._publish(project, SR, data_local, {"vocals": vocals}, stems._source_version(project), replace_midi=False,
                       log=_quiet)
    assert any(".recovery-backup-" in n for n in exc_info.value.__notes__)
    assert {p.name for p in stem_dir.glob("*.wav")} == wavs_before
    recovery = list(stem_dir.glob(".recovery-backup-*"))
    assert len(recovery) == 1
    assert {p.name: p.read_bytes() for p in recovery[0].iterdir() if p.is_file()} == prior_files

    # Subsequent publish must NOT delete .recovery-backup-*.
    monkeypatch.setattr(stems, "write_json", real_write)
    monkeypatch.setattr(stems._os, "rename", real_rename)
    _local(project, vocals)
    assert recovery[0].is_dir()
    assert {p.name: p.read_bytes() for p in recovery[0].iterdir() if p.is_file()} == prior_files

    # 3. Partial remove_tree failure still restores prior .backup and propagates original error.
    suno_again = dict(prior_manifest)
    suno_again["source"] = {"provider": "suno", "mode": "split"}
    stems.write_json(project.root / "stems.json", suno_again)
    for name, content in prior_files.items():
        if name.endswith(".wav"):
            (stem_dir / name).write_bytes(content)
    monkeypatch.setattr(stems, "write_json", lambda p, d: (_ for _ in ()).throw(OSError("disk full 3"))
                        if Path(p) == project.root / "stems.json" else real_write(p, d))
    monkeypatch.setattr(stems._os, "remove_tree", lambda p: (_ for _ in ()).throw(PermissionError("locked")))
    slot_before = {p.name: p.read_bytes() for p in slot.iterdir() if p.is_file()}
    with pytest.raises(OSError, match="disk full 3") as exc_info3:
        stems._publish(project, SR, data_local, {"vocals": vocals}, stems._source_version(project), replace_midi=False,
                       log=_quiet)
    assert {p.name: p.read_bytes() for p in slot.iterdir() if p.is_file()} == slot_before
    assert any("Could not clean rolled-back backup" in n for n in exc_info3.value.__notes__)

    # 4. Install failure whose rollback rename also fails preserves .recovery-backup-* across next publish.
    real_rename2 = real_rename
    def fail_install_and_restore(src, dst):
        if Path(src).name.startswith(".backup-") and Path(dst).name == ".backup":
            raise OSError("install rename failed")
        if Path(src).name.startswith(".recovery-backup-") and Path(dst).name == ".backup":
            raise OSError("install rollback denied")
        return real_rename2(src, dst)

    monkeypatch.setattr(stems._os, "rename", fail_install_and_restore)
    with pytest.raises(OSError, match="install rename failed") as exc_info4:
        stems._publish(project, SR, data_local, {"vocals": vocals}, stems._source_version(project), replace_midi=False,
                       log=_quiet)
    assert any(".recovery-backup-" in n for n in exc_info4.value.__notes__)
    monkeypatch.setattr(stems._os, "rename", real_rename2)
    monkeypatch.setattr(stems, "write_json", real_write)
    monkeypatch.setattr(stems._os, "remove_tree", lambda p: shutil.rmtree(p, ignore_errors=True))
    _local(project, vocals)
    assert len(list(stem_dir.glob(".recovery-backup-*"))) >= 2


def test_a_failed_publish_leaves_the_old_stems_and_no_backup(tmp_path, model_file):
    project, vocals, mix = _suno(tmp_path)
    suno = read_json(project.root / "stems.json")
    data = {"schema_version": 1, "parts": [{"part": "vocals", "name": "보컬", "fix": True}],
            "source": {"provider": "local-mlx", "mode": "vocals"}}
    with pytest.raises(ProjectError, match="원곡 파일이 바뀌었어요"):
        stems._publish(project, SR, data, {"vocals": vocals}, (project.audio_path, 0, 0, 0, 0), replace_midi=False,
                       log=_quiet)
    assert read_json(project.root / "stems.json") == suno
    assert all((project.root / p["file"]).is_file() for p in suno["parts"] if p.get("file"))
    assert not list((project.root / "stems").glob(".backup*"))
    # a staging folder a stopped run left behind is cleared by the next publish
    (project.root / "stems" / ".backup-deadbeef").mkdir()
    _local(project, vocals)
    assert [p.name for p in (project.root / "stems").glob(".backup*")] == [".backup"]


def test_cli_restores_and_prints_json(tmp_path, model_file, monkeypatch, capsys):
    project, vocals, _ = _suno(tmp_path)
    suno = read_json(project.root / "stems.json")
    _local(project, vocals)
    monkeypatch.setattr(cli, "_song", lambda name: project)
    monkeypatch.setattr(sys, "argv", ["aftertake-engine", "stems-restore", "s", "--json"])
    cli.main()
    import json
    assert json.loads(capsys.readouterr().out) == suno
    shutil.rmtree(project.root / "stems")
