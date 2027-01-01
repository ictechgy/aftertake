#!/usr/bin/env python3
"""Start the Mac app on made-up songs and walk through it with the app's own test hooks (DebugScript.swift).

    scripts/mac-ui-smoke.py [--app AfterTake.app] [--out mac-ui-smoke.json] [--keep]

Without --app the app is built first with `build-app.sh --test-hooks`, under a bundle ID of its own, so it shares no
settings with AfterTake or AfterTake Dev. The songs, the settings, the SoundFont folder and everything the app writes are
in a new temporary folder. An app given with --app is known by its hash alone: the result names no commit for it. The
clicks and keys go into the app's own event queue: the run needs no permission to control the screen, stays in the
background and makes no sound.

What it does: a song opens with its marker; M adds a marker, Delete removes it, undo brings it back; the marker's panel
opens and closes; a second song, a beat and the first song again open in turn, with what was in each; 설정 opens; quit
ends the app. A failed step, a crash, a window that is missing and an app that does not end are failures.

Exit code: 0 passed, 1 failed. Python 3.9+, standard library only.
"""
from __future__ import annotations

import argparse
import array
import hashlib
import json
import math
import os
import plistlib
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import wave
import zipfile
from pathlib import Path
from typing import Optional

sys.path.insert(0, str(Path(__file__).resolve().parent))
import harness  # noqa: E402  (the folder and the environment of a test run)

ROOT = harness.ROOT
BUNDLE_ID = "com.coden.AfterTake.uismoke.dev"
CHECKS = ("M.launch", "M.master", "M.marker", "M.panel", "M.projects", "M.lyrics", "M.archive", "M.settings", "M.quiet")
# In DebugScript's log: a step that did not do what it says.
FAILURES = re.compile(r"^(FAILED:|bad:|unknown step:|clicktext: no\b)")
CRASHES = re.compile(r"Terminating app due to uncaught exception|Fatal error:|EXC_[A-Z]+|Assertion failed|precondition failed", re.I)
RATE = 48000
SECONDS = 6


# -- made-up songs -------------------------------------------------------------------------------------------------

def write_json(path: Path, data: dict) -> None:
    path.write_bytes((json.dumps(data, ensure_ascii=False, indent=2) + "\n").encode("utf-8"))


def write_song(projects: Path, slug: str, title: str, tone: float, mark: tuple) -> Path:
    folder = projects / slug
    folder.mkdir(parents=True)
    audio = folder / "audio.wav"
    with wave.open(str(audio), "wb") as w:
        w.setnchannels(2)
        w.setsampwidth(2)
        w.setframerate(RATE)
        samples = (int(0.2 * 32767 * math.sin(2 * math.pi * tone * n / RATE)) for n in range(RATE * SECONDS))
        w.writeframes(b"".join(struct.pack("<hh", s, s) for s in samples))
    write_json(folder / "project.json", {
        "schema_version": 1, "title": title, "slug": slug, "audio": "audio.wav", "sample_rate": RATE, "channels": 2,
        "duration": float(SECONDS), "audio_sha256": hashlib.sha256(audio.read_bytes()).hexdigest(),
    })
    write_json(folder / "marks.json", {"schema_version": 1, "marks": [{
        "id": "m1", "start": mark[0], "end": mark[1], "kind": "noise", "note": "", "amount": "normal", "keep": [], "status": "open",
        "created": "2026-12-22T00:00:00Z", "updated": "2026-12-22T00:00:00Z",
    }]})
    return folder


def write_stems(folder: Path) -> None:
    """Attach synthetic vocals and instrumental stems matching Windows WriteSongs."""
    stems_dir = folder / "stems"
    stems_dir.mkdir(exist_ok=True)
    for name, tone in (("vocals", 246.94), ("instrumental", 110.0)):
        with wave.open(str(stems_dir / f"{name}.wav"), "wb") as w:
            w.setnchannels(2)
            w.setsampwidth(2)
            w.setframerate(RATE)
            samples = (int(0.2 * 32767 * math.sin(2 * math.pi * tone * n / RATE)) for n in range(RATE * SECONDS))
            w.writeframes(b"".join(struct.pack("<hh", s, s) for s in samples))
    sha = hashlib.sha256((folder / "audio.wav").read_bytes()).hexdigest()
    def part(key: str, label: str) -> dict:
        return {"part": key, "name": label, "file": f"stems/{key}.wav", "fix": True, "pitch_ok": True, "sample_locked": True}
    write_json(folder / "stems.json", {
        "schema_version": 1,
        "audio_sha256": sha,
        "source": {"provider": "aftertake-beat", "license_tier": "cleared", "commercial_safe": True, "sample_locked": True, "residual_rms_db": -140.0},
        "parts": [part("vocals", "Vocals"), part("instrumental", "Instrumental")],
    })


def write_master_and_codec(folder: Path, seconds: int) -> None:
    """Attach a synthetic master + codec preview matching contract/fixtures/{master,codec}.json."""
    audio = folder / "audio.wav"
    master_wav = folder / "master-smoke.wav"
    shutil.copy2(audio, master_wav)
    frames = RATE * seconds
    pcm = array.array("f", (0.2 * math.sin(2 * math.pi * 220.0 * (i // 2) / RATE) for i in range(frames * 2)))
    if sys.byteorder != "little":
        pcm.byteswap()
    (folder / "codec-youtube-smoke.f32").write_bytes(pcm.tobytes())
    sha = hashlib.sha256(audio.read_bytes()).hexdigest()
    fixtures = ROOT / "contract" / "fixtures"
    settings = {
        "denoise": False, "soften": False, "polish": False,
        "loudness": True, "target": -14.0, "ceiling": -1.0,
        "loudness_mode": "true_peak_limit", "lra": 9.5,
    }
    write_json(folder / "app.json", {"schema_version": 1, "lyrics_offset": 0.0, "master": settings})
    master = json.loads((fixtures / "master.json").read_text(encoding="utf-8"))
    master["file"] = master_wav.name
    master["sample_rate"] = RATE
    master["channels"] = 2
    master["duration"] = float(seconds)
    master["inputs"] = {"fixes": [], "bases": [], "settings": settings, "audio_sha256": sha}
    master["fixes"] = []
    master["members"] = []
    master["changed"] = []
    master["warnings"] = []
    master.pop("previous_codec_summary", None)
    master["loudness"] = {
        **master["loudness"],
        "on": True, "target": -14.0, "ceiling": -1.0,
        "mode": "true_peak_limit", "effective_mode": "true_peak_limit",
        "stopped_by_peak": False, "target_met": True,
        "max_gr_db": 2.4, "max_gr_time_s": 3.0,
        "gr_peaks": [{"at": 3.0, "db": 2.4}],
    }
    master["diagnostics"] = {**master["diagnostics"], "peak_time_s": 3.0}
    write_json(folder / "master.json", master)

    codec = json.loads((fixtures / "codec.json").read_text(encoding="utf-8"))
    yt = dict(next(v for v in codec["versions"] if v["preset"] == "youtube"))
    yt["file"] = "codec-youtube-smoke.f32"
    yt["size_bytes"] = frames * 8
    yt["tp"] = 0.3
    yt["peak_margin"] = -1.3
    yt["peak_time_s"] = 4.0
    yt["overs"] = {"samples": 8, "count": 1, "places": [[4.0, 4.01]]}
    yt["tp_peaks"] = [{"at": 4.0, "tp": 0.3}]
    codec["recipe"] = 3
    codec["master_file"] = master_wav.name
    codec["master_tp"] = -1.0
    codec["sample_rate"] = RATE
    codec["channels"] = 2
    codec["frames"] = frames
    codec["format"] = "f32le"
    codec["versions"] = [yt]
    codec["skipped"] = []
    codec["suggested_ceiling"] = -1.5
    codec["previous_summary"] = {
        "master_file": "master-old.wav",
        "ceiling": -0.5,
        "master_i": -14.0,
        "master_tp": -0.5,
        "worst_tp": 0.9,
        "over_ceiling_count": 3,
        "overs_samples": 24,
    }
    write_json(folder / "codec.json", codec)


def write_beat(projects: Path) -> Path:
    """The contract's made-up beat, without the recordings it names: this one has drums and notes only."""
    folder = projects / "smoke-beat"
    folder.mkdir(parents=True)
    fixtures = ROOT / "contract" / "fixtures"
    meta = json.loads((fixtures / "project-beat.json").read_text(encoding="utf-8"))
    write_json(folder / "project.json", {**meta, "title": "Smoke Beat", "slug": folder.name})
    beat = json.loads((fixtures / "beat.json").read_text(encoding="utf-8"))
    for part in ("audio_tracks", "audio_clips", "linked_song", "stems_weights_license"):
        beat.pop(part, None)
    write_json(folder / "beat.json", beat)
    return folder


# -- the walk ------------------------------------------------------------------------------------------------------

def walk(folder: Path, one: Path, two: Path, beat: Path, srt: Path, archive: Path, patience: int) -> str:
    """DebugScript's lines. `log == name` starts the part of a check."""
    shots = folder / "shots"
    shots.mkdir()
    return "\n".join(f"""
log == M.launch
until project={one.name} {patience}
until marks=1 {patience}
until duration={SECONDS} {patience}
window 1280 940
state {folder}/launch.json
shot {shots}/launch.png
log == M.master
pane master
until master_loaded=true {patience}
until codec_loaded=true {patience}
wait 0.4
state {folder}/master.json
shot {shots}/master.png
clickid Master.GrPeak.0
until active_slot=11 {patience}
state {folder}/master-gr.json
clickid Codec.Peak.youtube_0
until active_slot=13 {patience}
state {folder}/master-codec.json
clickid Codec.LowerCeiling
until master_ceiling=-1.5 {patience}
state {folder}/master-ceiling.json
key space
key 0
key home
pane close
log == M.marker
key m
until marks=2 {patience}
key delete
until marks=1 {patience}
undo
until marks=2 {patience}
key delete
until marks=1 {patience}
log == M.panel
key home
key down
until selected_mark=m1 {patience}
shot {shots}/panel.png
key esc
clickid rail.detailToggle
until detail_stage=false {patience}
clickid rail.spectrumToggle
until detail_stage=true {patience}
until spectrum_shown=true {patience}
state {folder}/rail-spectrum.json
clickid rail.spectrumToggle
until spectrum_shown=false {patience}
dragid workbench.inspectorSplitter -40 0
wait 0.25
state {folder}/splitter-dragged.json
dclickid workbench.inspectorSplitter
wait 0.25
state {folder}/splitter-reset.json
window 960 540
wait 0.25
state {folder}/narrow-960.json
window 1280 940
wait 0.25
log == M.projects
open {two}
until project={two.name} {patience}
until marks=1 {patience}
open {beat}
until project={beat.name} {patience}
wait 1
state {folder}/beat.json
shot {shots}/beat.png
open {one}
until project={one.name} {patience}
until marks=1 {patience}
state {folder}/again.json
log == M.lyrics
open {two}
until project={two.name} {patience}
attachlyrics {srt}
until lyrics_count=2 {patience}
until lyrics_source=srt {patience}
until busy=false {patience}
clickid rail.detailToggle
until detail_stage=false {patience}
clickid rail.lyricsToggle
until detail_stage=true {patience}
until show_lyrics=true {patience}
state {folder}/lyrics.json
log == M.archive
exportarchive {archive}
until busy=false {patience}
wait 0.5
importslug smoke-song-two-copy {archive}
until project=smoke-song-two-copy {patience}
until marks=1 {patience}
until lyrics_count=2 {patience}
until lyrics_source=srt {patience}
until busy=false {patience}
state {folder}/archive.json
log == M.settings
settings
wait 1
state {folder}/settings.json
shot {shots}/settings.png
log == M.quiet
quit
""".strip().splitlines()) + "\n"


def sections(log: str) -> dict:
    parts, name = {}, None
    for line in log.splitlines():
        if line.startswith("log == ") or line.startswith("== "):
            name = line.split("== ", 1)[1].strip()
            parts[name] = []
        elif name:
            parts[name].append(line)
    return parts


def json_of(path: Path) -> dict:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}


def picture(image: Path) -> tuple:
    """(what it shows, how many colours) of a picture made small. An empty window has one or two colours."""
    small = image.with_suffix(".bmp")
    code, _ = harness.run(["sips", "-s", "format", "bmp", "-Z", "320", image, "--out", small], timeout=60)
    if code != 0 or not small.is_file():
        return b"", 0
    raw = small.read_bytes()
    pixels, size = raw[struct.unpack_from("<I", raw, 10)[0]:], struct.unpack_from("<H", raw, 28)[0] // 8
    return pixels, len({pixels[n:n + size] for n in range(0, len(pixels) - size + 1, size)})


def _check_srt_lines(lines: object, label: str, out: harness.Problems) -> None:
    expected = (("첫째 줄", 0.5, 2.0), ("둘째 줄", 2.5, 4.5))
    if not isinstance(lines, list) or len(lines) != len(expected):
        out.append(f"{label}: expected {len(expected)} SRT lines, got {lines!r}")
        return
    for idx, (text, start, end) in enumerate(expected):
        item = lines[idx]
        if not isinstance(item, dict):
            out.append(f"{label}[{idx}]: expected object, got {item!r}")
            return
        try:
            got_s = float(item["start"])
            got_e = float(item["end"])
        except (KeyError, TypeError, ValueError):
            out.append(f"{label}[{idx}]: missing or non-numeric timestamps: {item!r}")
            return
        out.need(
            item.get("text") == text and abs(got_s - start) < 0.01 and abs(got_e - end) < 0.01,
            f"{label}[{idx}]: expected ({text!r}, {start}, {end}), got ({item.get('text')!r}, {got_s}, {got_e})",
        )


def judge(folder: Path, log: str, said: str, code: Optional[int], names: tuple, reports: list) -> dict:
    """check: what went wrong in it (nothing is a pass)."""
    parts = sections(log)
    found = {check: harness.Problems() for check in CHECKS}
    for check in CHECKS:
        found[check].need(check in parts, "the run did not get here")
        for line in parts.get(check, []):
            found[check].need(not FAILURES.search(line), line)
    one, two, beat = names
    launch = json_of(folder / "launch.json")
    found["M.launch"].need(launch.get("project") == one, f"the open project is {launch.get('project')!r}")
    seen = {}
    for shot, check in (("launch", "M.launch"), ("panel", "M.panel"), ("master", "M.master"), ("settings", "M.settings"), ("beat", "M.projects")):
        seen[shot], colours = picture(folder / "shots" / f"{shot}.png")
        found[check].need(colours >= 16, f"{shot}.png: {colours} colours, nothing is drawn")
    for shot, check in (("panel", "M.panel"), ("master", "M.master"), ("beat", "M.projects")):
        found[check].need(seen[shot] != seen["launch"], f"{shot}.png is the picture of the song before it")
    found["M.master"].need(seen["master"] != seen["panel"], "master.png is the same picture as panel.png")
    master_st = json_of(folder / "master.json")
    found["M.master"].need(master_st.get("master_loaded") is True and master_st.get("codec_loaded") is True,
                           f"master/codec did not load: {master_st.get('master_loaded')!r}, {master_st.get('codec_loaded')!r}")
    hooks = master_st.get("hooks") if isinstance(master_st.get("hooks"), dict) else {}
    for hid in ("Master.GrPeak.0", "Codec.Peak.youtube_0", "Codec.PreviousSummary", "Codec.LowerCeiling"):
        h = hooks.get(hid)
        found["M.master"].need(isinstance(h, dict) and h.get("visible") is True, f"hook {hid} is missing or not visible")
    for bid in ("Master.GrPeak.0", "Codec.Peak.youtube_0", "Codec.LowerCeiling"):
        h = hooks.get(bid)
        found["M.master"].need(isinstance(h, dict) and h.get("enabled") is True, f"button hook {bid} is disabled")
    if isinstance(hooks.get("Master.GrPeak.0"), dict):
        found["M.master"].need(hooks["Master.GrPeak.0"].get("text") == "0:03.0",
                               f"Master.GrPeak.0 text mismatch: {hooks['Master.GrPeak.0'].get('text')!r}")
    if isinstance(hooks.get("Codec.Peak.youtube_0"), dict):
        found["M.master"].need(hooks["Codec.Peak.youtube_0"].get("text") == "0:04.0",
                               f"Codec.Peak.youtube_0 text mismatch: {hooks['Codec.Peak.youtube_0'].get('text')!r}")
    if isinstance(hooks.get("Codec.LowerCeiling"), dict):
        found["M.master"].need("-1.5 dBTP" in str(hooks["Codec.LowerCeiling"].get("text") or ""),
                               f"Codec.LowerCeiling text missing -1.5 dBTP: {hooks['Codec.LowerCeiling'].get('text')!r}")
    if isinstance(hooks.get("Codec.PreviousSummary"), dict):
        prev_text = str(hooks["Codec.PreviousSummary"].get("text") or "")
        for token in ("-0.5 dBTP", "-1.0 dBTP", "0.9 dBTP", "0.3 dBTP", "→"):
            found["M.master"].need(token in prev_text, f"Codec.PreviousSummary missing {token!r}: {prev_text!r}")
    gr = json_of(folder / "master-gr.json")
    found["M.master"].need(
        gr.get("active_slot") == 11
        and gr.get("playing") is True
        and gr.get("looping") is True
        and abs(float(gr.get("loop_start", -1)) - 2.0) < 0.05
        and abs(float(gr.get("loop_end", -1)) - 4.0) < 0.05,
        f"GR peak jump mismatch: slot={gr.get('active_slot')!r} playing={gr.get('playing')!r} looping={gr.get('looping')!r} {gr.get('loop_start')}..{gr.get('loop_end')}",
    )
    codec_st = json_of(folder / "master-codec.json")
    found["M.master"].need(
        codec_st.get("active_slot") == 13
        and codec_st.get("playing") is True
        and codec_st.get("looping") is True
        and abs(float(codec_st.get("loop_start", -1)) - 3.5) < 0.05
        and abs(float(codec_st.get("loop_end", -1)) - 4.51) < 0.05,
        f"codec peak jump mismatch: slot={codec_st.get('active_slot')!r} playing={codec_st.get('playing')!r} looping={codec_st.get('looping')!r} {codec_st.get('loop_start')}..{codec_st.get('loop_end')}",
    )
    ceil_st = json_of(folder / "master-ceiling.json")
    found["M.master"].need(abs(float(ceil_st.get("master_ceiling", 0.0)) - (-1.5)) < 0.01,
                           f"lower ceiling did not set -1.5: {ceil_st.get('master_ceiling')!r}")
    app_doc = json_of(folder / "projects" / one / "app.json")
    disk_ceil = (app_doc.get("master") or {}).get("ceiling")
    found["M.master"].need(isinstance(disk_ceil, (int, float)) and abs(float(disk_ceil) - (-1.5)) < 0.01,
                           f"on-disk app.json master.ceiling did not persist -1.5: {disk_ceil!r}")
    lyr_state = json_of(folder / "lyrics.json")
    found["M.lyrics"].need(
        lyr_state.get("lyrics_count") == 2 and lyr_state.get("lyrics_source") == "srt"
        and lyr_state.get("detail_stage") is True and lyr_state.get("show_lyrics") is True,
        f"attached lyrics state mismatch: {lyr_state.get('lyrics_count')!r}, {lyr_state.get('lyrics_source')!r}, detail={lyr_state.get('detail_stage')!r}, show_lyrics={lyr_state.get('show_lyrics')!r}",
    )
    rail_spec = json_of(folder / "rail-spectrum.json")
    found["M.panel"].need(
        rail_spec.get("detail_stage") is True and rail_spec.get("spectrum_shown") is True,
        f"rail.spectrumToggle from closed detail failed: detail={rail_spec.get('detail_stage')!r}, spectrum={rail_spec.get('spectrum_shown')!r}",
    )
    dragged = json_of(folder / "splitter-dragged.json")
    reset = json_of(folder / "splitter-reset.json")
    found["M.panel"].need(
        float(dragged.get("right_panel_width", 0)) > 364 and dragged.get("has_custom_layout") is True,
        f"splitter drag failed: width={dragged.get('right_panel_width')!r}, custom={dragged.get('has_custom_layout')!r}",
    )
    found["M.panel"].need(
        abs(float(reset.get("right_panel_width", 0)) - 364) < 0.5 and reset.get("has_custom_layout") is False,
        f"splitter dclick reset failed: width={reset.get('right_panel_width')!r}, custom={reset.get('has_custom_layout')!r}",
    )
    narrow = json_of(folder / "narrow-960.json")
    nhooks = narrow.get("hooks") if isinstance(narrow.get("hooks"), dict) else {}
    for rid in ("rail.detailToggle", "rail.spectrumToggle", "rail.stemsToggle", "rail.lyricsToggle", "topbar.speedControl", "topbar.moreButton"):
        rh = nhooks.get(rid)
        found["M.panel"].need(isinstance(rh, dict) and rh.get("visible") is True, f"960x540 hook {rid} missing or hidden")
    _check_srt_lines(lyr_state.get("lyrics"), "lyrics state", found["M.lyrics"])
    disk_lyr = json_of(folder / "projects" / two / "lyrics.json")
    found["M.lyrics"].need(disk_lyr.get("source") == "srt", f"on-disk lyrics.json source mismatch: {disk_lyr.get('source')!r}")
    _check_srt_lines(disk_lyr.get("lines"), "on-disk lyrics.json", found["M.lyrics"])
    required_zip = {"aftertake-archive.json", "project.json", "marks.json", "lyrics.json", "stems.json", "stems/vocals.wav", "stems/instrumental.wav"}
    arc_path = folder / "exported-song.aftertake"
    missing_zip: set[str] = set(required_zip)
    if arc_path.is_file():
        try:
            with zipfile.ZipFile(arc_path, "r") as zf:
                missing_zip = required_zip - set(zf.namelist())
        except (zipfile.BadZipFile, OSError):
            missing_zip = set(required_zip)
    found["M.archive"].need(not missing_zip, f"exported-song.aftertake missing entries: {sorted(missing_zip)}")
    arc_state = json_of(folder / "archive.json")
    found["M.archive"].need(
        arc_state.get("project") == "smoke-song-two-copy"
        and arc_state.get("lyrics_count") == 2
        and arc_state.get("lyrics_source") == "srt",
        f"re-imported archive state mismatch: {arc_state.get('project')!r}, lyrics={arc_state.get('lyrics_count')!r}/{arc_state.get('lyrics_source')!r}",
    )
    arc_marks = arc_state.get("marks") if isinstance(arc_state.get("marks"), list) else []
    found["M.archive"].need(
        len(arc_marks) == 1
        and arc_marks[0].get("id") == "m1"
        and abs(float(arc_marks[0].get("start", -1)) - 1.5) < 0.01
        and abs(float(arc_marks[0].get("end", -1)) - 4.0) < 0.01,
        f"re-imported archive state marks mismatch: {arc_marks!r}",
    )
    _check_srt_lines(arc_state.get("lyrics"), "archive state lyrics", found["M.archive"])
    restored = folder / "projects" / "smoke-song-two-copy"
    orig_dir = folder / "projects" / two
    restored_meta = json_of(restored / "project.json")
    found["M.archive"].need(restored_meta.get("title") == "Smoke Song Two",
                            f"restored project title mismatch: {restored_meta.get('title')!r}")
    restored_marks = json_of(restored / "marks.json").get("marks")
    found["M.archive"].need(
        isinstance(restored_marks, list) and len(restored_marks) == 1
        and restored_marks[0].get("id") == "m1"
        and abs(float(restored_marks[0].get("start", -1)) - 1.5) < 0.01
        and abs(float(restored_marks[0].get("end", -1)) - 4.0) < 0.01,
        f"restored marks.json mismatch: {restored_marks!r}",
    )
    restored_lyr = json_of(restored / "lyrics.json")
    found["M.archive"].need(restored_lyr.get("source") == "srt",
                            f"restored lyrics.json source mismatch: {restored_lyr.get('source')!r}")
    _check_srt_lines(restored_lyr.get("lines"), "restored lyrics.json", found["M.archive"])
    found["M.archive"].need((restored / "stems.json").is_file(), "restored stems.json is missing")
    for stem_rel in ("stems/vocals.wav", "stems/instrumental.wav"):
        src_stem = orig_dir / stem_rel
        dst_stem = restored / stem_rel
        found["M.archive"].need(
            src_stem.is_file() and dst_stem.is_file() and harness.sha256(src_stem) == harness.sha256(dst_stem),
            f"restored {stem_rel} missing or SHA-256 mismatch",
        )
    found["M.settings"].need(len(json_of(folder / "settings.json").get("windows", [])) >= 2, "설정 did not open a window of its own")
    now = json_of(folder / "beat.json")
    found["M.projects"].need((now.get("beat") or {}).get("sections"), "the beat has no sections")
    again = json_of(folder / "again.json")
    found["M.projects"].need("beat" not in again and [m.get("id") for m in again.get("marks", [])] == ["m1"], "the first song came back otherwise than it was left")
    quiet = found["M.quiet"]
    quiet.need(code == 0, "the app did not end" if code is None else f"the app ended with {code}")
    for line in said.splitlines():
        quiet.need(not CRASHES.search(line), line.strip())
    for report in reports:
        quiet.append(f"crash report {report.name}")
    return found


REPORT_DELAY = 5                    # seconds macOS may need to write the report of a crash


def crash_reports(began: float, ended: float, where: Optional[Path] = None) -> list:
    """The crash reports of this run's app. The folder is the user's, with the reports of their own AfterTake in it: a name and
    a time decide what is opened at all, only the first line of that is read (it says whose report it is), and the result
    has no more of a report than its name."""
    where = where or Path.home() / "Library" / "Logs" / "DiagnosticReports"
    found = []
    for report in sorted(where.glob("AfterTake*.ips")):
        try:
            if not began <= report.stat().st_mtime <= ended + REPORT_DELAY:
                continue
            with open(report, "rb") as f:
                header = json.loads(f.readline(4096).decode("utf-8"))
        except (OSError, ValueError):
            continue
        if isinstance(header, dict) and header.get("bundleID") == BUNDLE_ID:
            found.append(report)
    return found


def crash_reports_of(began: float, ended: float) -> list:
    """The same after a run that failed, with the time macOS takes to write one."""
    while not (found := crash_reports(began, ended)) and time.time() < ended + REPORT_DELAY:
        time.sleep(0.5)
    return found


def provenance(given: bool) -> dict:
    """What the app was made from. Built here: this checkout, and whether it had changes no commit has. Given with --app:
    unknown, so no commit is named for it; the one of this script is no answer."""
    head = harness.git("rev-parse", "HEAD")
    if given:
        return {"app_source": "given", "git_commit": None, "script_commit": head}
    return {"app_source": "built", "git_commit": head, "git_dirty": bool(harness.git("status", "--porcelain").strip())}


def build(folder: Path) -> Path:
    app = folder / "AfterTake.app"
    env = {k: v for k, v in os.environ.items() if not k.startswith("AFTERTAKE_")}
    env.update({"AFTERTAKE_BUNDLE_ID": BUNDLE_ID, "AFTERTAKE_SIGN": "-"})
    subprocess.run([str(ROOT / "scripts" / "build-app.sh"), "--test-hooks", "--no-sync-strings", "--out", str(app)], env=env, check=True, stdin=subprocess.DEVNULL)
    return app


def forget_settings() -> None:
    """What macOS keeps for this script's own bundle ID, before a run and after it."""
    subprocess.run(["defaults", "delete", BUNDLE_ID], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL)
    (Path.home() / "Library" / "Preferences" / f"{BUNDLE_ID}.plist").unlink(missing_ok=True)
    shutil.rmtree(Path(tempfile.gettempdir()) / f"{BUNDLE_ID}.savedState", ignore_errors=True)


def main() -> int:
    ap = argparse.ArgumentParser(description="Walk through the Mac app on made-up songs.")
    ap.add_argument("--app", type=Path, help="an app already built with build-app.sh --test-hooks and this script's bundle ID")
    ap.add_argument("--out", type=Path, default=Path("mac-ui-smoke.json"))
    ap.add_argument("--shots", type=Path, help="copy the pictures there")
    ap.add_argument("--patience", type=int, default=60, help="seconds each step may take")
    ap.add_argument("--keep", action="store_true", help="leave the run's folder")
    args = ap.parse_args()
    if sys.platform != "darwin":
        raise SystemExit("this is for macOS")
    with harness.run_folder("mac-ui-smoke", args.keep) as folder:
        source = provenance(args.app is not None)             # before the build, which is of what is here now
        app = args.app.resolve() if args.app else build(folder)
        with open(app / "Contents" / "Info.plist", "rb") as f:
            bundle = plistlib.load(f)["CFBundleIdentifier"]
        if bundle != BUNDLE_ID:
            # Its settings would be a user's own.
            raise SystemExit(f"{app.name} is {bundle}. Build it with AFTERTAKE_BUNDLE_ID={BUNDLE_ID} scripts/build-app.sh --test-hooks --out …")
        program = app / "Contents" / "MacOS" / "AfterTake"
        run_dir = folder / "run"
        projects = run_dir / "projects"
        one = write_song(projects, "smoke-song-one", "Smoke Song One", 220.0, (1.0, 2.5))
        write_master_and_codec(one, SECONDS)
        two = write_song(projects, "smoke-song-two", "Smoke Song Two", 247.0, (1.5, 4.0))
        write_stems(two)
        beat = write_beat(projects)
        srt = run_dir / "smoke.srt"
        srt.write_text("1\n00:00:00,500 --> 00:00:02,000\n첫째 줄\n\n2\n00:00:02,500 --> 00:00:04,500\n둘째 줄\n", encoding="utf-8")
        arc = run_dir / "exported-song.aftertake"
        script, log = run_dir / "walk.txt", run_dir / "walk.log"
        script.write_text(walk(run_dir, one, two, beat, srt, arc, args.patience), encoding="utf-8")
        env = harness.sandbox_env(run_dir)
        env.update({
            "AFTERTAKE_OPEN": str(one), "AFTERTAKE_SCRIPT": str(script), "AFTERTAKE_SCRIPT_LOG": str(log),
            "AFTERTAKE_SCRIPT_BACKGROUND": "1", "AFTERTAKE_SILENT": "1", "AFTERTAKE_APPEARANCE": "light",
            "AFTERTAKE_ENGINE_DIR": str(ROOT / "engine"),
            # Set, it keeps the app away from saved settings (AppModel.debugRun). The picture itself comes far too late to matter.
            "AFTERTAKE_SNAPSHOT": str(run_dir / "never.png"), "AFTERTAKE_SNAPSHOT_DELAY": "86400",
        })
        if uv_path := shutil.which("uv"):
            env["AFTERTAKE_UV"] = uv_path
        began, clock = time.time(), time.monotonic()
        forget_settings()
        # The language is for this start only: an argument is not saved.
        code, words = harness.start_and_wait([program, "-AppleLanguages", "(en)", "-ApplePersistenceIgnoreState", "YES"],
                                             run_dir / "said.txt", run_dir, env, args.patience * 8)
        elapsed, ended = int((time.monotonic() - clock) * 1000), time.time()
        forget_settings()
        text = log.read_text(encoding="utf-8") if log.is_file() else ""
        found = judge(run_dir, text, words, code, (one.name, two.name, beat.name), crash_reports_of(began, ended) if code != 0 else [])
        failed = {check: problems for check, problems in found.items() if problems}
        crashes = sum(bool(CRASHES.search(line)) for line in words.splitlines()) + (code is not None and code != 0)
        result = {
            "schema_version": 1, "kind": "mac-ui-smoke", "status": harness.FAIL if failed else harness.PASS, "exit_code": 1 if failed else 0,
            "checks": [{"id": c, "status": harness.FAIL if c in failed else harness.PASS, "detail": harness.without_home("; ".join(found[c]))} for c in CHECKS],
            "unhandled_exceptions": int(crashes), "elapsed_ms": elapsed,
            **source, "app_sha256": harness.sha256(program),
        }
        harness.write_json(args.out.resolve(), result)
        if args.shots:
            args.shots.mkdir(parents=True, exist_ok=True)
            for image in sorted((run_dir / "shots").glob("*.png")):
                shutil.copy(image, args.shots / image.name)
        for check in result["checks"]:
            print(f"mac-ui-smoke: {check['status']:<5} {check['id']} {check['detail']}")
        if failed:
            print("--- the walk\n" + harness.without_home(text) + "--- the app\n" + harness.without_home(harness.tail(words, 40)))
        harness.announce("mac.gui", harness.Outcome(result["status"], f"{len(CHECKS) - len(failed)} of {len(CHECKS)} checks, {elapsed / 1000:.0f} s"))
        return result["exit_code"]


if __name__ == "__main__":
    sys.exit(main())
