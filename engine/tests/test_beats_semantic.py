from concurrent.futures import ThreadPoolExecutor

import numpy as np
import pytest

from aftertake_engine import beats_map, models, semantic, similar
from aftertake_engine.project import Project, ProjectError, encode, read_json, write_json

SR = 24000


@pytest.fixture(autouse=True)
def isolated_model_cache(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_MODEL_CACHE", str(tmp_path / "models"))


def _song(tmp_path, audio):
    root = tmp_path / "song"
    encode(audio.reshape(-1, 1), root / "audio.wav", SR, float32=True)
    write_json(root / "project.json", {"schema_version": 1, "title": "Synthetic song", "audio": "audio.wav",
                                       "sample_rate": SR, "channels": 1, "duration": len(audio) / SR})
    return Project(root)


def _click_track(seconds=16, spacing=0.5):
    track = np.zeros(round(seconds * SR), dtype=np.float32)
    n = round(0.02 * SR)
    t = np.arange(n) / SR
    for i, start in enumerate(np.arange(0, seconds - 0.02, spacing)):
        a = round(start * SR)
        f = 140 if i % 4 == 0 else 700
        track[a:a + n] = 0.6 * np.sin(2 * np.pi * f * t) * np.exp(-180 * t)
    return track


def test_tempo_click_track_and_same_path_invalidation(tmp_path):
    project = _song(tmp_path, _click_track())
    tempo = beats_map.analyze_beats(project)
    assert tempo == read_json(project.root / "tempo.json")
    assert tempo == beats_map.analyze_beats(project)
    assert tempo["algorithm"] == "numpy-onset-v1"
    assert tempo["bpm"] == pytest.approx(120.0, abs=1.0)
    assert tempo["time_signature"] == "4/4"
    assert len(tempo["beats"]) == 32 and len(tempo["bars"]) == 8
    assert tempo["downbeats"] == pytest.approx(np.arange(0, 16, 2), abs=0.03)

    encode(np.zeros((16 * SR, 1), dtype=np.float32), project.audio_path, SR, float32=True)
    silence = beats_map.analyze_beats(project)
    assert silence["audio_sha256"] == models.sha256_file(project.audio_path) != tempo["audio_sha256"]
    assert silence["bpm"] is silence["key"] is None
    assert silence["beats"] == silence["downbeats"] == silence["bars"] == []


def test_onnx_algorithm_cache_and_short_audio(tmp_path):
    project = _song(tmp_path, _click_track(4))
    baseline = beats_map.analyze_beats(project)
    calls = []

    def model(audio, sr):
        calls.append((len(audio), sr))
        return [0.02, 0.52, 1.02, 1.52, 2.02, 4.0], [0.02, 2.02]

    model.model_sha = "onnx-a"
    learned = beats_map.analyze_beats(project, _onnx_runner=model)
    assert learned["algorithm"] == "beat-this-onnx" and learned["model_sha"] == "onnx-a"
    assert learned["audio_sha256"] == baseline["audio_sha256"]
    assert learned["beats"][-1] == 2.02 and learned["bpm"] == 120
    assert learned == beats_map.analyze_beats(project, _onnx_runner=model)
    assert calls == [(4 * SR, SR)]
    model.model_sha = "onnx-b"
    assert beats_map.analyze_beats(project, _onnx_runner=model)["model_sha"] == "onnx-b"
    assert len(calls) == 2
    beats_map.analyze_beats(project, force=True, _onnx_runner=model)
    assert len(calls) == 3

    encode(_click_track(1).reshape(-1, 1), project.audio_path, SR, float32=True)
    short = beats_map.analyze_beats(project, _onnx_runner=model)
    assert short["bpm"] is short["key"] is None and short["beats"] == []
    assert len(calls) == 3


@pytest.mark.parametrize("pitches,root,mode", [((60, 64, 67), 0, "major"), ((57, 60, 64), 9, "minor")])
def test_krumhansl_resolves_major_and_minor_triads(pitches, root, mode):
    t = np.arange(2 * SR) / SR
    audio = sum(0.2 * np.sin(2 * np.pi * 440 * 2 ** ((note - 69) / 12) * t) for note in pitches)
    result = beats_map.krumhansl_key(audio[:, None], SR)
    assert result["root"] == root and result["mode"] == mode
    assert result["confidence"] > 0.6
    assert beats_map.krumhansl_key(audio[:SR - 1], SR) is None
    assert beats_map.krumhansl_key(np.zeros(SR), SR) is None


def test_verify_beat_alignment_uses_beat_document_and_vocal_timing(tmp_path):
    song = _song(tmp_path, _click_track())
    beat_path = tmp_path / "beat"
    write_json(beat_path / "project.json", {"schema_version": 1, "kind": "beat"})
    write_json(beat_path / "beat.json", {"tempo": 120.0, "sections": [{"name": "Verse", "bars": 8}]})
    write_json(song.root / "lyrics.json", {"lines": [{"words": [{"w": "hello", "s": 0.3, "e": 0.6}]}]})
    write_json(song.root / "melody.json", {"tracks": [
        {"part": "bass", "notes": [{"s": 0.0}]}, {"part": "vocals", "notes": [{"s": 0.18}]},
    ]})
    result = beats_map.verify_beat_alignment(song, Project(beat_path))
    assert result["bpm_diff"] == pytest.approx(0, abs=1)
    assert result["bar_ratio"] == 1.0 and result["expected_bars"] == result["song_bars"] == 8
    assert result["eight_bar_aligned"]
    assert result["first_vocal_s"] == 0.18 and result["early_vocal"] and result["warnings"]
    write_json(beat_path / "beat.json", {"tempo": 90, "sections": [{"name": "Verse", "bars": 8}]})
    result = beats_map.verify_beat_alignment(song, Project(beat_path))
    assert result["bpm_diff"] == pytest.approx(30, abs=1)
    assert result["bar_ratio"] == 0.75 and not result["eight_bar_aligned"]


class _Embedder:
    model_sha = "clap-fixture"

    def __init__(self):
        self.texts = []
        self.audio_calls = 0

    def embed_audio(self, windows, sr):
        assert sr == SR and max(map(len, windows)) <= 3 * sr
        self.audio_calls += 1
        means = np.array([x.mean() for x in windows])
        return np.column_stack([means, 1 - means])

    def embed_text(self, text):
        self.texts.append(text)
        return np.array([1, 0] if "bright" in text else [0, 1])


def test_clap_cache_normalizes_query_and_rebuilds_on_corruption_or_audio_change(tmp_path):
    signal = np.linspace(0, 1, 9 * SR, dtype=np.float32)
    project = _song(tmp_path, signal)
    embedder = _Embedder()
    old = similar.save_search(project, {"mark_id": "m1", "algorithm": similar.ALGORITHM,
                                        "suggestions": [{"id": "m1@100", "start": 0.1, "end": 0.2, "score": 0.8}]})
    first = semantic.search_audio(project, "  bright\t clang  ", 2, _embedder=embedder)
    assert first["query"] == embedder.texts[0] == "bright clang"
    assert first["algorithm"] == "clap-v1"
    a, b = first["suggestions"]
    assert a["score"] > b["score"] and a["start"] == b["end"] == 6.0
    assert "~clap" in a["id"]
    cache = project.root / "work/clap-embeddings.npz"
    with np.load(cache, allow_pickle=False) as data:
        assert data["audio_sha256"].item() == models.sha256_file(project.audio_path)
        assert data["model_sha"].item() == embedder.model_sha
        assert data["win_s"].item() == 3 and data["hop_s"].item() == 1.5 and data["dim"].item() == 2
    calls = embedder.audio_calls
    again = semantic.search_audio(project, "bright clang", 2, _embedder=embedder)
    assert again["suggestions"] == first["suggestions"] and embedder.audio_calls == calls
    dark = semantic.search_audio(project, "dark rumble", 2, _embedder=embedder)
    assert dark["suggestions"][0]["start"] == 0 and embedder.audio_calls == calls
    searches = read_json(project.root / "suggestions.json")["searches"]
    assert old in searches and sorted(s.get("query", "") for s in searches) == ["", "bright clang", "dark rumble"]

    cache.write_bytes(b"invalid zip data")
    rebuilt = semantic.search_audio(project, "bright clang", 2, _embedder=embedder)
    assert rebuilt["suggestions"] == first["suggestions"] and embedder.audio_calls > calls
    calls = embedder.audio_calls
    encode((signal * 0.8).reshape(-1, 1), project.audio_path, SR, float32=True)
    semantic.search_audio(project, "bright clang", 2, _embedder=embedder)
    assert embedder.audio_calls > calls
    with np.load(cache, allow_pickle=False) as data:
        assert data["audio_sha256"].item() == models.sha256_file(project.audio_path)
    with pytest.raises(ProjectError, match="검색어"):
        semantic.search_audio(project, " \t ", _embedder=embedder)


def test_marker_search_keeps_each_algorithm_and_query(tmp_path, monkeypatch):
    project = _song(tmp_path, np.linspace(0, 1, 12 * SR, dtype=np.float32))
    entry = {"mark_id": "m1", "suggestions": [{"start": 6.0, "end": 9.0, "score": 0.8}]}
    paths = [dict(entry, algorithm=similar.ALGORITHM), dict(entry, algorithm=similar.TONE_ALGORITHM, tone_hz=425)]
    with ThreadPoolExecutor(max_workers=2) as pool:
        standout, tone = list(pool.map(lambda item: similar.save_search(project, item), paths))
    assert standout["suggestions"][0]["id"] == "m1@6000"
    assert tone["suggestions"][0]["id"] == "m1~425@6000"
    marks = [{"id": "m1", "start": 0.5, "end": 2.0, "kind": "noise", "note": "bright clang"}]
    write_json(project.root / "marks.json", {"marks": marks})
    with pytest.raises(ProjectError, match="1초보다 긴"):
        similar.find_similar(project, "m1")

    embedder = _Embedder()
    monkeypatch.setattr(semantic, "_load_embedder", lambda _: embedder)
    monkeypatch.setattr(semantic, "available", lambda: True)
    first = similar.find_similar(project, "m1", limit=2, mode="semantic")
    assert first["mark_id"] == "m1" and first["query"] == "bright clang"
    assert all(s["start"] >= marks[0]["end"] for s in first["suggestions"])
    marks[0]["note"] = "bright drum"
    write_json(project.root / "marks.json", {"marks": marks})
    second = similar.find_similar(project, "m1", limit=2)
    ids = lambda item: {s["id"] for s in item["suggestions"]}
    assert ids(first).isdisjoint(ids(second))
    searches = read_json(project.root / "suggestions.json")["searches"]
    assert searches[0] == second and first in searches and standout in searches and tone in searches
