"""음정/박자 card (pitch): one note moved on a sample-locked stem, put back by waveform, and the melody check that
measures an intended move instead of calling it a moved note."""
import shutil

import numpy as np
import pytest

from aftertake_engine.project import Project, ProjectError, decode, encode, read_json, write_json
from test_engine import SR

SEC = 6.0
OFF = 440 * 2 ** (50 / 1200)                      # an A4 sung 50 cents sharp
NOTES = [(1.0, 1.8, 392.0), (2.0, 3.0, OFF), (3.3, 4.2, 493.88)]
OLD_CARDS = ("declick", "tonal", "attenuate", "denoise", "deess", "deshimmer", "eq")


def _sung(seq, sec=SEC, partials=12, vibrato=0.1, amp=0.2):
    """A sung line (stereo): notes [(start, end, Hz)] with partials 1/k and a little vibrato."""
    x = np.zeros(int(sec * SR))
    for s, e, hz in seq:
        t = np.arange(int((e - s) * SR)) / SR
        ph = 2 * np.pi * np.cumsum(hz * 2 ** (vibrato / 12 * np.sin(2 * np.pi * 5.5 * t))) / SR
        y = sum(np.sin(k * ph) / k for k in range(1, partials + 1))
        env = np.minimum(1, np.minimum(t / 0.03, (e - s - t) / 0.05))
        x[int(s * SR):int(s * SR) + len(y)] += amp * y * env
    return np.stack([x, x], axis=1).astype(np.float32)


def _band(sec=SEC):
    """The accompaniment: a held bass chord and a hi-hat every 250 ms."""
    t = np.arange(int(sec * SR)) / SR
    b = 0.15 * np.sin(2 * np.pi * 110 * t) + 0.07 * np.sin(2 * np.pi * 220 * t) + 0.04 * np.sin(2 * np.pi * 165 * t)
    rng = np.random.default_rng(5)
    for k in range(int(sec / 0.25)):
        a, n = int(k * 0.25 * SR), int(0.03 * SR)
        b[a:a + n] += 0.03 * rng.standard_normal(n) * np.exp(-np.arange(n) / SR * 80)
    return np.stack([b, b], axis=1).astype(np.float32)


def _project(tmp_path, source=None, vocal_entry=None, stems=True, name="lp"):
    """A song that is exactly vocals + band, with both as stems (a local split unless `source` says else)."""
    voc, band = _sung(NOTES), _band()
    root = tmp_path / name
    encode(voc + band, root / "audio.wav", SR, float32=True)
    write_json(root / "project.json", {"schema_version": 1, "title": "t", "slug": name, "audio": "audio.wav",
                                       "sample_rate": SR, "channels": 2, "duration": SEC,
                                       "source": {"song_dir": "/x", "audio": "audio.wav", "imported_at": ""}})
    write_json(root / "lyrics.json", {"lines": []})
    write_json(root / "marks.json", {"schema_version": 1, "marks": []})
    if stems:
        encode(voc, root / "stems" / "vocals.wav", SR, float32=True)
        encode(band, root / "stems" / "instrumental.wav", SR, float32=True)
        write_json(root / "stems.json", {
            "schema_version": 1, "at": "",
            "source": {"provider": "local-mlx", "sample_locked": True} if source is None else source,
            "parts": [{"part": "vocals", "name": "보컬", "file": "stems/vocals.wav", "fix": True, **(vocal_entry or {})},
                      {"part": "instrumental", "name": "반주", "file": "stems/instrumental.wav", "fix": True}]})
    return Project(root), voc, band


def _pitch(cents=-50.0, shift_ms=0.0, amount=1.0, on=True):
    return {"kind": "pitch", "on": on, "amount": amount, "cents": cents, "shift_ms": shift_ms}


def _mark(p, chain, **kw):
    m = {"id": "m1", "start": 1.99, "end": 3.04, "kind": "melody", "note": "", "pitch": 69, "pitch_part": "vocals",
         "stem": "vocals", "keep": ["melody"], "chain": chain, **kw}
    m = {k: v for k, v in m.items() if v is not None}
    write_json(p.root / "marks.json", {"schema_version": 1, "marks": [m]})
    return m


def _peak_hz(x, t0, t1, lo=380.0, hi=500.0):
    seg = x[int(t0 * SR):int(t1 * SR), 0].astype(np.float64)
    F = np.abs(np.fft.rfft(seg * np.hanning(len(seg)), 1 << 18))
    f = np.fft.rfftfreq(1 << 18, 1 / SR)
    m = (f > lo) & (f < hi)
    return float(f[m][np.argmax(F[m])])


def _onset(v, t0, t1):
    """First time the smoothed envelope of v[t0:t1] (channel 0) reaches a tenth of its peak there."""
    env = np.convolve(np.abs(v[int(t0 * SR):int(t1 * SR), 0]), np.ones(96) / 96, "same")
    return t0 + int(np.argmax(env > 0.1 * env.max())) / SR


# -- the card itself -------------------------------------------------------------------------------------

def test_check_chain_keeps_the_pitch_card_last_and_leaves_other_chains_alone():
    from aftertake_engine.chain import CARDS, check_chain, default_chain, describe

    assert CARDS[:len(OLD_CARDS)] == OLD_CARDS and CARDS[-1] == "pitch"       # added at the end: indices stay
    plain = [{"kind": k, "on": k == "deess", "amount": 0.5} for k in reversed(OLD_CARDS)]
    out = check_chain(plain)
    assert [c["kind"] for c in out] == list(OLD_CARDS)                          # no pitch card is added
    assert all(set(c) <= {"kind", "on", "amount", "ref"} for c in out) and check_chain(out) == out
    c = check_chain([_pitch(-38.0, 20.0, 0.75), {"kind": "declick", "on": True, "amount": 0.5}])
    assert [k["kind"] for k in c] == ["declick", "pitch"]
    assert c[1] == {"kind": "pitch", "on": True, "amount": 0.75, "cents": -38.0, "shift_ms": 20.0}
    assert check_chain(c) == c                                                  # idempotent: the move is kept
    assert check_chain([{"kind": "pitch"}])[0] | {} == {"kind": "pitch", "on": True, "amount": 0.5, "cents": 0.0,
                                                         "shift_ms": 0.0}
    for bad in ({"cents": 250}, {"cents": float("nan")}, {"cents": "high"}, {"shift_ms": -121}, {"shift_ms": float("inf")}):
        with pytest.raises(ProjectError):
            check_chain([{"kind": "pitch", **bad}])
    hard = {k["kind"]: k for k in default_chain({"start": 1, "end": 2, "kind": "melody", "amount": "hard"})}
    assert hard["pitch"] == {"kind": "pitch", "on": False, "amount": 0.6, "cents": 0.0, "shift_ms": 0.0}
    assert describe(check_chain([_pitch(-38.0, 0.0, 0.75)])) == "음정/박자 -38¢ · 75"
    assert describe(check_chain([{"kind": "declick", "on": True, "amount": 0.5}, _pitch(12.5, -20.0, 0.75)])) == \
        "클릭 50 · 음정/박자 +12.5¢ -20ms · 75"
    assert describe(check_chain([_pitch(0.0, 0.0)])) == "모두 끔"               # on, but moves nothing


def test_the_card_moves_one_note_on_a_local_stem_and_rechecks_stay_kept(tmp_path):
    from aftertake_engine.candidates import check_candidates

    p, voc, band = _project(tmp_path)
    _mark(p, [_pitch(-50.0)])
    from aftertake_engine.chain import render
    item = render(p, "m1")
    mix = voc + band
    out = decode(p.root / item["file"], SR, 2)
    assert abs(_peak_hz(out - band, 2.3, 2.8) - 440.0) < 1.5                     # the note is an A4 now
    assert abs(_peak_hz(mix - band, 2.3, 2.8) - OFF) < 1.5
    # nothing outside the note moved (the crossfades sit inside it): the other notes and the band to the sample
    assert np.abs(out[:int(1.95 * SR)] - mix[:int(1.95 * SR)]).max() < 1e-6
    assert np.abs(out[int(3.05 * SR):] - mix[int(3.05 * SR):]).max() < 1e-6
    mel = item["melody"]
    assert mel["kept"] is True and mel["differs"] == []
    assert mel["pitch_fix"]["within_tol"] is True and abs(mel["pitch_fix"]["measured_cents"] + 50) < 10
    assert mel["pitch_fix"]["orig_left_db"] < -10                                # moved, not doubled
    assert item["intended"] == [{"start": 2.0, "end": 3.0, "cents": -50.0, "shift_ms": 0.0}]
    assert item["chain"] == [_pitch(-50.0)] and item["stem"]["pitch_ok"] is True
    assert item["note"] == "보컬에만: 음정/박자 -50¢ · 100"
    stored = read_json(p.root / "candidates.json")["candidates"][0]
    assert stored["intended"] == item["intended"]                                # kept for every later check
    again = check_candidates(p, force=True)[0]["melody"]
    assert again["kept"] is True and again["pitch_fix"]["within_tol"] is True


def test_the_note_comes_from_melody_json_and_the_strength_scales_the_move(tmp_path):
    from aftertake_engine.chain import render

    p, voc, band = _project(tmp_path)
    write_json(p.root / "melody.json", {"schema_version": 1, "hop": 0.01, "tracks": [
        {"part": "vocals", "name": "보컬", "notes": [{"s": 2.0, "e": 3.0, "pitch": 69}, {"s": 3.0, "e": 3.3, "pitch": 71}],
         "contour": [None] * 600}]})
    _mark(p, [_pitch(-50.0, amount=0.5)], end=3.12)                    # dragged past the note into the next one
    item = render(p, "m1")
    assert item["intended"] == [{"start": 2.0, "end": 3.0, "cents": -25.0, "shift_ms": 0.0}]
    assert item["melody"]["kept"] is True and abs(item["melody"]["pitch_fix"]["measured_cents"] + 25) < 10
    out = decode(p.root / item["file"], SR, 2)
    assert np.abs(out[int(3.01 * SR):] - (voc + band)[int(3.01 * SR):]).max() < 1e-6


def test_a_shift_moves_the_start_and_keeps_the_end(tmp_path):
    from aftertake_engine.chain import render

    p, voc, band = _project(tmp_path)
    _mark(p, [_pitch(-50.0, 0.0)])
    still = decode(p.root / render(p, "m1")["file"], SR, 2)
    _mark(p, [_pitch(-50.0, 30.0)])
    item = render(p, "m1")
    moved = decode(p.root / item["file"], SR, 2)
    assert abs((_onset(moved - band, 1.9, 2.2) - _onset(still - band, 1.9, 2.2)) - 0.030) < 0.008
    assert np.abs(moved[int(3.0 * SR):] - (voc + band)[int(3.0 * SR):]).max() < 1e-6   # the note still ends there
    assert item["intended"][0]["shift_ms"] == 30.0
    assert item["melody"]["kept"] is True and item["melody"]["pitch_fix"]["within_tol"] is True


def test_the_card_runs_with_the_other_stem_cards(tmp_path):
    from aftertake_engine.chain import render

    p, _, _ = _project(tmp_path)
    _mark(p, [{"kind": "deess", "on": True, "amount": 0.5}, _pitch(-50.0)])
    item = render(p, "m1")
    assert [c["kind"] for c in item["chain"]] == ["deess", "pitch"]
    assert item["melody"]["kept"] is True


# -- refusals and pass-throughs --------------------------------------------------------------------------

def test_the_card_is_refused_where_it_would_double_or_be_undone(tmp_path):
    from aftertake_engine.chain import render

    p, _, _ = _project(tmp_path, source={})                                    # Suno's stems (not sample-locked)
    _mark(p, [_pitch(-50.0)])
    with pytest.raises(ProjectError, match="Suno 스템"):
        render(p, "m1")
    p, _, _ = _project(tmp_path, vocal_entry={"pitch_ok": False}, name="no")   # the part's own verdict wins
    _mark(p, [_pitch(-50.0)])
    with pytest.raises(ProjectError, match="Suno 스템"):
        render(p, "m1")
    p, _, _ = _project(tmp_path, source={}, vocal_entry={"pitch_ok": True}, name="ok")
    _mark(p, [_pitch(-50.0)])
    assert render(p, "m1")["melody"]["kept"] is True
    p, _, _ = _project(tmp_path, stems=False, name="none")                     # no stems at all
    _mark(p, [_pitch(-50.0)], stem=None)
    with pytest.raises(ProjectError, match="로컬로 나눈 스템"):
        render(p, "m1")
    p, _, _ = _project(tmp_path, name="h")
    _mark(p, [_pitch(-50.0)], harmonics="partials")                            # the mask would take the move back
    with pytest.raises(ProjectError, match="배음"):
        render(p, "m1")
    _mark(p, [_pitch(-50.0, 30.0)], keep=["melody", "timing"])                 # the mark keeps its timing
    with pytest.raises(ProjectError, match="박자 지키기"):
        render(p, "m1")
    _mark(p, [_pitch(-50.0, 0.0)], keep=["melody", "timing"])                  # cents alone are fine
    assert render(p, "m1")["melody"]["kept"] is True


def test_a_pitch_card_that_moves_nothing_passes_on_any_mark(tmp_path):
    from aftertake_engine.chain import render

    p, _, _ = _project(tmp_path, stems=False)
    deess = {"kind": "deess", "on": True, "amount": 0.5}
    _mark(p, [deess, _pitch(-30.0, on=False)], stem=None, pitch=None, pitch_part=None, kind="noise")
    item = render(p, "m1")                                                      # the app writes every card
    assert item["chain"][-1] == _pitch(-30.0, on=False) and "intended" not in item
    _mark(p, [deess, _pitch(0.0, 0.0)], stem=None, pitch=None, pitch_part=None, kind="noise")
    assert render(p, "m1")["note"] == "치찰음 50"
    _mark(p, [_pitch(0.0, 0.0)], stem=None, pitch=None, pitch_part=None, kind="noise")
    assert render(p, "m1") == {"id": "cards-m1", "removed": True}              # nothing that does anything


# -- the melody check ------------------------------------------------------------------------------------

def test_a_move_outside_the_intended_note_is_still_a_moved_note(tmp_path):
    from aftertake_engine.candidates import add_candidate
    from aftertake_engine.chain import render, stretch_note
    from aftertake_engine.checks import melody_check

    p, voc, band = _project(tmp_path)
    _mark(p, [_pitch(-50.0)])
    item = render(p, "m1")
    moved = decode(p.root / item["file"], SR, 2)
    # the next note (B4) moved too, 60 cents, without saying so
    worse = band + stretch_note(moved - band, SR, (3.3, 4.2), 60.0)
    mix = voc + band
    res = melody_check(mix, worse, SR, [[2.0, 3.0], [3.3, 4.2]], intended=item["intended"])
    assert res["kept"] is False and res["pitch_fix"]["within_tol"] is True
    assert res["differs"] and all(s >= 3.1 for s, _ in res["differs"])        # the B4, not the intended A4
    f = tmp_path / "worse.wav"
    encode(worse, f, SR, float32=True)
    cand = add_candidate(p, f, "worse", "m1", align=False, intended=item["intended"])
    assert cand["melody"]["kept"] is False and cand["intended"] == item["intended"]
    # the same candidate without the intended move: the A4 counts as moved as well
    plain = melody_check(mix, worse, SR, [[2.0, 3.0], [3.3, 4.2]])
    assert plain["kept"] is False and any(s < 3.0 for s, _ in plain["differs"])


def test_an_intended_move_that_did_not_happen_or_doubled_the_note_fails(tmp_path):
    from aftertake_engine.chain import render
    from aftertake_engine.checks import melody_check

    p, voc, band = _project(tmp_path)
    mix = voc + band
    asked = [{"start": 2.0, "end": 3.0, "cents": -50.0, "shift_ms": 0.0}]
    same = melody_check(mix, mix, SR, [[2.0, 3.0]], intended=asked)
    assert same["kept"] is False and same["differs"] == [[2.0, 3.0]]           # never None: the move is the check
    assert same["pitch_fix"] == {
        "start": 2.0, "end": 3.0,
        "expected_cents": -50.0, "measured_cents": 0.0,
        "expected_shift_ms": 0.0, "measured_shift_ms": None,
        "within_tol": False, "orig_left_db": None,
    }
    _mark(p, [_pitch(-50.0)])
    moved = decode(p.root / render(p, "m1")["file"], SR, 2)
    doubled = mix + (moved - band) * (np.arange(len(mix)) / SR >= 1.9)[:, None]   # the old voice left under the new
    res = melody_check(mix, doubled, SR, [[1.9, SEC]], intended=asked)
    assert res["kept"] is False and res["pitch_fix"]["orig_left_db"] > -4 and not res["pitch_fix"]["within_tol"]
    assert res["differs"][0] == [2.0, 3.0]


def test_the_exclusion_follows_the_fft_window_not_the_frame_centre():
    from aftertake_engine.checks import intended_extent, shift_guard

    assert shift_guard(0) == 0.0 and shift_guard(20) == 0.06 and shift_guard(-100) == pytest.approx(0.25)
    assert intended_extent({"start": 2.0, "end": 3.0, "cents": -50}) == pytest.approx((1.98, 3.02))
    lo, hi = intended_extent({"start": 2.0, "end": 3.0, "cents": -50, "shift_ms": 40})
    assert lo == pytest.approx(2.0 - 0.02 - 0.04 - 0.1) and hi == pytest.approx(3.0 + 0.02 + 0.04)


# -- 곡 전체 점검 ------------------------------------------------------------------------------------------

def test_checkup_proposes_the_card_only_on_a_vocal_stem_a_note_may_move_on(tmp_path):
    from aftertake_engine.checkup import check_pitch

    hop, notes, contour = 0.01, [], [None] * 600
    for k in range(8):
        notes.append({"s": 0.3 * k, "e": 0.3 * k + 0.25, "pitch": 64})
        for i in range(int(0.3 * k / hop), int((0.3 * k + 0.25) / hop)):
            contour[i] = 64.0
    notes.append({"s": 2.6, "e": 2.9, "pitch": 64})
    for i in range(260, 290):
        contour[i] = 64.5                                                       # 50 cents sharp, steady
    melody = {"schema_version": 1, "hop": hop, "tracks": [
        {"part": "vocals", "name": "보컬", "source": "suno", "notes": notes, "contour": contour}]}
    p, _, _ = _project(tmp_path)
    write_json(p.root / "melody.json", melody)
    (f,) = check_pitch(p, [], 0.0)
    assert f["chain"] == [{"kind": "pitch", "on": True, "amount": 0.75, "cents": -50.0, "shift_ms": 0.0}]
    assert f["keep"] == ["timing"]
    for name, kw in (("suno", {"source": {}}), ("bare", {"stems": False})):
        q, _, _ = _project(tmp_path, name=name, **kw)
        write_json(q.root / "melody.json", melody)
        (g,) = check_pitch(q, [], 0.0)
        assert "chain" not in g and "keep" not in g                              # the suggestion only
        assert g["start"] == f["start"] and g["score"] == f["score"]


def test_timing_only_shift_fails_when_unchanged_and_passes_when_moved(tmp_path):
    from aftertake_engine.chain import stretch_note
    from aftertake_engine.checks import melody_check

    p, voc, band = _project(tmp_path)
    mix = voc + band
    asked = [{"start": 2.0, "end": 3.0, "cents": 0.0, "shift_ms": 40.0}]
    same = melody_check(mix, mix, SR, [[1.8, 3.1]], intended=asked)
    assert same["kept"] is False
    assert same["pitch_fix"]["measured_shift_ms"] == 0.0
    assert same["pitch_fix"]["within_tol"] is False

    moved_voc = stretch_note(voc, SR, (2.0, 3.0), 0.0, 40.0)
    moved = moved_voc + band
    good = melody_check(mix, moved, SR, [[1.8, 3.1]], intended=asked)
    assert good["kept"] is True
    assert good["pitch_fix"]["within_tol"] is True
    assert abs(good["pitch_fix"]["measured_shift_ms"] - 40.0) <= 15.0


def test_doubling_still_fails_even_with_unrelated_band_attenuation(tmp_path):
    from aftertake_engine.bands import split_band
    from aftertake_engine.chain import render
    from aftertake_engine.checks import melody_check

    p, voc, band = _project(tmp_path)
    _mark(p, [_pitch(-50.0)])
    moved = decode(p.root / render(p, "m1")["file"], SR, 2)
    mix = voc + band
    doubled = mix + (moved - band) * (np.arange(len(mix)) / SR >= 1.9)[:, None]
    high_band, _ = split_band(doubled, SR, 2000.0, 5000.0)
    doubled_cut = doubled - 0.85 * high_band
    res = melody_check(mix, doubled_cut, SR, [[1.9, SEC]], intended=[{"start": 2.0, "end": 3.0, "cents": -50.0, "shift_ms": 0.0}])
    assert res["kept"] is False
    assert res["pitch_fix"]["orig_left_db"] > -4.0
    assert res["pitch_fix"]["within_tol"] is False


def test_stacked_candidate_inherits_ancestor_intended_and_master_dedupes(tmp_path, monkeypatch):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    from aftertake_engine import candidates as C
    from aftertake_engine import master as M
    from aftertake_engine.chain import render

    p, voc, band = _project(tmp_path)
    _mark(p, [_pitch(-50.0)])
    c1 = render(p, "m1")
    assert c1["melody"]["kept"] is True

    # Add a second mark and build a stacked candidate on top of c1 touching [2.0, 3.0] as well (scaling 0.99x)
    data = read_json(p.root / "marks.json")
    data["marks"].append({"id": "m2", "start": 1.0, "end": 3.1, "kind": "other", "note": "", "keep": ["melody"]})
    write_json(p.root / "marks.json", data)
    base_audio = decode(p.root / c1["file"], SR, 2)
    stacked = base_audio.copy()
    i0, i1 = int(1.0 * SR), int(3.1 * SR)
    stacked[i0:i1] *= 0.95
    f = tmp_path / "stacked.wav"
    encode(stacked[i0:i1], f, SR, float32=True)
    c2 = C.add_candidate(p, f, "stacked", "m2", offset=1.0, align=False, base_candidate_id=c1["id"])
    assert c2["melody"]["kept"] is True and c2["melody"]["pitch_fix"]["within_tol"] is True
    assert C.check_candidates(p, force=True)[-1]["melody"]["kept"] is True

    data = read_json(p.root / "marks.json")
    data["marks"][0]["chosen_candidate_id"] = c1["id"]
    data["marks"][1]["chosen_candidate_id"] = c2["id"]
    write_json(p.root / "marks.json", data)
    res = M.build(p)
    assert res["checks"]["melody"]["kept"] is True
    assert not any(w["key"] in ("melody", "combined") for w in res["warnings"])


def test_short_and_song_start_note_pitch_render_and_deshimmer_persistence(tmp_path):
    from aftertake_engine.chain import deshimmer, render
    from aftertake_engine.spectral import persistence_mask

    # Short (<50 ms) matched note near song start renders cleanly without negative slices
    t_early = [(0.01, 0.055, 440.0 * 2 ** (50 / 1200))]
    voc = _sung(t_early, sec=2.0)
    band = _band(sec=2.0)
    root = tmp_path / "early"
    encode(voc + band, root / "audio.wav", SR, float32=True)
    write_json(root / "project.json", {"schema_version": 1, "title": "t", "slug": "early", "audio": "audio.wav",
                                       "sample_rate": SR, "channels": 2, "duration": 2.0})
    write_json(root / "lyrics.json", {"lines": []})
    write_json(root / "stems.json", {
        "schema_version": 1, "at": "", "source": {"provider": "local-mlx", "sample_locked": True},
        "parts": [{"part": "vocals", "name": "보컬", "file": "stems/vocals.wav", "fix": True},
                  {"part": "instrumental", "name": "반주", "file": "stems/instrumental.wav", "fix": True}],
    })
    encode(voc, root / "stems/vocals.wav", SR, float32=True)
    encode(band, root / "stems/instrumental.wav", SR, float32=True)
    write_json(root / "melody.json", {"schema_version": 1, "hop": 0.01, "tracks": [
        {"part": "vocals", "name": "보컬", "notes": [{"s": 0.01, "e": 0.055, "pitch": 69}]}
    ]})
    write_json(root / "marks.json", {"schema_version": 1, "marks": [
        {"id": "m1", "start": 0.0, "end": 0.09, "kind": "melody", "note": "", "pitch": 69,
         "pitch_part": "vocals", "stem": "vocals", "keep": ["melody"], "chain": [_pitch(-50.0)]}
    ]})
    item = render(Project(root), "m1")
    assert item["intended"][0]["start"] >= 0.0 and item["intended"][0]["end"] <= 0.056

    # persistence_mask preserves every frame of a 1-bin-per-frame drifting peak
    hot = np.zeros((5, 20), dtype=bool)
    hot[1, 10] = hot[2, 11] = hot[3, 12] = True
    masked = persistence_mask(hot, run=3, drift=1)
    assert masked[1, 10] and masked[2, 11] and masked[3, 12]

    # deshimmer protection: hit onset + partial energy is not damped across smoothing
    tt = np.arange(int(0.5 * SR)) / SR
    hit = np.zeros_like(tt)
    a = int(0.15 * SR)
    hit[a:a + 2000] = 0.4 * np.exp(-np.arange(2000) / 300) * np.sin(2 * np.pi * 6000 * np.arange(2000) / SR)
    st = np.stack([hit, hit], axis=1).astype(np.float32)
    out = deshimmer(st, SR, 1.0, lo=4000.0)
    assert float(np.max(np.abs(out[a:a + 128]))) > 0.9 * float(np.max(np.abs(st[a:a + 128])))


def test_native_stretch_exposes_zero_latency_and_preserves_vocal_formant():
    from aftertake_engine._stretch_native import _load_lib, stretch
    from aftertake_engine.chain import check_chain

    assert _load_lib() is not None
    # Sample-accurate zero-latency impulse
    imp = np.zeros((SR, 2), dtype=np.float32)
    imp[20000] = 1.0
    out_imp = stretch(imp, SR, 0.0, 1.0, keep_formant=True)
    assert out_imp.shape == imp.shape and int(np.argmax(np.abs(out_imp[:, 0]))) == 20000

    # Formant-filtered voice at F0=180 Hz with strong spectral formant bump around 1000 Hz shifted +4 semitones
    t = np.arange(SR) / SR
    f0 = 180.0
    voice = sum((1.0 / (1.0 + ((k * f0 - 1000.0) / 180.0) ** 2)) * np.sin(2 * np.pi * k * f0 * t)
                for k in range(1, 25))
    v = np.stack([voice, voice], axis=1).astype(np.float32) * 0.2
    fmt_on = stretch(v, SR, 4.0, 1.0, keep_formant=True, formant_base_hz=f0)
    fmt_off = stretch(v, SR, 4.0, 1.0, keep_formant=False)

    # Compare spectral centroid of mid section: formant preservation keeps spectral envelope closer to original
    def centroid(z):
        seg = z[int(0.25 * SR):int(0.75 * SR), 0].astype(np.float64)
        P = np.abs(np.fft.rfft(seg * np.hanning(len(seg)))) ** 2
        f = np.fft.rfftfreq(len(seg), 1.0 / SR)
        m = (f >= 200) & (f <= 4000)
        return float(np.sum(f[m] * P[m]) / np.maximum(np.sum(P[m]), 1e-12))

    c_orig, c_on, c_off = centroid(v), centroid(fmt_on), centroid(fmt_off)
    assert abs(c_on - c_orig) < abs(c_off - c_orig)
    assert check_chain([{**_pitch(-50.0), "formant": False}])[0]["formant"] is False


def test_native_stretch_uses_verified_cache_only_and_reports_fallback(tmp_path, monkeypatch):
    from aftertake_engine import _stretch_native
    from aftertake_engine.chain import render

    native_cache = tmp_path / "native-cache"
    monkeypatch.setenv("AFTERTAKE_NATIVE_CACHE", str(native_cache))
    # this test is about the build cache: no library named by hand, none shipped in the package
    monkeypatch.delenv("AFTERTAKE_STRETCH_LIB", raising=False)
    monkeypatch.setattr(_stretch_native, "prebuilt_path", lambda: tmp_path / "no-prebuilt" / "none")
    _stretch_native._LOADED.clear()

    lib = _stretch_native._load_lib()
    assert lib is not None
    from aftertake_engine._os import shared_lib_suffix

    ext = shared_lib_suffix()                    # .dylib on a Mac, .dll on Windows
    assert not list(_stretch_native._NATIVE_DIR.glob(f"*{ext}"))
    dylibs = list(native_cache.glob(f"*{ext}"))
    shas = list(native_cache.glob(f"*{ext}.sha256"))
    assert len(dylibs) == 1 and len(shas) == 1
    assert _stretch_native._verify_cached_lib(dylibs[0], shas[0]) is True

    # Tampering with cached dylib fails SHA verification and triggers clean rebuild. On a copy in a cache of its
    # own: Windows keeps the DLL loaded above open, so that file can be neither written nor replaced (a Mac
    # allows both); the copy was never loaded
    tampered_cache = tmp_path / "native-cache-tampered"
    tampered_cache.mkdir()
    lib_copy, sha_copy = tampered_cache / dylibs[0].name, tampered_cache / shas[0].name
    shutil.copy2(dylibs[0], lib_copy)
    shutil.copy2(shas[0], sha_copy)
    assert _stretch_native._verify_cached_lib(lib_copy, sha_copy) is True
    monkeypatch.setenv("AFTERTAKE_NATIVE_CACHE", str(tampered_cache))
    lib_copy.write_bytes(b"tampered")
    assert _stretch_native._verify_cached_lib(lib_copy, sha_copy) is False
    _stretch_native._LOADED.clear()
    rebuilt = _stretch_native._load_lib()
    assert rebuilt is not None
    assert _stretch_native._verify_cached_lib(lib_copy, sha_copy) is True

    # Fallback emits RuntimeWarning and marks stem["formant"] = "unavailable"
    monkeypatch.setattr(_stretch_native, "_load_lib", lambda: None)
    sig = np.zeros((SR // 2, 2), dtype=np.float32)
    sig[:, 0] = 0.1 * np.sin(2.0 * np.pi * 220.0 * np.arange(SR // 2) / SR)
    sig[:, 1] = sig[:, 0]
    info: dict = {}
    with pytest.warns(RuntimeWarning, match="formant"):
        _stretch_native.stretch(sig, SR, 2.0, 1.0, keep_formant=True, info=info)
    assert info["formant"] == "unavailable"

    p, _, _ = _project(tmp_path)
    _mark(p, [_pitch(-50.0)])
    with pytest.warns(RuntimeWarning, match="formant"):
        item = render(p, "m1")
    assert item["stem"]["formant"] == "unavailable"
