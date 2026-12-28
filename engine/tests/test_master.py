"""완성본: the chosen fixes together, song pass, loudness, export."""
import hashlib
import json
import wave
from pathlib import Path

import numpy as np
import pytest

from aftertake_engine import candidates as C
from aftertake_engine import master as M
from aftertake_engine.project import Project, ProjectError, decode, encode, read_json, write_json
from oshelp import symlink

SR = 48000


def _noise(sec, seed=0, amp=0.1):
    rng = np.random.default_rng(seed)
    return (rng.standard_normal((int(sec * SR), 2)) * amp).astype(np.float32)


@pytest.fixture
def song(tmp_path, monkeypatch):
    """6 s of noise, marks 1 (1.0-1.2 s), 2 (3.0-3.2 s), 3 (5.0-5.2 s)."""
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    root = tmp_path / "p"
    encode(_noise(6.0), root / "audio.wav", SR)
    write_json(root / "project.json", {"schema_version": 1, "title": "달 / 밤", "slug": "p", "audio": "audio.wav",
                                       "sample_rate": SR, "channels": 2, "duration": 6.0,
                                       "source": {"song_dir": "/x", "audio": "audio.wav", "imported_at": ""}})
    marks = [{"id": f"m{i}", "start": t, "end": t + 0.2, "kind": "noise", "note": ""}
             for i, t in ((1, 1.0), (2, 3.0), (3, 5.0))]
    write_json(root / "marks.json", {"schema_version": 1, "marks": marks})
    write_json(root / "lyrics.json", {"lines": []})
    return Project(root)


def _choose(p: Project, **picks):
    data = read_json(p.root / "marks.json")
    for m in data["marks"]:
        if m["id"] in picks:
            m["chosen_candidate_id"] = picks[m["id"]]
    write_json(p.root / "marks.json", data)


def _region(p, mark, t0, t1, gain, label, base=None):
    """A region fix: [t0, t1] of the base turned by `gain`, laid in as add_candidate does."""
    src = decode(p.root / next(c for c in p.candidates if c["id"] == base)["file"], SR, 2) if base \
        else decode(p.audio_path, SR, 2)
    f = p.root / f"{label}.wav"
    encode(src[int(t0 * SR):int(t1 * SR)] * gain, f, SR)
    return C.add_candidate(p, f, label, mark, offset=t0, align=False, base_candidate_id=base)


def _at(a, t0, t1):
    return a[int(t0 * SR):int(t1 * SR)]


def test_missing_choices_stop_master_and_export_even_with_stale_consent(song, tmp_path):
    _choose(song, m1="gone", m2="original", m3="also-gone")
    with pytest.raises(ProjectError, match="1, 3"):
        M.build(song, allow_stale=True)
    with pytest.raises(ProjectError, match="1, 3"):
        M.export(song, tmp_path, allow_stale=True)
    assert not (song.root / "master.json").exists()


def test_a_fix_stacked_on_a_chosen_fix_counts_once(song):
    b = _region(song, "m1", 0.9, 1.3, 0.5, "chik")
    c = _region(song, "m2", 2.9, 3.3, 0.25, "deess", base=b["id"])
    _choose(song, m1=b["id"], m2=c["id"])
    y, members = M.composite(song)
    want = decode(song.root / c["file"], SR, 2)
    assert np.allclose(y, want, atol=1e-4)
    assert {m["id"] for m in members} == {b["id"], c["id"]}
    assert M.check(song) == []


def test_a_fix_built_on_a_try_the_other_mark_did_not_choose_brings_only_its_own_change(song):
    x = decode(song.audio_path, SR, 2)
    b = _region(song, "m1", 0.9, 1.3, 0.5, "chik-hard")
    b2 = _region(song, "m1", 0.9, 1.3, 0.8, "chik-soft")
    c = _region(song, "m2", 2.9, 3.3, 0.25, "deess", base=b["id"])
    _choose(song, m1=b2["id"], m2=c["id"])
    y, _ = M.composite(song)
    assert np.allclose(_at(y, 1.0, 1.2), _at(x, 1.0, 1.2) * 0.8, atol=1e-4)   # mark 1 as chosen, not twice
    assert np.allclose(_at(y, 3.0, 3.2), _at(x, 3.0, 3.2) * 0.25, atol=1e-4)  # mark 2's own change
    assert {"key": "base", "marks": [2, 1]} in M.check(song)
    _choose(song, m1=None)
    y, _ = M.composite(song)
    assert np.allclose(_at(y, 1.0, 1.2), _at(x, 1.0, 1.2), atol=1e-4)         # mark 1 left as it was


def test_earlier_tries_of_the_same_mark_come_with_the_chosen_one(song):
    a = _region(song, "m1", 0.9, 1.3, 0.5, "first")
    a2 = _region(song, "m1", 0.95, 1.25, 0.5, "again", base=a["id"])
    _choose(song, m1=a2["id"])
    y, _ = M.composite(song)
    assert np.allclose(y, decode(song.root / a2["file"], SR, 2), atol=1e-4)


def test_overlapping_fixes_that_do_not_stack_are_reported(song):
    x = decode(song.audio_path, SR, 2)
    a = _region(song, "m1", 0.9, 1.5, 0.5, "wide")
    b = _region(song, "m2", 1.3, 3.3, 0.5, "wider")
    _choose(song, m1=a["id"], m2=b["id"])
    warns = M.check(song)
    hit = next(w for w in warns if w["key"] == "overlap")
    assert hit["marks"] == [1, 2] and hit["at"][0] == pytest.approx(1.3, abs=0.06)
    y, _ = M.composite(song)
    assert np.allclose(_at(y, 1.35, 1.45), _at(x, 1.35, 1.45) * 0.0, atol=1e-3)   # both went in (0.5 + 0.5 - 1)


def test_a_shorter_ending_owns_the_tail(song):
    x = decode(song.audio_path, SR, 2)
    end = x.copy()
    end[int(4.0 * SR):] = 0                             # the ending fix stops the song at 4 s
    f = song.root / "end.wav"
    encode(end, f, SR)
    e = C.add_candidate(song, f, "ending", "m3", align=False)
    a = _region(song, "m1", 0.9, 1.3, 0.5, "chik")
    _choose(song, m1=a["id"], m3=e["id"])
    y, _ = M.composite(song)
    assert len(y) == pytest.approx(4.5 * SR, abs=10)     # silence after the end trimmed to a short tail
    assert np.abs(y[int(4.0 * SR) + 10:]).max() < 1e-4


def test_a_full_length_fix_on_a_base_that_is_gone_is_refused(song):
    b = _region(song, "m1", 0.9, 1.3, 0.5, "chik")
    full = decode(song.root / b["file"], SR, 2)
    full[int(3.0 * SR):int(3.2 * SR)] *= 0.5
    f = song.root / "full.wav"
    encode(full, f, SR)
    c = C.add_candidate(song, f, "full", "m2", align=False, base_candidate_id=b["id"])
    assert c["base_file"] == b["file"]
    _choose(song, m2=c["id"])
    M.composite(song)                                    # fine while the base is there
    C.remove_candidate(song, b["id"])
    assert any(w["key"] == "remade" for w in M.check(song))
    with pytest.raises(ProjectError):
        M.composite(song)


def test_loudness_is_plain_gain_stopped_by_the_peak_ceiling():
    s = dict(M.DEFAULTS)
    assert M.loudness_gain({"i": -16.2, "tp": -4.2}, s, 0.5) == (2.2, False)
    g, stopped = M.loudness_gain({"i": -18.0, "tp": -2.0}, s, 0.7)
    assert g == pytest.approx(0.95) and stopped        # 0.05 dB kept for the meter's 0.1 dB rounding
    assert M.loudness_gain({"i": -10.0, "tp": 0.5}, s, 1.1) == (-4.0, False)
    off = {**s, "loudness": False}
    assert M.loudness_gain({"i": -10.0, "tp": 0.5}, off, 0.9) == (0.0, False)
    assert M.loudness_gain({"i": -10.0, "tp": 0.5}, off, 1.2)[0] < 0      # only so nothing clips


def test_build_measures_and_records_what_went_in(song):
    a = _region(song, "m1", 0.9, 1.3, 0.5, "chik")
    _choose(song, m1=a["id"], m2="original")
    write_json(song.root / "app.json", {"master": {"soften": True, "target": -20}})
    out = M.build(song)
    assert (song.root / out["file"]).exists()
    L = out["loudness"]
    assert L["target"] == -20 and abs(L["after"]["i"] - L["before"]["i"] - L["gain_db"]) < 0.2
    assert L["after"]["tp"] <= -1.0 + 0.05
    assert out["song_pass"]["filters"] == [M.SOFTEN]
    assert out["inputs"]["fixes"] == [{"mark_id": "m1", "candidate_id": a["id"], "file": a["file"]}]
    assert out["changed"] and out["changed"][0][0] >= 0.9
    assert M.status(song)["out_of_date"] is False
    first = out["file"]
    write_json(song.root / "app.json", {"master": {"soften": False}})
    assert M.status(song)["out_of_date"] is True
    again = M.build(song)
    assert not (song.root / first).exists() and (song.root / again["file"]).exists()


@pytest.mark.parametrize(("seconds", "expected_mode"), [(2, "linear"), (4, "dynamic")])
def test_two_pass_loudness_remeasures_the_written_wav_and_preserves_its_clock(song, seconds, expected_mode):
    sr = 44100
    frames = seconds * sr + 31
    amplitude = 0.1 if seconds == 2 else 0.04
    tone = amplitude * np.sin(2 * np.pi * 413 * np.arange(frames) / sr)
    x = np.column_stack((tone, tone)).astype(np.float32)
    if seconds == 4:
        # These peaks force dynamic processing and make a shifted or dropped edge easy to see.
        x[0, 0], x[-1, 1] = 0.45, -0.49
    encode(x, song.audio_path, sr)
    write_json(song.root / "project.json", {**song.meta, "sample_rate": sr, "duration": frames / sr})
    write_json(song.root / "app.json", {"master": {"loudness_mode": "loudnorm_dynamic", "lra": 7.0}})

    out = M.build(song)

    wav = song.root / out["file"]
    with wave.open(str(wav), "rb") as f:
        assert (f.getnframes(), f.getframerate(), f.getnchannels(), f.getsampwidth()) == (frames, sr, 2, 3)
    assert out["song_pass"]["delay_samples"] == 0
    level = out["loudness"]
    assert level["mode"] == "loudnorm_dynamic" and level["effective_mode"] == expected_mode
    assert level["after"] == M.measure(wav, sr)
    assert level["target_met"] is True and level["stopped_by_peak"] is False
    assert level["gain_db"] == round(level["after"]["i"] - level["before"]["i"], 2)
    assert level["lra_before"] is not None and level["lra_after"] is not None
    if expected_mode == "dynamic":
        y = decode(wav, sr, 2)
        assert np.argmax(np.abs(y[:64, 0])) == 0
        assert np.argmax(np.abs(y[-64:, 1])) == 63


@pytest.mark.parametrize(("seconds", "amplitude"), [(2, 0.0), (2, 0.00001), (0.49, 0.1)])
def test_two_pass_loudness_uses_gain_for_silence_and_very_short_clips(song, seconds, amplitude):
    x = (amplitude * np.sin(2 * np.pi * 440 * np.arange(round(seconds * SR)) / SR)).astype(np.float32)
    encode(np.column_stack((x, x)), song.audio_path, SR)
    write_json(song.root / "app.json", {"master": {"loudness_mode": "loudnorm_dynamic"}})

    out = M.build(song)

    level = out["loudness"]
    assert level["mode"] == "loudnorm_dynamic" and level["effective_mode"] == "gain"
    assert len(decode(song.root / out["file"], SR, 2)) == len(x)
    assert level["stopped_by_peak"] is (not level["target_met"])
    if amplitude == 0.0:
        assert level["after"]["i"] is None and level["gain_db"] == 0.0 and level["target_met"] is False


def test_loudness_disabled_with_dynamic_mode_still_meets_the_target(song):
    write_json(song.root / "app.json", {"master": {"loudness_mode": "loudnorm_dynamic", "loudness": False}})
    level = M.build(song)["loudness"]
    assert level["effective_mode"] == "gain" and level["target_met"] is True
    assert level["stopped_by_peak"] is False and level["gain_db"] == 0.0


@pytest.mark.parametrize(("raw", "expected"), [("3.48", 3.5), (7.25, 7.3), (7.35, 7.4), (True, 11.0), (-8, 1.0), (50, 20.0), ("invalid", 11.0)])
def test_master_settings_normalize_lra_and_mode(song, raw, expected):
    write_json(song.root / "app.json", {"master": {"loudness_mode": "unknown", "lra": raw}})
    settings = M.settings(song)
    assert settings["loudness_mode"] == "gain" and settings["lra"] == expected


def test_an_older_master_with_missing_settings_and_bases_stays_current(song):
    old = M.build(song)
    del old["inputs"]["settings"]["loudness_mode"], old["inputs"]["settings"]["lra"], old["inputs"]["bases"]
    write_json(song.root / "master.json", old)
    assert M.status(song)["out_of_date"] is False
    write_json(song.root / "app.json", {"master": {"loudness_mode": "gain", "lra": 11}})
    assert M.status(song)["out_of_date"] is False
    write_json(song.root / "app.json", {"master": {"loudness_mode": "loudnorm_dynamic"}})
    assert M.status(song)["out_of_date"] is True


def test_a_card_fix_made_again_makes_the_master_out_of_date(song):
    from aftertake_engine.chain import render
    data = read_json(song.root / "marks.json")
    data["marks"][0]["chain"] = [{"kind": "eq", "on": True, "amount": 0.5}]
    write_json(song.root / "marks.json", data)
    c = render(song, "m1")
    _choose(song, m1=c["id"])
    M.build(song)
    assert M.status(song)["out_of_date"] is False
    render(song, "m1")                                   # same id, new file
    assert M.status(song)["out_of_date"] is True


def test_denoise_pass_is_lined_up_with_the_song(song):
    x = decode(song.audio_path, SR, 2)
    y, lag = M.song_pass(x, SR, {**M.DEFAULTS, "denoise": True})
    assert lag > 0 and len(y) == len(x)
    # the song pass only takes a little noise down: lined up, it still matches the input closely
    mid = slice(int(1 * SR), int(5 * SR))
    corr = float(np.sum(x[mid] * y[mid]) / np.sqrt(np.sum(x[mid] ** 2) * np.sum(y[mid] ** 2)))
    assert corr > 0.9


def _lyrics(p):
    lines = [("하나 둘", 1.0, 1.8, "1절"), ("셋 넷", 2.0, 2.6, "1절"), ("다섯 & <여섯>", 5.5, 5.9, "후렴")]
    write_json(p.root / "lyrics.json", {"lines": [
        {"text": t, "start": s, "end": e, "section": sec,
         "words": [{"w": w, "s": s + i * 0.2, "e": s + i * 0.2 + 0.2, "est": False} for i, w in enumerate(t.split())]}
        for t, s, e, sec in lines]})
    write_json(p.root / "app.json", {"lyrics_offset": 0.1})


def test_export_writes_audio_lyrics_and_how_it_was_made(song, tmp_path):
    _lyrics(song)
    a = _region(song, "m1", 0.9, 1.3, 0.5, "chik")
    _choose(song, m1=a["id"])
    dest = tmp_path / "out"
    dest.mkdir()
    r = M.export(song, dest)
    folder = dest / Path(r["folder"]).name
    assert folder.name.startswith("달-밤-") and not any(p.name.startswith(".") for p in dest.iterdir())
    names = sorted(p.name for p in folder.iterdir())
    assert names == sorted(["달-밤.wav", "lyrics.txt", "lyrics.lrc", "lyrics.ttml", "aftertake.json", "README.md"])
    assert (folder / "lyrics.txt").read_text(encoding="utf-8") == "하나 둘\n셋 넷\n\n다섯 & <여섯>\n"
    lrc = (folder / "lyrics.lrc").read_text(encoding="utf-8").splitlines()
    assert lrc[1] == "[00:01.10]하나 둘" and "[00:02.50]" in lrc       # offset applied; an empty line in the gap
    ttml = (folder / "lyrics.ttml").read_text(encoding="utf-8")
    assert ttml.count("<div") == 2 and "&amp; &lt;여섯&gt;" in ttml and 'xml:lang="ko"' in ttml
    rec = json.loads((folder / "aftertake.json").read_text(encoding="utf-8"))
    assert rec["fixes"][0]["candidate_id"] == a["id"] and rec["lyrics_offset"] == 0.1
    assert "Marker 1" in (folder / "README.md").read_text(encoding="utf-8")
    assert len(decode(folder / "달-밤.wav", SR, 2)) == len(decode(song.root / r["master"]["file"], SR, 2))
    r2 = M.export(song, dest)                            # same day again: a new folder
    assert r2["folder"] != r["folder"]


def test_export_without_lyrics_writes_no_lyric_files(song, tmp_path):
    r = M.export(song, tmp_path)
    assert r["files"] == ["달-밤.wav", "aftertake.json", "README.md"]
    with pytest.raises(ProjectError):
        M.export(song, tmp_path / "nope")


def test_export_reaper_uses_the_wav_clock_and_copies_only_manifest_stems(song, tmp_path):
    x = _noise(6.0)[:-5]
    encode(x, song.audio_path, SR)
    duration = len(x) / SR
    write_json(song.root / "app.json", {"lyrics_offset": 0.25})
    write_json(song.root / "lyrics.json", {"lines": [
        {"text": "one", "start": -0.5, "end": 0.5, "section": 'First "verse"', "stanza": 0},
        {"text": "two", "start": 1.0, "end": 2.0, "section": 'First "verse"', "stanza": 1},
        {"text": "three", "start": 5.0, "end": 7.0, "section": "Chorus", "stanza": 2},
    ]})
    marks = song.marks
    marks[0].update(start=-1.0, note='Click "here"\nplease')
    marks[-1].update(start=9.0, end=9.1)
    write_json(song.root / "marks.json", {"marks": marks})
    tempo = song.root / "tempo.json"
    write_json(tempo, {"bpm": 104.5, "audio_sha256": hashlib.sha256(song.audio_path.read_bytes()).hexdigest()})
    stem = song.root / "stems" / "vocals-generation.wav"
    encode(x * 0.5, stem, SR, float32=True)
    symlink(song.root / "stems" / "drums.wav", song.audio_path)
    (song.root / "stems" / "bass.wav").write_bytes(b"unlisted")
    write_json(song.root / "stems.json", {"parts": [
        {"part": "vocals", "file": "stems/vocals-generation.wav"},
        {"part": "drums", "file": "stems/drums.wav"},
        {"part": "instrumental", "file": "audio.wav"},
    ]})

    result = M.export(song, tmp_path, export_daw="reaper")

    folder = Path(result["folder"])
    rpp = (folder / "달-밤.rpp").read_text(encoding="utf-8")
    assert rpp.startswith("<REAPER_PROJECT 0.1\n  TIMELOCKMODE 0\n") and "  TEMPO 104.5 4 4\n" in rpp
    assert "MARKER 1 0.000000000000 'Click \"here\" please' 0\n" in rpp
    assert f'MARKER 3 {duration:.12f} "noise" 0\n' in rpp
    assert "MARKER 4 0.000000000000 'First \"verse\"' 1 " in rpp
    assert 'MARKER 4 2.250000000000 "" 1\n' in rpp
    assert 'MARKER 5 5.250000000000 "Chorus" 1 ' in rpp and f'MARKER 5 {duration:.12f} "" 1\n' in rpp
    master_track, stem_track = rpp.split("  <TRACK ")[1:]
    assert 'MUTE 0 0\n' in master_track and 'FILE "달-밤.wav"\n' in master_track
    assert 'MUTE 1 0\n' in stem_track and 'FILE "stems/vocals.wav"\n' in stem_track
    assert sorted(p.name for p in (folder / "stems").iterdir()) == ["vocals.wav"]
    assert (folder / "stems" / "vocals.wav").read_bytes() == stem.read_bytes()
    for rel in ("달-밤.rpp", "stems/vocals.wav"):
        assert rel in result["files"] and rel in read_json(folder / "aftertake.json")["files"]
    readme = (folder / "README.md").read_text(encoding="utf-8")
    assert "Mode `gain` with `gain` processing." in readme and "Target " in readme

    write_json(tempo, {"bpm": 104.5, "audio_sha256": "stale"})
    fallback = Path(M.export(song, tmp_path, export_daw="reaper")["folder"])
    assert "  TEMPO 120 4 4\n" in (fallback / "달-밤.rpp").read_text(encoding="utf-8")
    with pytest.raises(ProjectError):
        M.export(song, tmp_path, export_daw="unsupported")


def test_mcp_reports_the_master_and_makes_it_only_when_needed(song, tmp_path):
    from aftertake_engine import mcp_server
    assert mcp_server.get_project("p")["master"] == {"exists": False, "settings": M.DEFAULTS}
    a = _region(song, "m1", 0.9, 1.3, 0.5, "chik")
    _choose(song, m1=a["id"])
    first = mcp_server.make_master("p")["master"]
    assert first["exists"] and not first["out_of_date"] and first["fixes"][0]["candidate_id"] == a["id"]
    assert first["diagnostics"] and "true_peak_4x_db" in first["diagnostics"] and "crest_db" in first["diagnostics"]
    again = mcp_server.make_master("p")["master"]
    assert again["file"] == first["file"]                # up to date: not made again
    out = tmp_path / "x"
    out.mkdir()
    r = mcp_server.make_master("p", export_dir=str(out))
    assert r["export_folder"].startswith(str(out)) and r["master"]["file"] == first["file"]


def test_lrc_title_cannot_break_out_of_its_tag():
    st = [[{"text": "a", "s": 1.0, "e": 1.5}]]
    first = M.lyrics_lrc(st, "밤] [ar:x\ny").splitlines()[0]
    assert first.count("[") == 1 and first.count("]") == 1 and first.startswith("[ti:")


def test_a_try_of_the_same_mark_under_another_marks_fix_still_comes_in(song):
    # A on marker 1, B on marker 2 made on A, C on marker 1 made on B: choosing B and C is C
    a = _region(song, "m1", 0.9, 1.3, 0.5, "a1")
    b = _region(song, "m2", 2.9, 3.3, 0.5, "b2", base=a["id"])
    c = _region(song, "m1", 0.95, 1.25, 0.5, "c1", base=b["id"])
    _choose(song, m1=c["id"], m2=b["id"])
    y, _ = M.composite(song)
    assert np.allclose(y, decode(song.root / c["file"], SR, 2), atol=1e-4)


def test_the_denoise_delay_is_found_on_opposite_phase_stereo():
    n = _noise(6.0)[:, :1]
    x = np.concatenate([n, -n], axis=1)
    y, lag = M.song_pass(x, SR, {**M.DEFAULTS, "denoise": True})
    assert 1000 < lag < 1400


def test_a_base_made_again_makes_the_master_out_of_date(song):
    b = _region(song, "m1", 0.9, 1.3, 0.5, "under")
    c = _region(song, "m2", 2.9, 3.3, 0.5, "over", base=b["id"])
    _choose(song, m2=c["id"])
    M.build(song)
    assert M.status(song)["inputs"]["bases"] == [{"id": b["id"], "file": b["file"]}]
    assert M.status(song)["out_of_date"] is False
    f = song.root / "again.wav"
    encode(decode(song.audio_path, SR, 2)[int(0.9 * SR):int(1.3 * SR)] * 0.7, f, SR)
    C.add_candidate(song, f, "under", "m1", offset=0.9, align=False, candidate_id=b["id"])   # same id, new file
    assert M.status(song)["out_of_date"] is True


def test_an_originals_own_silence_at_the_end_stays(song):
    x = _noise(6.0)
    x[int(4.0 * SR):] = 0
    encode(x, song.audio_path, SR)
    y, _ = M.composite(song)
    assert len(y) == len(x)


def test_a_fix_starting_between_rounded_milliseconds_keeps_its_first_samples(song):
    x = decode(song.audio_path, SR, 2)
    at = 0.5006
    f = song.root / "z.wav"
    encode(np.zeros((int(0.1 * SR), 2), np.float32), f, SR)
    c = C.add_candidate(song, f, "zero", "m1", offset=at, align=False, xfade_ms=0)
    _choose(song, m1=c["id"])
    y, _ = M.composite(song)
    a = int(round(at * SR))
    assert np.abs(y[a:a + 40]).max() < 1e-4 and np.abs(x[a:a + 40]).max() > 0.01


def test_master_respects_intended_pitch_fix_without_combined_warning(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    root = tmp_path / "pitch-master"
    sr = SR
    t = np.arange(int(4.0 * sr)) / sr
    # 440 Hz vocal tone + soft 110 Hz bass bed; mark 1 is [1.0, 2.0] shifted -50 cents to 440*2^(-0.5/12)
    f_orig = 440.0 * (2 ** (0.5 / 12))
    sig = 0.25 * np.sin(2 * np.pi * f_orig * t) + 0.08 * np.sin(2 * np.pi * 110.0 * t)
    orig = np.stack([sig, sig], axis=1).astype(np.float32)
    encode(orig, root / "audio.wav", sr)
    write_json(root / "project.json", {"schema_version": 1, "title": "pitch", "slug": "pitch-master",
                                       "audio": "audio.wav", "sample_rate": sr, "channels": 2, "duration": 4.0,
                                       "source": {"song_dir": "/x", "audio": "audio.wav", "imported_at": ""}})
    write_json(root / "marks.json", {"schema_version": 1, "marks": [
        {"id": "m1", "start": 1.0, "end": 2.0, "kind": "melody", "note": ""}
    ]})
    write_json(root / "lyrics.json", {"lines": []})
    p = Project(root)

    cand_arr = orig.copy()
    i0, i1 = int(1.0 * sr), int(2.0 * sr)
    shifted = 0.25 * np.sin(2 * np.pi * 440.0 * t[i0:i1]) + 0.08 * np.sin(2 * np.pi * 110.0 * t[i0:i1])
    cand_arr[i0:i1] = np.stack([shifted, shifted], axis=1).astype(np.float32)
    f = root / "pitched.wav"
    encode(cand_arr[int(0.8 * sr):int(2.2 * sr)], f, sr)
    cand = C.add_candidate(p, f, "음정 교정", "m1", offset=0.8, align=False,
                           intended=[{"start": 1.0, "end": 2.0, "cents": -50.0, "shift_ms": 0.0}])
    assert cand["melody"]["kept"] is True
    _choose(p, m1=cand["id"])
    res = M.build(p)
    assert res["checks"]["melody"]["kept"] is True
    assert not any(w["key"] in ("melody", "combined") for w in res["warnings"])


def test_master_records_research_stem_provenance_in_json_and_readme(song, tmp_path):
    write_json(song.root / "stems.json", {
        "schema_version": 1, "at": "2026-12-06T00:00:00Z",
        "source": {"provider": "local-mlx", "model": "htdemucs", "weights_license": "Research / MUSDB18 (#327)", "sample_locked": True},
        "parts": [{"part": "vocals", "name": "보컬", "file": "stems/vocals.wav", "fix": True, "pitch_ok": True}],
    })
    out_dir = tmp_path / "export_prov"
    out_dir.mkdir()
    exported = M.export(song, out_dir)
    folder = Path(exported["folder"])
    assert exported["master"]["stem_provenance"]["commercial_safe"] is False
    assert "#327" in exported["master"]["stem_provenance"]["weights_license"]
    rec = read_json(folder / "aftertake.json")
    assert rec["stem_provenance"]["model"] == "htdemucs"
    readme = (folder / "README.md").read_text(encoding="utf-8")
    assert "## Stems" in readme and "#327" in readme


def test_true_peak_limiter_reaches_target_on_intersample_and_spiky_mix(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    root = tmp_path / "tp-lim"
    sr = SR
    t = np.arange(int(4.0 * sr)) / sr
    # Phase-shifted 12 kHz carrier + drum transient spike that would stall gain mode
    bed = 0.09 * np.sin(2 * np.pi * 12000 * t + 0.35) + 0.08 * np.sin(2 * np.pi * 220 * t)
    x = np.stack([bed, -bed], axis=1).astype(np.float32)
    x[sr:sr + 12, :] = 0.85
    encode(x, root / "audio.wav", sr)
    write_json(root / "project.json", {"schema_version": 1, "title": "tplim", "slug": "tp-lim",
                                       "audio": "audio.wav", "sample_rate": sr, "channels": 2, "duration": 4.0,
                                       "source": {"song_dir": "/x", "audio": "audio.wav", "imported_at": ""}})
    write_json(root / "marks.json", {"schema_version": 1, "marks": []})
    write_json(root / "lyrics.json", {"lines": []})
    p = Project(root)

    # Gain mode stalls well under -14 LUFS because of the transient spike
    g_res = M.build(p)
    assert g_res["loudness"]["effective_mode"] == "gain" and g_res["loudness"]["stopped_by_peak"] is True

    write_json(root / "app.json", {"master": {"loudness_mode": "true_peak_limit", "target": -14.0, "ceiling": -1.0}})
    l_res = M.build(p)
    L = l_res["loudness"]
    assert L["mode"] == "true_peak_limit" and L["effective_mode"] == "true_peak_limit"
    assert L["target_met"] is True and L["stopped_by_peak"] is False
    assert L["after"]["i"] is not None and abs(L["after"]["i"] - (-14.0)) <= 0.35
    assert L["after"]["tp"] is not None and L["after"]["tp"] <= -0.85
    assert (L.get("max_gr_db") or 0) > 0
    diag = l_res["diagnostics"]
    assert diag["true_peak_4x_db"] <= -0.85 and diag["plr_db"] is not None and diag["clip_runs"] == 0


def test_master_diagnostics_detects_phase_inversion_and_clip_runs():
    from aftertake_engine.checks import master_diagnostics

    sr = SR
    t = np.arange(sr) / sr
    low = 0.3 * np.sin(2 * np.pi * 65 * t)
    inv = np.stack([low, -low], axis=1).astype(np.float32)
    inv[2000:2010, 0] = 1.0
    d = master_diagnostics(inv, sr, {"i": -14.0, "tp": 0.0})
    assert d["low_corr"] is not None and d["low_corr"] < -0.9
    assert d["clip_runs"] == 1 and d["plr_db"] == 14.0


def test_export_supports_alac_and_aac_apple_delivery(song, tmp_path):
    dest = tmp_path / "apple_out"
    dest.mkdir()
    r_alac = M.export(song, dest, export_format="alac")
    alac_dir = Path(r_alac["folder"])
    assert "달-밤-alac.m4a" in r_alac["files"] and (alac_dir / "달-밤-alac.m4a").stat().st_size > 1000
    r_aac = M.export(song, dest, export_format="aac")
    aac_dir = Path(r_aac["folder"])
    assert "달-밤-aac.m4a" in r_aac["files"] and (aac_dir / "달-밤-aac.m4a").stat().st_size > 1000
    with pytest.raises(ProjectError):
        M.export(song, dest, export_format="flac")


def test_limiter_4x_phase_alignment_and_clip_only2_clean_channel_high_sr():
    from aftertake_engine.limiter import _SUBFILTERS_4X, clip_only2_safety

    # Linear ramp interpolation hits +0.25 / +0.50 / +0.75 within tiny Kaiser window precision
    ramp = np.arange(64, dtype=np.float64)
    for p, h in enumerate(_SUBFILTERS_4X, 1):
        padded = np.pad(ramp, (5, 6), mode="edge")
        out = np.convolve(padded, h, mode="valid")[:len(ramp)]
        err = np.abs(out[12:48] - (ramp[12:48] + p / 4.0)).max()
        assert err < 0.02

    # Clean channel 1 must stay bit-for-bit untouched at 48 / 96 / 192 kHz when channel 0 clips
    for sr in (48000, 96000, 192000):
        buf = np.zeros((256, 2), dtype=np.float32)
        buf[:, 1] = np.linspace(-0.5, 0.5, 256, dtype=np.float32)
        buf[120, 0] = 1.5
        out = clip_only2_safety(buf, sr, 0.891)
        assert out[120, 0] <= 0.891
        assert np.array_equal(out[:, 1], buf[:, 1])


def test_song_pass_polish_zero_lag_tames_glare_fizz_and_skips_marked_spans():
    rng = np.random.default_rng(7)
    n = 3 * SR
    t = np.arange(n) / SR
    clean = 0.18 * np.sin(2 * np.pi * 240 * t) + 0.08 * np.sin(2 * np.pi * 480 * t)
    glare = np.where((t >= 1.2) & (t <= 1.7), 0.22 * np.sin(2 * np.pi * 3100 * t), 0.0)
    hi_band = np.fft.rfft(rng.standard_normal(n))
    freqs = np.fft.rfftfreq(n, 1.0 / SR)
    hi_band[(freqs < 7500) | (freqs > 13000)] = 0.0
    fizz = np.fft.irfft(hi_band, n=n) * 1.8
    x = np.stack([clean + glare + fizz, clean + glare - fizz], axis=1).astype(np.float32)

    s = dict(M.DEFAULTS, polish=True)
    y, lag = M.song_pass(x, SR, s, skip_spans=[(2.0, 2.5)])
    assert lag == 0 and y.shape == x.shape
    # Marker-fixed region [2.0, 2.5] stays bit-identical
    assert np.allclose(y[int(2.05 * SR):int(2.45 * SR)], x[int(2.05 * SR):int(2.45 * SR)], atol=1e-6)
    # Anti-phase HF Side fizz outside skip span is attenuated
    side_in = (x[int(0.3 * SR):int(0.9 * SR), 0] - x[int(0.3 * SR):int(0.9 * SR), 1]) * 0.5
    side_out = (y[int(0.3 * SR):int(0.9 * SR), 0] - y[int(0.3 * SR):int(0.9 * SR), 1]) * 0.5
    assert np.mean(side_out ** 2) < np.mean(side_in ** 2) * 0.85


def test_checkup_palatal_korean_syllables_widen_sibilance_band(tmp_path):
    from aftertake_engine.checkup import check_sibilance

    ht = 512 / SR
    n_frames = 800
    f = np.fft.rfftfreq(2048, 1.0 / SR)
    P = np.ones((n_frames, len(f)), dtype=np.float64) * 1e-6
    lines = [{"words": [
        {"w": "사", "s": 0.5, "e": 0.7},
        {"w": "서", "s": 1.0, "e": 1.2},
        {"w": "소", "s": 1.5, "e": 1.7},
        {"w": "수", "s": 2.0, "e": 2.2},
        {"w": "치", "s": 3.0, "e": 3.2},
    ]}]
    # Strong 4.1 kHz palatal spike on "치" at t=3.0 (below 5 kHz old cutoff!)
    pal_bin = (f >= 3800) & (f <= 4500)
    P[int(2.97 / ht):int(3.12 / ht), pal_bin] = 100.0
    body_bin = (f >= 1000) & (f < 3000)
    P[:, body_bin] = 0.01

    class _P:
        root = tmp_path
        meta = {"duration": n_frames * ht}
        lyrics_offset = 0.0

    found = check_sibilance(_P(), lines, P, f, ht)
    assert any(item["fmin"] == 3400 and "치" in item["title"] for item in found)


def test_master_becomes_out_of_date_when_source_audio_changes_and_export_rebuilds(song, tmp_path):
    first = M.build(song)
    assert M.status(song)["out_of_date"] is False

    # Replace audio.wav with a distinct take -> master immediately becomes out of date & export rebuilds
    t = np.arange(int(2.0 * SR)) / SR
    new_audio = np.stack([0.22 * np.sin(2.0 * np.pi * 440.0 * t)] * 2, axis=1).astype(np.float32)
    encode(new_audio, song.audio_path, SR)
    st = M.status(song)
    assert st is not None and st["out_of_date"] is True

    dest = tmp_path / "rebuilt_export"
    dest.mkdir()
    exported = M.export(song, dest)
    assert exported["master"]["file"] != first["file"]
    assert M.status(song)["out_of_date"] is False


def test_target_met_rejects_zero_dbtp_against_negative_ceiling(song, monkeypatch):
    monkeypatch.setattr(M, "measure", lambda *args, **kwargs: {"i": -14.0, "tp": 0.0, "lra": 5.0})
    write_json(song.root / "app.json", {"master": {"loudness": True, "target": -14.0, "ceiling": -1.0}})
    res = M.build(song)
    assert res["loudness"]["target_met"] is False


def test_song_polish_tiling_is_seamless_and_memory_bounded():
    import tracemalloc

    rng = np.random.default_rng(11)
    n = 20 * SR
    t = np.arange(n) / SR
    sig = 0.2 * np.sin(2.0 * np.pi * 260.0 * t) + 0.08 * np.sin(2.0 * np.pi * 3200.0 * t)
    noise = rng.normal(0.0, 0.015, (n, 2))
    x = (sig[:, None] + noise).astype(np.float32)

    tracemalloc.start()
    y = M._song_polish(x, SR)
    _, peak = tracemalloc.get_traced_memory()
    tracemalloc.stop()

    assert y.shape == x.shape and np.isfinite(y).all()
    assert peak < 260 * 1024 * 1024
    # Seam around first tile boundary (core_n = 192_000) shows no step click
    seam = 192_000
    step_jump = float(np.max(np.abs(np.diff(y[seam - 512:seam + 512], axis=0))))
    baseline_jump = float(np.max(np.abs(np.diff(y[seam - 4096:seam - 1024], axis=0))))
    assert step_jump <= max(baseline_jump * 1.5, 0.08)


def test_master_diagnostics_chunked_matches_boundaries():
    from aftertake_engine.checks import master_diagnostics
    from aftertake_engine.limiter import true_peak_4x_db

    n = 288_000
    t = np.arange(n) / SR
    low = 0.25 * np.sin(2.0 * np.pi * 65.0 * t)
    y = np.stack([low, -low], axis=1).astype(np.float32)
    # 3-sample clip run straddling the 262_144 chunk boundary
    y[262_143:262_146, 0] = 1.0

    d = master_diagnostics(y, SR, after={"i": -14.0, "tp": -0.5})
    assert d["low_corr"] is not None and d["low_corr"] < -0.9
    assert d["clip_runs"] == 1
    assert d["plr_db"] == 13.5
    assert d["true_peak_4x_db"] == pytest.approx(true_peak_4x_db(y), abs=0.01)


def test_master_tracks_historical_and_ancestor_stem_provenance_without_faking_suno(song):
    # Render/add candidate on htdemucs + derived base candidate, then replace stems.json with cleared external
    write_json(song.root / "stems.json", {
        "schema_version": 1, "generation": "aaa111",
        "source": {"provider": "local-mlx", "model": "htdemucs", "weights_license": "Research / MUSDB18 (#327)",
                   "license_tier": "author_restricted", "commercial_safe": False, "sample_locked": True},
        "parts": [{"part": "vocals", "name": "보컬", "file": "stems/vocals-aaa111.wav", "fix": True, "pitch_ok": True}],
    })
    cand1 = song.root / "cand1.wav"
    encode(_noise(6.0, seed=1), cand1, SR)
    c1 = C.add_candidate(
        song, cand1, "스템 수정본", "m1",
        extra={
            "stem": {"part": "vocals", "name": "보컬", "generation": "aaa111", "pitch_ok": True},
            "stem_provenance": {
                "provider": "local-mlx", "model": "htdemucs",
                "weights_license": "Research / MUSDB18 (#327)",
                "license_tier": "author_restricted", "commercial_safe": False, "generation": "aaa111",
            },
        },
    )
    cand2 = song.root / "cand2.wav"
    encode(_noise(6.0, seed=2), cand2, SR)
    c2 = C.add_candidate(song, cand2, "후속 수정본", "m1", base_candidate_id=c1["id"])
    _choose(song, m1=c2["id"])

    # Overwrite stems.json later with cleared external WAVs: master must still carry ancestor htdemucs provenance!
    write_json(song.root / "stems.json", {
        "schema_version": 1, "generation": "bbb222",
        "source": {"provider": "external", "tool": "DAW", "license_tier": "cleared", "commercial_safe": True, "sample_locked": True},
        "parts": [{"part": "vocals", "name": "보컬", "file": "stems/vocals-bbb222.wav", "fix": True, "pitch_ok": True}],
    })
    res = M.build(song)
    spv = res["stem_provenance"]
    assert spv["license_tier"] == "author_restricted" and spv["commercial_safe"] is False
    assert spv["used_in_master"] is True and spv["used_stems"] == ["vocals"]

    # Plain unverified import used in master never pretends provider="suno" or commercial_safe=True
    write_json(song.root / "stems.json", {
        "schema_version": 1, "generation": "ccc333",
        "source": {},
        "parts": [{"part": "vocals", "name": "보컬", "file": "stems/vocals-ccc333.wav", "fix": True, "pitch_ok": False}],
    })
    cand3 = song.root / "cand3.wav"
    encode(_noise(6.0, seed=3), cand3, SR)
    c3 = C.add_candidate(song, cand3, "외부 스템 수정본", "m2", extra={"stem": {"part": "vocals", "name": "보컬"}})
    _choose(song, m1="original", m2=c3["id"])
    res2 = M.build(song)
    spv2 = res2["stem_provenance"]
    assert spv2["provider"] == "import"
    assert spv2["license_tier"] == "unverified"
    assert spv2["commercial_safe"] is False
    assert spv2["used_in_master"] is True and spv2["used_stems"] == ["vocals"]


# -- a chosen card fix made before its mark moved or changed (stale) -------------------------------
def _move(p: Project, mark_id: str, **changes):
    data = read_json(p.root / "marks.json")
    for m in data["marks"]:
        if m["id"] == mark_id:
            m.update(changes)
    write_json(p.root / "marks.json", data)


def _card_fix(p: Project, mark_id: str = "m1", chain=None):
    from aftertake_engine.chain import render
    _move(p, mark_id, chain=chain if chain is not None else [{"kind": "eq", "on": True, "amount": 0.5}])
    c = render(p, mark_id)
    _choose(p, **{mark_id: c["id"]})
    return c


def test_a_card_render_records_the_mark_it_was_made_from(song):
    _move(song, "m1", fmin=800.0, fmax=2500.0)
    c = _card_fix(song)
    rm = next(x for x in song.candidates if x["id"] == c["id"])["rendered_mark"]
    assert rm["start"] == 1.0 and rm["end"] == 1.2 and rm["fmin"] == 800.0 and rm["fmax"] == 2500.0
    assert rm["stem"] is None and rm["harmonics"] is None
    assert [x["kind"] for x in rm["chain"] if x["on"]] == ["eq"]
    assert M.stale_chosen_marks(song) == []              # just made: matches its mark, padding and all


def test_an_ai_draft_carries_no_rendered_mark(song):
    from aftertake_engine.chain import render
    d = render(song, "m2", [{"kind": "eq", "on": True, "amount": 0.4}], draft=True)
    assert "rendered_mark" not in next(x for x in song.candidates if x["id"] == d["id"])


def test_a_card_render_on_the_default_chain_is_not_stale(song):
    from aftertake_engine.chain import render
    c = render(song, "m3")                               # no chain on the mark: its defaults
    _choose(song, m3=c["id"])
    assert M.stale_chosen_marks(song) == []


@pytest.mark.parametrize("changes, why", [
    ({"start": 1.5, "end": 1.7}, "span"),
    ({"end": 1.25}, "span"),
    ({"fmin": 500.0, "fmax": 4000.0}, "band"),
    ({"stem": "vocals"}, "stem"),
    ({"harmonics": "gaps"}, "harmonics"),
    ({"chain": [{"kind": "eq", "on": True, "amount": 0.8}]}, "chain"),
])
def test_a_mark_moved_or_changed_after_its_card_fix_is_stale(song, changes, why):
    c = _card_fix(song)
    _move(song, "m1", **changes)
    stale = M.stale_chosen_marks(song)
    assert [(s["mark_id"], s["number"], s["candidate_id"]) for s in stale] == [("m1", 1, c["id"])]
    assert why in stale[0]["why"]


def test_changes_that_do_nothing_or_stay_within_tolerance_are_not_stale(song):
    _card_fix(song)
    # 5 ms nudge, an off card added, the same card written with more cards off: the same fix
    _move(song, "m1", start=1.005, chain=[{"kind": "declick", "on": False, "amount": 0.5},
                                          {"kind": "eq", "on": True, "amount": 0.5},
                                          {"kind": "tonal", "on": True, "amount": 0.0}])
    assert M.stale_chosen_marks(song) == []


def test_master_and_export_refuse_a_stale_card_fix_unless_allowed(song, tmp_path):
    _card_fix(song)
    M.build(song)
    _move(song, "m1", start=2.0, end=2.2)               # moved after the fix (and after a current 완성본)
    with pytest.raises(ProjectError, match="마커 1"):
        M.build(song)
    with pytest.raises(ProjectError, match="마커 1"):
        M.make_master(song)
    dest = tmp_path / "out"
    dest.mkdir()
    with pytest.raises(ProjectError, match="마커 1"):
        M.export(song, dest)                             # the 완성본 on disk is current by its inputs: still refused
    with pytest.raises(ProjectError, match="마커 1"):
        M.export_master(song, dest)
    assert list(dest.iterdir()) == []
    out = M.build(song, allow_stale=True)
    assert {"key": "stale", "marks": [1]} in out["warnings"]
    r = M.export_master(song, dest, allow_stale=True)
    assert "Effect fix kept as made at an earlier marker place" in (Path(r["folder"]) / "README.md").read_text(encoding="utf-8")


def test_remaking_the_card_fix_clears_stale(song):
    from aftertake_engine.chain import render
    _card_fix(song)
    _move(song, "m1", start=2.0, end=2.2)
    assert M.stale_chosen_marks(song)
    render(song, "m1")                                   # same id, made at the new place
    assert M.stale_chosen_marks(song) == []
    M.build(song)


def test_an_older_card_fix_without_rendered_mark_is_stale_only_outside_its_padded_region(song):
    from aftertake_engine.chain import PAD
    c = _card_fix(song)
    data = read_json(song.root / "candidates.json")
    for x in data["candidates"]:
        if x["id"] == c["id"]:
            x.pop("rendered_mark")
            assert x["region"][0] <= 1.0 - PAD + 0.01 and x["region"][1] >= 1.2 + PAD - 0.01
    write_json(song.root / "candidates.json", data)
    assert M.stale_chosen_marks(song) == []              # the normal padded render
    _move(song, "m1", start=1.5, end=1.7)               # moved, still inside the rendered stretch: not told apart
    assert M.stale_chosen_marks(song) == []
    _move(song, "m1", chain=[{"kind": "eq", "on": True, "amount": 0.9}])
    assert M.stale_chosen_marks(song) == []              # no record of the cards: not called stale
    _move(song, "m1", start=3.0, end=3.2)               # outside it: cannot have been rendered here
    assert [s["why"] for s in M.stale_chosen_marks(song)] == [["outside"]]
    with pytest.raises(ProjectError):
        M.build(song)


def test_cli_master_and_export_take_allow_stale(song, tmp_path, capsys):
    from aftertake_engine import cli
    _card_fix(song)
    _move(song, "m1", start=2.0, end=2.2)
    assert cli.main(["master", "p"]) == 1
    assert "마커 1" in capsys.readouterr().err
    assert cli.main(["master", "p", "--allow-stale"]) == 0
    dest = tmp_path / "out"
    dest.mkdir()
    assert cli.main(["export", "p", str(dest)]) == 1
    assert cli.main(["export", "p", str(dest), "--allow-stale"]) == 0


def test_mcp_make_master_refuses_stale_unless_allowed(song):
    from aftertake_engine import mcp_server
    _card_fix(song)
    mcp_server.make_master("p")
    _move(song, "m1", start=2.0, end=2.2)
    with pytest.raises(Exception, match="마커 1"):
        mcp_server.make_master("p")
    assert mcp_server.make_master("p", allow_stale=True)["master"]["exists"]


def test_expected_settings_rejects_drift_before_build_and_reuse(song, tmp_path):
    approved = {**M.DEFAULTS, "target": -14.0}
    write_json(song.root / "app.json", {"schema_version": 1, "lyrics_offset": 0.0, "master": approved})
    built = M.build(song, expected_settings=approved)
    assert built["inputs"]["settings"]["target"] == -14.0

    drifted = {**approved, "target": -11.0}
    write_json(song.root / "app.json", {"schema_version": 1, "lyrics_offset": 0.0, "master": drifted})
    dest = tmp_path / "out"
    dest.mkdir()
    with pytest.raises(ProjectError, match="master_settings_changed"):
        M.build(song, expected_settings=approved)
    with pytest.raises(ProjectError, match="master_settings_changed"):
        M.export(song, dest, expected_settings=approved)
    assert list(dest.iterdir()) == []

    # Even when an existing master matches the drifted disk target, export refuses the stale expectation.
    M.build(song, expected_settings=drifted)
    with pytest.raises(ProjectError, match="master_settings_changed"):
        M.export(song, dest, expected_settings=approved)
    assert list(dest.iterdir()) == []


def test_frozen_snapshot_ignores_settings_change_after_capture(song, tmp_path, monkeypatch):
    approved = {**M.DEFAULTS, "target": -14.0}
    drifted = {**approved, "target": -11.0}
    write_json(song.root / "app.json", {"schema_version": 1, "lyrics_offset": 0.0, "master": approved})

    orig_composite = M._composite
    swapped = {"done": False}

    def mutate_after_capture(frozen):
        if not swapped["done"]:
            swapped["done"] = True
            write_json(song.root / "app.json", {"schema_version": 1, "lyrics_offset": 0.0, "master": drifted})
        return orig_composite(frozen)

    monkeypatch.setattr(M, "_composite", mutate_after_capture)
    built = M.build(song, expected_settings=approved)
    assert swapped["done"] is True
    assert built["inputs"]["settings"]["target"] == -14.0
    assert read_json(song.root / "master.json")["inputs"]["settings"]["target"] == -14.0

    # Export also freezes before status() and keeps -14.0 when disk mutates during status().
    write_json(song.root / "app.json", {"schema_version": 1, "lyrics_offset": 0.0, "master": approved})
    orig_status = M.status
    swapped_export = {"done": False}

    def mutate_during_status(frozen):
        if not swapped_export["done"]:
            swapped_export["done"] = True
            write_json(song.root / "app.json", {"schema_version": 1, "lyrics_offset": 0.0, "master": drifted})
        return orig_status(frozen)

    monkeypatch.setattr(M, "status", mutate_during_status)
    dest = tmp_path / "out"
    dest.mkdir()
    res = M.export(song, dest, expected_settings=approved)
    assert swapped_export["done"] is True
    assert read_json(Path(res["folder"]) / "aftertake.json")["inputs"]["settings"]["target"] == -14.0


def test_cli_master_and_export_enforce_expected_settings_json(song, tmp_path, capsys):
    import json as _json
    from aftertake_engine import cli

    approved = {**M.DEFAULTS, "target": -14.0}
    drifted = {**approved, "target": -11.0}
    write_json(song.root / "app.json", {"schema_version": 1, "lyrics_offset": 0.0, "master": approved})
    assert cli.main(["master", "p", "--expected-settings-json", _json.dumps(approved)]) == 0

    write_json(song.root / "app.json", {"schema_version": 1, "lyrics_offset": 0.0, "master": drifted})
    capsys.readouterr()
    assert cli.main(["master", "p", "--expected-settings-json", _json.dumps(approved)]) == 1
    assert "master_settings_changed" in capsys.readouterr().err

    dest = tmp_path / "out"
    dest.mkdir()
    assert cli.main(["export-master", "p", str(dest), "--expected-settings-json", _json.dumps(approved)]) == 1
    assert "master_settings_changed" in capsys.readouterr().err
    assert list(dest.iterdir()) == []

    assert cli.main(["master", "p", "--expected-settings-json", "{"]) == 1
    assert "valid JSON" in capsys.readouterr().err
    assert cli.main(["master", "p", "--expected-settings-json", "[]"]) == 1
    assert "JSON object" in capsys.readouterr().err


def test_allowed_stale_marks_json_approves_only_listed_pairs(song, tmp_path, capsys):
    import json as _json
    from aftertake_engine import cli

    _card_fix(song, mark_id="m1")
    _card_fix(song, mark_id="m2")
    m1 = next(m for m in song.marks if m["id"] == "m1")
    m2 = next(m for m in song.marks if m["id"] == "m2")
    c1 = next(c for c in song.candidates if c["id"] == "cards-m1")
    c2 = next(c for c in song.candidates if c["id"] == "cards-m2")
    _move(song, "m1", start=m1["start"] + 0.4, end=m1["end"] + 0.4)
    _move(song, "m2", start=m2["start"] + 0.4, end=m2["end"] + 0.4)

    only_m1 = [{"mark_id": "m1", "candidate_id": "cards-m1", "candidate_file": c1["file"]}]
    both = [
        {"mark_id": "m1", "candidate_id": "cards-m1", "candidate_file": c1["file"]},
        {"mark_id": "m2", "candidate_id": "cards-m2", "candidate_file": c2["file"]},
    ]

    with pytest.raises(ProjectError, match="마커 2"):
        M.build(song, allow_stale=True, allowed_stale_marks=only_m1)
    dest = tmp_path / "out"
    dest.mkdir()
    with pytest.raises(ProjectError, match="마커 2"):
        M.export(song, dest, allow_stale=True, allowed_stale_marks=only_m1)
    assert list(dest.iterdir()) == []

    # Matching wrong candidate_id or stale candidate_file under the same ID is refused.
    wrong_cid = [
        {"mark_id": "m1", "candidate_id": "other", "candidate_file": c1["file"]},
        {"mark_id": "m2", "candidate_id": "cards-m2", "candidate_file": c2["file"]},
    ]
    with pytest.raises(ProjectError, match="마커 1"):
        M.build(song, allow_stale=True, allowed_stale_marks=wrong_cid)
    wrong_file = [
        {"mark_id": "m1", "candidate_id": "cards-m1", "candidate_file": "candidates/cards-m1-old.wav"},
        {"mark_id": "m2", "candidate_id": "cards-m2", "candidate_file": c2["file"]},
    ]
    with pytest.raises(ProjectError, match="마커 1"):
        M.build(song, allow_stale=True, allowed_stale_marks=wrong_file)

    capsys.readouterr()
    assert cli.main(["master", "p", "--allow-stale", "--allowed-stale-marks-json", _json.dumps(only_m1)]) == 1
    assert "마커 2" in capsys.readouterr().err
    assert cli.main(["master", "p", "--allow-stale", "--allowed-stale-marks-json", "{"]) == 1
    assert "valid JSON" in capsys.readouterr().err
    assert cli.main(["master", "p", "--allow-stale", "--allowed-stale-marks-json", _json.dumps([{"mark_id": "m1", "candidate_id": "cards-m1"}])]) == 1
    assert "candidate_file" in capsys.readouterr().err

    assert cli.main(["master", "p", "--allow-stale", "--allowed-stale-marks-json", _json.dumps(both)]) == 0


def test_expected_settings_rejects_malformed_app_json_and_allows_absent_or_lenient(song, tmp_path):
    approved = dict(M.DEFAULTS)
    dest = tmp_path / "out"
    dest.mkdir()
    app_path = song.root / "app.json"

    for label, raw_text in [
        ("array", "[]"),
        ("bad-target", '{"schema_version":1,"lyrics_offset":0,"master":{"target":"bad"}}'),
        ("future-schema", '{"schema_version":2,"lyrics_offset":0}'),
        ("broken-json", "{bad"),
    ]:
        app_path.write_text(raw_text, encoding="utf-8")
        with pytest.raises(ProjectError, match="app_json_unreadable"):
            M.build(song, expected_settings=approved)
        with pytest.raises(ProjectError, match="app_json_unreadable"):
            M.export(song, dest, expected_settings=approved)
        assert list(dest.iterdir()) == [], label

    # Absent app.json is valid and resolves to defaults.
    app_path.unlink()
    assert M.build(song, expected_settings=approved)["inputs"]["settings"]["target"] == -14.0

    # Whole-number schema_version and lenient master fields match Rust AppSettingsFile/MasterSettings.
    write_json(
        app_path,
        {
            "schema_version": 1.0,
            "lyrics_offset": 0,
            "master": {"loudness_mode": 123, "lra": "11.0", "extra_k": True},
        },
    )
    assert M.build(song, expected_settings=approved)["inputs"]["settings"]["lra"] == 11.0


def test_expected_choices_refuses_changed_selection(song, tmp_path, capsys):
    import json as _json
    from aftertake_engine import cli

    _card_fix(song, mark_id="m1")
    c1 = next(c for c in song.candidates if c["id"] == "cards-m1")
    dest = tmp_path / "out"
    dest.mkdir()
    approved = [{"mark_id": "m1", "candidate_id": "cards-m1", "candidate_file": c1["file"]}]

    # Matching choices succeed for build and export.
    M.build(song, expected_choices=approved)
    M.export(song, dest, expected_choices=approved)
    assert any(dest.iterdir())

    # Switching m1 to original (or empty expected list) fails with master_choices_changed.
    dest2 = tmp_path / "out2"
    dest2.mkdir()
    with pytest.raises(ProjectError, match="master_choices_changed"):
        M.build(song, expected_choices=[])
    with pytest.raises(ProjectError, match="master_choices_changed"):
        M.export(song, dest2, expected_choices=[])
    assert list(dest2.iterdir()) == []

    capsys.readouterr()
    assert cli.main(["master", "p", "--expected-choices-json", _json.dumps([])]) == 1
    assert "master_choices_changed" in capsys.readouterr().err
    assert cli.main(["master", "p", "--expected-choices-json", "{"]) == 1
    assert "valid JSON" in capsys.readouterr().err
    assert cli.main(["master", "p", "--expected-choices-json", _json.dumps(approved)]) == 0


def test_limiter_peak_moments_and_previous_codec_summary(tmp_path, monkeypatch):
    from aftertake_engine import codec as C

    sr = SR
    n = 4 * sr
    t = np.arange(n) / sr
    y = np.stack([0.08 * np.sin(2 * np.pi * 220 * t)] * 2, axis=1).astype(np.float32)
    # Loud transient spike at 2.5 s so gain mode stops early and limiter hits hardest near 2.5 s.
    y[int(2.5 * sr):int(2.51 * sr)] = 0.92
    root = tmp_path / "peak-moments"
    root.mkdir()
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    encode(y, root / "audio.wav", sr)
    write_json(root / "project.json", {
        "schema_version": 1, "title": "peak", "slug": "peak-moments",
        "audio": "audio.wav", "sample_rate": sr, "channels": 2, "duration": 4.0,
        "source": {"song_dir": "/x", "audio": "audio.wav", "imported_at": ""},
    })
    write_json(root / "marks.json", {"schema_version": 1, "marks": []})
    write_json(root / "lyrics.json", {"lines": []})
    p = Project(root)

    g_res = M.build(p)
    assert g_res["loudness"]["stopped_by_peak"] is True
    assert g_res["diagnostics"]["peak_time_s"] is not None
    assert abs(g_res["diagnostics"]["peak_time_s"] - 2.5) < 0.1

    write_json(root / "app.json", {"master": {"loudness_mode": "true_peak_limit", "target": -14.0, "ceiling": -1.0}})
    l_res = M.build(p)
    L = l_res["loudness"]
    assert L["effective_mode"] == "true_peak_limit"
    assert L["max_gr_time_s"] is not None and abs(L["max_gr_time_s"] - 2.5) < 0.25
    assert isinstance(L["gr_peaks"], list) and len(L["gr_peaks"]) >= 1
    assert abs(L["gr_peaks"][0]["at"] - L["max_gr_time_s"]) < 0.01

    # Seed matching codec.json for the current master file, then rebuild with lower ceiling.
    write_json(root / "codec.json", {
        "schema_version": 1, "recipe": C.RECIPE, "master_file": l_res["file"],
        "created": "2026-12-28T00:00:00Z", "ceiling": -1.0, "master_tp": -1.0,
        "versions": [{"preset": "apple", "tp": -0.3}, {"preset": "youtube", "tp": -0.6}],
    })
    write_json(root / "app.json", {"master": {"loudness_mode": "true_peak_limit", "target": -14.0, "ceiling": -2.0}})
    l_res2 = M.build(p)
    prev = l_res2["previous_codec_summary"]
    assert prev["master_file"] == l_res["file"]
    assert prev["ceiling"] == -1.0
    assert prev["master_tp"] == -1.0
    assert prev["worst_tp"] == -0.3
    assert prev["over_ceiling_count"] == 2
    assert prev["overs_samples"] == 0


@pytest.mark.parametrize("bad_codec", [
    "{",
    '{"schema_version": 2, "recipe": 3, "master_file": "x", "versions": []}',
    '{"schema_version": 1, "recipe": 99, "master_file": "x", "versions": []}',
    '{"schema_version": 1, "recipe": 3, "master_file": "x", "versions": [{"tp": -0.5, "overs": true}]}',
    '{"schema_version": 1, "recipe": 3, "master_file": "x", "versions": [{"tp": -0.5, "overs": {"samples": "0"}}]}',
    '{"schema_version": 1, "recipe": 3, "master_file": "x", "versions": [{"tp": -0.5, "overs": {"samples": -1}}]}',
    '{"schema_version": 1, "recipe": 3, "master_file": "x", "versions": [{"tp": -0.5, "overs": {"samples": true}}]}',
])
def test_corrupt_previous_codec_json_never_blocks_master_rebuild(song, bad_codec):
    from aftertake_engine import codec as C

    first = M.build(song)
    payload = bad_codec.replace('"x"', f'"{first["file"]}"')
    (song.root / "codec.json").write_text(payload, encoding="utf-8")
    rebuilt = M.build(song)
    assert "previous_codec_summary" not in rebuilt
    assert rebuilt["file"] != first["file"]

    # Undeletable corrupt codec.json in codec.clear() must not raise.
    (song.root / "codec.json").write_text("{broken", encoding="utf-8")
    real_unlink = Path.unlink

    def _refuse_codec(self, *args, **kwargs):
        if self.name == "codec.json":
            raise PermissionError("locked")
        return real_unlink(self, *args, **kwargs)

    with pytest.MonkeyPatch.context() as mp:
        mp.setattr(Path, "unlink", _refuse_codec)
        C.clear(song)


@pytest.mark.parametrize("bad_codec_template", [
    '{{"schema_version": 1, "recipe": 3, "master_file": "{mf}", "versions": [{{"tp": {huge}, "overs": {{"samples": 0}}}}]}}',
    '{{"schema_version": 1, "recipe": 3, "master_file": "{mf}", "versions": [{{"tp": -0.5, "overs": {{"samples": {i64_over}}}}}]}}',
    '{{"schema_version": 1, "recipe": 3, "master_file": "{mf}", "versions": [{{"tp": -0.5, "overs": {{"samples": {half}}}}}, {{"tp": -0.4, "overs": {{"samples": {half}}}}}]}}',
    '{{"schema_version": 1, "master_file": "{mf}", "versions": [{{"tp": -0.7, "overs": {{"samples": 0}}}}]}}',
    '{{"schema_version": 1, "recipe": null, "master_file": "{mf}", "versions": [{{"tp": -0.7, "overs": {{"samples": 0}}}}]}}',
    '{{"recipe": 3, "master_file": "{mf}", "versions": [{{"tp": -0.7, "overs": {{"samples": 0}}}}]}}',
])
def test_oversized_and_unversioned_codec_json_never_blocks_master_rebuild(song, bad_codec_template):
    first = M.build(song)
    payload = bad_codec_template.format(
        mf=first["file"],
        huge=10 ** 400,
        i64_over=1 << 63,
        half=1 << 62,
    )
    (song.root / "codec.json").write_text(payload, encoding="utf-8")
    rebuilt = M.build(song)
    assert "previous_codec_summary" not in rebuilt
    assert rebuilt["file"] != first["file"]
