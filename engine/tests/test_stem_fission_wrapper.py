"""The standalone Stem Fission command line (`_stem_fission_wrapper.py`) and the wheel it is packed into.

The engine's own environment has no torch, soundfile or stem_fission: numpy-backed stand-ins take their place
here, with the handful of calls the wrapper makes."""
import base64
import csv
import hashlib
import io
import os
import shutil
import socket
import subprocess
import sys
import urllib.request
import zipfile
from pathlib import Path
from types import SimpleNamespace

import numpy as np
import pytest

from aftertake_engine import _stem_fission_wrapper as W
from aftertake_engine import stems_runner_install as installer
from aftertake_engine.project import decode, encode, ffmpeg
from oshelp import symlink

SR = 48000


class FakeTensor:
    def __init__(self, a):
        self.a = np.asarray(a)

    shape = property(lambda self: self.a.shape)
    T = property(lambda self: FakeTensor(self.a.T))

    def mean(self, dim, keepdim=False):
        return FakeTensor(self.a.mean(dim, keepdims=keepdim))

    def all(self):
        return bool(self.a.all())

    def contiguous(self):
        return FakeTensor(np.ascontiguousarray(self.a))

    def numpy(self):
        return self.a

    def __sub__(self, other):
        return FakeTensor(self.a - other.a)


def fake_torch(cuda=False, mps=False):
    return SimpleNamespace(
        from_numpy=FakeTensor,
        isfinite=lambda t: FakeTensor(np.isfinite(t.a)),
        any=lambda t: bool(t.a.any()),
        equal=lambda x, y: bool(np.array_equal(x.a, y.a)),
        cuda=SimpleNamespace(is_available=lambda: cuda),
        backends=SimpleNamespace(mps=SimpleNamespace(is_available=lambda: mps)),
        hub=SimpleNamespace(download_url_to_file=lambda *a, **k: None),
    )


class FakeSoundFile:
    """`soundfile` for float WAVs written by `write`, and for whatever header a test gives `headers`."""

    class LibsndfileError(Exception):
        pass

    def __init__(self):
        self.headers: dict[str, tuple[str, str]] = {}       # file name -> (format, subtype)
        self.writes: list[tuple[str, str]] = []
        outer = self

        class SoundFile:
            def __init__(self, path):
                p = Path(path)
                if p.name not in outer.headers:
                    raise outer.LibsndfileError(path)
                self.format, self.subtype = outer.headers[p.name]
                with np.load(p, allow_pickle=False) as doc:
                    self.data, self.samplerate = doc["x"], int(doc["sr"])
                self.channels = self.data.shape[1]

            def __enter__(self):
                return self

            def __exit__(self, *exc):
                return None

            def read(self, dtype, always_2d):
                assert dtype == "float32" and always_2d
                return self.data

        self.SoundFile = SoundFile

    def put(self, path: Path, x, sr, form="WAV", subtype="FLOAT") -> Path:
        with open(path, "wb") as f:
            np.savez(f, x=np.asarray(x, np.float32), sr=sr)
        self.headers[path.name] = (form, subtype)
        return path

    def write(self, path, data, sr, subtype):
        self.writes.append((Path(path).name, subtype))
        self.put(Path(path), data, sr, subtype=subtype)

    def read(self, path, always_2d, dtype):
        with np.load(path, allow_pickle=False) as doc:
            return doc["x"], int(doc["sr"])


@pytest.fixture(autouse=True)
def no_overrides(monkeypatch):
    """What the developer's own shell sets does not decide a test."""
    for name in ("AFTERTAKE_FFMPEG", "AFTERTAKE_RUNNER_DEVICE"):
        monkeypatch.delenv(name, raising=False)


def _song(channels=2, seconds=0.25):
    t = np.arange(int(SR * seconds)) / SR
    return np.stack([0.3 * np.sin(2 * np.pi * (220 + 110 * c) * t) for c in range(channels)], axis=1).astype(np.float32)


@pytest.fixture
def small_pins(tmp_path, monkeypatch):
    """A weights folder of a few bytes with matching pins for every model and mode."""
    weights = tmp_path / "weights"
    weights.mkdir()
    pins = {}
    for key, files in W.CHECKPOINTS.items():
        rows = []
        for name, _, _ in files:
            data = b"weights of " + name.encode()
            (weights / name).write_bytes(data)
            rows.append((name, len(data), hashlib.sha256(data).hexdigest()))
        pins[key] = tuple(rows)
    monkeypatch.setattr(W, "CHECKPOINTS", pins)
    return weights


@pytest.fixture
def fakes(monkeypatch):
    """torch, soundfile and stem_fission as the wrapper imports them; network entry points are put back after."""
    torch, sf = fake_torch(), FakeSoundFile()
    calls = SimpleNamespace(load=None, separate=None, stems=None)

    class StemSeparator:
        @classmethod
        def from_pretrained(cls, model, **kw):
            calls.load = (model, kw)
            return cls()

        def separate(self, x, sample_rate):
            calls.separate = (x, sample_rate)
            return calls.stems(x)

    def four(x):
        stereo = np.broadcast_to(x.a, (2, x.a.shape[1]))
        return {r: FakeTensor((stereo * g * np.array([[1.0], [0.5]])).astype(np.float32))
                for r, g in (("vocals", 0.5), ("drums", 0.2), ("bass", 0.2), ("other", 0.05))}

    calls.stems = four
    calls.four = four
    monkeypatch.setitem(sys.modules, "torch", torch)
    monkeypatch.setitem(sys.modules, "soundfile", sf)
    monkeypatch.setitem(sys.modules, "stem_fission", SimpleNamespace(StemSeparator=StemSeparator))
    for owner, name in ((socket, "create_connection"), (socket.socket, "connect"), (urllib.request, "urlopen")):
        monkeypatch.setattr(owner, name, getattr(owner, name))          # restored when the test ends
    return SimpleNamespace(torch=torch, sf=sf, calls=calls)


def _argv(tmp_path, weights, src, *, channels=2, extra=()):
    out = tmp_path / "out"
    out.mkdir(exist_ok=True)
    return [str(src), "--weights-dir", str(weights), "--output-dir", str(out), "--channels", str(channels),
            "--sample-rate", str(SR), *extra], out


def _stem(path: Path) -> np.ndarray:
    with np.load(path, allow_pickle=False) as doc:
        return doc["x"]


# -- checkpoints ------------------------------------------------------------------------------------
def test_the_wrapper_and_the_installer_pin_the_same_files():
    for rid in ("stem-fission-small", "stem-fission-large-vocals"):
        spec = installer._RUNNERS_BY_ID[rid]
        assert W.CHECKPOINTS[(spec["sf_model"], spec["sf_mode"])] == spec["checkpoints"]
    assert len(W.CHECKPOINTS[("v1-Large", "four")]) == 4


def test_checkpoints_are_checked_by_size_and_hash(small_pins):
    for model, mode in W.CHECKPOINTS:
        W.verify_checkpoints(small_pins, model, mode)
    name, size, _ = W.CHECKPOINTS[("v1-Small", "four")][1]
    path = small_pins / name
    good = path.read_bytes()
    path.write_bytes(good + b"x")
    with pytest.raises(W.WrapperError, match="wrong size"):
        W.verify_checkpoints(small_pins, "v1-Small", "four")
    path.write_bytes(b"y" * size)
    with pytest.raises(W.WrapperError, match="SHA-256"):
        W.verify_checkpoints(small_pins, "v1-Small", "four")
    path.unlink()
    with pytest.raises(W.WrapperError, match="missing"):
        W.verify_checkpoints(small_pins, "v1-Small", "four")
    W.verify_checkpoints(small_pins, "v1-Large", "pair")                    # the other model's files are intact
    with pytest.raises(W.WrapperError, match="does not exist"):
        W.verify_checkpoints(small_pins / "nowhere", "v1-Small", "four")


def test_four_stems_from_large_need_all_four_files(small_pins):
    for name, _, _ in W._LARGE_REST:
        (small_pins / name).unlink()                                        # what AfterTake's runner installs
    W.verify_checkpoints(small_pins, "v1-Large", "pair")
    with pytest.raises(W.WrapperError, match="missing"):
        W.verify_checkpoints(small_pins, "v1-Large", "four")


def test_a_linked_checkpoint_or_folder_is_refused(small_pins, tmp_path):
    path = small_pins / W.CHECKPOINTS[("v1-Small", "four")][0][0]
    outside = tmp_path / "outside.pt"
    path.rename(outside)
    symlink(path, outside)
    with pytest.raises(W.WrapperError, match="link"):
        W.verify_checkpoints(small_pins, "v1-Small", "four")
    path.unlink()
    outside.rename(path)
    linked = tmp_path / "linked-weights"
    symlink(linked, small_pins)
    with pytest.raises(W.WrapperError, match="link"):
        W.verify_checkpoints(linked, "v1-Small", "four")


def test_nothing_is_loaded_before_the_checkpoints_pass(small_pins, tmp_path, fakes, capsys):
    (small_pins / W.CHECKPOINTS[("v1-Small", "four")][0][0]).write_bytes(b"broken")
    argv, out = _argv(tmp_path, small_pins, fakes.sf.put(tmp_path / "s.wav", _song(), SR))
    assert W.main(argv) == 1
    assert fakes.calls.load is None and list(out.iterdir()) == []
    assert "wrong size" in capsys.readouterr().err


# -- network and device -----------------------------------------------------------------------------
def test_every_way_out_to_the_network_is_blocked(fakes):
    W.block_network(fakes.torch)
    with pytest.raises(RuntimeError, match="blocked"):
        socket.create_connection(("127.0.0.1", 9))
    with socket.socket() as s, pytest.raises(RuntimeError, match="blocked"):
        s.connect(("127.0.0.1", 9))
    with pytest.raises(RuntimeError, match="blocked"):
        urllib.request.urlopen("https://example.com")
    with pytest.raises(RuntimeError, match="blocked"):
        fakes.torch.hub.download_url_to_file("https://example.com", "x")


def test_the_network_is_blocked_while_the_model_loads(small_pins, tmp_path, fakes):
    seen = []

    def stems(x):
        with pytest.raises(RuntimeError, match="blocked"):
            fakes.torch.hub.download_url_to_file("https://example.com", "x")
        seen.append(True)
        return fakes.calls.four(x)

    fakes.calls.stems = stems
    argv, _ = _argv(tmp_path, small_pins, fakes.sf.put(tmp_path / "s.wav", _song(), SR))
    assert W.main(argv) == 0 and seen == [True]


@pytest.mark.parametrize("cuda, mps, expected", [
    (True, True, "cuda"), (True, False, "cuda"), (False, True, "mps"), (False, False, "cpu")])
def test_auto_takes_cuda_then_mps_then_cpu(cuda, mps, expected):
    assert W.resolve_device(fake_torch(cuda, mps), "auto") == expected
    assert W.resolve_device(fake_torch(cuda, mps), "cpu") == "cpu"


def test_the_environment_can_keep_auto_on_the_cpu(monkeypatch):
    torch = fake_torch(cuda=True, mps=True)
    for value in ("cpu", " CPU "):
        monkeypatch.setenv("AFTERTAKE_RUNNER_DEVICE", value)
        assert W.resolve_device(torch, "auto") == "cpu"
        assert W.resolve_device(torch, "cuda") == "cuda" and W.resolve_device(torch, "mps") == "mps"
    for value in ("", "cuda", "gpu"):
        monkeypatch.setenv("AFTERTAKE_RUNNER_DEVICE", value)
        assert W.resolve_device(torch, "auto") == "cuda"


def test_a_named_device_that_is_not_there_is_an_error():
    with pytest.raises(W.WrapperError, match="CUDA"):
        W.resolve_device(fake_torch(mps=True), "cuda")
    with pytest.raises(W.WrapperError, match="MPS"):
        W.resolve_device(fake_torch(cuda=True), "mps")
    old = fake_torch()
    del old.backends.mps                                                    # a PyTorch built without MPS
    assert W.resolve_device(old, "auto") == "cpu"
    with pytest.raises(W.WrapperError, match="MPS"):
        W.resolve_device(old, "mps")
    assert W.resolve_device(fake_torch(cuda=True, mps=True), "mps") == "mps"


# -- reading the song -------------------------------------------------------------------------------
@pytest.mark.parametrize("subtype", W.DIRECT_WAV_SUBTYPES)
def test_a_matching_wav_is_read_without_ffmpeg(tmp_path, fakes, monkeypatch, subtype):
    monkeypatch.setattr(shutil, "which", lambda name: pytest.fail("ffmpeg was asked for"))
    x = _song()
    got = W.load_audio(fakes.torch, fakes.sf, fakes.sf.put(tmp_path / "s.wav", x, SR, subtype=subtype), 2, SR)
    assert np.array_equal(got.a, x.T)


@pytest.mark.parametrize("form, subtype, channels, sr", [
    ("FLAC", "PCM_16", 2, SR), ("WAV", "PCM_U8", 2, SR), ("WAV", "PCM_16", 1, SR), ("WAV", "PCM_16", 2, 44100)])
def test_anything_else_goes_to_ffmpeg(tmp_path, fakes, monkeypatch, form, subtype, channels, sr):
    x = _song()
    seen = []

    def run(argv, **kw):
        seen.append(argv)
        return SimpleNamespace(returncode=0, stdout=x.tobytes(), stderr=b"")

    monkeypatch.setattr(shutil, "which", lambda name: "/opt/ffmpeg")
    monkeypatch.setattr(subprocess, "run", run)
    src = fakes.sf.put(tmp_path / "s.bin", _song(channels), sr, form, subtype)
    got = W.load_audio(fakes.torch, fakes.sf, src, 2, SR)
    assert np.array_equal(got.a, x.T)
    assert seen == [["/opt/ffmpeg", "-v", "error", "-i", str(src), "-f", "f32le", "-ac", "2", "-ar", str(SR), "-"]]


@pytest.mark.parametrize("ext", ["flac", "mp3"])
def test_a_real_compressed_file_decodes_as_the_engine_decodes_it(tmp_path, fakes, monkeypatch, ext):
    wav, src = tmp_path / "s.wav", tmp_path / f"노래.{ext}"
    encode(_song(), wav, SR)
    subprocess.run([ffmpeg(), "-v", "error", "-i", str(wav), str(src)], check=True)
    monkeypatch.setattr(shutil, "which", lambda name: ffmpeg())
    got = W.load_audio(fakes.torch, fakes.sf, src, 2, SR)                   # libsndfile does not know it
    assert np.array_equal(got.a, decode(src, SR, 2).T)
    assert got.a.shape[1] >= len(_song())


def test_the_ffmpeg_aftertake_names_is_used_whatever_its_file_is_called(tmp_path, fakes, monkeypatch):
    """imageio-ffmpeg's binary carries its version in its name: a PATH lookup for `ffmpeg` never finds it."""
    named = tmp_path / "tools" / f"ffmpeg-macos-aarch64-v9.0{'.exe' if os.name == 'nt' else ''}"
    named.parent.mkdir()
    shutil.copy2(shutil.which(ffmpeg()) or ffmpeg(), named)
    wav, src = tmp_path / "s.wav", tmp_path / "s.flac"
    encode(_song(), wav, SR)
    subprocess.run([str(named), "-v", "error", "-i", str(wav), str(src)], check=True)
    want = decode(src, SR, 2).T
    monkeypatch.setenv("PATH", "")
    with pytest.raises(W.WrapperError, match="ffmpeg was not found"):
        W.load_audio(fakes.torch, fakes.sf, src, 2, SR)
    monkeypatch.setenv("AFTERTAKE_FFMPEG", str(named))
    assert np.array_equal(W.load_audio(fakes.torch, fakes.sf, src, 2, SR).a, want)
    link = tmp_path / "ffmpeg-link"
    symlink(link, named)                                                    # as Homebrew's is
    monkeypatch.setenv("AFTERTAKE_FFMPEG", str(link))
    assert W._find_ffmpeg() == str(link)


def test_an_ffmpeg_named_wrongly_falls_back_to_the_one_on_path(tmp_path, monkeypatch):
    monkeypatch.setattr(shutil, "which", lambda name: "/opt/ffmpeg")
    for value in ("", str(tmp_path / "gone"), str(tmp_path)):
        monkeypatch.setenv("AFTERTAKE_FFMPEG", value)
        assert W._find_ffmpeg() == "/opt/ffmpeg"
    if os.name != "nt":                                                     # Windows has no executable bit
        plain = tmp_path / "ffmpeg"
        plain.write_bytes(b"x")
        plain.chmod(0o644)
        monkeypatch.setenv("AFTERTAKE_FFMPEG", str(plain))
        assert W._find_ffmpeg() == "/opt/ffmpeg"


@pytest.mark.parametrize("channels, size", [(1, 3), (2, 3), (2, 4), (2, 6), (2, 8 * 100 + 4)])
def test_output_cut_off_inside_a_frame_is_refused(small_pins, tmp_path, fakes, monkeypatch, capsys, channels, size):
    monkeypatch.setattr(shutil, "which", lambda name: "/opt/ffmpeg")
    monkeypatch.setattr(subprocess, "run",
                        lambda *a, **k: SimpleNamespace(returncode=0, stdout=b"\x01" * size, stderr=b""))
    src = tmp_path / "s.mp3"
    src.write_bytes(b"compressed")
    argv, out = _argv(tmp_path, small_pins, src, channels=channels)
    assert W.main(argv) == 1
    assert "cut off" in capsys.readouterr().err
    assert fakes.calls.load is None and list(out.iterdir()) == []


def test_ffmpeg_missing_or_failing_is_one_clear_line(tmp_path, fakes, monkeypatch):
    src = tmp_path / "s.m4a"
    src.write_bytes(b"not audio")
    monkeypatch.setattr(shutil, "which", lambda name: None)
    with pytest.raises(W.WrapperError, match="ffmpeg was not found"):
        W.load_audio(fakes.torch, fakes.sf, src, 2, SR)
    monkeypatch.setattr(shutil, "which", lambda name: ffmpeg())
    with pytest.raises(W.WrapperError, match="could not decode"):
        W.load_audio(fakes.torch, fakes.sf, src, 2, SR)


def test_blank_or_broken_audio_is_refused(tmp_path, fakes, monkeypatch):
    def load(x):
        return W.load_audio(fakes.torch, fakes.sf, fakes.sf.put(tmp_path / "s.wav", x, SR), 2, SR)

    with pytest.raises(W.WrapperError, match="silent"):
        load(np.zeros((100, 2)))
    with pytest.raises(W.WrapperError, match="no audio"):
        load(np.zeros((0, 2)))
    for bad in (np.nan, np.inf):
        x = _song()
        x[5, 1] = bad
        with pytest.raises(W.WrapperError, match="broken samples"):
            load(x)
    monkeypatch.setattr(shutil, "which", lambda name: "/opt/ffmpeg")
    monkeypatch.setattr(subprocess, "run", lambda *a, **k: SimpleNamespace(returncode=0, stdout=b"", stderr=b""))
    with pytest.raises(W.WrapperError, match="no audio"):
        W.load_audio(fakes.torch, fakes.sf, tmp_path / "empty.mp3", 2, SR)


# -- stems ------------------------------------------------------------------------------------------
def test_four_stems_are_written_as_the_model_gave_them(small_pins, tmp_path, fakes):
    x = _song()
    argv, out = _argv(tmp_path, small_pins, fakes.sf.put(tmp_path / "s.wav", x, SR))
    assert W.main(argv) == 0
    assert fakes.calls.load == ("v1-Small", {"stems": None, "quality": "medium", "device": "cpu",
                                             "weights_dir": small_pins})
    assert fakes.calls.separate[1] == SR
    assert [p.name for p in out.iterdir()] == ["stems"]                     # the temp folder is gone
    got = {p.stem: _stem(p) for p in (out / "stems").iterdir()}
    want = fakes.calls.four(FakeTensor(x.T))
    assert set(got) == {"vocals", "drums", "bass", "other"}
    for role, y in want.items():
        assert np.array_equal(got[role], y.a.T), role
    assert np.abs(x - sum(got.values())).max() > 0.01                       # the missing part is not made up
    assert {subtype for _, subtype in fakes.sf.writes} == {"FLOAT"}


@pytest.mark.parametrize("channels", [1, 2])
def test_a_pair_is_the_vocals_and_what_is_left_of_the_song(small_pins, tmp_path, fakes, channels):
    fakes.calls.stems = lambda x: {"vocals": fakes.calls.four(x)["vocals"]}
    x = _song(channels)
    argv, out = _argv(tmp_path, small_pins, fakes.sf.put(tmp_path / "s.wav", x, SR), channels=channels,
                      extra=["--model", "v1-Large", "--mode", "pair"])
    assert W.main(argv) == 0
    assert fakes.calls.load[0] == "v1-Large" and fakes.calls.load[1]["stems"] == ["vocals"]
    got = {p.stem: _stem(p) for p in (out / "stems").iterdir()}
    assert set(got) == {"vocals", "instrumental"}
    assert got["vocals"].shape == x.shape
    assert np.array_equal(got["instrumental"], x - got["vocals"])


def test_a_mono_song_gets_the_average_of_both_sides(small_pins, tmp_path, fakes):
    x = _song(1)
    argv, out = _argv(tmp_path, small_pins, fakes.sf.put(tmp_path / "s.wav", x, SR), channels=1)
    assert W.main(argv) == 0
    for role, y in fakes.calls.four(FakeTensor(x.T)).items():
        assert np.array_equal(_stem(out / "stems" / f"{role}.wav"), y.a.mean(0, keepdims=True).T), role


@pytest.mark.parametrize("change, message", [
    (lambda s: s.pop("bass"), "unexpected stems"),
    (lambda s: s.update(piano=s["bass"]), "unexpected stems"),
    (lambda s: s.update(bass=FakeTensor(s["bass"].a[:, :-1])), "wrong shape"),
    (lambda s: s.update(bass=FakeTensor(s["bass"].a * np.nan)), "broken samples")])
def test_wrong_stems_leave_nothing_behind(small_pins, tmp_path, fakes, capsys, change, message):
    def stems(x):
        out = fakes.calls.four(x)
        change(out)
        return out

    fakes.calls.stems = stems
    argv, out = _argv(tmp_path, small_pins, fakes.sf.put(tmp_path / "s.wav", _song(), SR))
    assert W.main(argv) == 1
    assert message in capsys.readouterr().err and list(out.iterdir()) == []


def test_a_failed_read_back_publishes_no_stem(small_pins, tmp_path, fakes, monkeypatch):
    real = fakes.sf.read
    monkeypatch.setattr(fakes.sf, "read", lambda path, **kw: (
        real(path, **kw)[0] * (0.5 if Path(path).stem == "other" else 1), SR))
    argv, out = _argv(tmp_path, small_pins, fakes.sf.put(tmp_path / "s.wav", _song(), SR))
    assert W.main(argv) == 1 and list(out.iterdir()) == []


# -- arguments and paths ----------------------------------------------------------------------------
def test_the_registered_arguments_are_ones_the_wrapper_takes(tmp_path):
    for rid, model, mode in (("stem-fission-small", "v1-Small", "four"),
                             ("stem-fission-large-vocals", "v1-Large", "pair")):
        args = installer._default_args(installer._RUNNERS_BY_ID[rid], tmp_path)
        filled = [a.replace("{input}", "in.wav").replace("{output_dir}", "out").replace("{channels}", "1")
                  .replace("{sample_rate}", "44100") for a in args]
        o = W.parse_args(filled)
        assert (o.model, o.mode, o.quality, o.device, o.channels, o.sample_rate) == (model, mode, "medium", "auto", 1, 44100)
        assert o.weights_dir == tmp_path and o.input == Path("in.wav") and o.output_dir == Path("out")
    for bad in (["--channels", "3"], ["--model", "dereverb-v1-Large"], ["--mode", "six"], ["--device", "tpu"]):
        with pytest.raises(SystemExit):
            W.parse_args([*filled, *bad])


def test_input_and_output_paths_are_checked(small_pins, tmp_path, fakes, capsys):
    src = fakes.sf.put(tmp_path / "s.wav", _song(), SR)
    argv, out = _argv(tmp_path, small_pins, src)

    def refused(args) -> str:
        assert W.main(args) == 1
        return capsys.readouterr().err

    assert "not a regular file" in refused([str(tmp_path / "gone.wav"), *argv[1:]])
    assert "not a regular file" in refused([str(tmp_path), *argv[1:]])
    for rate in ("0", "-1", "192001"):
        assert "sample rate" in refused([*argv, f"--sample-rate={rate}"])
    (out / "old.wav").write_bytes(b"x")
    assert "not empty" in refused(argv)
    (out / "old.wav").unlink()
    assert "does not exist" in refused([*argv, "--output-dir", str(tmp_path / "gone")])
    link = tmp_path / "link.wav"
    symlink(link, src)
    assert "not a regular file" in refused([str(link), *argv[1:]])
    out_link = tmp_path / "out-link"
    symlink(out_link, out)
    assert "is a link" in refused([*argv, "--output-dir", str(out_link)])
    assert fakes.calls.load is None


# -- the wheel --------------------------------------------------------------------------------------
def test_the_wheel_is_valid_and_the_same_every_time(tmp_path):
    wheel = installer.build_stem_fission_wrapper_wheel(tmp_path)
    assert wheel.name == "aftertake_stem_fission-1.0.0-py3-none-any.whl"
    first = wheel.read_bytes()
    assert installer.build_stem_fission_wrapper_wheel(tmp_path).read_bytes() == first
    info = "aftertake_stem_fission-1.0.0.dist-info"
    with zipfile.ZipFile(wheel) as zf:
        assert zf.testzip() is None
        files = {n: zf.read(n) for n in zf.namelist()}
    assert set(files) == {"aftertake_stem_fission.py",
                          *(f"{info}/{n}" for n in ("METADATA", "WHEEL", "entry_points.txt", "RECORD"))}
    assert files["aftertake_stem_fission.py"] == Path(W.__file__).read_bytes()
    assert files[f"{info}/entry_points.txt"] == \
        b"[console_scripts]\naftertake-stem-fission = aftertake_stem_fission:main\n"
    assert b"Name: aftertake-stem-fission\nVersion: 1.0.0\n" in files[f"{info}/METADATA"]
    assert b"Root-Is-Purelib: true\nTag: py3-none-any\n" in files[f"{info}/WHEEL"]
    rows = {r[0]: r[1:] for r in csv.reader(io.StringIO(files[f"{info}/RECORD"].decode("utf-8")))}
    assert set(rows) == set(files) and rows.pop(f"{info}/RECORD") == ["", ""]
    for name, (digest, size) in rows.items():
        want = base64.urlsafe_b64encode(hashlib.sha256(files[name]).digest()).rstrip(b"=").decode("ascii")
        assert digest == f"sha256={want}" and int(size) == len(files[name]), name


def test_the_wheels_module_runs_on_its_own(tmp_path):
    """Unpacked into an empty folder, `python -I` with only that folder runs --help: no engine, no torch."""
    with zipfile.ZipFile(installer.build_stem_fission_wrapper_wheel(tmp_path)) as zf:
        zf.extractall(tmp_path / "site")
    code = f"import sys; sys.path[:0] = [{str(tmp_path / 'site')!r}]; import aftertake_stem_fission as m; m.main(['--help'])"
    r = subprocess.run([sys.executable, "-I", "-S", "-c", code], capture_output=True, text=True, encoding="utf-8")
    assert r.returncode == 0 and "--weights-dir" in r.stdout, r.stderr
