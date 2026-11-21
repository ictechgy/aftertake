"""완성본: the chosen fixes together, song pass, loudness, export."""
import json

import numpy as np
import pytest

from aftertake_engine import candidates as C
from aftertake_engine import master as M
from aftertake_engine.project import Project, ProjectError, decode, encode, read_json, write_json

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
    folder = dest / r["folder"].rsplit("/", 1)[1]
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


def test_mcp_reports_the_master_and_makes_it_only_when_needed(song, tmp_path):
    from aftertake_engine import mcp_server
    assert mcp_server.get_project("p")["master"] == {"exists": False, "settings": M.DEFAULTS}
    a = _region(song, "m1", 0.9, 1.3, 0.5, "chik")
    _choose(song, m1=a["id"])
    first = mcp_server.make_master("p")["master"]
    assert first["exists"] and not first["out_of_date"] and first["fixes"][0]["candidate_id"] == a["id"]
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
