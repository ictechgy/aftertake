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
from pathlib import Path
from typing import Optional

sys.path.insert(0, str(Path(__file__).resolve().parent))
import harness  # noqa: E402  (the folder and the environment of a test run)

ROOT = harness.ROOT
BUNDLE_ID = "com.coden.AfterTake.uismoke.dev"
CHECKS = ("M.launch", "M.marker", "M.panel", "M.projects", "M.settings", "M.quiet")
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

def walk(folder: Path, one: Path, two: Path, beat: Path, patience: int) -> str:
    """DebugScript's lines. `log == name` starts the part of a check."""
    shots = folder / "shots"
    shots.mkdir()
    return "\n".join(f"""
log == M.launch
until project={one.name} {patience}
until marks=1 {patience}
until duration={SECONDS} {patience}
window 1280 820
state {folder}/launch.json
shot {shots}/launch.png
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
key down
until selected_mark=m1 {patience}
shot {shots}/panel.png
key esc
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
    for shot, check in (("launch", "M.launch"), ("panel", "M.panel"), ("settings", "M.settings"), ("beat", "M.projects")):
        seen[shot], colours = picture(folder / "shots" / f"{shot}.png")
        found[check].need(colours >= 16, f"{shot}.png: {colours} colours, nothing is drawn")
    for shot, check in (("panel", "M.panel"), ("beat", "M.projects")):
        found[check].need(seen[shot] != seen["launch"], f"{shot}.png is the picture of the song before it")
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
        two = write_song(projects, "smoke-song-two", "Smoke Song Two", 247.0, (1.5, 4.0))
        beat = write_beat(projects)
        script, log = run_dir / "walk.txt", run_dir / "walk.log"
        script.write_text(walk(run_dir, one, two, beat, args.patience), encoding="utf-8")
        env = harness.sandbox_env(run_dir)
        env.update({
            "AFTERTAKE_OPEN": str(one), "AFTERTAKE_SCRIPT": str(script), "AFTERTAKE_SCRIPT_LOG": str(log),
            "AFTERTAKE_SCRIPT_BACKGROUND": "1", "AFTERTAKE_SILENT": "1", "AFTERTAKE_APPEARANCE": "light",
            # Set, it keeps the app away from saved settings (AppModel.debugRun). The picture itself comes far too late to matter.
            "AFTERTAKE_SNAPSHOT": str(run_dir / "never.png"), "AFTERTAKE_SNAPSHOT_DELAY": "86400",
        })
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
