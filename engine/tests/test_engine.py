import json
import re

import numpy as np
import pytest

from aftertake_engine import candidates as C
from aftertake_engine.importer import word_timings
from aftertake_engine.project import Project, ProjectError, decode, encode, read_json, write_json
from oshelp import symlink

SR = 48000


def _noise(sec, seed=0, ch=2):
    rng = np.random.default_rng(seed)
    return (rng.standard_normal((int(sec * SR), ch)) * 0.1).astype(np.float32)


@pytest.fixture
def project(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    root = tmp_path / "p"
    audio = _noise(6.0)
    encode(audio, root / "audio.wav", SR)
    write_json(root / "project.json", {"schema_version": 1, "title": "t", "slug": "p", "audio": "audio.wav",
                                       "sample_rate": SR, "channels": 2, "duration": 6.0,
                                       "source": {"song_dir": "/x", "audio": "audio.wav", "imported_at": ""}})
    write_json(root / "marks.json", {"schema_version": 1, "marks": [{"id": "m1", "start": 1.0, "end": 1.2,
                                                                "kind": "noise", "note": ""}]})
    write_json(root / "lyrics.json", {"lines": []})
    return Project(root)


def test_word_timings_matches_and_fills():
    lines = ["잘 지내니 나는 그래"]
    transcript = [{"w": " 잘", "s": 1.0, "e": 1.4}, {"w": " 지내니", "s": 1.4, "e": 2.0},
                  {"w": " 그래", "s": 2.6, "e": 3.0}]
    out = word_timings(lines, transcript, [(1.0, 3.2)], 4.0, cap_onsets=False)
    ws = out[0]["words"]
    assert [w["w"] for w in ws] == ["잘", "지내니", "나는", "그래"]
    assert ws[0]["s"] == 1.0 and not ws[0]["est"]
    assert ws[2]["est"] and 2.0 <= ws[2]["s"] < ws[2]["e"] <= 2.6  # filled between its neighbours
    assert all(a["e"] <= b["s"] + 1e-6 for a, b in zip(ws, ws[1:]))


def test_word_outside_lrc_line_is_estimated():
    out = word_timings(["하나 둘"], [{"w": "하나", "s": 9.0, "e": 9.5}, {"w": "둘", "s": 1.5, "e": 1.8}],
                       [(1.0, 2.0)], 10.0, cap_onsets=False)
    assert out[0]["words"][0]["est"] and 1.0 <= out[0]["words"][0]["s"] <= 2.0


def test_measure_lag_finds_afftdn_delay():
    orig = _noise(5.0)
    late = np.concatenate([np.zeros((1200, 2), np.float32), orig])
    assert C.measure_lag(orig, late, 0, SR) == 1200
    early = orig[300:]
    assert C.measure_lag(orig, early, 0, SR) == -300


def test_add_region_candidate_splices_and_aligns(project):
    orig = decode(project.audio_path, SR, 2)
    region = orig[int(2.0 * SR):int(3.0 * SR)] * 0.5
    delayed = np.concatenate([np.zeros((1200, 2), np.float32), region])  # as if a denoiser ran on it
    f = project.root / "r.wav"
    encode(delayed, f, SR)
    item = C.add_candidate(project, f, "약하게", "m1", offset=2.0)
    assert item["aligned_by_samples"] == 1200
    out = decode(project.root / item["file"], SR, 2)
    assert len(out) == len(orig)
    mid = slice(int(2.3 * SR), int(2.7 * SR))
    assert np.allclose(out[mid], orig[mid] * 0.5, atol=1e-4)  # 24-bit rounding
    assert np.allclose(out[:int(1.9 * SR)], orig[:int(1.9 * SR)], atol=1e-4)
    saved = json.loads((project.root / "candidates.json").read_text(encoding="utf-8"))["candidates"]
    assert saved[0]["id"] == item["id"] and saved[0]["region"][0] == 2.0


def test_cli_retake_stays_on_marker_and_preserves_handles(project, capsys, monkeypatch):
    from aftertake_engine.cli import main

    original = project.audio_path.read_bytes()
    audio = decode(project.audio_path, SR, 2)
    window = project.root / "window.wav"
    encode(audio[SR // 2:2 * SR] * 0.25, window, SR)
    args = ["add-candidate", str(project.root), str(window), "--label", "Retake", "--mark", "m1",
            "--offset", "0.5", "--no-align", "--xfade-ms", "5", "--retake-range", "1", "1.2", "--json"]
    assert main(args) == 0
    item = json.loads(capsys.readouterr().out.strip().splitlines()[-1])
    assert item["region"] == [0.5, 2.0] and item["aligned_by_samples"] == 0
    assert item["mark_id"] == "m1" and item["number"] == 1 and isinstance(item["seams"], list)
    dest = project.root / item["file"]
    fixed = decode(dest, SR, 2)
    assert len(fixed) == len(audio)
    assert np.allclose(fixed[:SR + 1], audio[:SR + 1], atol=1e-6)
    assert np.allclose(fixed[SR + 300:SR + 1500], audio[SR + 300:SR + 1500] * 0.25, atol=1e-6)
    assert np.allclose(fixed[round(1.2 * SR) - 1:], audio[round(1.2 * SR) - 1:], atol=1e-6)
    saved = dest.read_bytes()
    assert main(args) == 0
    assert project.numbering == {"m1": 2} and project.candidates[0] == item
    assert project.audio_path.read_bytes() == original and dest.read_bytes() == saved
    # A marker removed during the seam check must not leave an orphan or consume a number.
    def remove_mark(*_):
        write_json(project.root / "marks.json", {"marks": []})
        return []

    monkeypatch.setattr(C, "seam_check", remove_mark)
    assert main(args) == 1
    assert project.numbering == {"m1": 2} and len(list(dest.parent.glob("*.wav"))) == 2


def test_short_full_candidate_rejected_and_unknown_mark(project):
    f = project.root / "short.wav"
    encode(_noise(2.0), f, SR)
    with pytest.raises(ProjectError):
        C.add_candidate(project, f, "x")
    with pytest.raises(ProjectError):
        C.add_candidate(project, f, "x", mark_id="nope", offset=1.0)


def test_remove_candidate(project):
    f = project.root / "full.wav"
    encode(decode(project.audio_path, SR, 2), f, SR)
    item = C.add_candidate(project, f, "같음")
    assert item["aligned_by_samples"] == 0
    assert C.remove_candidate(project, item["id"])
    assert not (project.root / item["file"]).exists()
    assert project.candidates == []


def test_numbers_changed_ranges_and_stacking(project):
    orig = decode(project.audio_path, SR, 2)
    f1 = project.root / "r1.wav"
    encode(orig[int(1.0 * SR):int(1.5 * SR)] * 0.25, f1, SR)
    a = C.add_candidate(project, f1, "첫 수리", "m1", offset=1.0, align=False)
    assert a["number"] == 1 and "slot" not in a
    assert a["changed"] and a["changed"][0][0] >= 0.95 and a["changed"][-1][1] <= 1.55
    f2 = project.root / "r2.wav"
    encode(orig[int(4.0 * SR):int(4.5 * SR)] * 0.25, f2, SR)
    b = C.add_candidate(project, f2, "둘째 수리", offset=4.0, align=False, base_candidate_id=a["id"])
    assert b["number"] == 1                            # no mark: the loose fixes count on their own
    out = decode(project.root / b["file"], SR, 2)
    both = [r for r in b["changed"]]
    assert any(r[0] < 1.5 for r in both) and any(r[0] >= 3.9 for r in both)  # first fix kept
    C.remove_candidate(project, a["id"])
    c = C.add_candidate(project, f1, "셋째", "m1", offset=1.0, align=False)
    assert c["number"] == 2                            # m1's removed 1 is not given again
    assert {x["id"]: x["number"] for x in project.candidates} == {b["id"]: 1, c["id"]: 2}
    assert len(out) == len(orig)


def test_extract_region_roundtrip(project):
    r = C.extract_region(project, 2.0, 2.5, pad=0.5)
    assert r["offset_samples"] == int(1.5 * SR) and r["frames"] == int(1.5 * SR)
    item = C.add_candidate(project, r["path"], "그대로", offset=r["offset"])
    assert item["changed"] == [] and item["aligned_by_samples"] == 0


def test_line_sections_from_tags():
    from aftertake_engine.importer import line_sections
    text = "[Intro]\n[Clean Guitar]\n\n[Verse 1]\n[Soft]\n하나\n둘\n\n[Pre-Chorus]\n셋\n[Chorus]\n넷\n[Guitar Solo]\n[Final Chorus]\n다섯"
    assert line_sections(text) == ["1절", "1절", "프리코러스", "후렴", "마지막 후렴"]


def test_retime_lyrics_from_suno(project):
    from aftertake_engine.importer import retime_lyrics
    write_json(project.root / "lyrics.json", {"lines": [
        {"text": "잘 지내니", "start": 0.5, "end": 2.0, "words": [{"w": "잘", "s": 0.5, "e": 1.0, "est": False},
                                                              {"w": "지내니", "s": 1.0, "e": 2.0, "est": False}]}]})
    align = {"words": [{"word": "[Verse]\n잘", "start_s": 1.3, "end_s": 1.7, "success": True},
                       {"word": " 지", "start_s": 1.76, "end_s": 1.84, "success": True},
                       {"word": "내", "start_s": 2.17, "end_s": 2.58, "success": True},
                       {"word": "니", "start_s": 2.64, "end_s": 2.8, "success": True}]}
    out = retime_lyrics(project, json.dumps(align), log=lambda *_: None)
    ws = project.lyrics["lines"][0]["words"]
    assert [(w["w"], w["s"], w["e"], w["est"]) for w in ws] == [("잘", 1.3, 1.7, False), ("지내니", 1.76, 2.8, False)]
    assert project.lyrics["source"] == "suno" and out["estimated"] == 0
    assert (project.root / "suno-alignment.json").exists()
    # another take's alignment (different words) is refused and lyrics.json is left alone
    other = {"words": [{"word": "전혀", "start_s": 1.0, "end_s": 1.5}, {"word": " 다른", "start_s": 1.6, "end_s": 2.0}]}
    with pytest.raises(ProjectError):
        retime_lyrics(project, json.dumps(other), log=lambda *_: None)
    assert project.lyrics["lines"][0]["words"][0]["s"] == 1.3


def test_lyrics_offset_and_session_alive(project):
    import os
    write_json(project.root / "lyrics.json", {"lines": [{"text": "a", "start": 1, "end": 2,
                                                         "words": [{"w": "a", "s": 1.0, "e": 1.5, "est": False}]}]})
    write_json(project.root / "app.json", {"lyrics_offset": 0.25})
    assert project.words()[0]["s"] == 1.25
    write_json(project.root / "session.json", {"pid": os.getpid(), "playhead": 1.0})
    assert project.session["app_running"] is True
    write_json(project.root / "session.json", {"pid": 999999, "playhead": 1.0})
    assert project.session["app_running"] is False


def test_word_timings_never_inverted_and_ordered():
    # first word matched just before the line start, last just after its end, a zero-gap pair in between
    tr = [{"w": "가", "s": 9.6, "e": 9.85}, {"w": "나", "s": 10.00, "e": 10.02}, {"w": "다", "s": 10.02, "e": 10.5},
          {"w": "라", "s": 15.1, "e": 15.3}]
    out = word_timings(["가 나 다 마 라"], tr, [(10.0, 15.0)], 20.0, cap_onsets=False)
    ws = out[0]["words"]
    assert all(w["s"] <= w["e"] for w in ws)
    assert all(a["s"] <= b["s"] and a["e"] <= b["s"] + 1e-6 for a, b in zip(ws, ws[1:]))
    assert not ws[2]["est"]  # "다" right after "나" is kept, not dropped as going backwards


def test_lag_near_song_end_and_early_region(project):
    orig = decode(project.audio_path, SR, 2)
    tail_start = 6.0 - 2.0
    region = orig[int(tail_start * SR):]
    late = np.concatenate([np.zeros((1200, 2), np.float32), region])
    assert C.measure_lag(orig, late, int(tail_start * SR), SR) == 1200
    # a region that is 300 samples early: it must move later, not gain 300 samples of silence
    early = orig[int(2.0 * SR) + 300:int(3.0 * SR)]
    f = project.root / "early.wav"
    encode(early, f, SR)
    item = C.add_candidate(project, f, "이른 구간", offset=2.0)
    assert item["aligned_by_samples"] == -300
    out = decode(project.root / item["file"], SR, 2)
    assert np.allclose(out, orig, atol=1e-4)  # unchanged audio, correctly placed
    assert item["changed"] == []


def test_changed_ranges_sees_side_only_changes():
    a = _noise(1.0)
    b = a.copy()
    b[int(0.5 * SR):int(0.6 * SR), 0] += 0.1
    b[int(0.5 * SR):int(0.6 * SR), 1] -= 0.1   # anti-phase: the mono mix is unchanged
    r = C.changed_ranges(a, b, SR)
    assert r and r[0][0] <= 0.5 <= r[0][1]


def test_parallel_add_candidate_gets_distinct_numbers(project):
    from concurrent.futures import ThreadPoolExecutor
    orig = decode(project.audio_path, SR, 2)
    files = []
    for i in range(3):
        f = project.root / f"p{i}.wav"
        encode(orig[int(1.0 * SR):int(1.5 * SR)] * (0.3 + 0.2 * i), f, SR)
        files.append(f)
    with ThreadPoolExecutor(3) as ex:
        items = list(ex.map(lambda f: C.add_candidate(project, f, f.stem, offset=1.0, align=False), files))
    assert sorted(i["number"] for i in items) == [1, 2, 3]
    assert len(project.candidates) == 3


def test_requests_list_open_asked_marks_and_count_answers(project, tmp_path):
    from aftertake_engine import mcp_server as M

    write_json(project.root / "marks.json", {"schema_version": 1, "marks": [
        {"id": "m1", "start": 1.0, "end": 1.2, "kind": "noise", "note": "", "status": "open",
         "requested": "2026-11-12T10:00:00+09:00"},
        {"id": "m2", "start": 2.0, "end": 2.2, "kind": "noise", "note": "", "status": "open"},
        {"id": "m3", "start": 3.0, "end": 3.2, "kind": "noise", "note": "", "status": "resolved",
         "requested": "2026-11-12T09:00:00+09:00", "chosen_candidate_id": "original"},
    ]})
    project.save_candidates([
        {"id": "c1", "slot": 1, "label": "a", "file": "x.wav", "mark_id": "m1", "created": "2026-11-12T09:59:00+0900"},
        {"id": "c2", "slot": 2, "label": "b", "file": "y.wav", "mark_id": "m1", "created": "2026-11-12T10:01:00+0900"},
    ])
    assert [m["id"] for m in M._filter_marks(project.marks, "requested")] == ["m1"]
    out = M.get_requests()
    assert len(out) == 1 and out[0]["project"] == "p"
    (r,) = out[0]["marks"]
    assert r["id"] == "m1" and r["candidates"] == 2 and r["candidates_since_request"] == 1


def test_a_mark_made_on_a_note_carries_its_name(project):
    from aftertake_engine import mcp_server as M

    write_json(project.root / "marks.json", {"schema_version": 1, "marks": [
        {"id": "m1", "start": 1.0, "end": 1.3, "kind": "noise", "note": "", "status": "open",
         "pitch": 63, "pitch_part": "vocals", "stem": "vocals"},
        {"id": "m2", "start": 2.0, "end": 2.2, "kind": "noise", "note": "", "status": "open"},
    ]})
    a, b = M.get_marks("p")
    assert a["pitch_name"] == "D#4" and a["pitch_part"] == "vocals"
    assert "pitch_name" not in b


def test_now_iso_has_milliseconds_so_same_second_orders():
    from aftertake_engine import mcp_server as M
    from aftertake_engine.project import now_iso

    t = now_iso()
    assert "." in t and M._when(t) is not None
    assert M._when("2026-11-12T10:00:00.100+09:00") < M._when("2026-11-12T10:00:00.900+09:00")


def _melody(notes, sec_per_note=0.4, noise=0.0, seed=1):
    """A sung-like line: harmonic tones at the given MIDI notes, optionally over noise."""
    out = []
    for n in notes:
        f0 = 440.0 * 2 ** ((n - 69) / 12)
        t = np.arange(int(sec_per_note * SR)) / SR
        tone = sum(np.sin(2 * np.pi * f0 * k * t) / k for k in range(1, 6)) * 0.2
        out.append(tone * np.hanning(len(t)) ** 0.2)
    x = np.concatenate(out).astype(np.float32)
    if noise:
        x = x + np.random.default_rng(seed).standard_normal(len(x)).astype(np.float32) * noise
    return np.stack([x, x], 1)


def test_melody_check_passes_denoise_and_flags_changed_notes():
    from aftertake_engine.checks import melody_check
    clean = _melody([60, 62, 64, 65, 67, 69, 67, 64])
    noisy = _melody([60, 62, 64, 65, 67, 69, 67, 64], noise=0.03)
    whole = [[np.float64(0.0), np.float64(len(clean) / SR)]]   # as changed_ranges gives them
    kept = melody_check(noisy, clean, SR, whole)       # "denoised": noise gone, notes the same
    assert kept["kept"] is True and kept["similarity"] > 0.9
    moved = _melody([60, 62, 64, 66, 68, 69, 67, 64])  # notes 4 and 5 a semitone up
    bad = melody_check(clean, moved, SR, whole)
    assert bad["kept"] is False
    s, e = bad["differs"][0]
    assert all(type(v) is float for d in bad["differs"] for v in d)   # plain JSON numbers, not numpy
    assert 1.0 <= s < 1.4 and 1.6 < e <= 2.2           # the two changed notes sit at 1.2-2.0 s
    gap = np.concatenate([clean, _melody([60], sec_per_note=1.0, noise=0.0) * 0])   # a rest after the line
    hiss = gap.copy()
    hiss[len(clean):] += np.random.default_rng(3).standard_normal((len(gap) - len(clean), 1)).astype(np.float32) * 0.002
    rest = [[len(clean) / SR, len(gap) / SR]]
    assert melody_check(hiss, gap, SR, rest)["kept"] is not False   # hiss cleaned out of a rest is no new melody
    sung = gap.copy()
    sung[len(clean):] = _melody([72], sec_per_note=1.0)
    added = melody_check(gap, sung, SR, rest)                    # a note appeared where the song rested
    assert added["kept"] is False and added["differs"][0][0] >= len(clean) / SR - 0.15
    faded = clean.copy()
    faded[int(2.4 * SR):] *= np.linspace(1, 0.05, len(clean) - int(2.4 * SR))[:, None].astype(np.float32)
    assert melody_check(clean, faded, SR, [[2.4, len(clean) / SR]])["kept"] is not False   # a fade is not a new melody
    silent = np.zeros_like(clean)
    assert melody_check(silent, silent, SR, whole)["kept"] is None
    assert melody_check(clean, moved, SR, [])["kept"] is None


def test_strength_group_is_validated_and_stored(project):
    orig = decode(project.audio_path, SR, 2)
    f = project.root / "r.wav"
    encode(orig[int(2.0 * SR):int(3.0 * SR)] * 0.7, f, SR)
    with pytest.raises(ProjectError):
        C.add_candidate(project, f, "칙 줄임", "m1", offset=2.0, align=False, strength="soft")   # no group
    with pytest.raises(ProjectError):
        C.add_candidate(project, f, "칙 줄임", "m1", offset=2.0, align=False, group="g", strength="loud")
    item = C.add_candidate(project, f, "칙 줄임", "m1", offset=2.0, align=False, group="g", strength="soft")
    assert item["group"] == "g" and item["strength"] == "soft"
    assert item["melody"]["kept"] in (True, None)       # quieter noise, nothing to compare as notes


def test_check_candidates_fills_old_candidates(project):
    orig = decode(project.audio_path, SR, 2)
    f = project.root / "r.wav"
    encode(orig[int(2.0 * SR):int(3.0 * SR)] * 0.5, f, SR)
    item = C.add_candidate(project, f, "x", offset=2.0, align=False)
    items = project.candidates
    for c in items:
        c.pop("melody")                                  # as written before the check existed
    project.save_candidates(items)
    out = C.check_candidates(project)
    assert [c["id"] for c in out] == [item["id"]] and "kept" in out[0]["melody"]
    assert "melody" in project.candidates[0]


def test_check_candidates_keeps_a_card_render_made_meanwhile(project, monkeypatch):
    """check_candidates measures outside the lock and saves under it. A card render saved in between keeps the
    card's id with a new file: the old file's checks (changed, melody, seams) must not land on it."""
    orig = decode(project.audio_path, SR, 2)
    f1, f2 = project.root / "r1.wav", project.root / "r2.wav"
    encode(orig[int(2.0 * SR):int(3.0 * SR)] * 0.5, f1, SR)                  # changes 2.0-3.0
    r2 = orig[int(2.0 * SR):int(3.0 * SR)].copy()
    r2[int(0.6 * SR):] *= 0.2                                                 # changes only 2.6-3.0
    encode(r2, f2, SR)
    first = C.add_candidate(project, f1, "카드로 고친 소리", "m1", offset=2.0, align=False, candidate_id="cards-m1")
    real, made = C.seam_check, {}

    def seam_check(*a):
        if not made:                    # the app's card render lands while check_candidates measures the old file
            made["item"] = None         # its own seam check is the real one
            made["item"] = C.add_candidate(project, f2, "카드로 고친 소리", "m1", offset=2.0, align=False,
                                           candidate_id="cards-m1")
        return real(*a)

    monkeypatch.setattr(C, "seam_check", seam_check)
    C.check_candidates(project, force=True)
    new = made["item"]
    assert new["changed"] != first["changed"] and new["file"] != first["file"]
    (saved,) = project.candidates
    assert saved["file"] == new["file"] and saved["number"] == first["number"] == 1
    assert (saved["changed"], saved["melody"], saved["seams"]) == (new["changed"], new["melody"], new["seams"])


def test_mcp_add_candidate_takes_group_and_strength(project):
    import inspect
    from aftertake_engine import mcp_server
    assert {"group", "strength"} <= set(inspect.signature(mcp_server.add_candidate).parameters)
    orig = decode(project.audio_path, SR, 2)
    f = project.root / "r.wav"
    encode(orig[int(2.0 * SR):int(3.0 * SR)] * 0.7, f, SR)
    plain = mcp_server.add_candidate("p", str(f), "줄임", "m1", offset=2.0, align=False)
    grouped = mcp_server.add_candidate("p", str(f), "줄임", "m1", offset=2.0, align=False, group="g", strength="hard")
    assert plain["group"] is None and grouped["strength"] == "hard"


def test_melody_check_hears_the_stereo_sides_and_short_changes():
    from aftertake_engine.checks import melody_check
    mid = _melody([60] * 6)[:, :1]
    a4, b4 = _melody([69] * 6)[:, :1], _melody([71] * 6)[:, :1]
    orig = np.concatenate([mid + a4, mid - a4], 1)          # A4 only in the sides
    cand = np.concatenate([mid + b4, mid - b4], 1)
    whole = [[0.0, len(orig) / SR]]
    assert melody_check(orig, cand, SR, whole)["kept"] is False
    line = _melody([60, 62, 64, 65, 67, 69])
    short = line.copy()
    k0 = int(1.0 * SR); k1 = k0 + int(0.15 * SR)                # 0.15 s sung a whole tone higher
    short[k0:k1] = _melody([66], sec_per_note=0.15)
    assert melody_check(line, short, SR, [[1.0, 1.15]])["kept"] is False


def _song_with_bursts(times, sec=12.0, seed=3):
    """A beat (decaying noise hits every 0.5 s) over a chord, plus 40 ms 3-10 kHz bursts at `times`."""
    rng = np.random.default_rng(seed)
    t = np.arange(int(sec * SR)) / SR
    x = sum(0.05 * np.sin(2 * np.pi * f * t) for f in (220, 277, 330))
    hit = rng.standard_normal(int(0.25 * SR)) * np.exp(-np.arange(int(0.25 * SR)) / (0.04 * SR)) * 0.3
    for k in np.arange(0.25, sec - 0.5, 0.5):
        i = int(k * SR)
        x[i:i + len(hit)] += hit
    n = int(0.04 * SR)
    for k in times:
        b = rng.standard_normal(n)
        spec = np.fft.rfft(b)
        f = np.fft.rfftfreq(n, 1 / SR)
        spec[(f < 3000) | (f > 10000)] = 0
        b = np.fft.irfft(spec, n) * np.hanning(n)
        i = int(k * SR)
        x[i:i + n] += 0.15 * b / np.abs(b).max()
    return np.stack([x, x * 0.9], axis=1).astype(np.float32)


def test_similar_finds_the_other_bursts_not_the_beat():
    from aftertake_engine.similar import search

    # Between beats (a burst right on a drum's tail does not stand out: a known limit, see similar.py).
    times = [1.13, 3.61, 6.08, 8.59, 10.6]
    audio = _song_with_bursts(times)
    res = search(audio, SR, 1.13 + 0.02, 1.13 + 0.02)          # point placed 20 ms late
    assert 1.1 <= res["template"][0] <= 1.2
    found = [s["start"] for s in res["suggestions"]]
    hits = [k for k in times[1:] if any(abs(f - 0.02 - k) < 0.03 for f in found)]
    assert len(hits) == 4
    # the best ones are the bursts, not the beat
    assert all(any(abs(f - 0.02 - k) < 0.03 for k in times) for f in found[:4])
    assert all(isinstance(s["start"], float) and s["start"] == s["end"] for s in res["suggestions"])
    # an existing mark is not suggested again
    res2 = search(audio, SR, 1.15, 1.15, exclude=[(5.87, 5.87)])
    assert not any(abs(s["start"] - 0.02 - 5.87) < 0.06 for s in res2["suggestions"])


def test_similar_rejects_long_marks_and_silence():
    from aftertake_engine.similar import search

    audio = _song_with_bursts([])
    with pytest.raises(ProjectError):
        search(audio, SR, 1.0, 3.0)
    quiet = np.zeros((SR * 4, 2), np.float32)
    with pytest.raises(ProjectError):
        search(quiet, SR, 2.0, 2.0)


def test_find_similar_saves_suggestions_and_keeps_ids(project):
    from aftertake_engine import mcp_server
    from aftertake_engine.similar import find_similar

    times = [1.13, 3.61, 5.87]
    encode(_song_with_bursts(times, sec=6.0), project.audio_path, SR)
    write_json(project.root / "marks.json", {"schema_version": 1, "marks": [
        {"id": "m1", "start": 1.15, "end": 1.15, "kind": "noise", "note": ""},
        {"id": "m2", "start": 5.0, "end": 5.2, "kind": "noise", "note": ""}]})
    first = find_similar(project, "m1")
    assert first["mark_id"] == "m1" and first["algorithm"]
    assert any(abs(s["start"] - 3.63) < 0.03 for s in first["suggestions"])
    again = mcp_server.find_similar(str(project.root), "m1")
    assert [s["id"] for s in again["suggestions"]] == [s["id"] for s in first["suggestions"]]
    saved = json.loads((project.root / "suggestions.json").read_text(encoding="utf-8"))
    assert [x["mark_id"] for x in saved["searches"]] == ["m1"]
    with pytest.raises(Exception):
        find_similar(project, "nope")


def test_similar_ids_stay_with_their_place_and_never_repeat():
    from aftertake_engine.similar import assign_ids

    before = [{"id": "m@2002", "start": 2.002, "end": 2.002}]
    out = assign_ids("m", before, [{"start": 1.977, "end": 1.977, "score": 0.9},
                                   {"start": 2.026, "end": 2.026, "score": 0.8}])
    ids = [o["id"] for o in out]
    assert len(set(ids)) == 2 and ids.count("m@2002") == 1
    again = assign_ids("m", [{"id": "m@1000", "start": 1.0, "end": 1.0}],
                       [{"start": 1.0, "end": 1.0, "score": 0.9}, {"start": 1.0004, "end": 1.0004, "score": 0.5}])
    assert [o["id"] for o in again] == ["m@1000", "m@1000-1"]


def test_find_similar_keeps_marked_places_in_the_file(project):
    from aftertake_engine.similar import find_similar

    times = [1.13, 3.61, 5.37]
    encode(_song_with_bursts(times, sec=6.0), project.audio_path, SR)
    write_json(project.root / "marks.json", {"schema_version": 1, "marks": [
        {"id": "m1", "start": 1.15, "end": 1.15, "kind": "noise", "note": ""},
        {"id": "m2", "start": 3.63, "end": 3.63, "kind": "noise", "note": ""}]})
    shown = find_similar(project, "m1")
    assert not any(abs(s["start"] - 3.63) < 0.06 for s in shown["suggestions"])      # m2 is there already
    stored = json.loads((project.root / "suggestions.json").read_text(encoding="utf-8"))["searches"][0]["suggestions"]
    assert any(abs(s["start"] - 3.63) < 0.03 for s in stored)                        # back if m2 is deleted


def _tones(sec, freqs, amp=0.1):
    t = np.arange(int(sec * SR)) / SR
    x = sum(amp * np.sin(2 * np.pi * f * t) for f in freqs)
    return np.stack([x, x], axis=1).astype(np.float32)


def test_split_band_is_exact_and_separates():
    from aftertake_engine.bands import split_band

    x = _tones(1.0, [440]) + _tones(1.0, [4000]) + _noise(1.0) * 0.1
    band, rest = split_band(x, SR, 2000, 8000)
    assert np.allclose(band + rest, x, atol=1e-6)
    b4, _ = split_band(_tones(1.0, [4000]), SR, 2000, 8000)
    b440, _ = split_band(_tones(1.0, [440]), SR, 2000, 8000)
    assert np.sqrt((b4 ** 2).mean()) > 0.99 * 0.1 / np.sqrt(2)
    assert np.sqrt((b440 ** 2).mean()) < 1e-4


def test_band_only_candidate_changes_only_the_band(project):
    from aftertake_engine import mcp_server
    from aftertake_engine.bands import split_band

    encode(_tones(6.0, [440]) + _noise(6.0, seed=5) * 0.5, project.audio_path, SR)   # noise: a delay is measurable
    write_json(project.root / "marks.json", {"schema_version": 1, "marks": [
        {"id": "m1", "start": 2.0, "end": 3.0, "kind": "noise", "note": "", "fmin": 3000, "fmax": 8000},
        {"id": "m2", "start": 4.0, "end": 4.1, "kind": "noise", "note": ""}]})
    cut = mcp_server.extract_region(str(project.root), mark_id="m1")
    assert cut["band"] == [3000.0, 8000.0] and cut["band_path"].endswith(".wav")
    band = decode(__import__("pathlib").Path(cut["band_path"]), SR, 2)
    quieter = np.concatenate([np.zeros((1200, 2), np.float32), band * 0.25])   # a fix with a denoiser's delay
    f = project.root / "b.wav"
    encode(quieter, f, SR)
    item = mcp_server.add_candidate(str(project.root), str(f), "높은 소리 줄임", mark_id="m1",
                                    offset=cut["offset"], band_only=True)
    assert item["aligned_by_samples"] == 1200 and item["band"] == [3000.0, 8000.0]
    orig = decode(project.audio_path, SR, 2)
    out = decode(project.root / item["file"], SR, 2)
    mid = slice(int(2.2 * SR), int(2.8 * SR))
    low_o, _ = split_band(orig, SR, 20, 2000)            # well below the band and its 1/6-octave edge
    low_c, _ = split_band(out, SR, 20, 2000)
    assert np.allclose(low_c[mid], low_o[mid], atol=2e-4)                    # outside the band untouched
    ob, _ = split_band(orig, SR, 3500, 7000)
    cb, _ = split_band(out, SR, 3500, 7000)
    assert np.sqrt((cb[mid] ** 2).mean()) < 0.3 * np.sqrt((ob[mid] ** 2).mean())   # the band turned down
    assert item["melody"]["kept"] is not False
    same = mcp_server.add_candidate(str(project.root), cut["band_path"], "그대로", mark_id="m1",
                                    offset=cut["offset"], band_only=True, align=False)
    assert same["changed"] == []                                            # a no-op changes nothing
    loud = np.sign(_tones(6.0, [4000])) * 0.95                               # a square wave's band peaks above 1
    encode(loud, project.audio_path, SR)
    cut2 = mcp_server.extract_region(str(project.root), mark_id="m1")
    same2 = mcp_server.add_candidate(str(project.root), cut2["band_path"], "그대로", mark_id="m1",
                                     offset=cut2["offset"], band_only=True, align=False)
    assert same2["changed"] == []
    with pytest.raises(ProjectError):                                       # no band on m2
        C.add_candidate(project, f, "x", "m2", offset=4.0, band_only=True)


def test_similar_inside_a_band_ignores_sounds_outside_it():
    from aftertake_engine.similar import search

    times = [1.13, 3.61, 6.08, 8.59, 10.6]
    audio = _song_with_bursts(times)
    res = search(audio, SR, 1.15, 1.15, band=(3000.0, 10000.0))
    found = [s["start"] for s in res["suggestions"]]
    assert sum(any(abs(f - 0.02 - k) < 0.03 for f in found) for k in times[1:]) == 4
    assert all(any(abs(f - 0.02 - k) < 0.03 for k in times) for f in found[:4])


def test_default_cards_follow_the_mark_and_chains_are_checked():
    from aftertake_engine.chain import check_chain, default_chain, describe

    on = lambda ch: [c["kind"] for c in ch if c["on"]]
    assert on(default_chain({"start": 1, "end": 1, "kind": "noise", "amount": "hard"})) == ["declick"]
    hard = {c["kind"]: c for c in default_chain({"start": 1, "end": 1, "kind": "noise", "amount": "hard"})}
    assert hard["declick"]["amount"] == 0.8 and hard["denoise"]["amount"] == 0.48   # declick full, denoise gentler
    assert hard["attenuate"]["amount"] == 0.8 and not hard["attenuate"]["on"]       # 기준만큼 줄이기 starts off
    assert on(default_chain({"start": 1, "end": 3, "kind": "noise"})) == ["denoise"]
    assert on(default_chain({"start": 1, "end": 3, "kind": "noise", "fmin": 3000, "fmax": 8000})) == ["deshimmer", "eq"]
    assert on(default_chain({"start": 1, "end": 1, "kind": "noise", "fmin": 3000, "fmax": 8000})) == ["declick"]
    assert on(default_chain({"start": 1, "end": 3, "kind": "melody"})) == []
    assert [c["kind"] for c in check_chain([{"kind": "eq"}, {"kind": "declick", "amount": 0.2}])] == ["declick", "eq"]
    for bad in ([{"kind": "reverb"}], [{"kind": "eq", "amount": 2}], [{"kind": "eq"}, {"kind": "eq"}]):
        with pytest.raises(ProjectError):
            check_chain(bad)
    assert describe([{"kind": "declick", "on": True, "amount": 0.5}, {"kind": "eq", "on": False, "amount": 1}]) == "클릭 50"


def test_declick_card_takes_out_the_burst_and_leaves_the_beat():
    from aftertake_engine.chain import process

    times = [1.13, 3.61]
    dirty = _song_with_bursts(times, sec=5.0)
    clean = _song_with_bursts([], sec=5.0)
    a, b = int(0.13 * SR), int(2.13 * SR)                       # 1 s each side of the burst at 1.13
    x, c = dirty[a:b], clean[a:b]
    y = process(x, SR, [{"kind": "declick", "on": True, "amount": 0.5}], focus=(1.0, 1.0))
    burst = slice(int(1.0 * SR), int(1.05 * SR))
    rms = lambda v: float(np.sqrt((v ** 2).mean()))
    assert rms(y[burst] - c[burst]) < 0.35 * rms(x[burst] - c[burst])
    away = np.r_[0:int(0.8 * SR), int(1.25 * SR):len(x)]       # the beat elsewhere is untouched
    assert rms(y[away] - x[away]) < 1e-4


def test_tonal_card_notches_a_whine_but_not_a_held_note():
    from aftertake_engine.chain import process

    whine = _tones(4.0, [3150], amp=0.05) + _noise(4.0) * 0.05
    y = process(whine, SR, [{"kind": "tonal", "on": True, "amount": 1.0}])   # 12 dB
    spec = lambda v: np.abs(np.fft.rfft(v[SR:3 * SR, 0]))
    k = int(3150 * 2)                                           # 2 s of audio: 0.5 Hz per bin
    assert spec(y)[k - 4:k + 5].max() < 0.3 * spec(whine)[k - 4:k + 5].max()
    note = _tones(4.0, [440], amp=0.2) + _noise(4.0) * 0.02     # a held sung note is left alone
    y2 = process(note, SR, [{"kind": "tonal", "on": True, "amount": 0.8}])
    assert np.allclose(y2, note, atol=1e-4)


def test_render_replaces_the_users_card_candidate_and_keeps_drafts(project):
    from aftertake_engine import mcp_server
    from aftertake_engine.chain import render

    encode(_song_with_bursts([1.13, 3.61], sec=6.0), project.audio_path, SR)
    write_json(project.root / "marks.json", {"schema_version": 1, "marks": [
        {"id": "m1", "start": 1.15, "end": 1.15, "kind": "noise", "amount": "normal", "note": "",
         "chain": [{"kind": "declick", "on": True, "amount": 0.4}]}]})
    first = render(project, "m1")
    assert first["id"] == "cards-m1" and first["cards"] and first["chain"][0]["amount"] == 0.4
    assert first["note"] == "클릭 40" and first["melody"]["kept"] is not False
    second = render(project, "m1", [{"kind": "declick", "on": True, "amount": 0.9}])
    assert second["id"] == "cards-m1" and second["number"] == first["number"] and second["file"] != first["file"]
    assert not (project.root / first["file"]).exists()
    draft = mcp_server.render_chain(str(project.root), "m1", [{"kind": "declick", "on": True, "amount": 0.5}],
                                    "AI 초안: 칙 줄임")
    assert draft["id"] != "cards-m1" and draft["cards"] is False and draft["label"] == "AI 초안: 칙 줄임"
    ids = [c["id"] for c in json.loads((project.root / "candidates.json").read_text(encoding="utf-8"))["candidates"]]
    assert ids.count("cards-m1") == 1 and len(ids) == 2
    gone = render(project, "m1", [{"kind": "eq", "on": False, "amount": 0.5}])   # all off: the card sound goes
    assert gone["removed"]
    ids = [c["id"] for c in json.loads((project.root / "candidates.json").read_text(encoding="utf-8"))["candidates"]]
    assert ids == [draft["id"]] and not (project.root / second["file"]).exists()
    with pytest.raises(Exception):                              # an AI draft with nothing on is an error
        mcp_server.render_chain(str(project.root), "m1", [{"kind": "eq", "on": False, "amount": 0.5}])


def test_denoise_card_stays_aligned_on_opposite_phase_stereo():
    from aftertake_engine.chain import process

    n = _noise(3.0, ch=1)[:, 0]
    x = np.stack([n, -n], axis=1)                                   # a part only in the sides
    y = process(x, SR, [{"kind": "denoise", "on": True, "amount": 0.3}])
    lag = int(np.argmax(np.correlate(y[SR:SR + 4800, 0], x[SR - 2400:SR + 7200, 0], "valid")))
    assert abs(lag - 2400) <= 2                                     # no leftover delay


# --- 곡 전체 점검 -----------------------------------------------------------------------------------------

def _song_project(tmp_path, audio, lines=None, name="c"):
    root = tmp_path / name
    encode(audio.astype(np.float32), root / "audio.wav", SR)
    write_json(root / "project.json", {"schema_version": 1, "title": "t", "slug": name, "audio": "audio.wav",
                                       "sample_rate": SR, "channels": 2, "duration": len(audio) / SR,
                                       "source": {"song_dir": "/x", "audio": "audio.wav", "imported_at": ""}})
    write_json(root / "marks.json", {"schema_version": 1, "marks": []})
    write_json(root / "lyrics.json", {"lines": lines or []})
    return Project(root)


def _fade_out(a, sec=1.0):
    a = a.copy()
    n = int(sec * SR)
    a[-n:] *= np.linspace(1, 0, n)[:, None]
    return a


def test_checkup_clean_noise_finds_nothing(tmp_path):
    from aftertake_engine.checkup import checkup
    p = _song_project(tmp_path, _fade_out(_noise(40.0, seed=4)))
    r = checkup(p)
    assert r["findings"] == []
    assert {c["check"] for c in r["checks"]} >= {"clipping", "stereo", "resonance", "ending"}
    assert (p.root / "checkup.json").exists()


def test_checkup_finds_planted_problems(tmp_path):
    from aftertake_engine.checkup import checkup
    t = np.arange(int(60 * SR)) / SR
    a = _noise(60.0, seed=5) * 0.5
    a += (0.02 * np.sin(2 * np.pi * 3100 * t))[:, None]                     # a ring through the whole song
    lo = 0.3 * np.sin(2 * np.pi * 60 * t[: 2 * SR])                         # 2 s of bass, left and right opposite
    a[20 * SR:22 * SR, 0] += lo
    a[20 * SR:22 * SR, 1] -= lo
    a[40 * SR:40 * SR + 10] = 1.0                                           # a flat top at full scale
    r = checkup(_song_project(tmp_path, a))                                 # ends while still sounding
    found = {d["check"]: d for d in r["findings"]}
    assert abs((found["resonance"]["fmin"] + found["resonance"]["fmax"]) / 2 - 3100) < 20
    assert found["resonance"]["chain"][0]["kind"] == "tonal"
    assert 19.5 < found["stereo"]["start"] < 20.5 and found["stereo"]["fmax"] == 120
    assert 39.9 < found["clipping"]["start"] < 40.1
    assert found["ending"]["kind"] == "ending"


def test_checkup_pitch_finds_steady_off_notes_only(project):
    from aftertake_engine.checkup import check_pitch, checkup

    assert check_pitch(project, [], 0.0) is None                            # no pitch line: not measured
    hop, notes, contour = 0.01, [], [None] * 600
    rng = np.random.default_rng(3)

    def sing(s, e, pitch, line):
        notes.append({"s": s, "e": e, "pitch": pitch})
        for i in range(int(s / hop), int(e / hop)):
            contour[i] = line(i * hop)

    for k in range(8):                                                      # the song's own tuning: +15 cents
        sing(0.3 * k, 0.3 * k + 0.25, 64, lambda t: 64.15 + rng.normal(0, 0.03))
    sing(2.6, 2.9, 64, lambda t: 63.6)                                      # steady, 55 cents under the tuning
    sing(3.0, 3.4, 64, lambda t: 63.5 + 0.8 * np.sin(2 * np.pi * 6 * t))    # wide vibrato: expression
    sing(3.5, 3.8, 64, lambda t: 62.8)                                      # 130 cents: the note read wrong
    sing(4.0, 4.1, 64, lambda t: 63.4)                                      # too short to judge
    write_json(project.root / "melody.json", {"schema_version": 1, "hop": hop, "tracks": [
        {"part": "vocals", "name": "보컬", "source": "suno", "notes": notes, "contour": contour}]})
    r = checkup(project)
    (f,) = [f for f in r["findings"] if f["check"] == "pitch"]
    assert (f["start"], f["end"]) == (2.59, 2.94)                            # the note's span, as a picked note
    assert f["pitch"] == 64 and f["pitch_part"] == "vocals" and f["kind"] == "melody"
    assert 50 <= f["score"] <= 60 and "낮" in f["title"] and "E4" in f["detail"]
    assert {"check": "pitch", "name": "음정", "found": 1, "ran": True} in r["checks"]
    assert "센트 높게 불려서" in f["detail"]                                # the song's +15 cents, taken off
    assert f["msg"]["key"] == "pitch.low" and f["msg"]["args"]["note"] == "E4" and 13 <= f["msg"]["args"]["tuning"] <= 17
    # a pitch line with no clear frames: not measured, rather than "found nothing"
    write_json(project.root / "melody.json", {"schema_version": 1, "hop": hop, "tracks": [
        {"part": "vocals", "name": "보컬", "source": "suno", "notes": notes, "contour": [None] * 600}]})
    assert check_pitch(project, [], 0.0) is None
    # a note running past the end of the song is cut to the song
    late = [{"s": 5.5, "e": 6.5, "pitch": 64}] + [{"s": 0.3 * k, "e": 0.3 * k + 0.25, "pitch": 64} for k in range(8)]
    line = [64.0] * 600 + [None] * 100
    for i in range(550, 650):
        line[i] = 63.4
    write_json(project.root / "melody.json", {"schema_version": 1, "hop": hop, "tracks": [
        {"part": "vocals", "name": "보컬", "source": "suno", "notes": late, "contour": line}]})
    (g,) = check_pitch(project, [], 0.0)
    assert g["start"] == 5.49 and g["end"] == 6.0


def test_checkup_level_compares_sections_of_the_same_kind(tmp_path):
    from aftertake_engine.checkup import checkup
    a = _fade_out(_noise(40.0, seed=6))
    a[25 * SR:35 * SR] *= 2.5                                               # 2절 ~8 dB louder than 1절
    a[12 * SR:20 * SR] *= 2.5                                               # a louder 후렴 is style: alone, no peer
    def line(text, s, e, sec):
        return {"text": text, "start": s, "end": e, "section": sec, "words": [{"w": text, "s": s, "e": e, "est": False}]}
    lines = [line("가", 2, 9, "1절"), line("나", 12, 19, "후렴"), line("다", 26, 34, "2절")]
    r = checkup(_song_project(tmp_path, a, lines))
    levels = [d for d in r["findings"] if d["check"] == "level"]
    assert levels and all("절" in d["title"] for d in levels)
    assert any(25 < d["start"] < 27 and "큰" in d["title"] for d in levels)


def test_checkup_sibilance_only_on_sibilant_syllables(tmp_path):
    from aftertake_engine.checkup import checkup
    rng = np.random.default_rng(7)
    a = np.zeros((int(30 * SR), 2))
    lines, words = [], []
    for k in range(12):
        s = 1.0 + 2.2 * k
        n = int(0.5 * SR)
        t = np.arange(n) / SR
        a[int(s * SR):int(s * SR) + n] += (0.2 * np.sin(2 * np.pi * 1500 * t))[:, None]      # the vowel body
        hiss = rng.standard_normal(int(0.08 * SR))
        hiss = np.diff(np.diff(hiss, prepend=0), prepend=0)                                 # tilted up: mostly highs
        level = 0.4 if k == 5 else 0.04                                                     # one harsh 'ㅅ'
        a[int(s * SR):int(s * SR) + len(hiss)] += (level * hiss)[:, None]
        w = "사" if k % 2 == 0 or k == 5 else "가"
        words.append({"w": w, "s": s, "e": s + 0.5, "est": False})
    a[int((1 + 2.2 * 6) * SR):int((1 + 2.2 * 6) * SR) + int(0.08 * SR)] *= 10              # loud, but 'ㄱ': not sibilant
    lines = [{"text": " ".join(w["w"] for w in words), "start": 1, "end": 28, "words": words}]
    r = checkup(_song_project(tmp_path, a, lines))
    sib = [d for d in r["findings"] if d["check"] == "sibilance"]
    assert len(sib) == 1 and abs(sib[0]["start"] - (1 + 2.2 * 5 - 0.03)) < 0.01
    assert sib[0]["chain"] == [{"kind": "deess", "on": True, "amount": 0.4}]


def test_deess_card_cuts_only_the_jump_at_the_mark():
    from aftertake_engine.bands import split_band
    from aftertake_engine.chain import deess
    rng = np.random.default_rng(8)
    t = np.arange(4 * SR) / SR
    x = np.stack([0.2 * np.sin(2 * np.pi * 1500 * t)] * 2, axis=1)
    burst = np.diff(rng.standard_normal(int(0.08 * SR)), prepend=0) * 0.3
    x[2 * SR:2 * SR + len(burst)] += burst[:, None]
    x[3 * SR:3 * SR + len(burst)] += burst[:, None]                         # same burst outside the focus
    y = deess(x.astype(np.float32), SR, 0.5, focus=(2.0, 2.1))
    hb, _ = split_band(x, SR, 5000, 10000)
    hy, _ = split_band(y, SR, 5000, 10000)
    def lv(z, a, b): return 10 * np.log10((z[int(a * SR):int(b * SR)] ** 2).mean() + 1e-15)
    assert lv(hy, 2.0, 2.08) - lv(hb, 2.0, 2.08) < -2                         # the marked burst came down
    assert abs(lv(hy, 3.0, 3.08) - lv(hb, 3.0, 3.08)) < 0.1                   # the other one did not


# -- stems ------------------------------------------------------------------------------------------
def _bandnoise(n, lo, hi, seed):
    from aftertake_engine.bands import split_band
    rng = np.random.default_rng(seed)
    b, _ = split_band(rng.standard_normal((n, 2)), SR, lo, hi)
    return b / (np.abs(b).max() + 1e-9)


def _song(sec, seed=0, s_at=()):
    """A tiny song: sung syllables (a harmonic tone that comes and goes) and a beat (a low thump and a
    hi-hat every half second). `s_at`: times (s) of an ㅅ burst in the voice."""
    rng = np.random.default_rng(seed)
    n = int(sec * SR)
    voc, inst = np.zeros((n, 2)), np.zeros((n, 2))
    t0 = 0.3
    while t0 < sec - 0.8:
        L = int(rng.uniform(0.25, 0.6) * SR)
        f = 220 * 2 ** (rng.integers(0, 8) / 12)
        env = np.sin(np.linspace(0, np.pi, L)) ** 0.5 * rng.uniform(0.5, 1)
        k = np.arange(L) / SR
        for h in (1, 2, 3, 4):
            voc[int(t0 * SR):int(t0 * SR) + L] += (0.12 / h * np.sin(2 * np.pi * f * h * k) * env)[:, None]
        t0 += L / SR + rng.uniform(0.05, 0.3)
    for t in s_at:
        b = _bandnoise(int(0.08 * SR), 5000, 7500, int(t * 10)) * 0.3
        voc[int(t * SR):int(t * SR) + len(b)] += b
    for k in range(int(sec / 0.5)):
        a, L = int(k * 0.5 * SR), int(0.12 * SR)
        if a + L >= n:
            break
        inst[a:a + L] += (np.exp(-np.arange(L) / SR * 30) * np.sin(2 * np.pi * 55 * np.arange(L) / SR) * 0.5)[:, None]
        h = _bandnoise(int(0.05 * SR), 7500, 10000, seed * 1000 + k) * 0.15
        inst[a + int(0.25 * SR):a + int(0.25 * SR) + len(h)] += h
    return voc.astype(np.float32), inst.astype(np.float32)


def _stem_project(tmp_path, mix, stems):
    """A project whose original is `mix`, plus raw stem files {name: audio} in tmp_path/raw."""
    root = tmp_path / "s"
    encode(mix.astype(np.float32), root / "audio.wav", SR, float32=True)
    write_json(root / "project.json", {"schema_version": 1, "title": "t", "slug": "s", "audio": "audio.wav",
                                       "sample_rate": SR, "channels": 2, "duration": len(mix) / SR,
                                       "source": {"song_dir": "/x", "audio": "audio.wav", "imported_at": ""}})
    write_json(root / "lyrics.json", {"lines": []})
    raw = tmp_path / "raw"
    for name, x in stems.items():
        encode(x.astype(np.float32), raw / f"{name}.wav", SR, float32=True)
    return Project(root), raw


def _mark(t0, t1, stem=None, cards=("deess",)):
    m = {"id": "m1", "start": t0, "end": t1, "kind": "noise", "note": "",
         "chain": [{"kind": k, "on": True, "amount": 1.0} for k in cards]}
    if stem:
        m["stem"] = stem
    return m


def test_import_stems_lines_up_levels_and_picks_the_take(tmp_path):
    from aftertake_engine.stems import import_stems
    voc, inst = _song(30, seed=1)
    mix = voc + inst
    n = len(mix)
    late = np.concatenate([np.zeros((300, 2), np.float32), voc * 0.5])[:n]     # 300 samples late, 6 dB down
    other, _ = _song(30, seed=9)                                               # a take that is another performance
    p, raw = _stem_project(tmp_path, mix, {"vocals-1": other, "vocals-2": late, "instrumental-1": inst,
                                           "brass-1": _noise(30, seed=14) * 1e-4})
    data = import_stems(p, raw, log=lambda *_: None)
    parts = {q["part"]: q for q in data["parts"]}
    v = parts["vocals"]
    assert v["take"] == 2 and v["fix"] and abs(v["gain"] - 2.0) < 0.05
    assert v["pieces"] == [{"start": 0.0, "end": 30.0, "lag": 300}]
    assert [t["take"] for t in v["takes"]] == [1, 2] and not v["takes"][0]["fix"]
    assert parts["brass"].get("silent") and "file" not in parts["brass"]
    assert data["leftover_db"] < -30                                          # vocals + instrumental = the mix
    got = decode(p.root / v["file"], SR, 2)
    assert np.allclose(got[1000:-1000], voc[1000:-1000], atol=2e-3)            # shifted and level-matched


def test_time_map_finds_a_stretch_made_apart():
    from aftertake_engine.stems import apply_map, time_map
    voc, inst = _song(40, seed=2)
    mix = voc + inst
    stem = voc.copy()
    a, b, lag = 12 * SR, 25 * SR, 2257                                          # 12-25 s runs 47 ms late
    stem[a:b] = np.concatenate([np.zeros((lag, 2), np.float32), voc[a:b - lag]])
    pieces = time_map(mix, stem, SR, (300, 4000))
    assert [p["lag"] for p in pieces] == [0, lag, 0]
    assert abs(pieces[1]["start"] - 12) <= 0.5 and abs(pieces[1]["end"] - 25) <= 0.5
    fixed = apply_map(stem, pieces, len(mix), SR)
    mid = slice(14 * SR, 23 * SR)
    assert np.allclose(fixed[mid], voc[mid], atol=1e-5)
    # pieces that all keep the stem where it is give the stem back, seams included
    same = apply_map(stem, [{**q, "lag": 0} for q in pieces], len(mix), SR)
    assert np.allclose(same, stem, atol=1e-6)


def test_guided_fix_follows_stem_gains_not_its_phase():
    from aftertake_engine.chain import _istft, _stft
    from aftertake_engine.stems import guided
    n = 2 * SR
    voc = _bandnoise(n, 5000, 7000, 21) * 0.3
    hat = _bandnoise(n, 8000, 10000, 22) * 0.3
    mix = (voc + hat).astype(np.float32)
    # the stem has the vocal's spectrum but scrambled phase (a generative stem need not match the waveform)
    spec, win, n_out, n_pad = _stft(voc, 1024, 256)
    rng = np.random.default_rng(3)
    xs = _istft(np.abs(spec) * np.exp(2j * np.pi * rng.random(spec.shape)), win, n_out, n_pad, 1024, 256)
    assert np.array_equal(guided(mix, xs, xs.copy(), SR), mix)                # no change in, no change out
    y = guided(mix, xs, xs * 0.5, SR, others=hat)                            # the fix halves the stem
    from aftertake_engine.bands import split_band
    def lv(z, lo, hi):
        b, _ = split_band(z[SR // 4:-SR // 4], SR, lo, hi)
        return 10 * np.log10((b.astype(np.float64) ** 2).mean() + 1e-20)
    assert lv(y, 5200, 6800) - lv(mix, 5200, 6800) < -4                       # the vocal's band came down
    assert abs(lv(y, 8200, 9800) - lv(mix, 8200, 9800)) < 0.5                 # the hi-hat did not move
    deep = guided(mix, xs, xs * 0.0, SR, others=hat)                         # a cut to nothing stops at -12 dB
    assert lv(deep, 5200, 6800) - lv(mix, 5200, 6800) > -13


def test_render_on_vocal_stem_spares_the_hihat(tmp_path):
    from aftertake_engine.bands import split_band
    from aftertake_engine.chain import render
    from aftertake_engine.stems import import_stems
    voc, inst = _song(8, seed=3, s_at=(3.25,))                                 # an ㅅ right on a hi-hat (every .5 s +.25)
    mix = voc + inst
    p, raw = _stem_project(tmp_path, mix, {"vocals": voc, "instrumental": inst})
    import_stems(p, raw, log=lambda *_: None)
    def level(z, lo, hi):
        b, _ = split_band(z, SR, lo, hi)
        seg = b[int(3.25 * SR):int(3.30 * SR)].astype(np.float64)
        return 10 * np.log10((seg ** 2).mean() + 1e-20)
    out = {}
    for stem in (None, "vocals"):
        write_json(p.root / "marks.json", {"schema_version": 1, "marks": [_mark(3.25, 3.33, stem)]})
        item = render(p, "m1")
        out[stem] = decode(p.root / item["file"], SR, 2)
    item_v = item
    assert item_v["stem"]["part"] == "vocals" and item_v["stem"]["ok"] and item_v["note"].startswith("보컬에만")
    y = out["vocals"]
    assert level(y, 5200, 7200) - level(mix, 5200, 7200) < -3                 # the ㅅ came down
    assert abs(level(y, 8600, 9800) - level(mix, 8600, 9800)) < 1.0           # the hi-hat stayed
    assert level(out[None], 8600, 9800) - level(mix, 8600, 9800) < -2         # a whole-song de-ess takes it too
    far = slice(0, int(2 * SR))
    assert np.allclose(y[far], mix[far], atol=1e-4)                           # nothing away from the mark


def test_render_on_stem_refuses_a_sound_only_the_stem_has(tmp_path):
    from aftertake_engine.chain import render
    from aftertake_engine.stems import import_stems
    voc, inst = _song(8, seed=4)
    stem_only, _ = _song(8, seed=4, s_at=(3.6,))                              # the stem has an ㅅ the song lacks
    p, raw = _stem_project(tmp_path, voc + inst, {"vocals": stem_only, "instrumental": inst})
    import_stems(p, raw, log=lambda *_: None)
    write_json(p.root / "marks.json", {"schema_version": 1, "marks": [_mark(3.6, 3.68, "vocals")]})
    with pytest.raises(ProjectError, match="어긋나요"):
        render(p, "m1")
    assert p.candidates == []


# --- 음표 (melody.json) ---

def _sung(seq, sec, vibrato=0.3):
    """A sung line: harmonic tones at MIDI pitches [(start, end, pitch)], with vibrato (semitones)."""
    x = np.zeros(int(sec * SR))
    for s, e, p in seq:
        t = np.arange(int((e - s) * SR)) / SR
        f = 440 * 2 ** ((p - 69) / 12) * 2 ** (vibrato / 12 * np.sin(2 * np.pi * 5.5 * t))
        ph = 2 * np.pi * np.cumsum(f) / SR
        y = sum(np.sin(k * ph) / k for k in range(1, 8))
        env = np.minimum(1, np.minimum(t / 0.03, (e - s - t) / 0.05))
        x[int(s * SR):int(s * SR) + len(y)] += 0.3 * y * env
    return x + 0.003 * np.random.default_rng(0).standard_normal(len(x))


def test_melody_finds_sung_notes_and_repeated_ones():
    from aftertake_engine.melody import track
    # E4 twice with a short gap, then a held G4 and an octave-and-more leap down and up
    seq = [(0.2, 0.6, 60), (0.6, 1.0, 62), (1.0, 1.5, 64), (1.6, 2.0, 64), (2.0, 2.8, 67), (3.0, 3.4, 55),
           (3.4, 4.0, 79)]
    got = track(_sung(seq, 4.5), SR, "vocals")["notes"]
    assert [n["pitch"] for n in got] == [p for *_, p in seq]
    for n, (s, e, _) in zip(got, seq):
        assert abs(n["s"] - s) < 0.05 and abs(n["e"] - e) < 0.05
        assert abs(n["cents"]) < 15


def _smf(tracks, div=480, tempo=None):
    """A format-1 MIDI file: tracks are lists of (tick, bytes) events; tempo [(tick, us per quarter)]."""
    def vlq(v):
        out = [v & 0x7F]
        v >>= 7
        while v:
            out.insert(0, 0x80 | (v & 0x7F))
            v >>= 7
        return bytes(out)

    def chunk(evs):
        body, last = b"", 0
        for t, ev in sorted(evs, key=lambda e: e[0]):
            body += vlq(t - last) + ev
            last = t
        body += b"\x00\xff\x2f\x00"
        return b"MTrk" + len(body).to_bytes(4, "big") + body

    first = [(t, b"\xff\x51\x03" + us.to_bytes(3, "big")) for t, us in (tempo or [])]
    data = b"MThd" + (6).to_bytes(4, "big") + (1).to_bytes(2, "big") + (len(tracks) + 1).to_bytes(2, "big") \
        + div.to_bytes(2, "big") + chunk(first)
    return data + b"".join(chunk(t) for t in tracks)


def test_midi_reader_follows_tempo_changes_and_running_status(tmp_path):
    from aftertake_engine import midi
    # 120 bpm, then 60 bpm from beat 2: a quarter is 0.5 s, then 1 s
    notes = [(0, b"\x90\x3c\x64"), (480, b"\x3c\x00"),            # running status: note on with vel 0 = off
             (960, b"\x90\x40\x50"), (1440, b"\x80\x40\x00")]
    drums = [(0, b"\x99\x24\x64"), (240, b"\x89\x24\x00")]
    f = tmp_path / "a.mid"
    f.write_bytes(_smf([notes, drums], tempo=[(0, 500000), (960, 1000000)]))
    tr = midi.read(f)
    assert len(tr) == 2 and tr[1]["is_drum"] and not tr[0]["is_drum"]
    a, b = tr[0]["notes"]
    assert (a["pitch"], a["s"], a["e"]) == (60, 0.0, 0.5)
    assert (b["pitch"], b["s"], b["e"]) == (64, 1.0, 2.0) and b["vel"] == 0x50
    # a note left sounding when the track ends lasts to the end
    hang = tmp_path / "c.mid"
    hang.write_bytes(_smf([[(0, b"\x90\x3c\x64"), (960, b"\x90\x3e\x64"), (960, b"\x80\x3e\x00")]]))
    (n,) = [x for x in midi.read(hang)[0]["notes"] if x["pitch"] == 60]
    assert (n["s"], n["e"]) == (0.0, 1.0)
    bad = tmp_path / "b.mid"
    bad.write_bytes(b"RIFF....")
    with pytest.raises(midi.MidiError):
        midi.read(bad)


def test_midi_notes_move_with_the_stem_alignment():
    from aftertake_engine.melody import to_song_time
    pieces = [{"start": 0.0, "end": 10.0, "lag": 0}, {"start": 10.0, "end": 20.0, "lag": 2400}]
    assert to_song_time(5.0, pieces, 48000) == 5.0
    # the stem ran 50 ms late there: its 15.05 s is the song's 15.0 s
    assert abs(to_song_time(15.05, pieces, 48000) - 15.0) < 1e-9


def test_import_stems_writes_notes_and_import_midi_replaces_them(tmp_path):
    from aftertake_engine.melody import import_midi
    from aftertake_engine.stems import import_stems
    seq = [(0.5 + 0.6 * k, 0.5 + 0.6 * k + 0.5, 57 + (k * 5) % 12) for k in range(15)]
    v = _sung(seq, 10.0)
    voc = np.stack([v, v], axis=1)
    inst = _noise(10, seed=3) * 0.02
    p, raw = _stem_project(tmp_path, voc + inst, {"vocals-1": voc, "drums-1": inst})
    import_stems(p, raw, log=lambda *_: None)
    mel = read_json(p.root / "melody.json")
    assert [t["part"] for t in mel["tracks"]] == ["vocals"]            # drums have no notes to show
    t = mel["tracks"][0]
    assert t["source"] == "pitch" and [n["pitch"] for n in t["notes"]] == [q for *_, q in seq]
    assert len(t["contour"]) >= int(10 / mel["hop"])

    folder = tmp_path / "mid"
    folder.mkdir()
    (folder / "vocals.mid").write_bytes(_smf([[(0, b"\x90\x45\x64"), (480, b"\x80\x45\x00")]]))
    mel = import_midi(p, folder, log=lambda *_: None)
    t = mel["tracks"][0]
    assert t["source"] == "suno" and [(n["pitch"], n["s"], n["e"]) for n in t["notes"]] == [(69, 0.0, 0.5)]
    assert "contour" in t                                              # the sung line still shows

    (folder / "piano.mid").write_bytes((folder / "vocals.mid").read_bytes())
    with pytest.raises(ProjectError, match="악기"):
        import_midi(p, folder, log=lambda *_: None)
    (folder / "piano.mid").unlink()
    (folder / "bass.mid").write_bytes((folder / "vocals.mid").read_bytes())
    with pytest.raises(ProjectError, match="bass"):
        import_midi(p, folder, log=lambda *_: None)

    # new stems make the transcription stale: it is dropped and the notes are measured again
    import_stems(p, raw, log=lambda *_: None)
    assert not list((p.root / "midi").glob("*.mid"))
    assert read_json(p.root / "melody.json")["tracks"][0]["source"] == "pitch"


def test_a_quiet_part_is_not_lifted_to_the_loud_parts_level(tmp_path):
    from aftertake_engine.stems import GAIN_LIMIT, import_stems
    voc, inst = _song(20, seed=4)
    loud = _bandnoise(len(voc), 300, 4000, 30) * 0.3              # a loud guitar that is always there
    quiet = _bandnoise(len(voc), 300, 4000, 31) * 0.01            # a faint pad under it
    other = _bandnoise(len(voc), 300, 4000, 32) * 0.01            # Suno's version of it: same level, not the same wave
    p, raw = _stem_project(tmp_path, voc + inst + loud + quiet, {"vocals-1": voc, "synth-1": other})
    data = import_stems(p, raw, log=lambda *_: None)
    synth = next(q for q in data["parts"] if q["part"] == "synth")
    assert synth["gain"] <= GAIN_LIMIT
    assert data["leftover_db"] < 0                               # the parts together are not louder than the song


def test_messages_follow_the_apps_language(monkeypatch):
    from aftertake_engine.messages import TABLE, lang, t

    monkeypatch.delenv("AFTERTAKE_LANG", raising=False)
    assert t("마커가 없어요: {id}", id="m1") == "마커가 없어요: m1"           # the AI and the CLI: Korean
    monkeypatch.setenv("AFTERTAKE_LANG", "en")
    assert t("마커가 없어요: {id}", id="m1") == "No such marker: m1"
    monkeypatch.setenv("AFTERTAKE_LANG", "zh-Hans-CN")
    assert lang() == "zh-Hans"
    monkeypatch.setenv("AFTERTAKE_LANG", "fr")
    assert lang() == "ko"
    monkeypatch.setenv("AFTERTAKE_LANG", "ja")
    assert t("처음 보는 문장") == "처음 보는 문장"                                     # not in the table: as is
    for ko, tr in TABLE.items():                                                     # every language, same fields
        fields = sorted(re.findall(r"{(\w+)}", ko))
        for code in ("en", "ja", "zh-Hans"):
            assert sorted(re.findall(r"{(\w+)}", tr[code])) == fields, (ko, code)


def _chord(notes, sec=1.2):
    """Several harmonic tones held together (a chord), stereo."""
    t = np.arange(int(sec * SR)) / SR
    x = sum(sum(np.sin(2 * np.pi * 440.0 * 2 ** ((n - 69) / 12) * k * t) / k for k in range(1, 6)) * 0.12
            for n in notes)
    return np.stack([x, x], 1).astype(np.float32)


def test_melody_check_tells_a_removed_sound_from_moved_notes():
    from aftertake_engine.checks import melody_check
    whole = [[0.0, 1.2]]
    full = _chord([60, 64, 67, 71])
    taken = melody_check(full, _chord([60, 64]), SR, whole)       # the fix took two notes out
    assert taken["kept"] is True and taken["differs"] == [] and taken["removed"]
    added = melody_check(_chord([60, 64]), full, SR, whole)       # the fix brought two notes in
    assert added["kept"] is False and added["differs"] and added["removed"] == []
    moved = melody_check(full, _chord([61, 65, 68, 72]), SR, whole)   # every note a semitone up
    assert moved["kept"] is False and moved["removed"] == []
    swapped = melody_check(full, _chord([60, 64, 66]), SR, whole)     # two notes out, a new one in
    assert swapped["kept"] is False
    quieter = melody_check(full, _chord([60, 64, 68, 71]) * 0.5, SR, whole)   # a note moved and 6 dB down
    assert quieter["kept"] is False and quieter["removed"] == []
    assert taken["similarity"] is None or taken["similarity"] > 0.85   # the removed run is not "low similarity"
    long = _chord([60, 64, 67, 71], sec=2.0)
    faint = melody_check(long, _chord([61, 65, 68, 72], sec=2.0) * 0.2, SR, [[0.0, 2.0]])   # moved and 14 dB down
    assert faint["kept"] is False and faint["removed"] == []
    later = _chord([60, 64], sec=2.0)
    k = int(1.7 * SR)
    later[k:] = _chord([61, 65], sec=2.0)[k:]                   # two notes out, then the rest moved for 0.3 s
    mixed = melody_check(long, later, SR, [[0.0, 2.0]])
    assert mixed["kept"] is False and mixed["differs"][0][0] > 1.5 and mixed["removed"][0][0] == 0.0


def test_seam_check_finds_a_step_without_crossfade():
    from aftertake_engine.checks import seam_check
    rng = np.random.default_rng(5)
    music = (_melody([60, 64, 67, 72] * 2) + rng.standard_normal((int(3.2 * SR), 1)).astype(np.float32) * 0.02)
    a, b = int(1.1 * SR), int(2.1 * SR)                         # mid-note (notes start every 0.4 s)
    hard = music.copy()
    hard[a:b] *= 0.4                                              # 8 dB down with no fades
    seams = seam_check(music, hard, SR, [[1.1, 2.1]])
    assert any(s["kind"] == "jump" and abs(s["at"] - 2.1) < 0.02 and s["db"] >= 1.6 for s in seams)
    assert any(s["kind"] == "drop" and abs(s["at"] - 1.1) < 0.02 for s in seams)
    assert all(type(s["at"]) is float and type(s["db"]) is float for s in seams)
    soft = music.copy()
    depth = np.ones(b - a, np.float32)
    k = int(0.05 * SR)
    depth[:k] = np.linspace(0, 1, k)
    depth[-k:] = np.linspace(1, 0, k)
    soft[a:b] *= (1 - 0.6 * depth)[:, None]                       # the same, with 50 ms fades
    assert seam_check(music, soft, SR, [[1.1, 2.1]]) == []
    assert seam_check(music, music, SR, []) == []


def test_add_candidate_reports_seams_and_check_candidates_fills_them(project):
    orig = decode(project.audio_path, SR, 2)
    f = project.root / "full.wav"
    step = orig.copy()
    step[int(2.0 * SR):int(3.0 * SR)] *= 0.3                      # a hard 10 dB step in the hiss
    encode(step, f, SR)
    item = C.add_candidate(project, f, "단차", align=False)
    assert item["seams"] and item["melody"]["removed"] == [] or item["melody"]["kept"] is None
    items = project.candidates
    items[0].pop("seams")
    items[0]["melody"].pop("removed", None)                       # as written before these checks
    project.save_candidates(items)
    out = C.check_candidates(project)
    assert out[0]["seams"] == item["seams"] and "removed" in project.candidates[0]["melody"]


def test_candidate_path_traversal_is_rejected(project, tmp_path):
    from aftertake_engine import master as M

    escape = project.root.parent / "escape.wav"
    encode(np.zeros((SR, 2), dtype=np.float32), escape, SR)
    bad = {"id": "c-bad", "number": 1, "mark_id": "m1", "label": "bad", "file": "../escape.wav",
           "created": "2026-12-28T00:00:00+09:00"}
    project.save_candidates([bad])
    with pytest.raises(ProjectError):
        C.check_candidates(project, force=True)
    with pytest.raises(ProjectError):
        C.extract_region(project, 0.5, 1.0, candidate_id="c-bad")
    marks = read_json(project.root / "marks.json")
    marks["marks"][0].update(status="resolved", chosen_candidate_id="c-bad")
    write_json(project.root / "marks.json", marks)
    with pytest.raises(ProjectError):
        M.chosen(project)
    with pytest.raises(ProjectError):
        M.check(project)
    with pytest.raises(ProjectError):
        M.composite(project)
    # Missing file inside candidates/ still reports file=None rather than ProjectError.
    project.save_candidates([{**bad, "file": "candidates/missing.wav"}])
    assert M.chosen(project)[0]["file"] is None


def test_archived_candidates_keep_their_numbers_and_are_not_answers(project):
    from aftertake_engine import mcp_server as M
    orig = decode(project.audio_path, SR, 2)
    f = project.root / "r.wav"
    encode(orig[int(2.0 * SR):int(3.0 * SR)] * 0.7, f, SR)
    made = [C.add_candidate(project, f, f"수정 {i}", "m1", offset=2.0, align=False) for i in range(10)]
    assert [c["number"] for c in made] == list(range(1, 11))      # no nine-key limit: the tenth is 10
    # the user archives 1 and 2 and has chosen 2: no number moves (the app maps its own keys)
    write_json(project.root / "app.json", {"schema_version": 1, "lyrics_offset": 0,
                                           "archived_candidates": [made[0]["id"], made[1]["id"]]})
    marks = read_json(project.root / "marks.json")
    marks["marks"][0].update(status="resolved", chosen_candidate_id=made[1]["id"])
    write_json(project.root / "marks.json", marks)
    new = C.add_candidate(project, f, "새 수정", "m1", offset=2.0, align=False)
    assert new["number"] == 11
    by_id = {c["id"]: c for c in project.candidates}
    assert by_id[made[0]["id"]]["number"] == 1 and by_id[made[1]["id"]]["number"] == 2
    listed = {c["id"]: c for c in M.get_project("p")["candidates"]}
    assert listed[made[0]["id"]]["archived"] is True and "archived" not in listed[new["id"]]
    marks["marks"][0].update(status="open", chosen_candidate_id=None, requested="2000-01-01T00:00:00+09:00")
    write_json(project.root / "marks.json", marks)
    req = M._requests(project)[0]
    assert req["candidates"] == len(project.candidates) - 2       # the two archived are not answers


def test_remove_candidate_refuses_outside_path_and_project_open_empty(project, tmp_path):
    outside = tmp_path / "outside.wav"
    outside.write_bytes(b"keep-me")
    project.save_candidates([
        {"id": "escape", "label": "escape", "file": "../outside.wav", "mark_id": "m1"},
    ])
    with pytest.raises(ProjectError):
        C.remove_candidate(project, "escape")
    assert outside.exists()
    assert len(project.candidates) == 1

    with pytest.raises(ProjectError):
        Project.open("")

    from aftertake_engine import mcp_server as M
    from aftertake_engine.master import build as build_master
    build_master(project)
    before_master = read_json(project.root / "master.json")
    with pytest.raises(Exception, match="폴더가 없습니다"):
        M.make_master(project.root.name, export_dir=str(tmp_path / "no-such-export-dir"), rebuild=True)
    assert read_json(project.root / "master.json") == before_master


def test_cli_lists_beats_and_rejects_song_commands_on_beat(project, tmp_path, monkeypatch, capsys):
    from pathlib import Path
    from aftertake_engine import beat as B, cli

    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(project.root.parent))
    b = B.create_beat("CLI 비트")
    slug = Path(b["folder"]).name

    assert cli.main(["list"]) == 0
    out = capsys.readouterr().out
    assert slug in out and "비트" in out

    assert cli.main(["checkup", slug]) == 1
    err = capsys.readouterr().err
    assert "비트 프로젝트" in err


def test_mcp_validates_mark_status_limit_and_isolates_corrupt_projects(project):
    from mcp.server.mcpserver.exceptions import ToolError
    from aftertake_engine import mcp_server as M

    with pytest.raises(ToolError):
        M.get_marks(project.root.name, status="bogus")
    with pytest.raises(ToolError):
        M.find_similar(project.root.name, "m1", limit=0)
    with pytest.raises(ToolError):
        M.find_donors(project.root.name, "m1", limit=0)

    bad = project.root.parent / "corrupt-proj"
    bad.mkdir()
    (bad / "project.json").write_text("{corrupt", encoding="utf-8")

    listed = {item["slug"]: item for item in M.list_projects()}
    assert listed["corrupt-proj"]["unreadable"] is True
    assert "p" in listed

    reqs = M.get_requests()
    assert isinstance(reqs, list)


def test_lock_files_reject_symlinks_without_truncating_target(project, tmp_path):
    from aftertake_engine import master as M

    victim = tmp_path / "victim.txt"
    victim.write_text("keep-me", encoding="utf-8")

    eng_lock = project.root / ".engine.lock"
    eng_lock.unlink(missing_ok=True)
    symlink(eng_lock, victim)
    with pytest.raises(ProjectError):
        with project.lock():
            pass
    assert victim.read_text(encoding="utf-8") == "keep-me"

    mas_lock = project.root / ".master.lock"
    mas_lock.unlink(missing_ok=True)
    symlink(mas_lock, victim)
    with pytest.raises(ProjectError):
        M.build(project)
    assert victim.read_text(encoding="utf-8") == "keep-me"


def test_render_expect_mark_guards_lookup_and_publication(project, monkeypatch):
    from aftertake_engine import candidates as cand_mod
    from aftertake_engine import chain as chain_mod
    from aftertake_engine import cli
    from aftertake_engine.project import write_json

    mark = {
        "id": "mb",
        "start": 0.5,
        "end": 0.9,
        "kind": "noise",
        "note": "",
        "status": "open",
        "amount": "normal",
        "keep": ["melody", "timing"],
        "created": "2026-12-27T00:00:00.000+00:00",
        "updated": "2026-12-27T00:00:00.000+00:00",
        "chain": [{"kind": "denoise", "on": True, "amount": 0.5}],
    }
    write_json(project.root / "marks.json", {"schema_version": 1, "marks": [mark]})
    created_item = chain_mod.render(project, "mb", expected_mark=mark)
    orig_wav = project.root / created_item["file"]
    assert orig_wav.exists()
    orig_bytes = orig_wav.read_bytes()

    # Mismatched expected mark (missing, duplicate, spot, amount, keep, created) fails without touching WAV.
    for variant in ("missing", "duplicate", "spot", "amount", "keep", "created"):
        if variant == "missing":
            write_json(project.root / "marks.json", {"schema_version": 1, "marks": []})
        elif variant == "duplicate":
            write_json(project.root / "marks.json", {"schema_version": 1, "marks": [mark, dict(mark)]})
        else:
            changed = dict(mark)
            if variant == "spot":
                changed["start"] = 1.1
                changed["end"] = 1.3
            elif variant == "amount":
                changed["amount"] = "hard"
            elif variant == "keep":
                changed["keep"] = ["melody"]
            elif variant == "created":
                changed["created"] = "2026-12-27T00:01:00.000+00:00"
            write_json(project.root / "marks.json", {"schema_version": 1, "marks": [changed]})
        with pytest.raises(ProjectError):
            chain_mod.render(project, "mb", expected_mark=mark)
        assert orig_wav.exists() and orig_wav.read_bytes() == orig_bytes

    # Mid-render replacement before remove_candidate (all-cards-off) preserves prior WAV and candidates.json.
    all_off = dict(mark, chain=[{"kind": "denoise", "on": False, "amount": 0.5}])
    replacement = dict(all_off, start=1.2, end=1.4, kind="other", chain=None, created="2026-12-27T00:02:00.000+00:00")
    write_json(project.root / "marks.json", {"schema_version": 1, "marks": [all_off]})
    real_remove = chain_mod.remove_candidate

    def mutate_before_remove(proj, cid, **kw):
        write_json(proj.root / "marks.json", {"schema_version": 1, "marks": [replacement]})
        return real_remove(proj, cid, **kw)

    monkeypatch.setattr(chain_mod, "remove_candidate", mutate_before_remove)
    assert cli.main(["render", str(project.root), "mb", "--expect-mark", json.dumps(all_off)]) == 1
    assert orig_wav.exists() and orig_wav.read_bytes() == orig_bytes
    assert [c["id"] for c in project.candidates] == ["cards-mb"]
    monkeypatch.setattr(chain_mod, "remove_candidate", real_remove)

    # Mid-render replacement before add_candidate (active cards) leaves prior WAV intact and removes new temp WAV.
    write_json(project.root / "marks.json", {"schema_version": 1, "marks": [mark]})
    before_wavs = {p.name for p in (project.root / "candidates").iterdir()}
    real_encode = cand_mod.encode

    def mutate_after_encode(samples, target, sr, **kw):
        real_encode(samples, target, sr, **kw)
        write_json(project.root / "marks.json", {"schema_version": 1, "marks": [replacement]})

    monkeypatch.setattr(cand_mod, "encode", mutate_after_encode)
    with pytest.raises(ProjectError):
        chain_mod.render(project, "mb", expected_mark=mark)
    assert orig_wav.exists() and orig_wav.read_bytes() == orig_bytes
    assert [c["id"] for c in project.candidates] == ["cards-mb"]
    assert {p.name for p in (project.root / "candidates").iterdir()} == before_wavs

    # Default-chain mark with amount change is rejected even when chain is None.
    default_mark = dict(mark, chain=None, amount="normal")
    hard_mark = dict(default_mark, amount="hard")
    write_json(project.root / "marks.json", {"schema_version": 1, "marks": [hard_mark]})
    with pytest.raises(ProjectError):
        chain_mod.render(project, "mb", expected_mark=default_mark)
    assert orig_wav.exists() and orig_wav.read_bytes() == orig_bytes


def test_render_expect_mark_rejects_missing_or_invalid_required_fields(project, monkeypatch):
    from aftertake_engine import candidates as cand_mod
    from aftertake_engine import chain as chain_mod
    from aftertake_engine import cli
    from aftertake_engine.project import write_json

    base = {
        "id": "mb",
        "start": 0.5,
        "end": 0.9,
        "kind": "noise",
        "note": "",
        "status": "open",
        "amount": "normal",
        "keep": ["melody", "timing"],
        "created": "2026-12-27T00:00:00.000+00:00",
        "updated": "2026-12-27T00:00:00.000+00:00",
        "chain": [{"kind": "denoise", "on": True, "amount": 0.5}],
    }
    write_json(project.root / "marks.json", {"schema_version": 1, "marks": [base]})
    created_item = chain_mod.render(project, "mb", expected_mark=base)
    orig_wav = project.root / created_item["file"]
    orig_bytes = orig_wav.read_bytes()

    all_off = dict(base, chain=[{"kind": "denoise", "on": False, "amount": 0.5}])
    bad_mutations = [
        ("drop-kind", lambda m: m.pop("kind")),
        ("null-kind", lambda m: m.__setitem__("kind", None)),
        ("bad-kind", lambda m: m.__setitem__("kind", "invalid")),
        ("drop-amount", lambda m: m.pop("amount")),
        ("null-amount", lambda m: m.__setitem__("amount", None)),
        ("bad-amount", lambda m: m.__setitem__("amount", "extreme")),
        ("drop-keep", lambda m: m.pop("keep")),
        ("bad-keep", lambda m: m.__setitem__("keep", ["melody", 1])),
        ("drop-created", lambda m: m.pop("created")),
        ("bool-start", lambda m: m.__setitem__("start", True)),
        ("drop-note", lambda m: m.pop("note")),
        ("drop-status", lambda m: m.pop("status")),
        ("drop-updated", lambda m: m.pop("updated")),
        ("bad-card-on", lambda m: m.__setitem__("chain", [{"kind": "denoise", "on": 1, "amount": 0.5}])),
        ("bad-card-ref", lambda m: m.__setitem__("chain", [{"kind": "attenuate", "on": False, "amount": 0.5, "ref": ""}])),
    ]

    real_remove = chain_mod.remove_candidate
    real_encode = cand_mod.encode

    for label, mutate in bad_mutations:
        # All-off card path: mutate just before remove_candidate -> WAV and candidate survive.
        def mutate_before_remove(proj, cid, _mut=mutate, **kw):
            bad = dict(all_off)
            _mut(bad)
            write_json(proj.root / "marks.json", {"schema_version": 1, "marks": [bad]})
            return real_remove(proj, cid, **kw)

        write_json(project.root / "marks.json", {"schema_version": 1, "marks": [all_off]})
        monkeypatch.setattr(chain_mod, "remove_candidate", mutate_before_remove)
        rc = cli.main(["render", str(project.root), "mb", "--expect-mark", json.dumps(all_off)])
        monkeypatch.setattr(chain_mod, "remove_candidate", real_remove)
        assert rc == 1, label
        assert orig_wav.exists() and orig_wav.read_bytes() == orig_bytes, label
        assert [c["id"] for c in project.candidates] == ["cards-mb"], label

        # Active card path: mutate just after encode -> WAV and candidate survive.
        def mutate_after_encode(samples, target, sr, _mut=mutate, **kw):
            real_encode(samples, target, sr, **kw)
            bad = dict(base)
            _mut(bad)
            write_json(project.root / "marks.json", {"schema_version": 1, "marks": [bad]})

        write_json(project.root / "marks.json", {"schema_version": 1, "marks": [base]})
        monkeypatch.setattr(cand_mod, "encode", mutate_after_encode)
        with pytest.raises(ProjectError):
            chain_mod.render(project, "mb", expected_mark=base)
        monkeypatch.setattr(cand_mod, "encode", real_encode)
        assert orig_wav.exists() and orig_wav.read_bytes() == orig_bytes, label
        assert [c["id"] for c in project.candidates] == ["cards-mb"], label

    # CLI rejects invalid --expect-mark JSON contract directly (missing kind/amount/etc. and out-of-range cents).
    for drop_key in ("kind", "amount", "keep", "created"):
        bad_exp = dict(base)
        bad_exp.pop(drop_key)
        assert cli.main(["render", str(project.root), "mb", "--expect-mark", json.dumps(bad_exp)]) == 1
        assert orig_wav.exists() and orig_wav.read_bytes() == orig_bytes
    bad_cents = dict(base, chain=[{"kind": "pitch", "on": True, "amount": 0.5, "cents": 500.0, "shift_ms": 0.0}])
    assert cli.main(["render", str(project.root), "mb", "--expect-mark", json.dumps(bad_cents)]) == 1
    assert orig_wav.exists() and orig_wav.read_bytes() == orig_bytes

    # marks.json with unsupported schema_version (2) or missing schema_version is refused without deleting WAV.
    for bad_doc in ({"schema_version": 2, "marks": [all_off]}, {"marks": [all_off]}):
        write_json(project.root / "marks.json", bad_doc)
        assert cli.main(["render", str(project.root), "mb", "--expect-mark", json.dumps(all_off)]) == 1
        assert orig_wav.exists() and orig_wav.read_bytes() == orig_bytes
        assert [c["id"] for c in project.candidates] == ["cards-mb"]


def test_empty_chain_matches_rust_all_off_semantics(project):
    from aftertake_engine import chain as chain_mod
    from aftertake_engine import cli
    from aftertake_engine import master as master_mod
    from aftertake_engine.project import write_json

    base = {
        "id": "me",
        "start": 0.5,
        "end": 1.2,
        "kind": "noise",
        "note": "",
        "status": "resolved",
        "chosen_candidate_id": "cards-me",
        "amount": "normal",
        "keep": ["melody", "timing"],
        "created": "2026-12-27T00:00:00.000+00:00",
        "updated": "2026-12-27T00:00:00.000+00:00",
        "chain": None,
    }
    write_json(project.root / "marks.json", {"schema_version": 1, "marks": [base]})
    created_item = chain_mod.render(project, "me", expected_mark=base)
    wav_path = project.root / created_item["file"]
    assert wav_path.exists()

    # Absent/null vs empty list mismatch is refused and leaves the candidate intact.
    empty_mark = dict(base, chain=[])
    write_json(project.root / "marks.json", {"schema_version": 1, "marks": [empty_mark]})
    with pytest.raises(ProjectError):
        chain_mod.render(project, "me", expected_mark=base)
    assert wav_path.exists()
    assert [c["id"] for c in project.candidates] == ["cards-me"]

    # Master stale detection distinguishes [] (all off) from None (default denoise on).
    assert master_mod.stale_chosen_marks(project)[0]["why"] == ["chain"]
    write_json(project.root / "marks.json", {"schema_version": 1, "marks": [base]})
    assert master_mod.stale_chosen_marks(project) == []

    # When candidate was rendered with chain: [], [] is clean while None is stale.
    empty_cand = dict(created_item, rendered_mark={**created_item["rendered_mark"], "chain": []})
    project.save_candidates([empty_cand])
    write_json(project.root / "marks.json", {"schema_version": 1, "marks": [empty_mark]})
    assert master_mod.stale_chosen_marks(project) == []
    write_json(project.root / "marks.json", {"schema_version": 1, "marks": [base]})
    assert master_mod.stale_chosen_marks(project)[0]["why"] == ["chain"]

    # Rendering a mark with explicit chain: [] takes the all-off removal path (never default denoise).
    write_json(project.root / "marks.json", {"schema_version": 1, "marks": [empty_mark]})
    assert cli.main(["render", str(project.root), "me", "--expect-mark", json.dumps(empty_mark)]) == 0
    assert not wav_path.exists()
    assert project.candidates == []


def test_render_expect_mark_validates_whole_file_and_whole_numbers(project, monkeypatch):
    from aftertake_engine import chain as chain_mod
    from aftertake_engine import cli
    from aftertake_engine.project import write_json

    base = {
        "id": "mb",
        "start": 0.5,
        "end": 0.9,
        "kind": "noise",
        "note": "",
        "status": "open",
        "amount": "normal",
        "keep": ["melody", "timing"],
        "created": "2026-12-27T00:00:00.000+00:00",
        "updated": "2026-12-27T00:00:00.000+00:00",
        "chain": [{"kind": "denoise", "on": True, "amount": 0.5}],
    }
    all_off = dict(base, chain=[{"kind": "denoise", "on": False, "amount": 0.5}])
    write_json(project.root / "marks.json", {"schema_version": 1, "marks": [base]})
    created_item = chain_mod.render(project, "mb", expected_mark=base)
    orig_wav = project.root / created_item["file"]
    orig_bytes = orig_wav.read_bytes()
    orig_cands = (project.root / "candidates.json").read_bytes()

    real_remove = chain_mod.remove_candidate
    unreadable_docs = [
        ("sibling-null", {"schema_version": 1, "marks": [all_off, None]}),
        ("bad-taken-ai-marks", {"schema_version": 1, "marks": [all_off], "taken_ai_marks": {"x": 1}}),
        (
            "anchor-line-i64-overflow",
            {
                "schema_version": 1,
                "marks": [
                    dict(
                        all_off,
                        anchor={"line": 9223372036854775808, "word": 0, "text": "w", "word_start": 0.5, "offset": 0.0, "est": False},
                    )
                ],
            },
        ),
    ]
    for label, bad_doc in unreadable_docs:
        def mutate_before_remove(proj, cid, _doc=bad_doc, **kw):
            write_json(proj.root / "marks.json", _doc)
            return real_remove(proj, cid, **kw)

        write_json(project.root / "marks.json", {"schema_version": 1, "marks": [all_off]})
        monkeypatch.setattr(chain_mod, "remove_candidate", mutate_before_remove)
        rc = cli.main(["render", str(project.root), "mb", "--expect-mark", json.dumps(all_off)])
        monkeypatch.setattr(chain_mod, "remove_candidate", real_remove)
        assert rc == 1, label
        assert orig_wav.exists() and orig_wav.read_bytes() == orig_bytes, label
        assert (project.root / "candidates.json").read_bytes() == orig_cands, label

    # Whole-number JSON floats (1.0, 62.0) and lenient sibling cards/unknown keys match Rust decoding.
    whole_mark = dict(
        base,
        pitch=62.0,
        anchor={"line": 1.0, "word": 0.0, "text": "w", "word_start": 0.5, "offset": 0.0, "est": False, "extra_a": 1},
        extra_m=True,
    )
    sibling = dict(
        base,
        id="sib",
        start=1.1,
        end=1.2,
        chain=[{"kind": "future_card", "on": True, "amount": 0.5, "cents": "low", "formant": "yes"}],
    )
    write_json(project.root / "marks.json", {"schema_version": 1.0, "marks": [whole_mark, sibling]})
    exp_int = dict(base, pitch=62)
    assert cli.main(["render", str(project.root), "mb", "--expect-mark", json.dumps(exp_int)]) == 0
