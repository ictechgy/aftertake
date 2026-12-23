"""Stem separation Wave B: SCNet-large on ONNX Runtime, the hybrid 4-stem split (Kim's vocals, then SCNet's drums
and bass from what Kim left), the 4-stem backend switch on MLX, the research notice for MUSDB18-HQ weights."""
import numpy as np
import pytest

from pathlib import Path

from aftertake_engine import master, models, stems, stems_local
from aftertake_engine.project import ProjectError, decode, encode, read_json, write_json
from test_engine import SR, _stem_project
from test_master import song  # noqa: F401 - the fixture
from test_stems_local import ONNX_ID, ONNX_NO_SIX, _Node, _tracks, model_file  # noqa: F401 - the fixture
from test_stems_wave_a import _energy, _hiss, _quiet

SCNET_ID = "scnet-large-onnx"
RATE = 44100


def _kim_cfg():
    return models.get_spec(ONNX_ID)["onnx"]


def _scnet_cfg(**over):
    return {**models.get_spec(SCNET_ID)["onnx"], **over}


class _Spectral:
    """A stand-in for a spectrogram-in, stems-out graph: stem s is the input spectrogram times `gains[s]`, a
    gain per frequency bin (a scalar, or a function of the bin's Hz). It checks the feed against the config,
    keeps the last one, and can be an accelerator that breaks ("raise" or "nan")."""

    def __init__(self, cfg, gains, *, providers=("CPUExecutionProvider",), fail=None, out_shape=None):
        self.cfg, self.providers, self.fail, self.calls, self.feeds = cfg, list(providers), fail, 0, []
        bins = cfg["n_fft"] // 2 + 1
        frames = stems_local._frames(cfg)
        hz = np.arange(bins) * cfg["sample_rate"] / cfg["n_fft"]
        self.gains = [np.broadcast_to(np.asarray(g(hz) if callable(g) else g, np.float32), (bins,)) for g in gains]
        assert len(self.gains) == len(stems_local._stem_names(cfg))
        self.shape = [1, 2 * cfg["channels"], bins, frames]
        self.out_shape = out_shape or [1, len(self.gains) * 2 * cfg["channels"], bins, frames]

    def get_inputs(self):
        return [_Node(self.cfg["input"], self.shape)]

    def get_outputs(self):
        return [_Node(self.cfg["output"], self.out_shape)]

    def get_providers(self):
        return self.providers

    def run(self, names, feed):
        assert names == [self.cfg["output"]] and list(feed) == [self.cfg["input"]]
        x = feed[self.cfg["input"]]
        assert x.dtype == np.float32 and list(x.shape) == self.shape
        self.calls += 1
        self.feeds = [x]
        if self.fail == "raise":
            raise RuntimeError("synthetic accelerator failure")
        if self.fail == "nan":
            return [np.full((1, len(self.gains) * x.shape[1], *x.shape[2:]), np.nan, np.float32)]
        return [np.concatenate([x * g[None, None, :, None] for g in self.gains], axis=1)]


@pytest.fixture
def hybrid(monkeypatch, model_file):  # noqa: F811 - the fixture imported above
    """The ONNX backend on fake graphs (`graphs["gains"]` can be changed before a split): Kim keeps half of
    the mix; SCNet gives drums half of what Kim left, bass 0.3, other 0.2 and its vocals 0.7 (a guess the hybrid
    must drop: kept, the vocals would be 0.85 of the mix)."""
    monkeypatch.setenv(stems_local.BACKEND_ENV, "onnx")
    monkeypatch.setattr(stems_local, "_require", lambda *a, **k: None)
    graphs = {"kim": [], "scnet": [], "gains": {"kim": [0.5], "scnet": [0.5, 0.3, 0.2, 0.7]}}

    def open_session(path, cfg, *, cpu=False):
        assert path == model_file
        name = "scnet" if cfg == _scnet_cfg() else "kim"
        assert cfg == (_scnet_cfg() if name == "scnet" else _kim_cfg())
        graphs[name].append(_Spectral(cfg, graphs["gains"][name]))
        return graphs[name][-1]

    monkeypatch.setattr(stems_local, "_open_session", open_session)
    return graphs


def _music(seconds=2.0, sr=SR, seed=4, air=False):
    """A voice (300-4000 Hz noise in phrases), a bass (40-200 Hz noise) and a hi-hat (8-18 kHz hiss every half
    second), 2 channels each; with `air` the hat reaches 24 kHz. Noise, not tones: a periodic source leaves the
    lag check a rival peak as strong as the true one."""
    rng = np.random.default_rng(seed)
    n = int(seconds * sr)
    t = np.arange(n) / sr

    def noise(lo, hi, level):
        spec = np.fft.rfft(rng.normal(0, 1, (n, 2)), axis=0)
        f = np.fft.rfftfreq(n, 1 / sr)
        spec[(f < lo) | (f >= hi)] = 0
        x = np.fft.irfft(spec, n, axis=0)
        return level * x / np.sqrt(np.mean(x ** 2))
    vocals = noise(300, 4000, 0.06) * (0.6 + 0.4 * np.sin(2 * np.pi * 0.7 * t))[:, None]
    bass = noise(40, 200, 0.08)
    hat = np.zeros((n, 2))
    for s in range(int(0.25 * sr), n - int(0.1 * sr), int(0.5 * sr)):
        m = int(0.08 * sr)
        h = _hiss(rng, m, lo=8000.0) * np.hanning(m)[:, None]
        if not air:
            spec = np.fft.rfft(h, axis=0)
            spec[np.fft.rfftfreq(m, 1 / sr) > 18000] = 0
            h = np.fft.irfft(spec, m, axis=0)
        hat[s:s + m] += 0.08 * h
    return {"vocals": vocals.astype(np.float32), "bass": bass.astype(np.float32), "drums": hat.astype(np.float32)}


# -- the graph ------------------------------------------------------------------------------------------------
def test_scnet_is_registered_pinned_and_gated():
    spec = models.get_spec(SCNET_ID)
    assert spec["repo_id"] == "audiojs/scnet-large" and spec["filename"] == "scnet-large.int8.onnx"
    assert spec["revision"] == "95f22d9e68f6cab78aef358f1a0de248d4edf805"
    assert spec["sha256"] == "b2dc586a1e0e6c0afe4915e9057ea29111397b7bbf589edc3d85de91de79cd72"
    assert spec["extra_files"] == ["LICENSE"]
    assert spec["extra_sha256"] == {"LICENSE": "0bdf1b69335198118ab16cfc50d337b496b8c6d90e83beeaba4643781ab62513"}
    assert spec["code_license"] == "MIT" and spec["commercial_safe"] is False
    assert spec["weights_license"] == "MIT (starrytong/SCNet#35) / MUSDB18-HQ trained"
    cfg = spec["onnx"]
    assert cfg["stems"] == ["drums", "bass", "other", "vocals"]
    assert (cfg["sample_rate"], cfg["chunk_size"], cfg["frames"], cfg["n_fft"], cfg["hop_length"]) == \
        (44100, 485100, 476, 4096, 1024)
    assert cfg["window"] == "ones" and cfg["normalized"] and cfg["standardize"]
    assert stems_local._frames(cfg) == 476 and stems_local._frames(_kim_cfg()) == 801
    assert stems_local._stem_names(_kim_cfg()) == ["vocals"]
    assert "CoreMLExecutionProvider" in cfg["ort_exclude"]
    assert stems_local.HYBRID == "kim-melband-roformer+scnet-large"
    assert stems_local.HYBRID_LICENSE == "MIT (KimberleyJSN #18) / MUSDB18+MoisesDB (#3) + MIT/MUSDB18-HQ (SCNet#35)"


def test_a_multi_stem_graph_must_give_every_stem_of_one_chunk():
    cfg = _scnet_cfg()
    stems_local._check_graph(_Spectral(cfg, [1, 1, 1, 1]), cfg)
    with pytest.raises(ProjectError, match="입출력이 설정과 맞지 않아요") as one:
        stems_local._check_graph(_Spectral(cfg, [1, 1, 1, 1], out_shape=[1, 4, 2049, 476]), cfg)   # one stem
    assert "[1, 16, 2049, 476]" in str(one.value)
    stems_local._check_graph(_Spectral(cfg, [1, 1, 1, 1], out_shape=[1, 4, 4, 2049, 476]), cfg)  # a stems axis
    with pytest.raises(ProjectError, match="입출력이 설정과 맞지 않아요"):       # the frames hold no whole chunk
        stems_local._check_graph(_Spectral(_scnet_cfg(frames=470), [1, 1, 1, 1]), _scnet_cfg(frames=470))
    with pytest.raises(ProjectError, match="입출력이 설정과 맞지 않아요"):       # a vocal graph read as four stems
        stems_local._check_graph(_Spectral(_kim_cfg(), [1]), {**_kim_cfg(), "stems": cfg["stems"]})


def test_the_scnet_chunk_is_padded_unwindowed_normalized_and_comes_back_whole():
    cfg = _scnet_cfg()
    graph = _Spectral(cfg, [1.0, 0.25, 0.0, -0.5])
    part = np.random.default_rng(2).normal(0, 0.1, (2, cfg["chunk_size"])).astype(np.float32)
    out = stems_local._chunk_model(graph, cfg)(part)
    assert out.shape == (8, cfg["chunk_size"])                  # drums L R, bass L R, other L R, vocals L R
    for s, gain in enumerate((1.0, 0.25, 0.0, -0.5)):
        np.testing.assert_allclose(out[2 * s:2 * s + 2], gain * part, atol=2e-6)
    feed = graph.feeds[0][0].astype(np.float64)
    assert feed.shape == (4, 2049, 476)
    # frame 10, left channel: a plain rectangular frame of the chunk (zero-padded to 486400), over sqrt(4096)
    x = np.pad(part[0].astype(np.float64), (0, 1024 * 475 - cfg["chunk_size"]))
    frame = np.fft.rfft(x[10 * 1024 - 2048:10 * 1024 + 2048]) / 64.0
    np.testing.assert_allclose(feed[0, :, 10] + 1j * feed[1, :, 10], frame, atol=2e-5)
    assert np.abs(feed[:, :, -1]).max() < np.abs(feed[:, :, 10]).max()   # the last frame: mostly the padding


def test_onnx_net_standardizes_and_scales_the_stems_back():
    cfg = _scnet_cfg()
    net = object.__new__(stems_local._OnnxNet)
    seen = []

    def run(part):
        seen.append(part.astype(np.float64))
        return np.concatenate([part, 2 * part, 0 * part, -part])
    net.cfg, net.stems, net.cpu, net.run, net.log = cfg, stems_local._stem_names(cfg), True, run, None
    x = 0.3 + np.random.default_rng(1).normal(0, 0.2, (2, RATE)).astype(np.float64)
    split = net.separate(x, num_overlap=2)
    mono = x.mean(axis=0)
    assert abs(seen[0][:, :RATE].mean()) < 1e-6 and abs(seen[0][:, :RATE].mean(axis=0).std() - 1) < 1e-4
    np.testing.assert_allclose(split["drums"], x - mono.mean(), atol=1e-5)     # the mean goes to no stem
    np.testing.assert_allclose(split["bass"], 2 * (x - mono.mean()), atol=1e-5)
    np.testing.assert_allclose(split["vocals"], -(x - mono.mean()), atol=1e-5)
    assert set(split) == {"drums", "bass", "other", "vocals"}
    silent = net.separate(np.zeros((2, 1000)), num_overlap=2)                   # no deviation: no division
    assert all(np.isfinite(v).all() and not v.any() for v in silent.values())


def test_a_failing_accelerator_hands_scnet_to_the_cpu(monkeypatch, tmp_path):
    cfg = _scnet_cfg()
    gpu = _Spectral(cfg, [1, 0, 0, 0], providers=["DmlExecutionProvider", "CPUExecutionProvider"], fail="nan")
    on_cpu = _Spectral(cfg, [1, 0, 0, 0])

    def open_session(path, c, *, cpu=False):
        return on_cpu if cpu else gpu
    monkeypatch.setattr(stems_local, "_open_session", open_session)
    lines = []
    net = stems_local._OnnxNet(tmp_path / "m.onnx", SCNET_ID, log=lines.append)
    x = np.random.default_rng(3).normal(0, 0.1, (2, RATE)).astype(np.float64)
    split = net.separate(x, num_overlap=2)
    assert gpu.calls == 1 and on_cpu.calls == 1 and net.cpu
    assert stems_local._executed([net.ran]) == {"execution_provider": "CPUExecutionProvider", "cpu_fallback": True}
    assert any("CPU로 이어서" in line for line in lines)
    np.testing.assert_allclose(split["drums"], x - x.mean(), atol=1e-4)


# -- the hybrid -----------------------------------------------------------------------------------------------
def test_onnx_four_stems_is_the_hybrid_and_nulls(tmp_path, hybrid):
    src = _music()
    mix = sum(src.values())
    project, _ = _stem_project(tmp_path, mix, {})
    lines = []
    data = stems_local.separate_local_stems(project, "4stems", accept_research_weights=True, allow_download=False,
                                            log=lines.append)
    assert data == read_json(project.root / "stems.json")
    tracks = _tracks(project, data)
    assert set(tracks) == {"vocals", "drums", "bass", "other"}
    src_ = data["source"]
    assert src_["provider"] == "local-onnx" and src_["mode"] == "4stems"
    assert src_["model"] == "kim-melband-roformer+scnet-large"
    assert src_["weights_license"] == stems_local.HYBRID_LICENSE
    assert src_["license_tier"] == "dataset_notice" and src_["commercial_safe"] is False
    assert src_["model_sha"] == src_["pipeline"][0]["model_sha"] and src_["num_overlap"] == 2
    assert "shifts" not in src_
    assert [(p["stage"], p["model_id"], p["parts"], p["commercial_safe"], p["license_tier"]) for p in src_["pipeline"]] == [
        (1, ONNX_ID, ["vocals"], False, "dataset_notice"), (2, SCNET_ID, ["drums", "bass"], False, "dataset_notice")]
    assert src_["pipeline"][1]["weights_license"] == models.get_spec(SCNET_ID)["weights_license"]
    # one Kim session, one SCNet session, one chunk each (2 s), Kim first
    assert [len(hybrid["kim"]), len(hybrid["scnet"])] == [1, 1]
    assert hybrid["kim"][0].calls == 1 and hybrid["scnet"][0].calls == 1
    # the sum is the mix, below -120 dB, on the files as written
    assert src_["residual_rms_db"] < -120 and data["leftover_db"] < -120
    total = sum(t.astype(np.float64) for t in tracks.values())
    assert stems.db(total - mix) - stems.db(mix) < -120
    assert src_["sample_locked"] is True
    assert all(p["drift_ms"] == 0.0 for p in data["parts"] if not p["silent"])
    # what the fake graphs say, through the 44.1 kHz round trip: Kim's half for the vocals (SCNet's own vocal
    # guess dropped: 0.85 if kept), SCNet's on what Kim left for drums and bass, the fold for other
    inner = slice(SR // 10, -SR // 10)
    for part, share in (("vocals", 0.5), ("drums", 0.25), ("bass", 0.15), ("other", 0.1)):
        want = share * mix[inner].astype(np.float64)
        assert stems.db(tracks[part][inner] - want) - stems.db(want) < -40, part
    # progress: stage 1 to 50 %, stage 2 to 100 %, in the order they ran
    progress = [line for line in lines if "% (" in line]
    assert progress == ["보컬 분리 중… 50% (1/1)", "드럼·베이스 분리 중… 100% (1/1)"]
    assert any("Kim MelBand" in line for line in lines) and any("SCNet-large" in line for line in lines)


def test_the_hybrid_says_where_each_stage_ran(tmp_path, hybrid, monkeypatch):
    # DirectML ran Kim; SCNet is kept off it (`ort_exclude`), so the split as a whole is not GPU work
    opened = stems_local._open_session

    def open_session(path, cfg, *, cpu=False):
        graph = opened(path, cfg, cpu=cpu)
        if cfg == _kim_cfg():
            graph.providers = ["DmlExecutionProvider", "CPUExecutionProvider"]
        return graph

    monkeypatch.setattr(stems_local, "_open_session", open_session)
    project, _ = _stem_project(tmp_path, sum(_music().values()), {})
    data = stems_local.separate_local_stems(project, "4stems", accept_research_weights=True, allow_download=False,
                                            log=_quiet)
    source = data["source"]
    assert [(stage["model_id"], stage["execution_provider"], stage["cpu_fallback"]) for stage in source["pipeline"]] == [
        (ONNX_ID, "DmlExecutionProvider", False), (SCNET_ID, "CPUExecutionProvider", False)]
    assert (source["execution_provider"], source["cpu_fallback"]) == ("CPUExecutionProvider", False)


def test_the_hybrid_routes_the_top_band_above_441_by_the_band_below(tmp_path, hybrid):
    # Kim keeps half of what is below 8 kHz; SCNet gives drums all of what is above it (the hat)
    below = lambda gain: lambda hz: np.where(hz < 8000, gain, 0.0)   # noqa: E731
    hybrid["gains"]["kim"] = [below(0.5)]
    hybrid["gains"]["scnet"] = [lambda hz: np.where(hz >= 8000, 1.0, 0.0), below(0.3), below(0.2), below(0.5)]
    src = _music(air=True, seed=8)
    mix = sum(src.values())
    project, _ = _stem_project(tmp_path, mix, {})
    data = stems_local.separate_local_stems(project, "4stems", accept_research_weights=True, allow_download=False,
                                            log=_quiet)
    tracks = _tracks(project, data)
    assert data["leftover_db"] < -120
    air = lambda x: _energy(x, SR, 22500, 23900)             # noqa: E731
    hat = slice(int(0.27 * SR), int(0.31 * SR))               # inside the first hat
    whole = air(mix[hat])
    assert whole > 0
    # the hat's 12-20 kHz is in drums alone (Kim keeps nothing above 8 kHz, SCNet's drums take it all)
    assert abs(10 * np.log10(air(tracks["drums"][hat]) / whole)) < 1.0
    for part in ("vocals", "bass", "other"):
        assert air(tracks[part][hat]) < 1e-2 * whole, part
    np.testing.assert_allclose(sum(t.astype(np.float64) for t in tracks.values()), mix, atol=5e-7)


def test_cancelling_between_the_stages_runs_no_scnet_and_publishes_nothing(tmp_path, hybrid):
    src = _music()
    mix = sum(src.values())
    project, _ = _stem_project(tmp_path, mix, {})

    def cancel():
        # yes once Kim has run its one chunk: before SCNet opens or runs any
        kim = hybrid["kim"]
        return bool(kim and kim[0].calls >= 1)

    with pytest.raises(stems_local.StemsCancelled):
        stems_local.separate_local_stems(project, "4stems", accept_research_weights=True, allow_download=False,
                                         log=_quiet, cancel_check=cancel)
    assert hybrid["kim"][0].calls == 1
    assert all(graph.calls == 0 for graph in hybrid["scnet"])
    assert not (project.root / "stems.json").exists() and not (project.root / "stems").exists()


def test_kim_is_let_go_before_scnet_runs():
    import gc
    import weakref

    class Kim:
        def __call__(self, part):
            return 0.5 * part

    refs = []

    def open_vocal():
        kim = Kim()
        refs.append(weakref.ref(kim))
        return {**_kim_cfg(), "num_overlap": 2}, kim

    alive = []

    class Scnet(_Spectral):
        def run(self, names, feed):
            gc.collect()
            alive.append(refs[0]() is not None)
            return super().run(names, feed)

    net = object.__new__(stems_local._OnnxNet)
    graph = Scnet(_scnet_cfg(), [1, 0, 0, 0])
    net.cfg, net.stems, net.cpu, net.log = _scnet_cfg(), stems_local._stem_names(_scnet_cfg()), True, None
    net.run, net.rate, net.channels = stems_local._chunk_model(graph, _scnet_cfg()), 44100, 2
    mix = np.random.default_rng(2).normal(0, 0.05, (RATE, 2)).astype(np.float32)
    out = stems_local._run_hybrid(mix, RATE, open_vocal, net, num_overlap=2)
    assert alive == [False] and set(out) == {"vocals", "drums", "bass"}


def test_stem_sessions_run_lean_and_others_as_before(tmp_path, monkeypatch):
    import sys
    from types import SimpleNamespace

    from aftertake_engine import melody

    made = []

    class Options:
        enable_mem_pattern, enable_cpu_mem_arena, execution_mode = True, True, None

    class Session:
        def __init__(self, path, providers, sess_options=None):
            made.append((providers, sess_options))

    fake = SimpleNamespace(InferenceSession=Session, SessionOptions=Options,
                           ExecutionMode=SimpleNamespace(ORT_SEQUENTIAL="sequential"),
                           get_available_providers=lambda: ["CoreMLExecutionProvider", "CPUExecutionProvider"])
    monkeypatch.setitem(sys.modules, "onnxruntime", fake)
    stems_local._open_session(tmp_path / "m.onnx", _scnet_cfg())
    providers, opts = made[-1]
    assert providers == ["CPUExecutionProvider"]                 # Core ML: slower than the CPU for SCNet-large
    assert opts.enable_cpu_mem_arena is False and opts.enable_mem_pattern is False and opts.execution_mode is None
    melody.open_ort_session(tmp_path / "m.onnx")
    assert made[-1] == (["CoreMLExecutionProvider", "CPUExecutionProvider"], None)   # Basic Pitch, melody: as before
    fake.get_available_providers = lambda: ["DmlExecutionProvider", "CPUExecutionProvider"]
    for model_id in ("scnet-onnx", "scnet-large-onnx"):
        cfg = models.get_spec(model_id)["onnx"]
        assert set(cfg["ort_exclude"]) == {"CoreMLExecutionProvider", "DmlExecutionProvider"}
        stems_local._open_session(tmp_path / "m.onnx", cfg)
        providers, opts = made[-1]
        assert providers == ["CPUExecutionProvider"] and opts.execution_mode is None
    stems_local._open_session(tmp_path / "m.onnx", _kim_cfg())
    providers, opts = made[-1]
    assert providers == ["DmlExecutionProvider", "CPUExecutionProvider"]
    assert opts.enable_cpu_mem_arena is False and opts.execution_mode == "sequential"


def test_cancelling_inside_stage_two_between_chunks(tmp_path, hybrid):
    sr = 44100
    n = int(12.0 * sr)                                          # two SCNet chunks at overlap 2
    rng = np.random.default_rng(1)
    mix = rng.normal(0, 0.05, (n, 2)).astype(np.float32)
    vocal = lambda: (_kim_cfg(), lambda part: 0.5 * part)    # noqa: E731
    graph = _Spectral(_scnet_cfg(), [1, 0, 0, 0])
    net = object.__new__(stems_local._OnnxNet)
    net.cfg, net.stems, net.cpu, net.run, net.log = _scnet_cfg(), ["drums", "bass", "other", "vocals"], True, \
        stems_local._chunk_model(graph, _scnet_cfg()), None
    net.rate, net.channels = 44100, 2
    assert net.chunks(n, 2) > 1
    with pytest.raises(stems_local.StemsCancelled):
        stems_local._run_hybrid(mix, sr, vocal, net, num_overlap=2, cancel_check=lambda: graph.calls >= 1)
    assert graph.calls == 1


def test_six_stems_are_still_refused_on_onnx_before_the_notice(tmp_path, hybrid):
    project, _ = _stem_project(tmp_path, np.zeros((SR // 4, 2), np.float32), {})
    for accept in (False, True):
        with pytest.raises(ProjectError, match=ONNX_NO_SIX):
            stems_local.separate_local_stems(project, "6stems", accept_research_weights=accept,
                                             allow_download=False, log=_quiet)
    assert hybrid["kim"] == [] and hybrid["scnet"] == []
    assert not models.has_consent(SCNET_ID) and not models.has_consent("htdemucs_6s")


def test_the_musdb18_notice_gates_before_any_model_is_fetched_or_run(tmp_path, hybrid, monkeypatch):
    project, _ = _stem_project(tmp_path, sum(_music(0.5).values()), {})
    resolved = []
    real_resolve = models.resolve_model

    def resolve(model_id, **kwargs):
        resolved.append(model_id)
        return real_resolve(model_id, **kwargs)
    monkeypatch.setattr(models, "resolve_model", resolve)
    with pytest.raises(ProjectError, match="MUSDB18"):
        stems_local.separate_local_stems(project, "4stems", allow_download=False, log=_quiet)
    # MCP: even with the flag, BOTH Kim stage 1 and SCNet stage 2 require stored user consent
    with pytest.raises(ProjectError, match="MCP에서 실행할 수 있어요") as mcp_kim:
        stems_local.separate_local_stems(project, "4stems", accept_research_weights=True, allow_download=False,
                                         require_stored_consent=True, log=_quiet)
    assert ONNX_ID in str(mcp_kim.value)
    assert resolved == [] and hybrid["kim"] == [] and hybrid["scnet"] == []

    # Recording SCNet alone still refuses when Kim stage 1 lacks consent; recording Kim alone still refuses SCNet
    models.record_consent(SCNET_ID)
    with pytest.raises(ProjectError, match=ONNX_ID):
        stems_local.separate_local_stems(project, "4stems", accept_research_weights=True, allow_download=False,
                                         require_stored_consent=True, log=_quiet)
    assert resolved == [] and not (project.root / "stems.json").exists()


def test_mcp_runs_the_hybrid_once_the_user_consented(tmp_path, hybrid):
    import inspect

    from aftertake_engine import mcp_server

    project, _ = _stem_project(tmp_path, sum(_music(0.5).values()), {})
    models.record_consent(ONNX_ID)
    models.record_consent(SCNET_ID)                           # the app's notice, or the CLI's
    data = stems_local.separate_local_stems(project, "4stems", accept_research_weights=True, allow_download=False,
                                            require_stored_consent=True, log=_quiet)
    assert data["source"]["model"] == stems_local.HYBRID
    tool = getattr(mcp_server.separate_local_stems, "fn", mcp_server.separate_local_stems)
    assert "require_stored_consent=True" in inspect.getsource(inspect.unwrap(tool))
    assert "scnet-large-onnx" in inspect.getdoc(tool) and ONNX_ID in inspect.getdoc(tool)
    assert "MUSDB18" in inspect.getdoc(tool)


# -- the switch on MLX ------------------------------------------------------------------------------------------
def test_the_four_stem_backend_switch(monkeypatch):
    monkeypatch.delenv(stems_local.FOUR_STEM_ENV, raising=False)
    assert stems_local._hybrid_four("onnx") is True           # ONNX Runtime has no HTDemucs
    assert stems_local._hybrid_four("mlx") is False           # the default on a Mac: HTDemucs, as before
    monkeypatch.setenv(stems_local.FOUR_STEM_ENV, " Hybrid ")
    assert stems_local._hybrid_four("mlx") is True
    monkeypatch.setenv(stems_local.FOUR_STEM_ENV, "htdemucs")
    assert stems_local._hybrid_four("mlx") is False and stems_local._hybrid_four("onnx") is True
    monkeypatch.setenv(stems_local.FOUR_STEM_ENV, "scnet")
    assert stems_local._four_stem_backend("mlx") == "scnet"
    assert stems_local._four_stem_backend("onnx") == "scnet"
    monkeypatch.setenv(stems_local.FOUR_STEM_ENV, "subroformer")
    assert stems_local._four_stem_backend("mlx") == "subroformer"
    assert stems_local._four_stem_backend("onnx") == "subroformer"
    monkeypatch.setenv(stems_local.FOUR_STEM_ENV, "bogus")
    with pytest.raises(ProjectError, match="htdemucs, hybrid, scnet 또는 subroformer"):
        stems_local._hybrid_four("mlx")


def test_mlx_hybrid_runs_kim_on_mlx_and_scnet_on_onnx(tmp_path, hybrid, monkeypatch, model_file):  # noqa: F811
    monkeypatch.setenv(stems_local.BACKEND_ENV, "mlx")
    monkeypatch.setenv(stems_local.FOUR_STEM_ENV, "hybrid")
    required = []
    monkeypatch.setattr(stems_local, "_require", lambda module, *a, **k: required.append(module))
    kim_calls = []

    def kim_mlx(path, overlap):
        assert path == model_file

        def chunk_model(part):
            kim_calls.append(part.shape)
            return 0.5 * part
        return {"chunk_size": 4410 * 8, "num_overlap": overlap}, chunk_model
    monkeypatch.setattr(stems_local, "_kim_mlx", kim_mlx)
    src = _music()
    mix = sum(src.values())
    project, _ = _stem_project(tmp_path, mix, {})
    data = stems_local.separate_local_stems(project, "4stems", accept_research_weights=True, allow_download=False,
                                            log=_quiet)
    assert set(required) == {"onnxruntime", "mlx_audio_separator"}
    assert kim_calls and hybrid["kim"] == [] and len(hybrid["scnet"]) == 1
    src_ = data["source"]
    assert src_["provider"] == "local-mlx" and src_["model"] == stems_local.HYBRID
    assert [(p["model_id"], p["runtime"]) for p in src_["pipeline"]] == [
        ("kim-melband-roformer", "mlx"), (SCNET_ID, "onnx")]
    assert src_["residual_rms_db"] < -120


def test_mlx_four_stems_stay_htdemucs_by_default(tmp_path, model_file, monkeypatch):  # noqa: F811
    # about MLX whatever runs the test: elsewhere the default runtime is ONNX Runtime, which always runs the hybrid
    monkeypatch.setenv(stems_local.BACKEND_ENV, "mlx")
    monkeypatch.delenv(stems_local.FOUR_STEM_ENV, raising=False)
    mix = np.random.default_rng(6).normal(0, 0.02, (SR // 3, 2)).astype(np.float32)
    project, _ = _stem_project(tmp_path, mix, {})
    with pytest.raises(ProjectError, match="#327"):
        stems_local.separate_local_stems(project, "4stems", allow_download=False, log=_quiet)
    raw = {part: mix * np.float32(0.25) for part in ("vocals", "drums", "bass", "other")}
    data = stems_local.separate_local_stems(project, "4stems", accept_research_weights=True, allow_download=False,
                                            _runner=lambda *_: raw, log=_quiet)
    assert data["source"]["model"] == "htdemucs" and "pipeline" not in data["source"]


# -- release provenance ---------------------------------------------------------------------------------------
def test_musdb18_weights_count_as_research_in_the_master_provenance(song, tmp_path):  # noqa: F811
    write_json(song.root / "stems.json", {
        "schema_version": 1, "at": "2026-12-14T00:00:00Z",
        "source": {"provider": "local-onnx", "mode": "4stems", "model": stems_local.HYBRID,
                   "weights_license": stems_local.HYBRID_LICENSE, "sample_locked": True},
        "parts": [{"part": "drums", "name": "드럼", "file": "stems/drums.wav", "fix": True, "pitch_ok": True}],
    })
    out_dir = tmp_path / "export_hybrid"
    out_dir.mkdir()
    exported = master.export(song, out_dir)
    prov = exported["master"]["stem_provenance"]
    assert prov["commercial_safe"] is False and prov["model"] == stems_local.HYBRID
    assert prov["license_tier"] == "dataset_notice" and prov["used_in_master"] is False
    readme = (Path(exported["folder"]) / "README.md").read_text(encoding="utf-8")
    assert "## Stems" in readme and "MUSDB18" in readme


def test_dual_guitar_merge_and_sample_locked_external_wav_import(tmp_path):
    from aftertake_engine import candidates as cand_mod, chain
    from test_pitch_fix import NOTES, _band, _mark, _pitch, _sung

    vocals, band = _sung(NOTES), _band()
    t = np.arange(len(vocals)) / SR
    elec = np.stack([0.04 * np.sin(2 * np.pi * 330 * t)] * 2, axis=1).astype(np.float32)
    acoust = np.stack([0.04 * np.sin(2 * np.pi * 440 * t)] * 2, axis=1).astype(np.float32)
    drums = 0.4 * band
    bass = 0.3 * band
    other = 0.3 * band
    mix = vocals + drums + bass + elec + acoust + other

    # 1. Dual-guitar standard import keeps both electric and acoustic guitar summed into canonical guitar
    raw_dir = tmp_path / "dual_std"
    project, _ = _stem_project(tmp_path / "proj_std", mix, {})
    for name, arr in (("vocals", vocals), ("drums", drums), ("bass", bass),
                      ("electric_guitar", elec), ("acoustic_guitar", acoust), ("other", other)):
        encode(arr, raw_dir / f"{name}.wav", SR, float32=True)
    res_std = stems.import_stems(project, raw_dir, log=_quiet)
    guitar_entry = next(p for p in res_std["parts"] if p["part"] == "guitar")
    assert len(guitar_entry["takes"]) == 2
    assert "electric_guitar" in guitar_entry["source_file"] and "acoustic_guitar" in guitar_entry["source_file"]
    g_wav = decode(project.root / guitar_entry["file"], SR, 2)
    spec = np.abs(np.fft.rfft(g_wav[:, 0]))
    freqs = np.fft.rfftfreq(len(g_wav), 1 / SR)
    assert spec[np.argmin(np.abs(freqs - 330.0))] > spec.mean() * 20
    assert spec[np.argmin(np.abs(freqs - 440.0))] > spec.mean() * 20

    # Also test dual-guitar complementary merge under lossless 6-stem sample_locked=True verification
    src6 = _music(seconds=6.0, sr=SR, seed=12)
    keyboard_6 = np.stack([0.03 * np.sin(2 * np.pi * 523.25 * t)] * 2, axis=1).astype(np.float32)
    other_6 = (0.5 * band).astype(np.float32)
    mix_6 = src6["vocals"] + src6["drums"] + src6["bass"] + elec + acoust + keyboard_6 + other_6
    proj_6, _ = _stem_project(tmp_path / "proj_6", mix_6, {})
    dir_6 = tmp_path / "ext_6"
    for name, arr in (("vocals", src6["vocals"]), ("drums", src6["drums"]), ("bass", src6["bass"]),
                      ("electric_guitar", elec), ("acoustic_guitar", acoust),
                      ("keyboard", keyboard_6), ("other", other_6)):
        encode(arr, dir_6 / f"{name}.wav", SR, float32=True)
    res_6 = stems.import_stems(proj_6, dir_6, source={"provider": "external", "tool": "DAW", "commercial_safe": True}, sample_locked=True, log=_quiet)
    assert res_6["source"]["mode"] == "6stems" and res_6["source"]["sample_locked"] is True and res_6["source"]["remainder_folded"] is False
    g_6 = decode(proj_6.root / next(p for p in res_6["parts"] if p["part"] == "guitar")["file"], SR, 2)
    np.testing.assert_allclose(g_6, elec + acoust, atol=1e-5)

    # 2. Sample-locked external cleared 4-stem lossless WAV import (exact sum, no folding)
    project_ext, _ = _stem_project(tmp_path / "proj_ext", mix, {})
    ext_dir = tmp_path / "ext_wav"
    ext_parts = {"vocals": vocals, "drums": drums, "bass": bass, "other": elec + acoust + other}
    for name, arr in ext_parts.items():
        encode(arr, ext_dir / f"{name}.wav", SR, float32=True)
    res_ext = stems.import_stems(
        project_ext,
        ext_dir,
        source={"provider": "external", "tool": "Logic Pro", "commercial_safe": True},
        sample_locked=True,
        log=_quiet,
    )
    src_ext = res_ext["source"]
    assert src_ext["provider"] == "external" and src_ext["tool"] == "Logic Pro"
    assert src_ext["license_tier"] == "cleared" and src_ext["commercial_safe"] is True
    assert src_ext["sample_locked"] is True and src_ext["remainder_folded"] is False
    assert src_ext["residual_rms_db"] < -100 and res_ext["generation"]
    assert all(p["pitch_ok"] is True for p in res_ext["parts"])
    assert chain.stem_pitchable(project_ext, "vocals")
    mark = _mark(project_ext, [_pitch(-40)])
    cand = chain.render(project_ext, mark["id"])
    assert cand["stem"]["generation"] == res_ext["generation"]
    assert cand["stem_provenance"]["license_tier"] == "cleared"

    # Vocal retake generation check rejects mismatched generation
    with pytest.raises(ProjectError, match="스템 세대"):
        stems.provenance_snapshot(project_ext, expected_generation="000000")
    retake_wav = tmp_path / "retake.wav"
    encode(np.zeros((SR, 2), np.float32), retake_wav, SR)
    with pytest.raises(ProjectError, match="스템 세대"):
        cand_mod.add_candidate(
            project_ext, retake_wav, "리테이크", mark["id"],
            offset=mark["start"], align=False, retake_range=(mark["start"], mark["end"]),
            stem_generation="000000",
        )

    # 3. Uniform lag + small ~-40 dB difference folds remainder and still qualifies under sample_locked=True
    v_pad = vocals.copy(); v_pad[:50] = 0; v_pad[-50:] = 0
    b_pad = band.copy(); b_pad[:50] = 0; b_pad[-50:] = 0
    lag_samples = 12
    project_fold, _ = _stem_project(tmp_path / "proj_fold", v_pad + b_pad, {})
    fold_dir = tmp_path / "ext_fold"
    tiny_noise = (0.01 * v_pad).astype(np.float32)
    encode(stems.shift(v_pad, -lag_samples, len(vocals)), fold_dir / "vocals.wav", SR, float32=True)
    encode(stems.shift((b_pad + tiny_noise).astype(np.float32), -lag_samples, len(vocals)), fold_dir / "instrumental.wav", SR, float32=True)
    res_fold = stems.import_stems(project_fold, fold_dir, sample_locked=True, log=_quiet)
    assert res_fold["source"]["sample_locked"] is True
    assert res_fold["source"]["remainder_folded"] is True
    assert res_fold["source"]["residual_rms_db"] < -100

    # 4. Lossy .mp3, incomplete set, Suno clip_id, or high-residual mismatch are refused
    mp3_dir = tmp_path / "bad_mp3"
    mp3_dir.mkdir()
    (mp3_dir / "vocals.mp3").write_bytes(b"not-lossless")
    encode(band, mp3_dir / "instrumental.wav", SR, float32=True)
    with pytest.raises(ProjectError):
        stems.import_stems(project_ext, mp3_dir, sample_locked=True, log=_quiet)
    with pytest.raises(ProjectError, match="일치하지 않아"):
        stems.import_stems(project_ext, ext_dir, source={"clip_id": "suno-1"}, sample_locked=True, log=_quiet)
    bad_dir = tmp_path / "bad_res"
    encode(-vocals, bad_dir / "vocals.wav", SR, float32=True)
    encode(drums + bass + elec + acoust + other, bad_dir / "other.wav", SR, float32=True)
    with pytest.raises(ProjectError, match="일치하지 않아"):
        stems.import_stems(project_ext, bad_dir, sample_locked=True, log=_quiet)


def test_cli_import_attaches_sample_locked_external_wav_and_refuses_mismatch(tmp_path, capsys):
    from aftertake_engine import cli
    from test_pitch_fix import NOTES, _band, _sung
    import json

    vocals, acc = _sung(NOTES), _band()
    mix = (vocals + acc).astype(np.float32)
    proj, _ = _stem_project(tmp_path / "proj_cli", mix, {})

    good = tmp_path / "good"
    good.mkdir()
    vocals_wav = good / "vocals.wav"
    acc_wav = good / "instrumental.wav"
    encode(vocals, vocals_wav, SR, float32=True)
    encode(acc, acc_wav, SR, float32=True)

    rc = cli.main([
        "import",
        "--attach-to", str(proj.root),
        "--stems-only",
        "--sample-locked",
        "--provider", "external",
        "--tool", "Logic Pro",
        "--terms-url", "https://example.com/terms",
        "--commercial-cleared",
        "--json",
        "--",
        str(vocals_wav),
        str(acc_wav),
    ])
    assert rc == 0
    lines = [ln for ln in capsys.readouterr().out.splitlines() if ln.strip()]
    report = json.loads(lines[-1])
    assert report["attached"] is True
    assert set(report["stems"]) == {"vocals.wav", "instrumental.wav"}

    saved = read_json(proj.root / "stems.json")
    src = saved["source"]
    assert src["sample_locked"] is True
    assert src["license_tier"] == "cleared"
    assert src["commercial_safe"] is True
    assert src["provider"] == "external"
    assert src["tool"] == "Logic Pro"
    assert src["terms_url"] == "https://example.com/terms"
    by_part = {p["part"]: p for p in saved["parts"]}
    assert by_part["vocals"]["pitch_ok"] is True

    # Negative: non-summing WAVs under --sample-locked fail and preserve prior stems.json
    bad = tmp_path / "bad"
    bad.mkdir()
    bad_v = bad / "vocals.wav"
    bad_i = bad / "instrumental.wav"
    encode(-vocals, bad_v, SR, float32=True)
    encode(acc, bad_i, SR, float32=True)
    rc_bad = cli.main([
        "import",
        "--attach-to", str(proj.root),
        "--stems-only",
        "--sample-locked",
        "--provider", "external",
        "--json",
        "--",
        str(bad_v),
        str(bad_i),
    ])
    assert rc_bad != 0
    assert read_json(proj.root / "stems.json") == saved
