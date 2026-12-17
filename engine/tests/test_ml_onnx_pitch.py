"""Optional ML pitch and transcription (Wave 2A): SwiftF0 backend, RMVPE mix contour for the checkup, Basic Pitch
(nmp.onnx) transcription of stems, and hum -> beat. None of these need onnxruntime or swift_f0 installed: the
packages and ONNX sessions are faked, and the hum test runs on the YIN fallback."""
from __future__ import annotations

import hashlib
import sys
import types
from pathlib import Path

import numpy as np
import pytest

from aftertake_engine import beat as B
from aftertake_engine import melody, transcribe
from aftertake_engine.project import Project, ProjectError, encode, read_json, write_json

SR = 48000


def _hz(m):
    return 440.0 * 2 ** ((np.asarray(m, dtype=float) - 69) / 12)


def _tones(seq, sec, sr=SR, vibrato=0.0, partials=6, amp=0.3):
    """Harmonic tones [(start, end, MIDI pitch)] with 20 ms fades, plus a whisper of noise."""
    x = np.zeros(int(sec * sr))
    for s, e, p in seq:
        t = np.arange(int((e - s) * sr)) / sr
        f = _hz(p) * 2 ** (vibrato / 12 * np.sin(2 * np.pi * 5.5 * t))
        ph = 2 * np.pi * np.cumsum(f) / sr
        y = sum(np.sin(k * ph) / k for k in range(1, partials + 1))
        env = np.minimum(1, np.minimum(t / 0.02, (e - s - t) / 0.02))
        x[int(s * sr):int(s * sr) + len(y)] += amp * y * env
    return x + 1e-4 * np.random.default_rng(0).standard_normal(len(x))


class _Node:
    def __init__(self, name, shape):
        self.name, self.shape = name, shape


@pytest.fixture
def no_ml(monkeypatch, tmp_path):
    """Neither swift_f0 nor onnxruntime importable, an empty model cache, projects in tmp."""
    monkeypatch.setitem(sys.modules, "swift_f0", None)
    monkeypatch.setitem(sys.modules, "onnxruntime", None)
    monkeypatch.setenv("AFTERTAKE_MODEL_CACHE", str(tmp_path / "models"))
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path / "projects"))
    return tmp_path


# --- SwiftF0 ----------------------------------------------------------------------------------------------------

def _fake_swift(midi_line, voiced_at):
    """A swift_f0 module whose SwiftF0 reports `midi_line(t)` every 16 ms, voiced where `voiced_at(t)`."""
    mod = types.ModuleType("swift_f0")
    calls: dict = {}

    class SwiftF0:
        def __init__(self, fmin=46.875, fmax=2093.75, confidence_threshold=0.9):
            calls["init"] = (fmin, fmax, confidence_threshold)

        def detect_from_array(self, audio, sample_rate):
            calls["sr"], calls["len"] = sample_rate, len(audio)
            ts = np.arange(1 + len(audio) // 256) * 0.016
            voiced = voiced_at(ts)
            return types.SimpleNamespace(pitch_hz=_hz(midi_line(ts)), confidence=np.where(voiced, 0.95, 0.2),
                                         voicing=voiced, timestamps=ts)

    mod.SwiftF0 = SwiftF0
    mod.calls = calls
    return mod


def test_swift_f0_frames_go_onto_the_10ms_grid_with_the_quiet_gate(monkeypatch):
    sec = 2.0
    x = _tones([(0.0, 1.7, 57)], sec)                                   # the last 0.3 s is silent
    speck = 75 * 0.016                                                  # one voiced 16 ms frame alone at 1.2 s
    mod = _fake_swift(lambda t: 57 + 2 * t,
                      lambda t: ((t < 0.8) | (t >= 1.0) | np.isclose(t, speck)) & ~((t > 1.1) & (t < 1.3)
                                                                                    & ~np.isclose(t, speck)))
    monkeypatch.setitem(sys.modules, "swift_f0", mod)
    m = melody.contour(x, SR, "vocals", backend="swift-f0")
    assert len(m) == int(len(x) / 480) + 1
    assert mod.calls["sr"] == 16000 and mod.calls["len"] == int(np.ceil(len(x) / 3))
    assert mod.calls["init"][:2] == (70.0, 1100.0)                      # the vocal's range, inside the model's
    grid = np.arange(len(m)) * 0.01
    inner = ((grid > 0.05) & (grid < 0.78)) | ((grid > 1.02) & (grid < 1.08)) | ((grid > 1.32) & (grid < 1.65))
    np.testing.assert_allclose(m[inner], 57 + 2 * grid[inner], atol=1e-6)   # linear between 16 ms frames
    assert np.isnan(m[(grid > 0.81) & (grid < 0.99)]).all()             # unvoiced frames stay unvoiced
    assert np.isnan(m[(grid > 1.11) & (grid < 1.29)]).all()             # the lone 16 ms speck is dropped
    assert np.isnan(m[grid > 1.75]).all()                               # silence: the YIN contour's own gate


def test_swift_f0_out_of_range_pitch_is_unvoiced_and_track_records_it(monkeypatch):
    x = _tones([(0.0, 1.5, 60)], 1.5)
    mod = _fake_swift(lambda t: np.where(t < 0.7, 60.0, 98.0), lambda t: np.ones(len(t), bool))  # 98 = 2349 Hz
    monkeypatch.setitem(sys.modules, "swift_f0", mod)
    tr = melody.track(np.stack([x, x], axis=1), SR, "vocals", backend="swift-f0")
    assert tr["algorithm"] == "swift-f0"
    c = np.array([np.nan if v is None else v for v in tr["contour"]])
    assert np.nanmax(c) < 61 and np.isnan(c[80:]).all()                 # above 1100 Hz: no pitch
    assert [n["pitch"] for n in tr["notes"]] == [60]
    assert melody.resolve_backend("auto") == "swift-f0"


def test_swift_backend_needs_the_package_and_auto_falls_back_to_yin(no_ml):
    x = _tones([(0.2, 0.8, 60), (0.8, 1.4, 64)], 1.6)
    with pytest.raises(ProjectError, match="uv sync --extra ml-onnx"):
        melody.contour(x, SR, "vocals", backend="swift-f0")
    with pytest.raises(ProjectError, match="uv sync --extra ml-onnx"):
        melody.track(x, SR, "vocals", backend="swift-f0")
    with pytest.raises(ProjectError):
        melody.track(x, SR, "vocals", backend="crepe")
    assert melody.resolve_backend("auto") == "yin"
    auto = melody.track(x, SR, "vocals", backend="auto")
    plain = melody.track(x, SR, "vocals")
    assert auto == plain and plain["algorithm"] == "yin"
    np.testing.assert_array_equal(melody.contour(x, SR, "vocals", backend="auto"), melody.contour(x, SR, "vocals"))


# --- RMVPE ------------------------------------------------------------------------------------------------------

def _bin_of(m):
    return (1200 * np.log2(_hz(m) / 10.0) - 1997.3794084376191) / 20.0


def _salience_rows(midis):
    """(frames, 360): a Gaussian bump (0.9 high, 1.5 bins wide) at each frame's pitch, zeros where NaN."""
    out = np.zeros((len(midis), 360), np.float32)
    k = np.arange(360)
    for i, m in enumerate(midis):
        if not np.isnan(m):
            out[i] = 0.9 * np.exp(-0.5 * ((k - _bin_of(m)) / 1.5) ** 2)
    return out


class _RmvpeMel:
    """RVC's original export: log-mel [1, 128, T] in, salience [1, T, 360] out. Sings `line(t)` where the
    mel has sound."""

    def __init__(self, line):
        self.line, self.fed, self.calls = line, None, 0

    def get_inputs(self):
        return [_Node("mel", [1, 128, None])]

    def run(self, names, feed):
        self.calls += 1
        mel = feed["mel"]
        self.fed = mel
        sound = mel[0].max(axis=0) > np.log(1e-5) + 4
        t = np.arange(mel.shape[2]) * 0.01
        return [_salience_rows(np.where(sound, self.line(t), np.nan))[None]]


class _RmvpeAudio:
    """The registered export (Scicom-intl/rmvpe-onnx): 16 kHz audio [1, N] in, salience [1, N//160+1, 360]."""

    def __init__(self, line, voiced=None):
        self.line, self.voiced, self.calls = line, voiced, 0

    def get_inputs(self):
        return [_Node("audio", [1, None])]

    def get_outputs(self):
        return [_Node("salience", [1, None, 360])]

    def run(self, names, feed):
        self.calls += 1
        y = feed["audio"][0]
        frames = len(y) // 160 + 1
        t = np.arange(frames) * 0.01
        if self.voiced is None:
            yp = np.pad(y, (0, frames * 160 - len(y)))
            rms = np.sqrt((yp.reshape(frames, 160) ** 2).mean(axis=1))
            on = rms > 0.01
        else:
            on = self.voiced(t)
        return [_salience_rows(np.where(on, self.line(t), np.nan))[None]]


def test_rmvpe_mel_front_end_and_decoding_on_the_hop_grid():
    x = _tones([(0.5, 2.0, 57)], 3.0)
    sess = _RmvpeMel(lambda t: np.full(len(t), 57.3))
    m, lvl = melody.rmvpe_vocal_contour(np.stack([x, x], axis=1), SR, _session=sess)
    assert len(m) == len(lvl) == int(len(x) / 480) + 1
    mel = sess.fed
    frames16 = 1 + 48000 // 160
    assert mel.shape[:2] == (1, 128) and mel.shape[2] % 32 == 0 and mel.shape[2] >= frames16
    assert mel.dtype == np.float32 and np.isfinite(mel).all() and mel.min() >= np.log(1e-5) - 1e-6
    # the loudest band of a sung frame sits at A3 (220 Hz), the tone's fundamental
    fb = melody._mel_filters(16000, 1024, 128, 30.0, 8000.0)
    centre = np.fft.rfftfreq(1024, 1 / 16000)[fb.argmax(axis=1)]
    assert abs(centre[int(np.argmax(mel[0, :, 100]))] - 220) < 30
    grid = np.arange(len(m)) * 0.01
    sung = (grid > 0.6) & (grid < 1.9)
    np.testing.assert_allclose(m[sung], 57.3, atol=0.02)               # within 2 cents of the line
    assert np.isnan(m[grid < 0.45]).all() and np.isnan(m[grid > 2.1]).all()


def test_rmvpe_audio_input_export_gives_the_same_line():
    x = _tones([(0.5, 2.0, 57)], 3.0)
    a, _ = melody.rmvpe_vocal_contour(x, SR, _session=_RmvpeAudio(lambda t: np.full(len(t), 57.3)))
    b, _ = melody.rmvpe_vocal_contour(x, SR, _session=_RmvpeMel(lambda t: np.full(len(t), 57.3)))
    sung = ~np.isnan(a) & ~np.isnan(b)
    assert sung.sum() > 120
    np.testing.assert_allclose(a[sung], b[sung], atol=1e-6)


class _RmvpeHears(_RmvpeAudio):
    """Like the real model, it knows only the audio it is given: the strongest FFT peak of each frame's 1024
    samples (centred at i*160) where the frame is loud."""

    def __init__(self):
        super().__init__(None)

    def run(self, names, feed):
        self.calls += 1
        y = feed["audio"][0].astype(np.float64)
        frames = len(y) // 160 + 1
        fr = np.pad(y, 512)[160 * np.arange(frames)[:, None] + np.arange(1024)[None, :]] * np.hanning(1024)
        hz = (np.abs(np.fft.rfft(fr, axis=1))[:, 5:].argmax(axis=1) + 5) * 16000 / 1024
        loud = np.sqrt((fr ** 2).mean(axis=1)) > 0.01
        return [_salience_rows(np.where(loud, 69 + 12 * np.log2(hz / 440), np.nan))[None]]


def test_rmvpe_runs_a_long_song_in_chunks_that_join_seamlessly(monkeypatch):
    x = _tones([(0.3, 2.2, 57), (2.5, 4.8, 62)], 5.0)
    whole_sess = _RmvpeHears()
    whole, _ = melody.rmvpe_vocal_contour(x, SR, _session=whole_sess)
    monkeypatch.setattr(melody, "RMVPE_CHUNK", 1.0)
    monkeypatch.setattr(melody, "RMVPE_CONTEXT", 0.2)
    sess = _RmvpeHears()
    chunked, _ = melody.rmvpe_vocal_contour(x, SR, _session=sess)
    assert whole_sess.calls == 1 and sess.calls == int(np.ceil((1 + 5 * 16000 // 160) / 100)) == 6
    np.testing.assert_array_equal(np.isnan(whole), np.isnan(chunked))
    ok = ~np.isnan(whole)
    assert ok.sum() > 300 and abs(np.nanmedian(whole[:200]) - 57) < 0.5 and abs(np.nanmedian(whole[260:]) - 62) < 0.5
    np.testing.assert_allclose(chunked[ok], whole[ok], atol=1e-9)


def test_rmvpe_decode_and_missing_runtime(no_ml):
    hz, conf = melody.rmvpe_decode(_salience_rows(np.array([60.0, np.nan, 69.25])))
    assert abs(hz[0] - 261.63) < 0.3 and hz[1] == 0.0 and abs(69 + 12 * np.log2(hz[2] / 440) - 69.25) < 0.01
    assert conf[1] == 0.0
    with pytest.raises(ProjectError, match="uv sync --extra ml-onnx"):
        melody.rmvpe_vocal_contour(np.zeros(SR), SR)


# --- checkup: the mix fallback ----------------------------------------------------------------------------------

def _song(tmp_path, audio, name="song"):
    root = tmp_path / name
    root.mkdir(parents=True)
    encode(np.stack([audio, audio], axis=1).astype(np.float32), root / "audio.wav", SR)
    write_json(root / "project.json", {"schema_version": 1, "title": "t", "slug": name, "audio": "audio.wav",
                                       "sample_rate": SR, "channels": 2, "duration": len(audio) / SR,
                                       "source": {"song_dir": "/x", "audio": "audio.wav", "imported_at": ""}})
    write_json(root / "marks.json", {"schema_version": 1, "marks": []})
    write_json(root / "lyrics.json", {"lines": []})
    return Project(root)


NOTES = [(0.3 * k, 0.3 * k + 0.25) for k in range(8)] + [(2.6, 2.9)]


def _sung_line(t):
    """The song's own tuning +15 cents; the ninth note steady 55 cents under it."""
    return np.where((t >= 2.6) & (t < 2.9), 63.6, 64.15)


def _voiced(t):
    return np.any([(t >= s + 0.01) & (t < e - 0.01) for s, e in NOTES], axis=0)


def _mix_project(tmp_path, name="song"):
    return _song(tmp_path, _tones([(s, e, 64) for s, e in NOTES], 4.0), name)


def test_checkup_guesses_the_vocal_from_the_mix_without_the_card(tmp_path, monkeypatch, no_ml):
    from aftertake_engine import chain
    from aftertake_engine.checkup import MIX_NOTE, check_pitch

    p = _mix_project(tmp_path)
    monkeypatch.setattr(chain, "stem_pitchable", lambda project, part: True)   # even a movable vocal stem
    sess = _RmvpeAudio(_sung_line, _voiced)
    (f,) = check_pitch(p, [], 0.0, _rmvpe_session=sess)
    assert sess.calls == 1
    assert f["from_mix"] is True and f["detail"].endswith(MIX_NOTE)
    assert "chain" not in f and "keep" not in f                          # a guess from the mix: no card
    assert abs(f["start"] - 2.6) < 0.03 and 50 <= f["score"] <= 60 and f["pitch"] == 64
    assert not (p.root / "melody.json").exists()                         # the guess is never saved
    assert check_pitch(p, [], 0.0, allow_mix_fallback=False, _rmvpe_session=sess) is None
    assert sess.calls == 1
    # no runtime here (no_ml) and no session: quietly not measured, like before
    assert check_pitch(p, [], 0.0) is None


def test_checkup_prefers_the_stems_line_and_never_overwrites_it(tmp_path, monkeypatch):
    from aftertake_engine.checkup import check_pitch

    p = _mix_project(tmp_path)
    hop, notes, contour = 0.01, [], [None] * 400
    for k, (s, e) in enumerate(NOTES[:8]):
        notes.append({"s": s, "e": e, "pitch": 64})
        for i in range(int(s / hop), int(e / hop)):
            contour[i] = 64.0
    notes.append({"s": 2.6, "e": 2.9, "pitch": 64})
    for i in range(260, 290):
        contour[i] = 64.5
    mel = {"schema_version": 1, "hop": hop, "tracks": [
        {"part": "vocals", "name": "보컬", "source": "pitch", "algorithm": "yin", "notes": notes, "contour": contour}]}
    write_json(p.root / "melody.json", mel)
    sess = _RmvpeAudio(_sung_line, _voiced)
    (f,) = check_pitch(p, [], 0.0, _rmvpe_session=sess)
    assert sess.calls == 0 and "from_mix" not in f and "믹스" not in f["detail"]
    assert read_json(p.root / "melody.json") == mel


def test_checkup_runs_rmvpe_itself_once_the_model_is_cached(tmp_path, monkeypatch):
    from aftertake_engine import models
    from aftertake_engine.checkup import check_pitch, checkup

    monkeypatch.setenv("AFTERTAKE_MODEL_CACHE", str(tmp_path / "models"))
    fake_rmvpe = b"fake-onnx"
    monkeypatch.setitem(models.MODELS["rmvpe-onnx"], "sha256", hashlib.sha256(fake_rmvpe).hexdigest())
    made = []
    ort = types.ModuleType("onnxruntime")
    ort.get_available_providers = lambda: ["CoreMLExecutionProvider", "CPUExecutionProvider"]

    def session(path, providers=None):
        made.append((Path(path).name, providers))
        return _RmvpeAudio(_sung_line, _voiced)

    ort.InferenceSession = session
    monkeypatch.setitem(sys.modules, "onnxruntime", ort)
    p = _mix_project(tmp_path)
    assert check_pitch(p, [], 0.0) is None and made == []               # not cached, no download: not run
    target = models.cache_root() / "rmvpe-onnx" / "rmvpe.onnx"
    target.parent.mkdir(parents=True)
    target.write_bytes(fake_rmvpe)
    (f,) = check_pitch(p, [], 0.0)
    assert made == [("rmvpe.onnx", ["CoreMLExecutionProvider", "CPUExecutionProvider"])]
    assert f["from_mix"] is True and "chain" not in f
    r = checkup(p)
    assert {"check": "pitch", "name": "음정", "found": 1, "ran": True} in r["checks"]
    assert [d["from_mix"] for d in r["findings"] if d["check"] == "pitch"] == [True]
    assert not (p.root / "melody.json").exists()


# --- Basic Pitch ------------------------------------------------------------------------------------------------

class _BasicPitch:
    """nmp.onnx's interface: [1, 43844, 1] in; contour [1,172,264], note [1,172,88], onset [1,172,88] out
    (as StatefulPartitionedCall:0/:1/:2). Plays `truth` [(start, end, MIDI, bend bins)] in audio time, from
    how many windows it has seen."""

    def __init__(self, truth):
        self.truth, self.calls = truth, 0

    def get_inputs(self):
        return [_Node("serving_default_input_2:0", [None, transcribe.BP_WINDOW, 1])]

    def get_outputs(self):
        return [_Node(f"StatefulPartitionedCall:{i}", None) for i in range(3)]

    def run(self, names, feed):
        x = feed["serving_default_input_2:0"]
        assert x.shape == (1, transcribe.BP_WINDOW, 1) and x.dtype == np.float32
        start = (self.calls * transcribe.BP_STRIDE - transcribe.BP_OVERLAP // 2) / transcribe.BP_SR
        self.calls += 1
        t = start + np.arange(172) * transcribe.BP_HOP / transcribe.BP_SR
        note, onset = np.zeros((1, 172, 88), np.float32), np.zeros((1, 172, 88), np.float32)
        contour = np.zeros((1, 172, 264), np.float32)
        for s, e, p, bend in self.truth:
            on = (t >= s) & (t < e)
            note[0, on, p - 21] = 0.8
            first = np.flatnonzero(on)
            if len(first) and first[0] > 0:
                onset[0, first[0], p - 21] = 0.9
            contour[0, on, 3 * (p - 21) + bend] = 0.7
        return [contour, note, onset]


TRUTH = [(0.5, 1.2, 60, 0), (0.5, 1.2, 64, 0), (1.5, 2.0, 67, 1), (3.0, 4.5, 72, 0), (5.0, 5.6, 48, 0)]


def test_transcribe_audio_windows_and_decodes_notes():
    sess = _BasicPitch(TRUTH)
    x = np.zeros(6 * SR)
    got = transcribe.transcribe_audio(np.stack([x, x], axis=1), SR, _session=sess)
    padded = 6 * transcribe.BP_SR + transcribe.BP_OVERLAP // 2
    assert sess.calls == int(np.ceil(padded / transcribe.BP_STRIDE)) == 4
    assert [n["pitch"] for n in got] == [60, 64, 67, 72, 48]            # in time order, the chord low to high
    for n, (s, e, p, bend) in zip(got, TRUTH):
        assert abs(n["s"] - s) < 0.03 and abs(n["e"] - e) < 0.03, (n, s, e)
        assert n["vel"] == round(127 * 0.8) and n["cents"] == round(bend * 100 / 3)
    # a note held across two windows is still one note (3.0-4.5 s spans the second window's end)
    assert sum(1 for n in got if n["pitch"] == 72) == 1


def test_note_events_merge_the_same_note_and_respect_min_length():
    frames = np.zeros((60, 88))
    onsets = np.zeros((60, 88))
    frames[10:40, 39] = 0.8                       # MIDI 60
    onsets[10, 39] = onsets[25, 39] = 0.9         # a second onset inside the held note
    frames[45:48, 50] = 0.8                       # 3 frames: too short
    onsets[45, 50] = 0.9
    ev = transcribe.note_events(frames, onsets, 0.5, 0.3, min_frames=5)
    notes = [{"s": s / 86, "e": e / 86, "pitch": p, "vel": 100, "cents": 0} for s, e, p, _ in ev]
    # Abutting re-articulated notes stay separate so re-strikes and tempo detection keep every onset
    merged = transcribe._merge(notes)
    assert [(n["pitch"], round(n["s"] * 86), round(n["e"] * 86)) for n in merged] == [(60, 10, 25), (60, 25, 40)]
    # Truly overlapping duplicate detections (e.g., across inference windows) still merge into one note
    overlapped = transcribe._merge([
        {"s": 0.5, "e": 1.0, "pitch": 60, "vel": 80, "cents": -5},
        {"s": 0.75, "e": 1.3, "pitch": 60, "vel": 100, "cents": 0},
    ])
    assert overlapped == [{"s": 0.5, "e": 1.3, "pitch": 60, "vel": 100, "cents": 0}]


def _stem_project(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    seq = [(0.5 + 0.6 * k, 0.5 + 0.6 * k + 0.5, 57 + (k * 5) % 12) for k in range(8)]
    voc = _tones(seq, 6.0, vibrato=0.3)
    keys = _tones([(0.5, 1.2, 60), (0.5, 1.2, 64)], 6.0)
    p = _song(tmp_path, voc + keys, "stems")
    (p.root / "stems").mkdir()
    for part, a in (("vocals", voc), ("keyboard", keys), ("drums", np.zeros_like(voc))):
        encode(np.stack([a, a], axis=1).astype(np.float32), p.root / "stems" / f"{part}.wav", SR)
    write_json(p.root / "stems.json", {"schema_version": 1, "at": "2026-12-06T00:00:00Z", "source": {}, "parts": [
        {"part": "vocals", "name": "보컬", "file": "stems/vocals.wav"},
        {"part": "keyboard", "name": "건반", "file": "stems/keyboard.wav"},
        {"part": "drums", "name": "드럼", "file": "stems/drums.wav"}]})
    return p, [q for *_, q in seq]


def test_transcribe_stems_merges_into_melody_json_and_keeps_the_vocal(tmp_path, monkeypatch):
    p, sung = _stem_project(tmp_path, monkeypatch)
    quiet = lambda *_: None  # noqa: E731
    first = melody.build(p, log=quiet)
    assert [t["part"] for t in first["tracks"]] == ["vocals"]
    vocal = first["tracks"][0]
    assert vocal["source"] == "pitch" and vocal["algorithm"] == "yin" and [n["pitch"] for n in vocal["notes"]] == sung

    sess = _BasicPitch(TRUTH[:2])
    mel = transcribe.transcribe_stems(p, _session=sess, log=quiet)
    assert [t["part"] for t in mel["tracks"]] == ["vocals", "keyboard"]
    assert mel["tracks"][0] == vocal                                    # the vocal track untouched
    keys = mel["tracks"][1]
    assert keys["source"] == "basic-pitch" and keys["name"] == "건반"
    assert [(n["pitch"], round(n["s"], 1), round(n["e"], 1)) for n in keys["notes"]] == [(60, 0.5, 1.2), (64, 0.5, 1.2)]
    assert read_json(p.root / "melody.json")["tracks"] == mel["tracks"]
    entry = read_json(p.root / "midi" / "manifest.json")["files"]["keyboard.mid"]
    assert entry["clock"] == "song" and entry["source"] == "basic-pitch" and entry["stem_at"] == "2026-12-06T00:00:00Z"
    assert not (p.root / "midi" / "vocals.mid").exists()

    calls = sess.calls
    assert transcribe.transcribe_stems(p, _session=sess, log=quiet)["tracks"] == mel["tracks"]
    assert sess.calls == calls                                          # already transcribed: not again
    transcribe.transcribe_stems(p, ["vocals"], _session=sess, log=quiet, overwrite_midi=True)
    assert sess.calls == calls and not (p.root / "midi" / "vocals.mid").exists()   # never the vocal

    again = melody.build(p, log=quiet)                                  # a plain rebuild keeps the transcription
    assert [t["part"] for t in again["tracks"]] == ["vocals", "keyboard"]
    assert again["tracks"][1]["source"] == "basic-pitch" and again["tracks"][1]["notes"] == keys["notes"]
    assert [n["pitch"] for n in again["tracks"][0]["notes"]] == sung


def test_build_with_basic_pitch_opens_the_cached_model(tmp_path, monkeypatch):
    from aftertake_engine import models

    p, sung = _stem_project(tmp_path, monkeypatch)
    monkeypatch.setenv("AFTERTAKE_MODEL_CACHE", str(tmp_path / "models"))
    fake_bp = b"fake-onnx"
    monkeypatch.setitem(models.MODELS["basic-pitch-onnx"], "sha256", hashlib.sha256(fake_bp).hexdigest())
    monkeypatch.setitem(sys.modules, "swift_f0", None)
    made = []
    ort = types.ModuleType("onnxruntime")
    ort.get_available_providers = lambda: ["CPUExecutionProvider"]

    def session(path, providers=None):
        made.append((Path(path).name, providers))
        return _BasicPitch(TRUTH[:2])

    ort.InferenceSession = session
    monkeypatch.setitem(sys.modules, "onnxruntime", ort)
    with pytest.raises(ProjectError, match="내려받아져 있지 않습니다"):
        melody.build(p, log=lambda *_: None, use_basic_pitch=True)
    target = models.cache_root() / "basic-pitch-onnx" / "nmp.onnx"
    target.parent.mkdir(parents=True)
    target.write_bytes(fake_bp)
    mel = melody.build(p, log=lambda *_: None, backend="auto", use_basic_pitch=True)
    assert made == [("nmp.onnx", ["CPUExecutionProvider"])]
    by = {t["part"]: t for t in mel["tracks"]}
    assert set(by) == {"vocals", "keyboard"} and by["keyboard"]["source"] == "basic-pitch"
    assert by["vocals"]["algorithm"] == "yin" and [n["pitch"] for n in by["vocals"]["notes"]] == sung
    assert "contour" in by["vocals"] and "contour" not in by["keyboard"]


# --- hum -> beat ------------------------------------------------------------------------------------------------

HUM = [60, 64, 67, 65, 64, 62, 60, 62, 64, 67, 72, 71, 69, 65, 62, 60]   # 도미솔파 미레도레 미솔도시 라파레도


def _hum_file(tmp_path, bpm=100.0, sr=44100):
    q = 60.0 / bpm
    seq = [(0.5 + k * q, 0.5 + (k + 1) * q - 0.08, p) for k, p in enumerate(HUM)]
    x = _tones(seq, 0.5 + len(HUM) * q + 0.5, sr=sr, vibrato=0.1, partials=4)
    path = tmp_path / "hum.wav"
    encode(np.stack([x, x], axis=1).astype(np.float32), path, sr)
    return path, seq


def test_hum_to_beat_makes_a_beat_in_c_major(no_ml):
    path, seq = _hum_file(no_ml)
    r = transcribe.hum_to_beat(path)
    assert r["algorithm"] == "yin"                                      # no SwiftF0, no Basic Pitch here
    assert [n["pitch"] for n in r["notes"]] == HUM
    assert abs(r["tempo"] - 100) <= 2
    assert r["key"] == {"root": 0, "mode": "major"}
    assert r["bars"] == 4 and len(r["chords"]) == 4 and abs(r["start"] - 0.5) < 0.05
    scale = {0, 2, 4, 5, 7, 9, 11}
    for c in r["chords"]:
        root, quality = B._parse_chord(c)
        assert root in scale and quality in B.CHORD_QUALITIES
    assert r["chords"][0].startswith("C")                               # 도-미-솔: the tonic
    assert r["sections"] == [{"name": "허밍", "bars": 4, "chords": r["chords"], "energy": "normal"}]
    assert r["title"] == "hum 허밍"

    made = B.create_beat(**r["beat_args"])
    doc = read_json(Path(made["folder"]) / "beat.json")
    assert made["created"] and doc["tempo"] == r["tempo"] and doc["key"] == r["key"]
    assert [s["chords"] for s in doc["sections"]] == [r["chords"]] and doc["sections"][0]["bars"] == 4


def test_hum_to_beat_takes_a_given_tempo_and_basic_pitch(no_ml):
    path, seq = _hum_file(no_ml)
    r = transcribe.hum_to_beat(path, "내 허밍", tempo=120)
    assert r["tempo"] == 120 and r["title"] == "내 허밍" and r["bars"] == 5
    with pytest.raises(ProjectError, match="tempo"):
        transcribe.hum_to_beat(path, tempo=500)
    with pytest.raises(ProjectError, match="찾지 못했어요"):
        transcribe.hum_to_beat(no_ml / "missing.wav")

    sess = _BasicPitch([(s, e, p, 0) for s, e, p in seq])
    bp = transcribe.hum_to_beat(path, _session=sess)
    assert bp["algorithm"] == "basic-pitch" and sess.calls > 0
    assert [n["pitch"] for n in bp["notes"]] == HUM
    assert abs(bp["tempo"] - 100) <= 2 and bp["key"] == {"root": 0, "mode": "major"} and bp["bars"] == 4
    assert B.create_beat(**bp["beat_args"])["created"]


def test_key_and_tempo_estimates():
    def notes(pitches, step=0.5):
        return [{"s": k * step, "e": k * step + step * 0.9, "pitch": p} for k, p in enumerate(pitches)]

    assert transcribe.estimate_key(notes([57, 60, 64, 62, 60, 59, 57, 64, 57, 60, 57])) == {"root": 9, "mode": "minor"}
    assert transcribe.estimate_key(notes([67, 71, 74, 72, 71, 69, 67, 66, 67])) == {"root": 7, "mode": "major"}
    assert transcribe.estimate_tempo(notes([60] * 16, step=0.5)) == 120
    assert transcribe.estimate_tempo(notes([60] * 16, step=0.25)) == 120     # eighths: still 120, not 240
    assert transcribe.estimate_tempo(notes([60] * 2)) == transcribe.DEFAULT_TEMPO
