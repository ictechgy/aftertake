"""All audio here is generated in the test's private directory."""
import json
import os
import wave

import numpy as np
import pytest

from aftertake_engine import cli, mcp_server
from aftertake_engine.project import ProjectError, write_json
from aftertake_engine.similarity import NOTE, compare_similarity
from oshelp import symlink

SR = 8000
NOTES = [60, 64, 67, 69, 62, 65, 70, 67, 72, 69, 65, 64, 62, 67, 64, 60]


def tune(notes=NOTES, shift=0, speed=1, step=.5):
    size = round(SR * step / speed)
    t = np.arange(size) / SR
    gate = np.clip(np.minimum(t, step * .95 / speed - t) * 100, 0, 1)
    return np.concatenate([gate * np.sin(2 * np.pi * 440 * 2 ** ((p + shift - 69) / 12) * t) for p in notes])


def audio(path, samples):
    with wave.open(str(path), "wb") as f:
        f.setparams((1, 2, SR, 0, "NONE", ""))
        f.writeframes((samples * 16000).astype("<i2").tobytes())
    return str(path)


def song(root, samples, notes=None, step=.5):
    root.mkdir()
    audio(root / "mix.wav", samples)
    write_json(root / "project.json", {"audio": "mix.wav", "title": root.name})
    if notes:
        events = [{"s": i * step, "e": (i + .95) * step, "pitch": p} for i, p in enumerate(notes)]
        write_json(root / "melody.json", {"tracks": [{"part": "vocals", "notes": events}]})
    return str(root)


@pytest.mark.parametrize("speed", [1., 1.12])
def test_embedded_motif(tmp_path, speed):
    project = song(tmp_path / "mine", tune(), NOTES)
    ref = audio(tmp_path / "other.wav", np.r_[np.zeros(3 * SR), tune(shift=3, speed=speed), np.zeros(5 * SR)])
    result = compare_similarity(project, ref_audio_paths=[ref])
    assert result["note"] == NOTE
    hit = result["candidates"][0]
    assert hit["target_kind"] == "file" and hit["target_path"] == ref
    assert hit["transpose_semitones"] == 3
    assert hit["self_start"] == 0 and hit["ref_start"] == pytest.approx(3, abs=.08)
    assert hit["tempo_ratio"] == pytest.approx(speed, abs=.025)
    assert hit["melody_score"] > .9 and hit["harmony_score"] > .85
    assert hit["rhythm_score"] > .75


def test_same_chords_different_vocal_and_bars(tmp_path):
    chords = np.array([[48, 52, 55], [45, 48, 52], [41, 45, 48], [43, 47, 50]])
    backing = sum(tune(row, step=1.6) for row in chords.T) / 3
    for name, notes in [("a", NOTES), ("b", [74, 64, 60, 68] * 4)]:
        song(tmp_path / name, backing + .12 * tune(notes, step=.4), notes, .4)
        write_json(tmp_path / name / "tempo.json", {
            "bars": [{"start": i * 1.6, "end": (i + 1) * 1.6} for i in range(4)],
            "beats": (np.arange(16) * .4).tolist()})
    hit = compare_similarity(tmp_path / "a", ["b"])["candidates"][0]
    assert hit["duration"] == 6.4
    assert hit["harmony_score"] > .9
    assert hit["melody_score"] < .35
    assert "멜로디 다름" in hit["reason"]


@pytest.mark.parametrize("pink", [False, True])
def test_noise(tmp_path, pink):
    rng = np.random.default_rng(93)
    src = song(tmp_path / "mine", tune())
    noise = rng.normal(0, .15, 12 * SR)
    if pink:
        noise = np.fft.irfft(np.fft.rfft(noise) / np.sqrt(1 + np.arange(len(noise) // 2 + 1)))
        noise /= np.max(abs(noise))
    ref = audio(tmp_path / "noise.wav", noise)
    hit = compare_similarity(src, ref_audio_paths=[ref])["candidates"][0]
    assert hit["melody_score"] == 0
    assert hit["harmony_score"] < .3 and hit["overall_score"] < .2


def test_scope_cli_and_mcp(tmp_path, monkeypatch, capsys):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    monkeypatch.setenv("AFTERTAKE_MCP_STATE", str(tmp_path / "mcp.json"))
    src = song(tmp_path / "mine", tune(), NOTES)
    ref = song(tmp_path / "other", tune(shift=3), [p + 3 for p in NOTES])
    assert cli.main(["compare-similar", "mine", "--target-project", "other", "--top", "1", "--json"]) == 0
    data = json.loads(capsys.readouterr().out)
    assert data == mcp_server.compare_similarity(src, [ref], top_k=1)
    assert data["candidates"][0]["target_kind"] == "project"
    assert data["candidates"][0]["transpose_semitones"] == 3
    symlink(tmp_path / "link.wav", tmp_path / "other/mix.wav")
    symlink(tmp_path / "alias", tmp_path / "other")
    names = ["link.wav", "missing.wav", "alias/mix.wav"]
    if hasattr(os, "mkfifo"):                    # Windows has no named pipes in the file system
        os.mkfifo(tmp_path / "fifo.wav")
        names.append("fifo.wav")
    for name in names:
        path = str(tmp_path / name)
        assert cli.main(["compare-similar", src, "--ref-audio", path, "--json"]) == 1
        assert json.loads(capsys.readouterr().out)["error"]
        with pytest.raises(mcp_server.ToolError, match="일반 파일"):
            mcp_server.compare_similarity(src, ref_audio_paths=[path])
    write_json(tmp_path / "beat" / "project.json", {"kind": "beat"})
    for targets in ([], ["mine"], ["oth"], ["alias"], ["beat"], ["../other"], [str(tmp_path / "other" / "sub")]):
        with pytest.raises(ProjectError):
            compare_similarity(src, targets)
    with pytest.raises(ProjectError):
        compare_similarity(src, ["other"], top_k=0)
    symlink(tmp_path / "other/tempo.json", tmp_path / "unreadable")
    with pytest.raises(ProjectError):
        compare_similarity(src, ["other"])


def test_both_clocks_padded_prefers_complete_phrase(tmp_path):
    project = song(tmp_path / "song", np.r_[np.zeros(3 * SR), tune(), np.zeros(6 * SR)])
    ref = audio(tmp_path / "reference.wav", np.r_[np.zeros(23105), tune(shift=3, speed=1.12), np.zeros(67000)])
    hit = compare_similarity(project, ref_audio_paths=[ref])["candidates"][0]
    assert hit["self_start"] == pytest.approx(3, abs=.05)
    assert hit["ref_start"] == pytest.approx(23105 / SR, abs=.05)
    assert hit["transpose_semitones"] == 3 and hit["tempo_ratio"] == pytest.approx(1.12, abs=.025)


def test_explicit_mixed_targets_and_harmony_shift(tmp_path):
    # Unrelated vocal annotations ensure that only chroma can recover the key change.
    chords = np.array([[48, 52, 55], [45, 48, 52], [41, 45, 48], [43, 47, 50]])
    for name, shift, notes in [("a", 0, NOTES), ("b", -4, [74, 64, 60, 68] * 4)]:
        backing = sum(tune(row, shift=shift, step=2) for row in chords.T) / 3
        song(tmp_path / name, backing, notes)
    ref = audio(tmp_path / "quiet.wav", np.zeros(SR * 8))
    result = compare_similarity(tmp_path / "a", ["b"], [ref], top_k=2)
    one, two = result["candidates"]
    assert one["target_kind"] == "project" and two["target_kind"] == "file"
    assert one["harmony_score"] > .9 and one["transpose_semitones"] == -4
    assert one["overall_score"] > two["overall_score"] == 0.
    assert not two["melody_available"]
