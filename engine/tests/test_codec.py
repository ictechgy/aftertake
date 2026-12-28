"""코덱 미리듣기: the 완성본 through streaming codecs, decoded back on the song's clock."""
from pathlib import Path

import numpy as np
import pytest

from aftertake_engine import _os
from aftertake_engine import codec as C
from aftertake_engine import master as M
from aftertake_engine.project import Project, ProjectError, decode, encode, read_json, write_json
from oshelp import needs_immutable_flag

SR = 48000
# what takes over when afconvert fails: ffmpeg's AudioToolbox AAC, which only a Mac's ffmpeg has; elsewhere
# (Windows, Linux) ffmpeg's own AAC
AAC_AT = ("aac_at",) if _os.IS_MAC else ()
NEXT_AAC = "aac_at" if _os.IS_MAC else "aac"


def _tonal(sec, ch=2, seed=0, sr=SR):
    """A held chord with vibrato and a little noise: music-like enough for a perceptual codec to keep the
    waveform (white noise at 96 kbps would not)."""
    t = np.arange(int(sec * sr)) / sr
    rng = np.random.default_rng(seed)
    y = np.zeros_like(t)
    for f0 in (220.0, 277.2, 329.6):
        ph = 2 * np.pi * np.cumsum(f0 * (1 + 0.004 * np.sin(2 * np.pi * 5 * t))) / sr
        for k in range(1, 8):
            y += np.sin(k * ph) / k ** 1.5
    y = y / np.abs(y).max() * 0.3 + rng.standard_normal(len(t)) * 0.002
    out = np.stack([y, np.roll(y, 7)], axis=1)[:, :ch]
    return out.astype(np.float32)


def _project(tmp_path, monkeypatch, audio, name="p", sr=SR):
    monkeypatch.setenv("AFTERTAKE_PROJECTS", str(tmp_path))
    root = tmp_path / name
    ch = audio.shape[1]
    encode(audio, root / "audio.wav", sr)
    write_json(root / "project.json", {"schema_version": 1, "title": "곡", "slug": name, "audio": "audio.wav",
                                       "sample_rate": sr, "channels": ch, "duration": len(audio) / sr,
                                       "source": {"song_dir": "/x", "audio": "audio.wav", "imported_at": ""}})
    write_json(root / "marks.json", {"schema_version": 1, "marks": []})
    write_json(root / "lyrics.json", {"lines": []})
    return Project(root)


@pytest.fixture
def song(tmp_path, monkeypatch):
    return _project(tmp_path, monkeypatch, _tonal(4.0))


def _given_master(p: Project, audio: np.ndarray) -> dict:
    """A 완성본 written as it is (no loudness), for audio a build would not make."""
    rel = "master-test.wav"
    encode(audio, p.root / rel, SR)
    m = {"schema_version": 1, "file": rel, "sample_rate": SR, "channels": audio.shape[1],
         "duration": len(audio) / SR, "loudness": {"after": {"i": None, "tp": None}}}
    write_json(p.root / "master.json", m)
    return m


def _audio(p, v, ch=2):
    return C.read_f32(p.root / v["file"], ch)


def test_each_codec_comes_back_on_the_masters_clock(song):
    m = M.build(song)
    c = C.build(song)
    assert [v["preset"] for v in c["versions"]] == ["apple", "youtube", "spotify"] and c["skipped"] == []
    assert c["master_file"] == m["file"] and c["master_tp"] == m["loudness"]["after"]["tp"]
    x = decode(song.root / m["file"], SR, 2)
    assert c["frames"] == len(x) and c["recipe"] == C.RECIPE
    mid = slice(int(0.5 * SR), int(3.5 * SR))
    for v in c["versions"]:
        y = _audio(song, v)
        assert len(y) == len(x) and v["delay_applied"] == 0
        corr = float(np.sum(x[mid] * y[mid]) / np.sqrt(np.sum(x[mid] ** 2) * np.sum(y[mid] ** 2)))
        assert corr > 0.95, (v["preset"], corr)
        # lined up to the sample: it matches best in place, not a sample or three either way
        near = {k: float(np.sum(x[mid] * np.roll(y, k, axis=0)[mid])) for k in range(-3, 4)}
        assert max(near, key=near.get) == 0, (v["preset"], near)
        assert v["tp"] is not None and v["peak_db"] < 0 and v["overs"]["samples"] == 0
        assert v["peak_margin"] == round(m["inputs"]["settings"]["ceiling"] - v["tp"], 2)
    assert {v["preset"]: v["encoder"] for v in c["versions"]}["apple"] in ("afconvert", "aac_at", "aac")
    assert {v["preset"]: v["rate"] for v in c["versions"]} == {"apple": SR, "youtube": 48000, "spotify": 44100}
    # what the encoders really wrote, read back from the encoded files
    assert {v["preset"]: v["stream"] for v in c["versions"]} == {
        "apple": {"rate": SR, "channels": 2}, "youtube": {"rate": 48000, "channels": 2},
        "spotify": {"rate": 44100, "channels": 2}}
    assert C.status(song)["out_of_date"] is False


def test_a_decode_past_full_scale_is_counted_and_placed(song):
    # a near-full-scale square burst: every codec rebuilds it with ringing past 1.0 (Gibbs)
    a = _tonal(4.0) * 0.5
    t = np.arange(int(0.5 * SR)) / SR
    a[int(2.0 * SR):int(2.5 * SR)] = (0.98 * np.sign(np.sin(2 * np.pi * 1000 * t)))[:, None]
    _given_master(song, a)
    c = C.build(song)
    hot = [v for v in c["versions"] if v["overs"]["samples"] > 0]
    assert hot, [v["peak_db"] for v in c["versions"]]
    worst = max(max(v["tp"], v["peak_db"]) for v in c["versions"])
    assert c["suggested_ceiling"] == round(-1.0 - max(0.3, worst + 1.1), 1)
    assert read_json(song.root / "codec.json")["suggested_ceiling"] == c["suggested_ceiling"]
    for v in hot:
        assert v["peak_db"] > 0 and v["tp"] > 0 and v["overs"]["count"] >= len(v["overs"]["places"]) > 0
        assert all(1.95 <= s and e <= 2.55 for s, e in v["overs"]["places"]), v["overs"]["places"]
        assert float(np.abs(_audio(song, v)).max()) > 1.0        # kept as decoded, not clipped


@pytest.mark.parametrize(("ceiling", "master_tp", "tp", "peak_db", "overs", "margin", "suggested"), [
    (-1.5, -2.0, -1.7, -1.1, 0, 0.2, -2.5),       # sample peak is the worst decoded measurement
    (None, None, None, 0.12, 5, None, -2.2),       # missing master peak and ceiling
    (-2.0, -0.5, -1.9, -2.5, 0, -0.1, -2.1),     # force the recommendation below the current setting
    (-6.0, -5.2, 4.1, 3.4, 5, -10.1, -6.0),      # clamp to the supported range
    (-1.0, -1.5, -1.6, -2.0, 0, 0.6, None),
    (-1.0, None, None, None, 0, None, None),       # a silent decode
])
def test_cached_recipe_three_derives_peak_advice_without_reencoding(song, monkeypatch, ceiling, master_tp,
                                                                   tp, peak_db, overs, margin, suggested):
    master = _given_master(song, _tonal(2.0))
    if ceiling is not None:
        master["inputs"] = {"settings": {"ceiling": ceiling}}
        write_json(song.root / "master.json", master)
    audio = "codec-apple-test.f32"
    np.zeros((8, 2), dtype="<f4").tofile(song.root / audio)
    path = song.root / "codec.json"
    write_json(path, {"recipe": 3, "master_file": master["file"], "master_tp": master_tp,
                      "versions": [{"file": audio, "tp": tp, "peak_db": peak_db, "overs": {"samples": overs}}]})
    monkeypatch.setattr(C, "_build", lambda *_: pytest.fail("recipe-3 preview was re-encoded"))

    status = C.status(song)
    assert status["out_of_date"] is False and status["recipe"] == 3
    assert status["versions"][0]["peak_margin"] == margin and status["suggested_ceiling"] == suggested
    assert C.ensure(song) == status
    saved = read_json(path)
    assert saved["versions"][0]["peak_margin"] == margin and saved["suggested_ceiling"] == suggested


def test_overs_merge_samples_close_together_and_keep_at_most_twenty():
    y = np.zeros((10 * SR, 2), np.float32)
    y[[SR, SR + 100, SR + int(0.09 * SR)], 0] = 1.2            # one place (gaps under 0.1 s)
    y[int(1.5 * SR), 1] = -1.1                                  # a second
    o = C.overs(y, SR)
    assert o["samples"] == 4 and o["count"] == 2
    # [start, end) to the sample: the first place ends after its last over, a lone over is one sample long
    assert o["places"] == [[1.0, round((SR + int(0.09 * SR) + 1) / SR, 6)], [1.5, round((int(1.5 * SR) + 1) / SR, 6)]]
    both = np.zeros((SR, 2), np.float32)
    both[100] = 1.3                                             # one frame over on both channels
    assert C.overs(both, SR)["samples"] == 2 and C.overs(both, SR)["count"] == 1
    z = np.zeros((30 * SR, 1), np.float32)
    z[::SR] = 1.5                                               # 30 places a second apart
    o = C.overs(z, SR)
    assert len(o["places"]) == C.MAX_PLACES and o["count"] == 30 and o["samples"] == 30


def test_a_late_decode_is_moved_but_a_repeating_one_is_left_in_place():
    x = _tonal(6.0)
    late = np.concatenate([np.zeros((900, 2), np.float32), x])[:len(x)]
    assert C.offset(x, late, SR) == (900, 900)
    # a pure repeating tone matches itself one period away as well as in place: trust the container's 0
    t = np.arange(6 * SR) / SR
    tone = (0.5 * np.sin(2 * np.pi * 400 * t))[:, None].repeat(2, axis=1).astype(np.float32)
    seen, applied = C.offset(tone, tone, SR)
    assert applied == 0


def test_a_new_master_removes_the_preview(song):
    M.build(song)
    c = C.build(song)
    files = [song.root / v["file"] for v in c["versions"]]
    assert all(f.exists() for f in files)
    M.build(song)                                               # every build writes a new 완성본 file
    assert not (song.root / "codec.json").exists() and not any(f.exists() for f in files)
    assert C.status(song) is None


def test_made_again_the_old_audio_and_stray_files_go(song):
    M.build(song)
    first = C.build(song)
    (song.root / "codec-youtube-deadbeef.f32").write_bytes(b"left by a run that stopped")
    second = C.build(song)
    assert {v["file"] for v in first["versions"]}.isdisjoint({v["file"] for v in second["versions"]})
    assert sorted(f.name for f in song.root.glob("codec-*")) == sorted(v["file"] for v in second["versions"])


def test_out_of_date_when_the_master_file_or_the_recipe_is_another(song, monkeypatch):
    M.build(song)
    C.build(song)
    assert C.status(song)["out_of_date"] is False
    monkeypatch.setattr(C, "RECIPE", C.RECIPE + 1)
    assert C.status(song)["out_of_date"] is True
    monkeypatch.undo()
    m = read_json(song.root / "master.json")
    write_json(song.root / "master.json", {**m, "file": "master-other.wav"})
    assert C.status(song)["out_of_date"] is True


def test_needs_a_master(song):
    with pytest.raises(ProjectError, match="완성본을 먼저"):
        C.build(song)


def test_a_codec_this_machine_lacks_is_skipped(song, monkeypatch):
    monkeypatch.setattr(C, "encoders", lambda: frozenset({"aac", "libopus"}))
    M.build(song)
    c = C.build(song)
    assert [v["preset"] for v in c["versions"]] == ["apple", "youtube"]
    assert c["versions"][0]["encoder"] == "aac"                 # no Apple encoder: ffmpeg's own AAC
    assert c["skipped"] == [{"preset": "spotify", "why": "encoder"}]


def test_when_nothing_can_be_made_the_preview_there_stays(song, monkeypatch):
    M.build(song)
    first = C.build(song)
    monkeypatch.setattr(C, "encoders", lambda: frozenset())
    with pytest.raises(ProjectError, match="인코더가 없음"):
        C.build(song)
    assert read_json(song.root / "codec.json")["created"] == first["created"]
    assert all((song.root / v["file"]).exists() for v in first["versions"])


def test_a_decode_far_short_of_the_master_is_not_padded_into_a_preview(song, monkeypatch):
    M.build(song)
    real = C.decode
    monkeypatch.setattr(C, "decode", lambda path, sr, ch=2: real(path, sr, ch)[: -int(0.5 * sr)]
                        if str(path).endswith(".ogg") else real(path, sr, ch))
    c = C.build(song)
    assert [v["preset"] for v in c["versions"]] == ["apple", "youtube"]
    assert c["skipped"][0]["preset"] == "spotify" and c["skipped"][0]["why"] == "short"


def test_a_mono_song_is_streamed_as_stereo(tmp_path, monkeypatch):
    p = _project(tmp_path, monkeypatch, _tonal(3.0, ch=1))
    m = M.build(p)
    c = C.build(p)
    assert len(c["versions"]) == 3 and c["channels"] == 1
    # recipe 3 upmixes mono through afconvert (-c 2 -m 0 0) at 32-bit float precision
    assert {v["preset"]: v["encoder"] for v in c["versions"]}["apple"] in ("afconvert", "aac_at", "aac")
    assert all(v["stream"]["channels"] == 2 for v in c["versions"])
    x = decode(p.root / m["file"], SR, 1)
    mid = slice(int(0.5 * SR), int(2.5 * SR))
    for v in c["versions"]:
        y = _audio(p, v, ch=1)
        assert y.shape == (3 * SR, 1)
        # up to stereo and back down is level for level (not 3 dB louder or quieter)
        ratio = 20 * np.log10(np.sqrt(np.mean(y[mid] ** 2)) / np.sqrt(np.mean(x[mid] ** 2)))
        assert abs(ratio) < 0.5, (v["preset"], ratio)


def test_afconvert_recipes_cover_mono_and_bats_resampling(monkeypatch):
    monkeypatch.setattr(C, "AFCONVERT", "/usr/bin/afconvert")   # the recipe itself, whatever system builds it
    monkeypatch.setattr(C, "encoders", lambda: frozenset({"afconvert", "aac_at", "aac"}))
    mono = C.recipes(C.PRESETS[0], 48000, 1)[0]
    assert mono[0] == "afconvert" and "-q" in mono[2] and "--src-complexity" not in mono[2]
    hi_res = C.recipes(C.PRESETS[0], 96000, 2)[0]
    assert hi_res[0] == "afconvert" and "--src-complexity" in hi_res[2] and "bats" in hi_res[2] and "127" in hi_res[2]


def test_a_96khz_song_is_encoded_at_48khz_and_comes_back_at_its_own_rate(tmp_path, monkeypatch):
    p = _project(tmp_path, monkeypatch, _tonal(2.0, sr=96000), sr=96000)
    M.build(p)
    c = C.build(p)
    assert [v["preset"] for v in c["versions"]] == ["apple", "youtube", "spotify"], c["skipped"]
    assert {v["preset"]: v["rate"] for v in c["versions"]} == {"apple": 48000, "youtube": 48000, "spotify": 44100}
    assert {v["preset"]: v["stream"]["rate"] for v in c["versions"]} == {"apple": 48000, "youtube": 48000,
                                                                         "spotify": 44100}
    for v in c["versions"]:
        assert _audio(p, v).shape == (2 * 96000, 2)


def test_mcp_makes_it_when_asked_and_get_project_reports_it(song):
    from aftertake_engine import mcp_server
    with pytest.raises(Exception, match="완성본을 먼저"):
        mcp_server.codec_preview("p")
    mcp_server.make_master("p")
    first = mcp_server.codec_preview("p")["codec"]
    assert first["out_of_date"] is False and [v["preset"] for v in first["versions"]] == ["apple", "youtube", "spotify"]
    assert "file" not in first["versions"][0]                  # the AI gets numbers, not the app's files
    again = mcp_server.codec_preview("p")["codec"]
    assert again["created"] == first["created"]                # up to date: not made again
    assert mcp_server.get_project("p")["master"]["codec"]["created"] == first["created"]
    before = sorted(f.name for f in song.root.glob("codec-*.f32"))
    mcp_server.codec_preview("p", rebuild=True)
    assert sorted(f.name for f in song.root.glob("codec-*.f32")) != before       # made again, new files
    # the summary is about the 완성본 it reports: against another file it is out of date
    assert mcp_server._codec_summary(mcp_server.status_codec(song, "master-other.wav"))["out_of_date"] is True


def test_cli_prints_each_version(song, capsys):
    from aftertake_engine.cli import main
    M.build(song)
    assert main(["codec", str(song.root)]) == 0
    out = capsys.readouterr().out
    assert "Apple Music · AAC 256" in out and "Spotify · Vorbis 96" in out


def test_an_export_records_a_preview_of_its_own_master_only(song, tmp_path):
    import json
    M.build(song)
    C.build(song)
    dest = tmp_path / "out"
    dest.mkdir()
    r = M.export(song, dest)
    folder = dest / Path(r["folder"]).name
    rec = json.loads((folder / "aftertake.json").read_text(encoding="utf-8"))
    assert [v["preset"] for v in rec["codec_preview"]["versions"]] == ["apple", "youtube", "spotify"]
    assert "file" not in rec["codec_preview"]["versions"][0]
    assert "## Codec preview" in (folder / "README.md").read_text(encoding="utf-8")
    assert not any(p.name.startswith("codec") for p in folder.iterdir())   # no encoded audio in a release folder
    write_json(song.root / "app.json", {"master": {"soften": True}})         # out of date: export makes it again
    r2 = M.export(song, dest)
    folder2 = dest / Path(r2["folder"]).name
    rec2 = json.loads((folder2 / "aftertake.json").read_text(encoding="utf-8"))
    assert "codec_preview" not in rec2 and "## Codec preview" not in (folder2 / "README.md").read_text(encoding="utf-8")


def test_a_decode_that_comes_back_late_is_moved_back_on_the_clock(song, monkeypatch):
    m = M.build(song)
    real = C.decode
    late = 900                                                  # as if a container had lost its priming info

    def decode(path, sr, ch=2):
        y = real(path, sr, ch)
        if str(path).endswith(".opus"):
            y = np.concatenate([np.zeros((late, ch), np.float32), y])
        return y
    monkeypatch.setattr(C, "decode", decode)
    c = C.build(song)
    v = next(v for v in c["versions"] if v["preset"] == "youtube")
    assert v["delay_measured"] == late and v["delay_applied"] == late and v["tail_trimmed"] == 0
    x = real(song.root / m["file"], SR, 2)
    y = _audio(song, v)
    mid = slice(int(0.5 * SR), int(3.5 * SR))
    corr = float(np.sum(x[mid] * y[mid]) / np.sqrt(np.sum(x[mid] ** 2) * np.sum(y[mid] ** 2)))
    assert corr > 0.95


def test_a_decode_a_little_short_is_padded_but_one_missing_more_than_50ms_is_not(song, monkeypatch):
    M.build(song)
    real = C.decode
    cut = {"value": 0}
    monkeypatch.setattr(C, "decode", lambda path, sr, ch=2: real(path, sr, ch)[: -cut["value"]]
                        if str(path).endswith(".ogg") and cut["value"] else real(path, sr, ch))
    cut["value"] = int(0.03 * SR)                               # 30 ms: codec framing, padded
    c = C.build(song)
    assert [v["preset"] for v in c["versions"]] == ["apple", "youtube", "spotify"]
    assert next(v for v in c["versions"] if v["preset"] == "spotify")["tail_trimmed"] == -int(0.03 * SR)
    cut["value"] = int(0.06 * SR)                               # 60 ms: audio missing, not a preview
    c = C.build(song)
    assert [v["preset"] for v in c["versions"]] == ["apple", "youtube"] and c["skipped"][0]["why"] == "short"


def test_a_decode_that_lost_its_start_is_not_filled_with_silence(song, monkeypatch):
    M.build(song)
    real = C.decode
    monkeypatch.setattr(C, "decode", lambda path, sr, ch=2: real(path, sr, ch)[int(0.055 * sr):]
                        if str(path).endswith(".ogg") else real(path, sr, ch))
    c = C.build(song)
    assert [v["preset"] for v in c["versions"]] == ["apple", "youtube"]
    assert c["skipped"] == [{"preset": "spotify", "why": "short", "tried": [
        {"encoder": "libvorbis", "why": "short", "detail": f"{int(0.055 * SR)} samples missing"}]}]


def _chirp(sec, sr=SR):
    t = np.arange(int(sec * sr)) / sr
    return (0.4 * np.sin(2 * np.pi * (200 * t + 900 * t ** 2))).astype(np.float32)


def test_offset_checks_both_channels_on_what_both_signals_cover():
    c = _chirp(4.0)
    x = np.stack([c, c], axis=1)
    late = np.concatenate([np.zeros((432, 2), np.float32), x])[: len(x) - 1]      # late and a frame short
    assert C.offset(x, late, SR) == (432, 432)
    anti = np.stack([c, -c], axis=1)                                              # left and right cancel in a mix
    late_anti = np.concatenate([np.zeros((432, 2), np.float32), anti])
    assert C.offset(anti, late_anti, SR) == (432, 432)
    s = np.stack([_chirp(0.5)] * 2, axis=1)                                       # one stretch only, a frame short
    assert C.offset(s, np.concatenate([np.zeros((432, 2), np.float32), s])[: len(s) - 1], SR) == (432, 432)


def test_an_aac_encoder_that_fails_hands_over_to_the_next(song, monkeypatch):
    monkeypatch.setattr(C, "AFCONVERT", "/usr/bin/false")       # as afconvert refusing a rate
    monkeypatch.setattr(C, "encoders", lambda: frozenset({"afconvert", *AAC_AT, "aac", "libopus", "libvorbis"}))
    M.build(song)
    c = C.build(song)
    apple = c["versions"][0]
    assert apple["preset"] == "apple" and apple["encoder"] == NEXT_AAC
    assert apple["tried"][0]["encoder"] == "afconvert" and apple["tried"][0]["why"] == "failed"


def test_a_half_written_file_from_a_run_that_stopped_is_swept(song):
    M.build(song)
    (song.root / ".codec-apple-dead.f32.tmp").write_bytes(b"x")
    C.build(song)
    assert not (song.root / ".codec-apple-dead.f32.tmp").exists()
    (song.root / ".codec-apple-dead2.f32.tmp").write_bytes(b"x")
    M.build(song)
    assert not (song.root / ".codec-apple-dead2.f32.tmp").exists()


def test_a_master_that_fails_to_publish_leaves_the_old_one_and_its_preview(song, monkeypatch):
    M.build(song)
    c = C.build(song)
    files = sorted(f.name for f in song.root.glob("master-*.wav"))
    real = M.write_json

    def fail(path, data):
        if path.name == "master.json":
            raise OSError("disk full")
        return real(path, data)
    monkeypatch.setattr(M, "write_json", fail)
    with pytest.raises(OSError):
        M.build(song)
    assert sorted(f.name for f in song.root.glob("master-*.wav")) == files          # the new WAV is not left
    assert C.status(song)["out_of_date"] is False and C.status(song)["created"] == c["created"]


def test_an_export_takes_only_a_preview_of_its_own_file_and_keeps_its_recipe(song, tmp_path, monkeypatch):
    import json
    M.build(song)
    C.build(song)
    dest = tmp_path / "out"
    dest.mkdir()
    monkeypatch.setattr(C, "RECIPE", C.RECIPE + 1)              # an older recipe: still this file's numbers
    rec = json.loads((dest / Path(M.export(song, dest)["folder"]).name / "aftertake.json").read_text("utf-8"))
    assert rec["codec_preview"]["recipe"] == C.RECIPE - 1
    cj = read_json(song.root / "codec.json")
    write_json(song.root / "codec.json", {**cj, "master_file": "master-other.wav"})   # another file's preview
    rec = json.loads((dest / Path(M.export(song, dest)["folder"]).name / "aftertake.json").read_text("utf-8"))
    assert "codec_preview" not in rec


def test_a_44100_song_still_gets_its_opus_at_48khz(tmp_path, monkeypatch):
    p = _project(tmp_path, monkeypatch, _tonal(2.0, sr=44100), sr=44100)
    M.build(p)
    c = C.build(p)
    assert [v["preset"] for v in c["versions"]] == ["apple", "youtube", "spotify"], c["skipped"]
    assert {v["preset"]: v["stream"]["rate"] for v in c["versions"]} == {"apple": 44100, "youtube": 48000,
                                                                         "spotify": 44100}
    x = decode(p.root / read_json(p.root / "master.json")["file"], 44100, 2)
    mid = slice(int(0.3 * 44100), int(1.7 * 44100))
    for v in c["versions"]:
        y = _audio(p, v)
        assert y.shape == (2 * 44100, 2)
        near = {k: float(np.sum(x[mid] * np.roll(y, k, axis=0)[mid])) for k in range(-3, 4)}
        assert max(near, key=near.get) == 0, (v["preset"], near)          # on the clock to the sample


def test_a_write_that_fails_leaves_no_partial_file(song, monkeypatch):
    def fail(a, b):
        raise OSError("disk full")
    monkeypatch.setattr(C.os, "replace", fail)
    with pytest.raises(OSError):
        C._write_f32(np.zeros((10, 2), np.float32), song.root / "codec-apple-x.f32")
    assert not list(song.root.glob(".codec-*")) and not list(song.root.glob("codec-*"))


def _note(sec, sr=SR):
    """One low note with two harmonics after half a second of silence: it repeats every 600 samples."""
    t = np.arange(int(sec * sr)) / sr
    y = (np.sin(2 * np.pi * 80 * t) + 0.5 * np.sin(2 * np.pi * 160 * t) + 0.25 * np.sin(2 * np.pi * 240 * t)) * 0.3
    y *= np.clip((t - 0.5) / 0.01, 0, 1)
    return np.stack([y, y], axis=1).astype(np.float32)


def test_a_late_held_note_is_not_moved_a_guessed_number_of_periods():
    # it matches 100, 700 or −500 samples late about equally: which one can't be told, so it isn't moved
    x = _note(4.0)
    late = np.concatenate([np.zeros((100, 2), np.float32), x])[: len(x)]
    assert C.offset(x, late, SR) == (100, None)
    assert C.offset(x, x, SR) == (0, 0)                         # in place, 0 is among the ties: kept


def test_when_a_measurement_fails_the_new_audio_goes_and_the_old_preview_stays(song, monkeypatch):
    M.build(song)
    first = C.build(song)
    calls = {"n": 0}
    real = C.measure

    def fail(y, sr):
        calls["n"] += 1
        if calls["n"] == 2:
            raise RuntimeError("meter broke")
        return real(y, sr)
    monkeypatch.setattr(C, "measure", fail)
    with pytest.raises(RuntimeError):
        C.build(song)
    assert read_json(song.root / "codec.json")["created"] == first["created"]
    assert sorted(f.name for f in song.root.glob("codec-*")) == sorted(v["file"] for v in first["versions"])


def test_when_every_decode_comes_back_short_the_message_says_so(song, monkeypatch):
    M.build(song)
    real = C.decode
    monkeypatch.setattr(C, "decode", lambda path, sr, ch=2: real(path, sr, ch)[: -int(0.5 * sr)]
                        if str(path).endswith((".m4a", ".opus", ".ogg")) else real(path, sr, ch))
    with pytest.raises(ProjectError, match="짧게 돌아옴"):
        C.build(song)


def test_a_decode_matching_an_echo_about_as_well_as_in_place_stays_in_place():
    # a decode that is the song plus a slightly louder copy 30 ms later: the later peak is the best, but lag 0
    # matches nearly as well, so the container's timing is kept rather than chasing the echo
    c = _chirp(6.0)
    x = np.stack([c, c], axis=1)
    d = int(0.03 * SR)
    y = 0.95 * x + np.concatenate([np.zeros((d, 2), np.float32), x])[: len(x)]
    seen, applied = C.offset(x, y, SR)
    assert seen == d and applied == 0


def test_the_stream_is_read_back_from_the_encoded_file_not_assumed(song, monkeypatch):
    real = C.recipes

    def lying(p, sr, ch):                          # says 44.1 kHz, encodes at 32 kHz
        out = real(p, sr, ch)
        if p["id"] != "spotify":
            return out
        name, rate, cmd = out[0]
        return [(name, rate, ["32000" if a == str(rate) else a for a in cmd])]
    monkeypatch.setattr(C, "recipes", lying)
    M.build(song)
    v = next(v for v in C.build(song)["versions"] if v["preset"] == "spotify")
    assert v["rate"] == 44100 and v["stream"] == {"rate": 32000, "channels": 2}


def test_a_held_note_with_one_hit_is_not_folded_a_period_toward_0():
    x = _note(4.0)
    x[int(2.0 * SR):int(2.0 * SR) + 30] += 0.6                  # one hit in a held note
    late = np.concatenate([np.zeros((700, 2), np.float32), x])[: len(x)]
    assert C.offset(x, late, SR)[1] in (700, None)              # its own delay, or "can't be told": never 100
    lost = C.offset(x, x[2448:], SR)                            # a lost start: shown as lost, or not told
    assert lost[1] in (-2448, None)


def test_a_decode_that_cant_be_lined_up_is_left_out_not_shifted(tmp_path, monkeypatch):
    p = _project(tmp_path, monkeypatch, _note(4.0))
    M.build(p)
    real = C.decode
    monkeypatch.setattr(C, "decode", lambda path, sr, ch=2: np.concatenate(
        [np.zeros((100, ch), np.float32), real(path, sr, ch)]) if str(path).endswith(".ogg") else real(path, sr, ch))
    c = C.build(p)
    assert [v["preset"] for v in c["versions"]] == ["apple", "youtube"]
    assert c["skipped"][0]["preset"] == "spotify" and c["skipped"][0]["why"] == "misaligned"


def test_the_failure_message_groups_services_by_why():
    assert C._reasons([{"preset": "apple", "why": "failed"}, {"preset": "youtube", "why": "encoder"},
                       {"preset": "spotify", "why": "encoder"}]) == \
        "압축 실패 (Apple Music), 이 컴퓨터에 인코더가 없음 (YouTube, Spotify)"


def test_a_short_clip_is_still_checked():
    c = _chirp(0.2)                                             # 80 ms left between the two 60 ms margins
    x = np.stack([c, c], axis=1)
    y = np.concatenate([x[2640:], np.zeros((2640, 2), np.float32)])          # its first 55 ms lost
    assert C.offset(x, y, SR) == (-2640, -2640)


def test_an_encoder_that_will_not_start_hands_over_to_the_next(song, monkeypatch):
    monkeypatch.setattr(C, "AFCONVERT", "/nonexistent/afconvert")
    monkeypatch.setattr(C, "encoders", lambda: frozenset({"afconvert", *AAC_AT, "aac", "libopus", "libvorbis"}))
    M.build(song)
    apple = C.build(song)["versions"][0]
    assert apple["encoder"] == NEXT_AAC and apple["tried"][0]["encoder"] == "afconvert"


@needs_immutable_flag
def test_a_stale_file_that_will_not_go_does_not_fail_a_finished_build(song):
    import os
    import stat
    M.build(song)
    stuck = song.root / ".codec-apple-stuck.f32.tmp"
    stuck.write_bytes(b"x")
    os.chflags(stuck, stat.UF_IMMUTABLE)
    try:
        c = C.build(song)                                       # published; the sweep just leaves it
        assert read_json(song.root / "codec.json")["created"] == c["created"]
        M.build(song)
    finally:
        os.chflags(stuck, 0)


def test_a_stop_just_after_publishing_keeps_what_the_published_file_names(song, monkeypatch):
    M.build(song)
    real = C.write_json

    def then_stop(path, data):
        real(path, data)
        raise KeyboardInterrupt
    monkeypatch.setattr(C, "write_json", then_stop)
    with pytest.raises(KeyboardInterrupt):
        C.build(song)
    assert C.status(song) is not None                           # codec.json and every file it names
    monkeypatch.setattr(M, "write_json", then_stop)
    with pytest.raises(KeyboardInterrupt):
        M.build(song)
    assert M.status(song) is not None                           # master.json and its WAV


def test_the_app_knows_the_engines_recipe():
    """The app plays only a preview of the current recipe (Models.swift CodecFile.currentRecipe): the two numbers
    change together, or the app hides every new preview."""
    import re
    from pathlib import Path
    swift = (Path(__file__).resolve().parents[2] / "app/Sources/AfterTakeCore/Model/Models.swift").read_text("utf-8")
    assert int(re.search(r"static let currentRecipe = (\d+)", swift).group(1)) == C.RECIPE


@needs_immutable_flag
def test_cleanup_after_a_new_master_is_published_does_not_fail_it(song):
    import os
    import stat
    first = M.build(song)
    C.build(song)
    old_wav, cj = song.root / first["file"], song.root / "codec.json"
    names = [v["file"] for v in read_json(cj)["versions"]]
    for f in (old_wav, cj):
        os.chflags(f, stat.UF_IMMUTABLE)
    try:
        new = M.build(song)                                     # published: what won't go is left, not an error
        assert M.status(song)["file"] == new["file"] != first["file"]
        assert all((song.root / n).exists() for n in names)     # the codec.json that stays keeps its audio
        assert C.status(song)["out_of_date"] is True            # and reads as another 완성본's
    finally:
        for f in (old_wav, cj):
            os.chflags(f, 0)


def test_a_codec_json_that_is_a_folder_leaves_none_of_this_runs_audio(song):
    M.build(song)
    (song.root / "codec.json").mkdir()
    with pytest.raises(OSError):
        C.build(song)
    assert not list(song.root.glob("codec-*.f32"))


def test_a_held_note_late_by_whole_periods_is_told_by_its_hit():
    # late by exactly one period (or four), it matches in place as well; the hit in it says where it belongs
    for sec, late in ((4.0, 600), (20.0, 2400)):
        x = _note(sec)
        x[int(2.0 * SR):int(2.0 * SR) + 30] += 0.6
        y = np.concatenate([np.zeros((late, 2), np.float32), x])[: len(x)]
        assert C.offset(x, y, SR) == (late, late)
        assert C.offset(x, x, SR) == (0, 0)
    # a 12 kHz tone over the note ties the edges too: nothing tells, the container's timing stays
    x = _note(4.0)
    x += (0.05 * np.sin(2 * np.pi * 12000 * np.arange(len(x)) / SR))[:, None].astype(np.float32)
    x[int(2.0 * SR):int(2.0 * SR) + 30] += 0.6
    assert C.offset(x, np.concatenate([np.zeros((600, 2), np.float32), x])[: len(x)], SR) == (0, 0)


def test_codec_records_tp_peaks_and_carries_previous_summary(song, monkeypatch):
    m = M.build(song)
    # Attach a prior codec summary onto master.json as master.build() does after a rebuild.
    mj = read_json(song.root / "master.json")
    prev = {
        "master_file": "master-0.wav",
        "ceiling": -0.5,
        "master_tp": -0.5,
        "worst_tp": 0.4,
        "over_ceiling_count": 1,
        "overs_samples": 0,
    }
    write_json(song.root / "master.json", {**mj, "previous_codec_summary": prev})
    monkeypatch.setattr(
        C,
        "true_peak_4x_moments",
        lambda y, sr, threshold_dbtp, **kw: (0.2, 1.25, [{"at": 1.25, "tp": 0.2}, {"at": 2.4, "tp": -0.4}]),
    )
    c = C.build(song)
    assert c["previous_summary"] == prev
    assert c["master_file"] == m["file"]
    for v in c["versions"]:
        assert v["peak_time_s"] == 1.25
        assert v["tp_peaks"] == [{"at": 1.25, "tp": 0.2}, {"at": 2.4, "tp": -0.4}]


def test_true_peak_4x_moments_finds_intersample_peak_above_ceiling():
    from aftertake_engine.limiter import true_peak_4x_moments

    n = 2 * SR
    y = np.zeros((n, 2), dtype=np.float32)
    # Alternating ±0.88 pair at 1.2 s has sample peak < 0 dBFS yet 4x true peak > -1.0 dBTP.
    idx = int(1.2 * SR)
    y[idx:idx + 8, 0] = [0.88, -0.88, 0.88, -0.88, 0.88, -0.88, 0.88, -0.88]
    tp_db, peak_time_s, peaks = true_peak_4x_moments(y, SR, -1.0)
    assert tp_db > -1.0
    assert peak_time_s is not None and abs(peak_time_s - 1.2) < 0.05
    assert peaks and abs(peaks[0]["at"] - 1.2) < 0.05 and peaks[0]["tp"] > -1.0
