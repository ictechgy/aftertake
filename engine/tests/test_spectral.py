"""Stage 3 (스펙트럼 수리): 기준만큼 줄이기 (attenuate), 다른 반복 (donors), 배음 제한 (harmonics), the moving 고정음 notch
and its tone search, and the silent-removal case of the melody check."""
import json

import numpy as np
import pytest

from aftertake_engine.project import Project, ProjectError, encode, read_json, write_json
from test_engine import SR, _bandnoise, _noise, _song_project, _tones

HOP = 0.01


def _voice(seq, sec, partials=24, vibrato=0.15, amp=0.25, seed=0):
    """A sung line with rich partials (up to ~partials * f0), vibrato; mono. seq: [(start, end, midi)]."""
    x = np.zeros(int(sec * SR))
    for s, e, p in seq:
        t = np.arange(int((e - s) * SR)) / SR
        f = 440 * 2 ** ((p - 69) / 12) * 2 ** (vibrato / 12 * np.sin(2 * np.pi * 5.5 * t))
        ph = 2 * np.pi * np.cumsum(f) / SR
        y = sum(np.sin(k * ph) / k for k in range(1, partials + 1) if k * f.max() < 20000)
        env = np.minimum(1, np.minimum(t / 0.03, (e - s - t) / 0.05))
        x[int(s * SR):int(s * SR) + len(y)] += amp * y * env
    return x + 0.002 * np.random.default_rng(seed).standard_normal(len(x))


def _contour(seq, sec, vibrato=0.15):
    c = [None] * int(round(sec / HOP))
    for s, e, p in seq:
        for i in range(int(round(s / HOP)), min(len(c), int(round(e / HOP)))):
            c[i] = round(p + vibrato * np.sin(2 * np.pi * 5.5 * (i * HOP - s)), 3)
    return c


def _level(x, t0, t1, lo, hi):
    """dB of the band lo..hi in x[t0:t1] (seconds), channel 0."""
    seg = x[int(t0 * SR):int(t1 * SR), 0].astype(np.float64)
    F = np.abs(np.fft.rfft(seg * np.hanning(len(seg))))
    f = np.fft.rfftfreq(len(seg), 1 / SR)
    m = (f >= lo) & (f <= hi)
    return 20 * np.log10(np.sqrt(np.mean(F[m] ** 2)) + 1e-12)


def _mark(p, **kw):
    m = {"id": "m1", "kind": "noise", "note": "", **kw}
    write_json(p.root / "marks.json", {"schema_version": 1, "marks": [m]})
    return m


# -- 기준만큼 줄이기 ------------------------------------------------------------------------------------

def test_attenuate_with_an_identical_reference_changes_nothing():
    from aftertake_engine.chain import attenuate
    x = (_tones(3.0, [3000, 5215], amp=0.05) + _noise(3.0, seed=1) * 0.02)
    y = attenuate(x, SR, 1.0, (1.0, 1.6), None, donor=x)
    assert np.abs(y - x).max() < 1e-4          # held reference, compared bin for bin: nothing stands above it


def test_attenuate_near_cuts_a_burst_in_the_band_and_nothing_else():
    from aftertake_engine.chain import attenuate
    rng = np.random.default_rng(3)
    x = _tones(4.0, [440, 880, 1320], amp=0.05) + _noise(4.0, seed=2) * 0.01
    n = int(0.25 * SR)
    burst = _bandnoise(n, 4000, 7000, 5) * 0.08 * np.hanning(n)[:, None]
    dirty = x.copy()
    dirty[int(2.0 * SR):int(2.0 * SR) + n] += burst
    y = attenuate(dirty, SR, 0.8, (2.0, 2.25), (3500, 7500))
    assert _level(dirty, 2.05, 2.2, 4000, 7000) - _level(y, 2.05, 2.2, 4000, 7000) > 6
    assert abs(_level(dirty, 2.05, 2.2, 300, 1500) - _level(y, 2.05, 2.2, 300, 1500)) < 0.2
    assert np.abs(y[:int(1.7 * SR)] - dirty[:int(1.7 * SR)]).max() < 1e-4      # outside the mark: untouched
    # never louder anywhere (gains stay in 0..1)
    assert _level(y, 1.9, 2.4, 100, 20000) <= _level(dirty, 1.9, 2.4, 100, 20000) + 0.01


def test_attenuate_near_refuses_without_a_band_and_with_silent_sides(tmp_path):
    from aftertake_engine.chain import attenuate, render
    x = _noise(5.0, seed=4) * 0.01
    p = _song_project(tmp_path, x)
    _mark(p, start=2.0, end=2.4)
    with pytest.raises(ProjectError, match="대역"):
        render(p, "m1", [{"kind": "attenuate", "on": True, "amount": 0.5}], draft=True)
    loud = x.copy()
    loud[int(2.0 * SR):int(2.4 * SR)] += _bandnoise(int(0.4 * SR), 2000, 6000, 1) * 0.3
    gate = np.r_[np.zeros(int(1.9 * SR)), np.ones(int(0.6 * SR)), np.zeros(len(x) - int(2.5 * SR))][:, None]
    with pytest.raises(ProjectError, match="조용"):
        attenuate(loud * gate, SR, 0.5, (2.0, 2.4), (2000, 6000))      # rests on both sides: no reference


def test_check_chain_keeps_the_reference_and_is_idempotent():
    from aftertake_engine.chain import check_chain, describe
    c = check_chain([{"kind": "attenuate", "on": True, "amount": 0.5, "ref": "repeat", "offset": 62.2894},
                     {"kind": "declick", "on": False, "amount": 1}])
    assert c == check_chain(c)
    att = next(x for x in c if x["kind"] == "attenuate")
    assert att["ref"] == "repeat" and att["offset"] == 62.289
    assert describe(c) == "기준만큼(다른 반복) 50"
    assert check_chain([{"kind": "attenuate"}])[0]["ref"] == "near"
    for bad in ([{"kind": "attenuate", "ref": "side"}], [{"kind": "attenuate", "ref": "repeat", "offset": 0.1}],
                [{"kind": "attenuate", "ref": "repeat", "offset": float("nan")}]):
        with pytest.raises(ProjectError):
            check_chain(bad)


# -- 다른 반복 ----------------------------------------------------------------------------------------

LINE = [(0.0, 0.4, 64), (0.45, 0.85, 67), (0.9, 1.6, 69)]
WORDS = ["너를", "또", "기다려"]


def _chorus_song(tmp_path, starts=(2.0, 8.0, 14.0), sec=18.0, shift=0.0, burst_at=8.6, transpose_last=False,
                 burst=0.6, word_error=None):
    seq = []
    for i, t in enumerate(starts):
        up = 2 if transpose_last and i == len(starts) - 1 else 0
        seq += [(t + s, t + e, p + up) for s, e, p in LINE]
    v = _voice(seq, sec, partials=12)
    drums = np.zeros(int(sec * SR))
    for k in np.arange(0.0, sec, 0.5):                       # a beat that repeats exactly
        i = int(k * SR)
        n = int(0.05 * SR)
        drums[i:i + n] += np.random.default_rng(int(k * 2)).standard_normal(n) * np.exp(-np.arange(n) / 600) * 0.2
    x = np.stack([v + drums] * 2, 1) + _noise(sec, seed=7) * 0.01
    if burst_at is not None:
        n = int(0.06 * SR)
        x[int(burst_at * SR):int(burst_at * SR) + n] += _bandnoise(n, 3000, 9000, 11) * np.hanning(n)[:, None] * burst
    err = word_error or {}                                   # per repetition: word times off by this much
    lines = [{"text": "너를 또 기다려", "start": t, "end": t + 1.6, "section": "후렴",
              "words": [{"w": w, "s": round(t + s + shift + err.get(i, 0.0), 3),
                         "e": round(t + e + shift + err.get(i, 0.0), 3), "est": False}
                        for w, (s, e, _) in zip(WORDS, LINE)]} for i, t in enumerate(starts)]
    return _song_project(tmp_path, x, lines), seq


def test_donors_find_the_other_repetitions_and_line_them_up(tmp_path):
    from aftertake_engine.donors import find_donors
    # the last repetition's word times are 47 ms late (Whisper-style error); the first's are right
    p, _ = _chorus_song(tmp_path, word_error={2: 0.047})
    _mark(p, start=8.55, end=8.75)
    r = find_donors(p, "m1")
    offs = sorted(d["offset"] for d in r["donors"])
    assert len(offs) == 2
    assert abs(offs[0] + 6.0) < 0.004 and abs(offs[1] - 6.0) < 0.004      # the 47 ms is found and taken out
    assert all(d["score"] > 0.5 and not d["flags"] for d in r["donors"])
    saved = read_json(p.root / "donors.json")
    assert saved["searches"][0]["mark_id"] == "m1" and saved["searches"][0]["lyrics_offset"] == 0
    assert all(isinstance(d["offset"], float) for d in saved["searches"][0]["donors"])


def test_a_transposed_repetition_is_flagged_and_not_picked(tmp_path):
    from aftertake_engine.donors import pick, search
    from aftertake_engine.project import decode
    p, _ = _chorus_song(tmp_path, transpose_last=True)
    m = _mark(p, start=8.55, end=8.75)
    audio = decode(p.audio_path, SR, 2)
    found = {round(d["offset"]): d for d in search(p, m, audio, SR)}
    assert "key" in found[6]["flags"] and not found[-6]["flags"]
    assert round(pick(p, m, audio, SR)["offset"]) == -6


def test_render_with_another_repetition_cuts_the_burst_and_records_the_donor(tmp_path):
    from aftertake_engine.chain import render
    p, _ = _chorus_song(tmp_path)
    _mark(p, start=8.55, end=8.75, chain=[{"kind": "attenuate", "on": True, "amount": 0.8, "ref": "repeat"}])
    item = render(p, "m1")
    assert item["donor"]["auto"] and abs(abs(item["donor"]["offset"]) - 6.0) < 0.01
    att = next(c for c in item["chain"] if c["kind"] == "attenuate")
    assert att["offset"] == item["donor"]["offset"]                 # opening it as cards keeps the donor
    from aftertake_engine.project import decode
    out = decode(p.root / item["file"], SR, 2)
    src = decode(p.audio_path, SR, 2)
    assert _level(src, 8.6, 8.66, 3000, 9000) - _level(out, 8.6, 8.66, 3000, 9000) > 3
    assert abs(_level(src, 8.55, 8.75, 200, 2000) - _level(out, 8.55, 8.75, 200, 2000)) < 0.5   # in the mark
    assert abs(_level(src, 8.0, 8.4, 200, 2000) - _level(out, 8.0, 8.4, 200, 2000)) < 0.3
    assert item["melody"]["kept"] is not False


# -- 고정음 ---------------------------------------------------------------------------------------------

def _whistle_song(sec=12.0):
    seq = [(0.5 + 1.0 * k, 1.4 + 1.0 * k, 57 + (k * 5) % 12) for k in range(11)]
    v = _voice(seq, sec, partials=30, vibrato=0.1)
    gate = np.zeros(int(sec * SR))
    for s, e, _ in seq:
        gate[int((s + 0.2) * SR):int((e - 0.1) * SR)] = 1
    gate = np.convolve(gate, np.hanning(960) / 480, "same")
    t = np.arange(len(gate)) / SR
    w = gate * 0.004 * np.sin(2 * np.pi * 5215 * t)
    return np.stack([v + w] * 2, 1).astype(np.float32), seq


def test_tonal_takes_a_whistle_in_its_band_and_leaves_the_partials():
    from aftertake_engine.chain import process
    x, seq = _whistle_song()
    s, e, p0 = seq[4]                                             # 4.5-5.4 s
    y = process(x, SR, [{"kind": "tonal", "on": True, "amount": 1.0}], (5150, 5280), (s, e))
    assert _level(x, s + 0.3, e - 0.2, 5200, 5230) - _level(y, s + 0.3, e - 0.2, 5200, 5230) > 6
    f0 = 440 * 2 ** ((p0 - 69) / 12)
    for k in (14, 16):              # the note's partials in the band's soft edges (4889, 5588 Hz) stay: no band EQ
        lo, hi = k * f0 - 15, k * f0 + 15
        assert abs(_level(x, s + 0.3, e - 0.2, lo, hi) - _level(y, s + 0.3, e - 0.2, lo, hi)) < 0.5


def test_tonal_without_a_band_needs_the_sung_pitch_to_take_a_whistle():
    from aftertake_engine.chain import process
    from aftertake_engine.spectral import f0_from_melody
    x, seq = _whistle_song()
    s, e, _ = seq[5]                    # A#3: 5215 Hz sits 0.37 off its partials (on F4's 15th it would be spared)
    chain = [{"kind": "tonal", "on": True, "amount": 1.0}]
    assert np.abs(process(x, SR, chain, None, (s, e)) - x).max() < 1e-4      # can't tell: left alone
    melody = {"hop": HOP, "tracks": [{"part": "vocals", "notes": [], "contour": _contour(seq, 12.0, 0.1)}]}
    y = process(x, SR, chain, None, (s, e), lambda t: f0_from_melody(melody, t))
    assert _level(x, s + 0.3, e - 0.2, 5200, 5230) - _level(y, s + 0.3, e - 0.2, 5200, 5230) > 6


def test_tone_search_finds_the_same_whistle_elsewhere(tmp_path):
    from aftertake_engine.similar import find_similar
    x, seq = _whistle_song()
    p = _song_project(tmp_path, x)
    s, e, _ = seq[4]
    _mark(p, start=s, end=e, fmin=5150, fmax=5280, chain=[{"kind": "tonal", "on": True, "amount": 0.5}])
    r = find_similar(p, "m1", 12)
    assert r["algorithm"] == "tone-v1" and abs(r["tone_hz"] - 5215) < 6
    starts = [x["start"] for x in r["suggestions"]]
    hits = sum(any(abs(st - (ss + 0.2)) < 0.3 for st in starts) for ss, ee, _ in seq if ss != s)
    assert hits >= 8
    assert all("~5215@" in x["id"] or "~5209@" in x["id"] or "~5221@" in x["id"] for x in r["suggestions"])


# -- 배음 제한 ------------------------------------------------------------------------------------------

def test_harmonics_keep_a_cut_on_the_partials_or_between_them(tmp_path):
    from aftertake_engine.chain import render
    from aftertake_engine.project import decode
    seq = [(1.0, 4.0, 60)]
    v = _voice(seq, 5.0, partials=20, vibrato=0.0)
    x = np.stack([v, v], 1) + _noise(5.0, seed=9) * 0.01
    p = _song_project(tmp_path, x)
    write_json(p.root / "melody.json", {"schema_version": 1, "hop": HOP,
                                        "tracks": [{"part": "vocals", "name": "보컬", "source": "pitch",
                                                    "notes": [{"s": 1.0, "e": 4.0, "pitch": 60, "cents": 0}],
                                                    "contour": _contour(seq, 5.0, 0.0)}]})
    f0 = 440 * 2 ** ((60 - 69) / 12)
    on = lambda k: (k * f0 - 3, k * f0 + 3)
    gap = lambda k: ((k + 0.4) * f0, (k + 0.6) * f0)
    eq = [{"kind": "eq", "on": True, "amount": 1.0}]
    results = {}
    for mode in ("partials", "gaps"):
        _mark(p, start=2.0, end=3.0, fmin=1000, fmax=5000, pitch=60, pitch_part="vocals", harmonics=mode, chain=eq)
        item = render(p, "m1")
        results[mode] = decode(p.root / item["file"], SR, 2)
    src = decode(p.audio_path, SR, 2)
    k = 8                                                           # 2093 Hz, inside the band
    d_on = {m: _level(src, 2.2, 2.8, *on(k)) - _level(y, 2.2, 2.8, *on(k)) for m, y in results.items()}
    d_gap = {m: _level(src, 2.2, 2.8, *gap(k)) - _level(y, 2.2, 2.8, *gap(k)) for m, y in results.items()}
    assert d_on["partials"] > 6 and d_gap["partials"] < 1.5
    assert d_gap["gaps"] > 4 and d_on["gaps"] < 1.0


def test_partials_need_a_known_pitch(tmp_path):
    from aftertake_engine.chain import render
    p = _song_project(tmp_path, _noise(4.0) * 0.1)
    _mark(p, start=1.0, end=2.0, harmonics="partials", chain=[{"kind": "eq", "on": True, "amount": 0.5}])
    with pytest.raises(ProjectError, match="음높이"):
        render(p, "m1")


# -- melody check ---------------------------------------------------------------------------------------

def test_a_note_cut_to_silence_is_removed_but_a_quietly_moved_chord_still_moved():
    from aftertake_engine.checks import melody_check
    t = np.arange(int(3 * SR)) / SR
    chord = lambda fs, amp: sum(np.sin(2 * np.pi * f * k * t) / k for f in fs for k in range(1, 6)) * amp * \
        ((t >= 0.5) & (t < 2.5))
    x = chord([261.6, 329.6, 392.0], 0.1)
    X = np.stack([x, x], 1).astype(np.float32)
    silent = X.copy()
    silent[SR:2 * SR] = 0
    r = melody_check(X, silent, SR, [[1.0, 2.0]])
    assert r["kept"] is True and r["removed"] and abs(r["removed"][0][0] - 1.0) < 0.05
    moved = X.copy()
    q = chord([277.2, 349.2, 415.3], 0.008)             # 0.08x: quiet but above the floor (3% of the loud level)
    moved[SR:2 * SR] = np.stack([q, q], 1)[SR:2 * SR]
    r2 = melody_check(X, moved, SR, [[1.0, 2.0]])
    assert r2["kept"] is False and not r2["removed"]


# -- MCP ------------------------------------------------------------------------------------------------

def test_mcp_instructions_stay_short_and_put_the_rules_first():
    from aftertake_engine import mcp_server
    text = mcp_server.mcp.instructions
    assert len(text) <= 3200
    assert "Rules first" in text[:200] and "credits" in text[:400]


def test_mcp_find_donors(tmp_path, monkeypatch):
    from aftertake_engine import mcp_server
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    p, _ = _chorus_song(tmp_path)
    _mark(p, start=8.55, end=8.75)
    r = mcp_server.find_donors(str(p.root), "m1")
    assert len(r["donors"]) == 2 and r["algorithm"] == "lyrics-env-v1"


# -- review fixes --------------------------------------------------------------------------------------

def test_a_picked_note_keeps_its_own_pitch_for_the_tone_card_even_without_melody():
    from aftertake_engine.spectral import f0_from_melody, sung_pitch
    t = np.arange(0, 3, 0.1)
    mark = {"start": 1.0, "end": 2.0, "pitch": 69, "pitch_part": "keyboard"}
    no_melody = f0_from_melody(None, t, mark)
    assert np.allclose(no_melody[(t >= 1.0) & (t <= 2.0)], 440.0) and not no_melody[t < 0.95].any()
    melody = {"hop": HOP, "tracks": [{"part": "vocals", "notes": [], "contour": [60.0] * 300}]}
    p = sung_pitch(melody, t, mark)
    assert np.allclose(p[(t >= 1.0) & (t <= 2.0)], 440.0)                         # the keyboard note inside
    assert np.allclose(p[t < 0.95], 440 * 2 ** ((60 - 69) / 12))                  # the vocal elsewhere


def test_donor_envelopes_have_one_length_even_off_the_song():
    from aftertake_engine.donors import _env
    audio = _noise(3.0)
    a = _env(audio, SR, -2.0, -0.5)                      # wholly before the song
    b = _env(audio, SR, 1.0, 2.5)
    c = _env(audio, SR, 2.0, 3.5)                        # past the end
    assert a.shape == b.shape == c.shape


def test_a_mark_just_after_a_line_still_belongs_to_it():
    from aftertake_engine.donors import marked_line
    lines = [{"text": "a", "start": 0, "end": 2, "words": [{"w": "a", "s": 1.0, "e": 2.0}]}]
    assert marked_line(lines, 2.05, 2.75, 0.0) == 0       # 0.05 s after the last word, 0.7 s long
    assert marked_line(lines, 2.5, 3.2, 0.0) is None


def test_tone_search_sees_the_very_start_of_the_song():
    from aftertake_engine.similar import tone_search
    t = np.arange(int(3 * SR)) / SR
    x = 0.01 * np.sin(2 * np.pi * 5215 * t) * (t < 0.12) + 0.001 * np.random.default_rng(1).standard_normal(len(t))
    x2 = np.stack([x, x], 1).astype(np.float32)
    found = tone_search(x2, SR, 5215.0)
    assert found and 0.0 <= found[0]["start"] < 0.1


def test_a_donor_near_the_start_of_the_song_still_renders(tmp_path):
    from aftertake_engine.chain import render
    p, _ = _chorus_song(tmp_path, starts=(1.0, 7.0, 13.0), burst_at=7.1)
    _mark(p, start=7.05, end=7.25, chain=[{"kind": "attenuate", "on": True, "amount": 0.8, "ref": "repeat",
                                            "offset": -6.0}])
    item = render(p, "m1")                                    # its surroundings start before 0 s: padded
    assert abs(item["donor"]["offset"] + 6.0) < 0.05


def test_opposite_phase_repeats_are_not_taken_for_another_key(tmp_path):
    from aftertake_engine.donors import search
    from aftertake_engine.project import decode, encode
    p, _ = _chorus_song(tmp_path)
    audio = decode(p.audio_path, SR, 2)
    audio[:, 1] = -audio[:, 0]
    encode(audio, p.audio_path, SR)
    m = _mark(p, start=8.55, end=8.75)
    found = search(Project(p.root), m, decode(p.audio_path, SR, 2), SR)
    assert found and not any("key" in d["flags"] for d in found)


def test_the_tone_card_spares_a_partial_the_note_moves_onto_without_a_band():
    from aftertake_engine.chain import process
    from aftertake_engine.spectral import f0_from_melody
    sec = 4.0
    t = np.arange(int(sec * SR)) / SR
    f1, f2 = 300.0, 5215.0 / 18                               # the note moves so its 18th partial is 5215 Hz
    f0 = np.where(t < 2.0, f1, f2)
    ph = 2 * np.pi * np.cumsum(f0) / SR
    voice = sum(np.sin(k * ph) / k for k in range(1, 25)) * 0.2
    whistle = 0.01 * np.sin(2 * np.pi * 5215 * t) * ((t > 0.5) & (t < 1.9))
    x = np.stack([voice + whistle] * 2, 1).astype(np.float32)
    contour = [69 + 12 * np.log2((f1 if i * HOP < 2.0 else f2) / 440) for i in range(int(sec / HOP))]
    melody = {"hop": HOP, "tracks": [{"part": "vocals", "notes": [], "contour": contour}]}
    y = process(x, SR, [{"kind": "tonal", "on": True, "amount": 1.0}], None, (0.5, 1.9),
                lambda tt: f0_from_melody(melody, tt))
    assert _level(x, 0.8, 1.6, 5200, 5230) - _level(y, 0.8, 1.6, 5200, 5230) > 6     # the whistle goes
    assert abs(_level(x, 2.3, 3.5, 5200, 5230) - _level(y, 2.3, 3.5, 5200, 5230)) < 1.0   # the partial stays


# -- review fixes, 2nd round (internal verification, Grok) ----------------------------------------------

def test_attenuate_near_keeps_in_band_music_that_also_sounds_around_the_mark():
    from aftertake_engine.chain import attenuate
    x = _tones(4.0, [440, 880, 1320], amp=0.05) + _tones(4.0, [5000, 6000], amp=0.03) + _noise(4.0, seed=2) * 0.01
    n = int(0.25 * SR)
    dirty = x.copy()
    dirty[int(2.0 * SR):int(2.0 * SR) + n] += _bandnoise(n, 3600, 4600, 5) * 0.08 * np.hanning(n)[:, None]
    y = attenuate(dirty, SR, 1.0, (2.0, 2.25), (3500, 7500))
    assert _level(dirty, 2.05, 2.2, 3700, 4500) - _level(y, 2.05, 2.2, 3700, 4500) > 6      # the burst goes
    for f in (5000, 6000):                                         # the tones that also sound around it stay
        assert abs(_level(dirty, 2.05, 2.2, f - 30, f + 30) - _level(y, 2.05, 2.2, f - 30, f + 30)) < 1.0


def test_attenuate_near_keeps_a_continuing_note_with_vibrato():
    from aftertake_engine.chain import attenuate
    for vib in (0.3, 0.5):                     # a partial sweeps across bins: its median at the sides was low
        v = _voice([(0.0, 4.0, 69)], 4.0, partials=12, vibrato=vib)
        x = np.stack([v, v], 1).astype(np.float32)
        y = attenuate(x, SR, 1.0, (1.8, 2.2), (1000, 4000))
        for k in range(3, 10):
            lo, hi = 440 * k - 60, 440 * k + 60
            assert abs(_level(x, 1.85, 2.15, lo, hi) - _level(y, 1.85, 2.15, lo, hi)) < 1.0


def test_attenuate_near_refuses_an_isolated_sound_in_the_quiet():
    from aftertake_engine.chain import attenuate
    x = _noise(4.0, seed=4) * 0.001
    n = int(0.2 * SR)                                              # 5% of the stretch: its percentile is the quiet
    x[int(2.0 * SR):int(2.0 * SR) + n] += _bandnoise(n, 2000, 6000, 1) * 0.3 * np.hanning(n)[:, None]
    with pytest.raises(ProjectError, match="조용"):
        attenuate(x, SR, 0.8, (2.0, 2.2), (2000, 6000))


def test_attenuate_leaves_a_repeat_sung_a_little_off():
    from aftertake_engine.chain import attenuate
    mark = _voice([(0.0, 4.0, 64)], 4.0, partials=30, vibrato=0.15, seed=1)
    donor = _voice([(0.015, 4.0, 64.4)], 4.0, partials=30, vibrato=0.15, seed=2)   # 40 cents sharp, 15 ms late
    x, d = (np.stack([v, v], 1).astype(np.float32) for v in (mark, donor))
    y = attenuate(x, SR, 1.0, (1.8, 2.2), None, d)
    for lo in (500, 1000, 2000, 4000, 6000, 8000):
        assert abs(_level(x, 1.85, 2.15, lo, lo * 1.2) - _level(y, 1.85, 2.15, lo, lo * 1.2)) < 1.0


def test_a_picked_repetition_is_read_on_its_own_side(tmp_path):
    from aftertake_engine.chain import render
    from aftertake_engine.project import decode
    p, _ = _chorus_song(tmp_path, burst_at=2.6)                    # the first chorus: only later repetitions
    _mark(p, start=2.55, end=2.75, chain=[{"kind": "attenuate", "on": True, "amount": 0.8, "ref": "repeat"}])
    item = render(p, "m1")
    assert item["donor"]["offset"] > 5.5
    out, src = decode(p.root / item["file"], SR, 2), decode(p.audio_path, SR, 2)
    assert _level(src, 2.6, 2.66, 3000, 9000) - _level(out, 2.6, 2.66, 3000, 9000) > 3
    # read on the wrong side the reference would be silence and take the voice too
    assert abs(_level(src, 2.55, 2.75, 200, 2000) - _level(out, 2.55, 2.75, 200, 2000)) < 0.5


def test_a_donor_holding_the_same_burst_is_flagged_same(tmp_path):
    from aftertake_engine.donors import search
    from aftertake_engine.project import decode, encode
    p, _ = _chorus_song(tmp_path)
    audio = decode(p.audio_path, SR, 2)
    n = int(0.06 * SR)                                             # the mark's burst in the last chorus too
    audio[int(14.6 * SR):int(14.6 * SR) + n] += _bandnoise(n, 3000, 9000, 11) * np.hanning(n)[:, None] * 0.6
    encode(audio, p.audio_path, SR)
    m = _mark(p, start=8.55, end=8.75)
    found = {round(d["offset"]): d for d in search(Project(p.root), m, decode(p.audio_path, SR, 2), SR)}
    assert "same" in found[6]["flags"] and "same" not in found[-6]["flags"]


def test_a_best_fit_on_the_edge_of_the_search_is_flagged_timing(tmp_path):
    from aftertake_engine.donors import search
    from aftertake_engine.project import decode
    p, _ = _chorus_song(tmp_path, word_error={2: 0.2})            # 200 ms off: beyond the +-120 ms search
    m = _mark(p, start=8.55, end=8.75)
    found = {round(d["offset"]): d for d in search(p, m, decode(p.audio_path, SR, 2), SR)}
    assert "timing" in found[6]["flags"] and "timing" not in found[-6]["flags"]


def test_donor_line_mapping_ignores_ad_libs():
    from aftertake_engine.donors import _map
    tl = {"words": [{"w": "너를", "s": 1.0, "e": 1.4}, {"w": "또", "s": 1.5, "e": 1.8},
                    {"w": "기다려", "s": 1.9, "e": 2.6}]}
    dl = {"words": [{"w": "너를", "s": 7.0, "e": 7.3}, {"w": "또", "s": 7.6, "e": 7.8},
                    {"w": "기다려", "s": 7.9, "e": 8.4}, {"w": "(기다려)", "s": 8.5, "e": 9.2}]}
    assert abs(_map(1.65, tl, dl, 0.0) - 7.7) < 1e-6                 # the middle of 또 in both
    split = dict(dl, words=dl["words"][:3] + [{"w": "(oh", "s": 8.5, "e": 8.8}, {"w": "oh)", "s": 8.8, "e": 9.2}])
    assert abs(_map(1.65, tl, split, 0.0) - 7.7) < 1e-6
    glued = dict(dl, words=dl["words"][:2] + [{"w": "기다려(oh", "s": 7.9, "e": 8.6}, {"w": "oh)", "s": 8.6, "e": 9.2}])
    assert abs(_map(1.65, tl, glued, 0.0) - 7.7) < 1e-6                # an ad-lib glued to the word


def test_tonal_with_a_band_cuts_the_whistle_in_full_when_the_sung_pitch_is_known(tmp_path):
    from aftertake_engine.chain import render
    from aftertake_engine.project import decode
    for midi in (63, 67, 69):                     # D#4, G4, A4: a partial 74, 119, 65 Hz from the whistle
        seq = [(0.5, 5.5, midi)]
        v = _voice(seq, 6.0, partials=30, vibrato=0.1)
        t = np.arange(len(v)) / SR
        x = np.stack([v + 0.004 * np.sin(2 * np.pi * 5215 * t)] * 2, 1).astype(np.float32)
        p = _song_project(tmp_path / str(midi), x)
        write_json(p.root / "melody.json", {"schema_version": 1, "hop": HOP, "tracks": [
            {"part": "vocals", "name": "보컬", "source": "pitch", "notes": [], "contour": _contour(seq, 6.0, 0.1)}]})
        _mark(p, start=2.5, end=3.5, fmin=5195, fmax=5235, chain=[{"kind": "tonal", "on": True, "amount": 1.0}])
        item = render(p, "m1")
        y, src = decode(p.root / item["file"], SR, 2), decode(p.audio_path, SR, 2)
        assert [round(h) for h in item["tones"]["cut"]] == [5215]
        assert _level(src, 2.7, 3.3, 5208, 5222) - _level(y, 2.7, 3.3, 5208, 5222) > 9
        f0 = 440 * 2 ** ((midi - 69) / 12)
        fk = round(5215 / f0) * f0                                 # the nearest partial stays
        assert abs(_level(src, 2.7, 3.3, fk - 10, fk + 10) - _level(y, 2.7, 3.3, fk - 10, fk + 10)) < 0.5


def test_the_steady_rule_leaves_a_held_note_with_vibrato_alone():
    from aftertake_engine.chain import process
    from aftertake_engine.spectral import f0_from_melody
    for vib in (0.3, 0.5):
        seq = [(0.2, 5.8, 58)]                                    # A#3 held through the whole stretch
        v = _voice(seq, 6.0, partials=20, vibrato=vib)
        x = np.stack([v, v], 1).astype(np.float32)
        chain = [{"kind": "tonal", "on": True, "amount": 1.0}]
        assert np.abs(process(x, SR, chain, None, (2.7, 3.3)) - x).max() < 1e-3
        melody = {"hop": HOP, "tracks": [{"part": "vocals", "notes": [], "contour": _contour(seq, 6.0, vib)}]}
        assert np.abs(process(x, SR, chain, None, (2.7, 3.3), lambda t: f0_from_melody(melody, t)) - x).max() < 1e-3


def test_the_tone_hint_names_a_whistle_not_a_partial(tmp_path):
    from aftertake_engine.chain import render
    x, seq = _whistle_song()
    p = _song_project(tmp_path, x)
    s, e, _ = seq[5]
    _mark(p, start=s, end=e, chain=[{"kind": "tonal", "on": True, "amount": 1.0}])
    item = render(p, "m1", draft=True)                             # no melody.json: nothing cut, all left
    left = [t["hz"] for t in item["tones"]["left"]]
    assert not item["tones"]["cut"] and left and all(abs(h - 5215) < 10 for h in left)


def test_the_tone_notch_is_as_wide_as_the_line_on_each_side():
    from aftertake_engine.chain import _line_half, _tone_spectrum
    from aftertake_engine.spectral import ring_excess
    t = np.arange(int(2 * SR)) / SR
    one = 0.01 * np.sin(2 * np.pi * 5215 * t)
    two = one + 0.007 * np.sin(2 * np.pi * 5227 * t)              # a second, quieter peak 2 bins above
    halves = []
    for x in (one, two):
        x2 = np.stack([x + 1e-4 * np.random.default_rng(0).standard_normal(len(x))] * 2, 1).astype(np.float32)
        *_, pw, f, _c = _tone_spectrum(x2, SR)
        db = 10 * np.log10(pw + 1e-20)
        b = int(np.argmin(np.abs(f - 5215)))
        halves.append(_line_half(db, ring_excess(db, f), b, float(f[1] - f[0])))
    df = SR / 8192
    assert np.allclose(halves[0], (3 * df, 3 * df))
    assert np.isclose(halves[1][0], 3 * df) and halves[1][1] > 3 * df     # wider above only


def test_a_picked_note_fills_its_span_where_the_contour_leaves_it():
    from aftertake_engine.spectral import f0_from_melody, sung_pitch
    t = np.arange(0, 3, 0.01)
    contour = [69.0] * 150 + [72.0] * 150                          # the part slides up a minor third at 1.5 s
    melody = {"hop": HOP, "tracks": [{"part": "vocals", "notes": [], "contour": contour}]}
    mark = {"start": 1.0, "end": 2.0, "pitch": 69, "pitch_part": "vocals"}
    own = f0_from_melody(melody, t, mark)
    inside = (t >= 1.0) & (t <= 2.0)
    assert np.allclose(own[inside], 440.0) and not own[(t < 0.95) | (t > 2.05)].any()
    assert np.allclose(sung_pitch(melody, t, mark)[inside], 440.0)          # the tone card agrees with the mask


def test_partials_on_a_point_mark_still_change_the_note(tmp_path):
    from aftertake_engine.chain import render
    from aftertake_engine.project import decode
    v = _voice([(0.5, 3.5, 69)], 4.0, partials=12, vibrato=0.0)
    p = _song_project(tmp_path, np.stack([v, v], 1).astype(np.float32))
    _mark(p, start=2.0, end=2.0, fmin=1000, fmax=5000, pitch=69, pitch_part="vocals", harmonics="partials",
          chain=[{"kind": "eq", "on": True, "amount": 1.0}])
    item = render(p, "m1")
    y, src = decode(p.root / item["file"], SR, 2), decode(p.audio_path, SR, 2)
    assert _level(src, 1.97, 2.03, 1700, 1820) - _level(y, 1.97, 2.03, 1700, 1820) > 3     # the 4th partial


def test_a_quieter_decay_is_not_called_removed():
    from aftertake_engine.checks import melody_check
    t = np.arange(int(3 * SR)) / SR
    note = sum(np.sin(2 * np.pi * 330 * k * t) / k for k in range(1, 6)) * 0.1 * \
        np.exp(-np.maximum(t - 0.5, 0) * 3) * (t >= 0.5)
    X = np.stack([note, note], 1).astype(np.float32)
    r = melody_check(X, X * 0.8, SR, [[0.5, 2.9]])                 # dips under the floor ~70 ms sooner
    assert not r["removed"]


def test_tone_search_ids_stay_apart_from_other_searches(tmp_path):
    from aftertake_engine.similar import find_similar
    x, seq = _whistle_song()
    p = _song_project(tmp_path, x)
    s, e, _ = seq[4]
    _mark(p, start=s, end=e, fmin=5150, fmax=5280, chain=[{"kind": "tonal", "on": True, "amount": 0.5}])
    place = find_similar(p, "m1", 12)["suggestions"][0]
    near = round(place["start"] + 0.012, 3)                        # within SAME_PLACE of a tone place

    def again(algorithm, sid, hz=None):
        old = {"mark_id": "m1", "algorithm": algorithm,
               "suggestions": [{"id": sid, "start": near, "end": near, "score": 0.7}]}
        if hz is not None:
            old["tone_hz"] = hz
        write_json(p.root / "suggestions.json", {"schema_version": 1, "searches": [old]})
        return {q["id"] for q in find_similar(p, "m1", 12)["suggestions"]}

    assert "m1@1" not in again("stand-out-v1", "m1@1")               # another kind of search: a new id
    assert "m1~5300@1" not in again("tone-v1", "m1~5300@1", 5300.0)   # another tone: a new id
    assert "m1~5209@1" in again("tone-v1", "m1~5209@1", 5209.0)       # the next bin, same tone: kept


def test_a_stem_draft_with_whole_song_cards_is_refused_and_harmonics_stay_recorded(tmp_path):
    from aftertake_engine.chain import render
    from aftertake_engine.stems import import_stems
    from test_engine import _song, _stem_project
    voc, inst = _song(8, seed=3, s_at=(3.25,))
    p, raw = _stem_project(tmp_path, voc + inst, {"vocals": voc, "instrumental": inst})
    import_stems(p, raw, log=lambda *_: None)
    mark = {"id": "m1", "start": 3.25, "end": 3.33, "kind": "noise", "note": "", "stem": "vocals"}
    write_json(p.root / "marks.json", {"schema_version": 1, "marks": [mark]})
    with pytest.raises(ProjectError, match="다른 이펙트"):
        render(p, "m1", [{"kind": "deess", "on": True, "amount": 1.0}, {"kind": "tonal", "on": True, "amount": 0.5}],
               draft=True)
    cards = [{"kind": "declick", "on": True, "amount": 0.5}, {"kind": "deess", "on": True, "amount": 1.0}]
    plain = render(p, "m1", cards, draft=True)
    write_json(p.root / "marks.json", {"schema_version": 1, "marks": [{**mark, "harmonics": "gaps"}]})
    masked = render(p, "m1", cards, draft=True)
    from aftertake_engine.project import decode
    # declick on a stem: nothing is masked, but the setting is recorded (opening the draft keeps the recipe)
    assert masked["harmonics"] == "gaps" and "harmonics" not in plain
    assert np.allclose(decode(p.root / masked["file"], SR, 2), decode(p.root / plain["file"], SR, 2), atol=1e-6)


def test_check_chain_speaks_the_apps_language(monkeypatch):
    from aftertake_engine.chain import check_chain
    monkeypatch.setenv("AFTERTAKE_LANG", "en")
    with pytest.raises(ProjectError, match="Unknown effect"):
        check_chain([{"kind": "reverb"}])
    with pytest.raises(ProjectError, match=r"^The strength of deess is 0-1"):
        check_chain([{"kind": "deess", "amount": 2}])               # the card's kind, not its Korean name


def test_without_a_band_a_bass_line_is_no_tone_even_with_the_sung_pitch():
    from aftertake_engine.chain import process
    from aftertake_engine.spectral import f0_from_melody
    t = np.arange(int(6 * SR)) / SR
    notes = [58.27, 65.41, 58.27, 49.0, 58.27, 65.41]               # a bass line, a note a second, 49-65 Hz
    f = np.array(notes)[np.minimum((t // 1).astype(int), 5)]
    bass = 0.3 * np.sin(2 * np.pi * np.cumsum(f) / SR)
    seq = [(0.2, 5.8, 63)]
    v = _voice(seq, 6.0, partials=12, vibrato=0.1)
    x = np.stack([v + bass] * 2, 1).astype(np.float32)
    melody = {"hop": HOP, "tracks": [{"part": "vocals", "notes": [], "contour": _contour(seq, 6.0, 0.1)}]}
    y = process(x, SR, [{"kind": "tonal", "on": True, "amount": 1.0}], None, (2.0, 3.0),
                lambda tt: f0_from_melody(melody, tt))
    # under half the sung pitch a tone passes for no partial; below 1 kHz a moving one is a bass note: kept
    assert abs(_level(x, 2.1, 2.9, 50, 70) - _level(y, 2.1, 2.9, 50, 70)) < 0.5


def test_attenuate_near_refuses_an_isolated_sound_marked_as_a_point():
    from aftertake_engine.chain import attenuate
    x = _noise(4.0, seed=4) * 0.0001
    n = int(0.04 * SR)
    x[int(1.98 * SR):int(1.98 * SR) + n] += _bandnoise(n, 2000, 6000, 1) * 0.3 * np.hanning(n)[:, None]
    with pytest.raises(ProjectError, match="조용"):                  # the point is the sound, not the quiet around it
        attenuate(x, SR, 0.8, (2.0, 2.0), (2000, 6000))


def test_a_picked_repetition_refined_under_half_a_second_still_renders(tmp_path):
    from aftertake_engine.chain import render
    t = np.arange(int(6 * SR)) / SR
    beat = np.sin(2 * np.pi * 900 * t) * np.exp(-(t % 0.48) * 30)    # a phrase repeating every 0.48 s
    x = np.stack([beat * 0.3] * 2, 1).astype(np.float32) + _noise(6.0, seed=3) * 0.001
    p = _song_project(tmp_path, x)
    _mark(p, start=2.0, end=2.3, chain=[{"kind": "attenuate", "on": True, "amount": 0.8, "ref": "repeat",
                                          "offset": 0.5}])
    item = render(p, "m1")                                         # aligned to 0.48 s: still that repetition
    att = next(c for c in item["chain"] if c["kind"] == "attenuate")
    assert att["offset"] == 0.5 and abs(item["donor"]["offset"] - 0.48) < 0.01


# -- re-review fixes (Codex, Grok) ----------------------------------------------------------------------

def test_attenuate_near_refuses_an_isolated_vowel_and_a_short_sound_inside_a_longer_mark():
    from aftertake_engine.chain import attenuate
    v = _voice([(2.05, 2.25, 69)], 4.0, partials=20, vibrato=0.1, amp=0.005, seed=2) - _voice([], 4.0, seed=2)
    x = np.stack([v, v], 1).astype(np.float32) + _noise(4.0, seed=6) * 0.0008
    with pytest.raises(ProjectError, match="조용"):              # its energy is in a few bins: judged on energy
        attenuate(x, SR, 1.0, (2.05, 2.25), (1500, 8000))
    y = _noise(4.0, seed=4) * 0.0008
    n = int(0.08 * SR)
    y[int(2.1 * SR):int(2.1 * SR) + n] += _bandnoise(n, 2000, 6000, 1) * 0.3
    with pytest.raises(ProjectError, match="조용"):              # a fifth of the mark: its loud frames count
        attenuate(y, SR, 1.0, (1.95, 2.35), (2000, 6000))


def test_a_straight_held_partial_takes_no_slot_from_the_whistle():
    from aftertake_engine.chain import process
    from aftertake_engine.spectral import f0_from_melody
    seq = [(0.2, 5.8, 58)]                                         # A#3 held with no vibrato
    v = _voice(seq, 6.0, partials=16, vibrato=0.0)
    t = np.arange(len(v)) / SR
    x = np.stack([v + 0.004 * np.sin(2 * np.pi * 5250 * t) * ((t > 2.4) & (t < 3.6))] * 2, 1).astype(np.float32)
    melody = {"hop": HOP, "tracks": [{"part": "vocals", "notes": [], "contour": _contour(seq, 6.0, 0.0)}]}
    report = {}                                                    # 5250 Hz: 22.5 times the note, no partial
    y = process(x, SR, [{"kind": "tonal", "on": True, "amount": 1.0}], None, (2.5, 3.5),
                lambda tt: f0_from_melody(melody, tt), report=report)
    assert [round(tn["hz"]) for tn in report["tones"]["tones"]] == [5250]      # the whistle, no partial
    assert _level(x, 2.6, 3.4, 5240, 5260) - _level(y, 2.6, 3.4, 5240, 5260) > 5
    for k in (5, 8, 14):                                           # the note's partials stay
        fk = 440 * 2 ** ((58 - 69) / 12) * k
        assert abs(_level(x, 2.6, 3.4, fk - 10, fk + 10) - _level(y, 2.6, 3.4, fk - 10, fk + 10)) < 0.5


def test_the_tone_search_band_keeps_the_partial_beside_the_whistle(tmp_path):
    from aftertake_engine.chain import render
    from aftertake_engine.project import decode
    seq = [(0.5, 5.5, 65)]                                         # F4: its 15th partial at 5238 Hz
    v = _voice(seq, 6.0, partials=20, vibrato=0.0)
    t = np.arange(len(v)) / SR
    x = np.stack([v + 0.004 * np.sin(2 * np.pi * 5215 * t)] * 2, 1).astype(np.float32)
    p = _song_project(tmp_path, x)
    write_json(p.root / "melody.json", {"schema_version": 1, "hop": HOP, "tracks": [
        {"part": "vocals", "name": "보컬", "source": "pitch", "notes": [], "contour": _contour(seq, 6.0, 0.0)}]})
    _mark(p, start=2.5, end=3.5, fmin=5195, fmax=5235, chain=[{"kind": "tonal", "on": True, "amount": 1.0}])
    item = render(p, "m1")                                         # the band + 마커 gives a tone search's place
    y, src = decode(p.root / item["file"], SR, 2), decode(p.audio_path, SR, 2)
    assert _level(src, 2.7, 3.3, 5208, 5222) - _level(y, 2.7, 3.3, 5208, 5222) > 9
    assert abs(_level(src, 2.7, 3.3, 5231, 5245) - _level(y, 2.7, 3.3, 5231, 5245)) < 2


def test_a_whistle_past_the_40th_partial_is_still_named(tmp_path):
    from aftertake_engine.chain import render
    seq = [(0.5, 5.5, 45)]                                         # A2: 5215 Hz is its 47th partial
    v = _voice(seq, 6.0, partials=8, vibrato=0.1)
    t = np.arange(len(v)) / SR
    gate = (t > 2.3) & (t < 3.4)
    x = np.stack([v + 0.004 * np.sin(2 * np.pi * 5215 * t) * gate] * 2, 1).astype(np.float32)
    p = _song_project(tmp_path, x)
    write_json(p.root / "melody.json", {"schema_version": 1, "hop": HOP, "tracks": [
        {"part": "vocals", "name": "보컬", "source": "pitch", "notes": [], "contour": _contour(seq, 6.0, 0.1)}]})
    _mark(p, start=2.5, end=3.3, chain=[{"kind": "tonal", "on": True, "amount": 1.0}])
    item = render(p, "m1", draft=True)
    assert any(abs(tn["hz"] - 5215) < 10 for tn in item["tones"]["left"])


def test_a_steady_bass_note_just_above_80_hz_is_left_alone():
    from aftertake_engine.chain import process
    from aftertake_engine.spectral import f0_from_melody
    seq = [(0.2, 5.8, 64)]
    v = _voice(seq, 6.0, partials=8, vibrato=0.1, amp=0.05)
    t = np.arange(len(v)) / SR
    for hz in (80.5, 82.4, 86.0):
        x = np.stack([v + 0.3 * np.sin(2 * np.pi * hz * t)] * 2, 1).astype(np.float32)
        melody = {"hop": HOP, "tracks": [{"part": "vocals", "notes": [], "contour": _contour(seq, 6.0, 0.1)}]}
        y = process(x, SR, [{"kind": "tonal", "on": True, "amount": 1.0}], None, (2.5, 3.5),
                    lambda tt: f0_from_melody(melody, tt))
        assert abs(_level(x, 2.6, 3.4, hz - 3, hz + 3) - _level(y, 2.6, 3.4, hz - 3, hz + 3)) < 0.5, hz


def test_a_contour_on_the_next_note_is_not_the_picked_one():
    from aftertake_engine.spectral import f0_from_melody
    t = np.arange(0, 3, 0.01)
    mark = {"start": 1.0, "end": 2.0, "pitch": 60, "pitch_part": "vocals"}
    for c, want in ((60.5, 60.5), (61.0, 60.0), (59.0, 60.0)):
        melody = {"hop": HOP, "tracks": [{"part": "vocals", "notes": [], "contour": [c] * 300}]}
        own = f0_from_melody(melody, t, mark)[(t >= 1.0) & (t <= 2.0)]
        assert np.allclose(own, 440 * 2 ** ((want - 69) / 12)), c


def test_similar_and_donors_populated_low_bands():
    from aftertake_engine import donors, similar

    pop = similar.populated_bands(SR)
    assert not pop[:5].all() and pop[-5:].all()
    rows = donors._band_rows((150.0, 260.0), SR)
    assert rows.sum() >= 2
    assert np.all(rows <= pop)

    t = np.arange(int(1.5 * SR)) / SR
    burst = np.zeros_like(t)
    s, e = int(0.45 * SR), int(0.55 * SR)
    burst[s:e] = 0.5 * np.sin(2 * np.pi * 200 * t[s:e])
    x = np.stack([burst + 0.005 * np.sin(2 * np.pi * 440 * t)] * 2, 1).astype(np.float32)
    res = similar.search(x, SR, 0.45, 0.55, band=(150.0, 260.0))
    assert res["template"][0] < 0.5


def test_donors_align_flat_side_no_false_timing():
    from aftertake_engine.donors import _align

    x = np.zeros((int(6.0 * SR), 2), np.float32)
    off, score, inside = _align(x, SR, 2.0, 2.5, guess=2.0, lag=0.2, side="before")
    assert off == 2.0 and score == 0.0 and inside is False


def test_melody_silent_stem_unvoiced_and_clamps_negative_midi(tmp_path):
    from aftertake_engine import melody
    from test_engine import _smf

    c = melody.contour(np.zeros(SR, np.float32), SR, "vocals")
    assert np.all(np.isnan(c))

    mid = tmp_path / "early.mid"
    mid.write_bytes(_smf([[(10, b"\x90\x3c\x64"), (480, b"\x80\x3c\x00")]]))
    ns = melody.midi_notes(mid, [{"start": 0.0, "end": 5.0, "lag": 2400}], SR)
    assert ns and ns[0]["s"] == 0.0


def test_checkup_clamps_boundaries_and_low_sr():
    from aftertake_engine import checkup

    x = np.zeros((int(1.0 * SR), 2), np.float32)
    x[:8, :] = 1.0
    x[-8:, :] = 1.0
    clips = checkup.check_clipping(x, SR)
    assert all(0.0 <= c["start"] and c["end"] <= 1.0 for c in clips)

    P = np.ones((20, 65), np.float64)
    f = np.linspace(0, 8000, 65)   # 16 kHz sample rate (Nyquist 8 kHz)
    assert checkup.check_top(P, f) == []


def test_stems_part_of_double_digit_and_side_energy():
    from aftertake_engine import stems

    assert stems._part_of("vocals-10.wav") == ("vocals", 10)
    t = np.arange(int(1.0 * SR)) / SR
    tone = (0.4 * np.sin(2 * np.pi * 440 * t)).astype(np.float32)
    # Anti-phase stereo stem (L = tone, R = -tone): mid is identically zero
    stem = np.stack([tone, -tone], 1)
    mix = stem.copy()
    fixed_stem = stem * 0.5
    out = stems.guided(mix, stem, fixed_stem, SR)
    assert np.sqrt(np.mean(out ** 2)) < np.sqrt(np.mean(mix ** 2)) * 0.75


# -- 쉬머/공진 (deshimmer) -------------------------------------------------------------------------------

def _shimmer_scene(sec=4.0, hits=True):
    """A held voice (200/400/600 Hz), a held 6.1 kHz shimmer between its partials, faint hiss, and (with `hits`)
    drum hits whose metallic partials ring out over ~50 ms: (signal, hit times)."""
    t = np.arange(int(sec * SR)) / SR
    rng = np.random.default_rng(1)
    voice = sum(0.2 / k * np.sin(2 * np.pi * 200 * k * t) for k in (1, 2, 3))
    x = voice + 0.01 * np.sin(2 * np.pi * 6100 * t) + 0.002 * rng.standard_normal(len(t))
    times = [0.4 + 0.5 * k for k in range(7)] if hits else []
    for t0 in times:
        a, n = int(t0 * SR), int(0.08 * SR)
        tt = np.arange(n) / SR
        h = np.zeros(n)
        h[0] = 0.5
        h += sum(0.08 * np.sin(2 * np.pi * fr * tt + rng.uniform(0, 6)) for fr in (4730, 5310, 7420, 8890, 10350)) \
            * np.exp(-tt / 0.012)
        h += 0.05 * rng.standard_normal(n) * np.exp(-tt / 0.01)
        x[a:a + n] += h
    return np.stack([x, x], axis=1).astype(np.float32), times


def test_deshimmer_cuts_a_held_shimmer_and_keeps_the_voice_and_the_hits():
    from aftertake_engine.bands import split_band
    from aftertake_engine.chain import deshimmer

    x, times = _shimmer_scene()
    y = deshimmer(x, SR, 1.0)
    assert _level(x, 1.0, 3.0, 6050, 6150) - _level(y, 1.0, 3.0, 6050, 6150) > 6           # the ring: cut
    for hz in (200, 400, 600):                                                                # the voice: untouched
        assert abs(_level(x, 1.0, 3.0, hz - 10, hz + 10) - _level(y, 1.0, 3.0, hz - 10, hz + 10)) < 0.1
    # each hit and its ring-out (narrow partials standing out like a ring for ~50 ms) keeps its bite: what the
    # card changed around the hit, off the shimmer's own band, stays 20 dB under the hit (the card before
    # persistence and attack protection took ~10 dB of it)
    d = y - x
    lo, _ = split_band(d, SR, 4000, 5600)
    hi, _ = split_band(d, SR, 6600, 16000)
    hit, _ = split_band(x, SR, 4000, 16000)
    for t0 in times:
        a, n = int(t0 * SR), int(0.08 * SR)
        changed = (lo[a:a + n] ** 2).sum() + (hi[a:a + n] ** 2).sum()
        assert 10 * np.log10(changed / (hit[a:a + n] ** 2).sum()) < -20
    assert np.allclose(deshimmer(x, SR, 0.5), deshimmer(x, SR, 0.5, 4000.0))                # old calls still work


def test_deshimmer_spares_the_sung_partials_when_the_pitch_is_known():
    from aftertake_engine.chain import deshimmer, process

    x, _ = _shimmer_scene(hits=False)
    bare = deshimmer(x, SR, 1.0, lo=150.0)                    # a band mark down to 300 Hz: lo 150 Hz
    kept = deshimmer(x, SR, 1.0, lo=150.0, f0=200.0)
    for hz in (200, 400, 600):
        assert _level(x, 1.0, 3.0, hz - 10, hz + 10) - _level(bare, 1.0, 3.0, hz - 10, hz + 10) > 3   # cut as rings
        assert abs(_level(x, 1.0, 3.0, hz - 10, hz + 10) - _level(kept, 1.0, 3.0, hz - 10, hz + 10)) < 0.3
    assert _level(x, 1.0, 3.0, 6050, 6150) - _level(kept, 1.0, 3.0, 6050, 6150) > 5          # between partials: cut
    # process hands the sung pitch (melody.json's, on x's clock) to the card
    card = [{"kind": "deshimmer", "on": True, "amount": 1.0}]
    via = process(x, SR, card, band=(300.0, 8000.0), f0=lambda t: np.full(len(t), 200.0))
    plain = process(x, SR, card, band=(300.0, 8000.0))
    assert abs(_level(x, 1.0, 3.0, 390, 410) - _level(via, 1.0, 3.0, 390, 410)) < 0.3
    assert _level(x, 1.0, 3.0, 390, 410) - _level(plain, 1.0, 3.0, 390, 410) > 3


def test_shimmer_masks_hold_rings_and_light_only_what_a_hit_brought():
    from aftertake_engine.spectral import persistence_mask, transient_weight

    hot = np.zeros((12, 8), bool)
    hot[1, 1] = True                                       # one frame: no ring
    hot[3:5, 3] = True                                     # two frames: no ring
    hot[2:7, 5] = True                                     # five frames: a ring
    hot[6, 6], hot[7, 7], hot[8, 6] = True, True, True     # wandering a bin from frame to frame: still a ring
    m = persistence_mask(hot)
    assert not m[1, 1] and not m[3:5, 3].any() and m[2:7, 5].all() and m[6, 6] and m[7, 7] and m[8, 6]
    assert not (m & ~hot).any()
    mag = np.full((30, 64), 0.01)
    mag[:, 20] = 1.0                                       # a ring that holds throughout
    mag[15, :] = 1.0                                       # a hit: every bin at once
    mag[16:19, 40] = [0.8, 0.4, 0.2]                       # ...whose partial rings on
    w = transient_weight(mag)
    assert w[15, 5] > 0.9 and w[15, 40] > 0.9              # the attack
    assert w[17, 40] > 0.9                                 # its ring-out...
    assert w[25, 40] == pytest.approx(0.5)                 # ...then the flat background's even split (H = P)
    assert w[10, 20] < 0.1 and w[17, 20] < 0.1             # the held ring, before and after the hit


def test_dyneq_cuts_glare_and_mud_bursts_while_leaving_clean_signal_and_transients():
    from aftertake_engine.chain import dyneq

    sec = 3.0
    t = np.arange(int(sec * SR)) / SR
    # Steady bright voice harmonics + warm fundamental throughout
    clean = (0.15 * np.sin(2 * np.pi * 220 * t) + 0.08 * np.sin(2 * np.pi * 330 * t)
             + 0.05 * np.sin(2 * np.pi * 4400 * t))
    dirty = clean.copy()
    a, b = int(1.2 * SR), int(1.8 * SR)
    env = np.hanning(b - a)
    # Harsh glare burst at 3200 Hz + muddy boxy buildup at 280 Hz in [1.2, 1.8]
    dirty[a:b] += env * (0.28 * np.sin(2 * np.pi * 3200 * t[a:b]) + 0.25 * np.sin(2 * np.pi * 280 * t[a:b]))
    x = np.stack([dirty, dirty], axis=1).astype(np.float32)

    y = dyneq(x, SR, 1.0)
    assert _level(x, 1.3, 1.7, 3150, 3250) - _level(y, 1.3, 1.7, 3150, 3250) > 2.0
    assert _level(x, 1.3, 1.7, 250, 310) - _level(y, 1.3, 1.7, 250, 310) > 1.5
    # Clean stretch outside burst remains virtually untouched
    assert abs(_level(x, 0.2, 0.8, 200, 5000) - _level(y, 0.2, 0.8, 200, 5000)) < 0.15
    # Steady air at 4400 Hz stays preserved
    assert abs(_level(x, 0.2, 0.8, 4350, 4450) - _level(y, 0.2, 0.8, 4350, 4450)) < 0.2


def test_deess_v2_catches_korean_palatal_and_protects_stereo_hihat():
    from aftertake_engine.bands import split_band
    from aftertake_engine.chain import deess

    rng = np.random.default_rng(19)
    n = int(4.0 * SR)
    t = np.arange(n) / SR
    voice = np.zeros(n, dtype=np.float64)
    for k in range(1, 16):
        voice += (0.12 / (k ** 1.1)) * np.sin(2 * np.pi * (240.0 * k) * t)
    x = np.stack([voice, voice], axis=1)

    # Centered Korean palatal affricate/glide burst around 3.6-4.9 kHz at 1.20-1.34 s
    pal_mono = rng.standard_normal((int(0.14 * SR), 1))
    pal_raw = np.repeat(pal_mono, 2, axis=1)
    pal, _ = split_band(pal_raw.astype(np.float32), SR, 3600.0, 4900.0)
    pal = pal / (np.abs(pal).max() + 1e-9) * 0.42
    x[int(1.20 * SR):int(1.34 * SR)] += pal

    # Wide stereo hi-hat burst at 2.60-2.70 s (decorrelated L/R)
    hat_l, _ = split_band(rng.standard_normal((int(0.10 * SR), 1)).astype(np.float32), SR, 6000.0, 14000.0)
    hat_r, _ = split_band(rng.standard_normal((int(0.10 * SR), 1)).astype(np.float32), SR, 6000.0, 14000.0)
    hat = np.concatenate([hat_l / (np.abs(hat_l).max() + 1e-9) * 0.35,
                          hat_r / (np.abs(hat_r).max() + 1e-9) * 0.35], axis=1)
    x[int(2.60 * SR):int(2.70 * SR)] += hat

    y = deess(x.astype(np.float32), SR, 0.8, f0=lambda ts: np.where((ts < 1.18) | (ts > 1.36), 240.0, 0.0))
    pal_in, _ = split_band(x.astype(np.float32), SR, 3500.0, 5100.0)
    pal_out, _ = split_band(y, SR, 3500.0, 5100.0)
    assert _level(pal_in, 1.21, 1.33, 3500, 5100) - _level(pal_out, 1.21, 1.33, 3500, 5100) > 1.5
    # Wide stereo hi-hat is left untouched by Mix Mid-dominance gate
    hat_in, _ = split_band(x.astype(np.float32), SR, 6500.0, 14000.0)
    hat_out, _ = split_band(y, SR, 6500.0, 14000.0)
    assert abs(_level(hat_in, 2.61, 2.69, 6500, 14000) - _level(hat_out, 2.61, 2.69, 6500, 14000)) < 0.15


def test_deshimmer_v2_process_2khz_hash_and_side_icc_preserves_mid():
    from aftertake_engine.bands import split_band
    from aftertake_engine.chain import process

    rng = np.random.default_rng(29)
    n = int(3.0 * SR)
    t = np.arange(n) / SR
    f0 = 250.0
    voc = np.zeros(n, dtype=np.float64)
    for k in range(1, 20):
        voc += (0.14 / (k ** 1.15)) * np.sin(2 * np.pi * (f0 * k) * t)
    # 2.85 kHz metallic comb ring + half-integer inter-harmonic hash at (k+0.5)*f0
    comb = 0.14 * np.sin(2 * np.pi * 2875.0 * t)
    sig_mid = voc + comb
    # Stereo HF anti-phase glitter around 8.5 kHz in Side channel only
    glit_n, _ = split_band(rng.standard_normal((n, 1)).astype(np.float32), SR, 7500.0, 11500.0)
    glit = (glit_n[:, 0] / (np.abs(glit_n).max() + 1e-9) * 0.18).astype(np.float64)
    x = np.stack([sig_mid + glit, sig_mid - glit], axis=1).astype(np.float32)

    card = [{"kind": "deshimmer", "on": True, "amount": 0.9}]
    y = process(x, SR, card, f0=lambda ts: np.full(len(ts), f0))

    # 2.85 kHz comb ring below old 4 kHz cutoff is now caught by process()
    assert _level(x, 0.5, 2.5, 2820, 2930) - _level(y, 0.5, 2.5, 2820, 2930) > 3.5
    # Sung harmonic partial at 2.5 kHz is protected
    assert abs(_level(x, 0.5, 2.5, 2460, 2540) - _level(y, 0.5, 2.5, 2460, 2540)) < 0.35
    # Side anti-phase HF glitter was suppressed while Mid HF stays virtually identical
    sx_in = (x[:, 0] - x[:, 1]) * (2.0 ** -0.5)
    sx_out = (y[:, 0] - y[:, 1]) * (2.0 ** -0.5)
    e_in = float(np.mean(sx_in[SR:2 * SR] ** 2))
    e_out = float(np.mean(sx_out[SR:2 * SR] ** 2))
    assert 10.0 * np.log10((e_out + 1e-18) / (e_in + 1e-18)) < -1.5


def test_warmth_card_adds_2nd_harmonic_on_local_stem_and_stays_cut_only_on_unadditive():
    from aftertake_engine.chain import process
    from aftertake_engine.checks import melody_check
    from aftertake_engine.spectral import fixed_tone_fingerprint

    n = int(3.0 * SR)
    t = np.arange(n) / SR
    f0 = 330.0
    env = np.where((t >= 0.4) & (t <= 2.4), 1.0, 0.0)
    # 20 ms smooth sung fade-in/out avoids artificial square-step clicks
    fade_k = int(0.02 * SR)
    a0, b0 = int(0.4 * SR), int(2.4 * SR)
    env[a0:a0 + fade_k] = np.sin(np.linspace(0, np.pi / 2, fade_k)) ** 2
    env[b0 - fade_k:b0] = np.sin(np.linspace(np.pi / 2, 0, fade_k)) ** 2
    tone = (0.28 * env * np.sin(2 * np.pi * f0 * t))
    x = np.stack([tone, tone], axis=1).astype(np.float32)

    card = [{"kind": "warmth", "on": True, "amount": 0.8}]
    y_stem = process(x, SR, card, f0=lambda ts: np.where((ts >= 0.4) & (ts <= 2.4), f0, 0.0),
                     is_stem=True, allow_additive=True, micro_space=True)
    # 2nd harmonic at 660 Hz rises meaningfully above numerical floor (-100 dB -> > -55 dB), zero DC/silence bleed
    h2_in = _level(x, 0.8, 2.0, 640, 680)
    h2_out = _level(y_stem, 0.8, 2.0, 640, 680)
    assert h2_out > h2_in + 20.0
    assert float(np.abs(y_stem[:int(0.1 * SR)]).max()) < 1e-5
    mc = melody_check(x, y_stem, SR, [(0.4, 2.4)])
    assert mc["kept"] is True

    # Non-additive Suno stem path leaves pure clean tone untouched
    y_cut_only = process(x, SR, card, f0=lambda ts: np.where((ts >= 0.4) & (ts <= 2.4), f0, 0.0),
                         is_stem=True, allow_additive=False, micro_space=False)
    assert np.allclose(y_cut_only, x, atol=1e-5)

    # Afchar fixed_tone_fingerprint catches narrow persistent AI whistle peak
    whistle = x + (0.04 * np.sin(2 * np.pi * 5215.0 * t))[:, None].astype(np.float32)
    fp = fixed_tone_fingerprint(whistle, SR)
    assert any(abs(item["hz"] - 5215.0) < 20.0 for item in fp)


def test_hf_slew_soften_reduces_spikes_and_leaves_subthreshold_and_sine_untouched():
    from aftertake_engine.bands import split_band
    from aftertake_engine.spectral import hf_slew_soften

    rng = np.random.default_rng(42)
    sig = (rng.standard_normal((SR, 2)) * 0.05).astype(np.float32)
    for k in range(4000, SR - 4000, 4000):
        sig[k] += 0.6
        sig[k + 1] -= 0.6

    def hf_acc_stats(z):
        hi, _ = split_band(z, SR, 8000.0, 22000.0)
        acc = hi[:-2] - 2.0 * hi[1:-1] + hi[2:]
        return float(np.max(np.abs(acc))), float(np.percentile(np.abs(acc), 99.9))

    m0, p0 = hf_acc_stats(sig)
    m35, p35 = hf_acc_stats(hf_slew_soften(sig, SR, 0.35))
    m100, p100 = hf_acc_stats(hf_slew_soften(sig, SR, 1.0))
    assert m100 < m35 < m0
    assert p100 < p35 < p0

    t = np.arange(SR) / SR
    sine = np.stack([0.2 * np.sin(2.0 * np.pi * 10000.0 * t)] * 2, axis=1).astype(np.float32)
    sine_out = hf_slew_soften(sine, SR, 1.0)
    assert float(np.max(np.abs(sine_out - sine))) == 0.0
    assert abs(_level(sine_out, 0.1, 0.9, 9800, 10200) - _level(sine, 0.1, 0.9, 9800, 10200)) < 0.05

    # Sub-threshold first half and clean channel 1 stay bit-identical when channel 0 has a spike later
    half_sig = np.zeros((SR, 2), dtype=np.float32)
    half_sig[:SR // 2, 0] = 0.01 * np.sin(2.0 * np.pi * 10000.0 * t[:SR // 2])
    half_sig[3 * SR // 4, 0] = 0.8
    half_sig[3 * SR // 4 + 1, 0] = -0.8
    half_sig[:, 1] = 0.02 * np.sin(2.0 * np.pi * 10000.0 * t)
    half_out = hf_slew_soften(half_sig, SR, 1.0)
    assert float(np.max(np.abs(half_out[:int(0.4 * SR), 0] - half_sig[:int(0.4 * SR), 0]))) == 0.0
    assert np.array_equal(half_out[:, 1], half_sig[:, 1])


def test_micro_booth_ir_level_is_sr_invariant_and_warmth_handles_short_clips():
    from aftertake_engine.bands import split_band
    from aftertake_engine.chain import _micro_booth_ir, warmth

    rng = np.random.default_rng(17)
    ratios_a05 = []
    for sr_t in (44100, 48000, 96000):
        ir = _micro_booth_ir(sr_t)
        assert float(np.max(np.abs(ir[:int(0.011 * sr_t)]))) == 0.0
        assert float(np.max(np.abs(ir[-1]))) == 0.0
        noise, _ = split_band(rng.standard_normal((sr_t, 2)).astype(np.float32), sr_t, 200.0, 7000.0)
        fft_n = 1 << int(np.ceil(np.log2(len(noise) + len(ir))))
        wet = np.fft.irfft(
            np.fft.rfft(noise.astype(np.float64), n=fft_n, axis=0)
            * np.fft.rfft(ir.astype(np.float64), n=fft_n, axis=0),
            n=fft_n,
            axis=0,
        )[:len(noise)]
        dry_e = float(np.mean(noise[int(0.2 * sr_t):] ** 2))
        for a_val, lo_db, hi_db in ((0.5, -25.0, -22.0), (1.0, -22.5, -19.5)):
            wg = 0.045 + 0.045 * a_val
            wet_e = float(np.mean((wet[int(0.2 * sr_t):] * wg) ** 2))
            ratio_db = 10.0 * np.log10((wet_e + 1e-18) / (dry_e + 1e-18))
            assert lo_db <= ratio_db <= hi_db
            if a_val == 0.5:
                ratios_a05.append(ratio_db)
    assert max(ratios_a05) - min(ratios_a05) < 1.0

    # Short clips under 20 ms (32..959 samples at 48 kHz) in both mono and stereo must not fail broadcast
    for length in (32, 64, 512, 959):
        for ch in (1, 2):
            clip = (rng.standard_normal((length, ch)) * 0.1).astype(np.float32)
            for micro in (False, True):
                out = warmth(clip, SR, 0.7, allow_additive=True, micro_space=micro)
                assert out.shape == clip.shape and np.isfinite(out).all()


def test_deess_v2_protects_korean_alveolar_s_4_7khz_and_tames_whistle_and_harsh_s():
    from aftertake_engine.bands import split_band
    from aftertake_engine.chain import deess

    rng = np.random.default_rng(42)
    n = int(3.0 * SR)
    t = np.arange(n) / SR
    vow = sum((1.0 / (k ** 1.1)) * np.sin(2.0 * np.pi * 220.0 * k * t) for k in range(1, 16))
    vow = vow / np.max(np.abs(vow)) * 0.25
    s_noise, _ = split_band(rng.standard_normal((n, 1)).astype(np.float32), SR, 4000.0, 11000.0)
    s_noise = s_noise[:, 0] / np.max(np.abs(s_noise)) * 0.12

    sig = np.zeros(n, dtype=np.float64)
    for a0, b0 in ((0.1, 0.7), (0.9, 1.5), (1.7, 2.3)):
        sig[int(a0 * SR):int(b0 * SR)] = vow[int(a0 * SR):int(b0 * SR)]
    for a0, b0 in ((0.72, 0.88), (1.52, 1.68)):
        sig[int(a0 * SR):int(b0 * SR)] = s_noise[int(a0 * SR):int(b0 * SR)]
    x = np.stack([sig, sig], axis=1).astype(np.float32)

    def f0_fn(ts):
        return np.where(((ts >= 0.1) & (ts <= 0.7)) | ((ts >= 0.9) & (ts <= 1.5)) | ((ts >= 1.7) & (ts <= 2.3)),
                        220.0, 0.0)

    for a_val in (0.5, 0.8):
        for kw in ({}, {"f0": f0_fn}, {"focus": (0.72, 0.88), "f0": f0_fn}):
            y = deess(x, SR, a_val, **kw)
            assert _level(x, 0.74, 0.86, 4000, 7000) - _level(y, 0.74, 0.86, 4000, 7000) <= 0.5
            assert _level(x, 0.74, 0.86, 7000, 10000) - _level(y, 0.74, 0.86, 7000, 10000) <= 3.0
            assert abs(_level(x, 0.2, 0.6, 1000, 3000) - _level(y, 0.2, 0.6, 1000, 3000)) <= 0.1

    # Harsh 3x broadband /s/: 4-7 kHz stays protected while >7.5 kHz is gently capped
    x_harsh = x.copy()
    x_harsh[int(1.52 * SR):int(1.68 * SR)] = (s_noise[int(1.52 * SR):int(1.68 * SR)] * 3.0)[:, None].astype(np.float32)
    y_harsh = deess(x_harsh, SR, 0.8, f0=f0_fn)
    assert _level(x_harsh, 1.54, 1.66, 4000, 7000) - _level(y_harsh, 1.54, 1.66, 4000, 7000) <= 0.5
    hi_cut = _level(x_harsh, 1.54, 1.66, 7500, 11000) - _level(y_harsh, 1.54, 1.66, 7500, 11000)
    assert 1.0 <= hi_cut <= 3.5

    # Whistling /s/ (narrow 8.5 kHz whistle): 4-7 kHz stays protected while 8-9 kHz is attenuated >= 2 dB
    x_whistle = x.copy()
    ts = np.arange(int(0.16 * SR)) / SR
    x_whistle[int(1.52 * SR):int(1.52 * SR) + len(ts)] += (0.28 * np.sin(2.0 * np.pi * 8500.0 * ts))[:, None].astype(np.float32)
    y_whistle = deess(x_whistle, SR, 0.8, f0=f0_fn)
    assert _level(x_whistle, 1.54, 1.66, 4000, 7000) - _level(y_whistle, 1.54, 1.66, 4000, 7000) <= 0.5
    assert _level(x_whistle, 1.54, 1.66, 8000, 9000) - _level(y_whistle, 1.54, 1.66, 8000, 9000) >= 2.0
