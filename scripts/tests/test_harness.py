"""scripts/harness.py: each check finds what it is for, and nothing that was not tested reads as a pass.

    python3 -m unittest discover -s scripts/tests

The repositories here are made in a temporary folder. Nothing runs tier0 (tier0 runs this).
"""
from __future__ import annotations

import contextlib
import copy
import importlib.util
import io
import json
import os
import struct
import subprocess
import sys
import tempfile
import unittest
import zlib
from pathlib import Path
from unittest import mock

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
import harness as h  # noqa: E402

spec = importlib.util.spec_from_file_location("mac_ui_smoke", SCRIPTS / "mac-ui-smoke.py")
mac = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mac)

HEAD = "a" * 40


class Folder(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="aftertake-harness-test-")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()

    def put(self, path: str, text: str) -> None:
        file = self.root / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_bytes(text.encode("utf-8"))

    def repository(self, **files: str) -> None:
        for path, text in files.items():
            self.put(path, text)
        self.git("init", "-q")

    def git(self, *args: str) -> None:
        subprocess.run(["git", "-c", "core.autocrlf=false", "-c", "core.safecrlf=false", *args], cwd=self.root, check=True,
                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def assertFinds(self, problems, *words: str) -> None:
        for word in words:
            self.assertTrue(any(word in p for p in problems), f"{word!r} is not in {list(problems)}")


class Privacy(Folder):
    def test_what_must_not_be_in_git_is_found(self):
        self.repository(**{"README.md": "fine", ".gitignore": ".omc/\nprojects/\nRESEARCH*.md\n"})
        for path in ("RESEARCH_ideas.md", "docs/RESEARCH.md", "projects/a-song/marks.json", "exports/a.txt", ".omc/state.json", "engine/.omx/log.txt",
                     "CLAUDE.local.md", ".secrets/token", "build/key.p12", ".env"):
            self.put(path, "{}")
            self.git("add", "-f", path)                  # staged is enough: this runs before the commit
            problems, _, _ = h.privacy(self.root)
            self.assertFinds(problems, path)
            self.git("rm", "-q", "--cached", path)
        self.git("add", "README.md", ".gitignore")
        self.assertEqual(h.privacy(self.root)[0], [])

    def test_a_person_in_a_record_is_found(self):
        name = "min" + "ji"
        for text, what in ((f'{{"at": "/Users/{name}/Music"}}', name), (f'{{"at": "C:\\\\Users\\\\{name}\\\\x"}}', name),
                           (f'{{"by": "{name}@' + 'mail.example.com"}', "e-mail")):
            self.assertFinds(h.private_text("contract/fixtures/new.json", text), what)
            self.assertFinds(h.private_text("build/tier1-evidence.json", text), what)
        self.assertEqual(h.private_text("contract/fixtures/new.json", '{"at": "/Users/example/Music", "win": "C:\\\\Users\\\\example"}'), [])
        self.assertEqual(h.private_text("app/Some.swift", f'let path = "/Users/{name}/x"'), [])      # a test's made-up path

    def test_a_secret_anywhere_is_found(self):
        for secret in ("-----BEGIN PRIVATE " + "KEY-----", "gh" + "p_" + "a1" * 18, "sk-" + "ant-" + "b2" * 20, "AK" + "IA" + "ABCDEFGHIJKLMNOP"):
            self.assertEqual(len(h.private_text("scripts/any.sh", f"x={secret}")), 1, secret)

    def test_a_tools_folder_in_the_source_is_a_warning(self):
        self.repository(**{".gitignore": ".omc/\n", "app/Sources/.omc/state": "x"})
        problems, warnings, _ = h.privacy(self.root)
        self.assertEqual(problems, [])
        self.assertFinds(warnings, "app/Sources/.omc/")

    def test_a_run_has_its_own_folders(self):
        env = h.sandbox_env(self.root, {"PATH": "x", "AFTERTAKE_PROJECTS": "/somewhere/real", "AFTERTAKE_FFMPEG": "mine"})
        self.assertNotIn("AFTERTAKE_FFMPEG", env)
        self.assertEqual(env["PATH"], "x")
        for name in [*h.load(h.ROOT, "gates")["environment"]["isolated"]["names"], "AFTERTAKE_SOUNDFONTS"]:
            self.assertTrue(Path(env[name]).is_relative_to(self.root) if hasattr(Path, "is_relative_to") else env[name].startswith(str(self.root)), name)
        with h.run_folder("test") as folder:
            (folder / "x").write_bytes(b"x")
        self.assertFalse(folder.exists())
        with h.run_folder("test") as folder:
            (folder / h.MARKER).write_bytes(b"another run's")
        self.assertTrue(folder.exists(), "a folder that is not this run's was removed")
        (folder / h.MARKER).unlink()
        folder.rmdir()

    def test_evidence_does_not_say_whose_computer(self):
        text = h.without_home(f"{Path.home()}/x and {os.path.realpath(tempfile.gettempdir())}/y")
        self.assertNotIn(str(Path.home()), text)
        self.assertIn("<temp>", text)


class Product(Folder):
    def test_enums_are_read_as_they_are_written(self):
        swift = """enum Lane: CaseIterable {
            case one, two   // case three
            case four = "x"
            var name: String {
                switch self {
                case .one: return "a"
                case let x where x == .two: return "b"
                }
            }
        }"""
        self.assertEqual(h.enum_members(swift, "enum Lane"), ["one", "two", "four"])
        self.assertEqual(h.enum_members("enum EditorTab: String { case a, b }", "enum EditorTab"), ["a", "b"])
        self.assertEqual(h.enum_members("private enum Pane { Marks, Checkup = 2, Master }", "enum Pane"), ["Marks", "Checkup", "Master"])
        self.assertEqual(h.enum_members("record struct Lanes(float Ruler, float Bottom)\n{ }", "record struct Lanes"), ["Ruler", "Bottom"])
        for gone in ("enum Lanes { }", "enum Lane {\n}"):
            with self.assertRaises(LookupError):
                h.enum_members(gone, "enum Lane")

    def features(self, **more) -> dict:
        self.put("app/A.swift", "enum Lane { case wave, notes }\nstruct Timeline {}")
        self.put("windows/B.cs", "enum Pane { Marks }\nclass Canvas {}")
        return {"enums": {"mac.lane": {"source": "app/A.swift", "declaration": "enum Lane"}, "win.pane": {"source": "windows/B.cs", "declaration": "enum Pane"}},
                "features": [{"id": "all", "title": "t", "claims": ["mac.lane.wave", "mac.lane.notes", "win.pane.Marks"],
                              "mac": {"status": "shipped", "anchors": ["app/A.swift#Timeline"]}, "windows": {"status": "shipped", "anchors": ["windows/B.cs#Canvas"]}, **more}]}

    def test_a_part_of_the_app_nobody_wrote_down_is_found(self):
        self.assertEqual(h.check_features(self.root, self.features()), [])
        self.assertFinds(h.check_features(self.root, self.features(claims=["mac.lane.wave", "win.pane.Marks"])), "mac.lane.notes")
        self.assertFinds(h.check_features(self.root, self.features(claims=["mac.lane.wave", "mac.lane.notes", "mac.lane.gone", "win.pane.Marks"])), "mac.lane.gone is not in the source")
        self.assertFinds(h.check_features(self.root, self.features(windows={"status": "gap", "note": "n"})), "is gap, but its source has win.pane.Marks")
        self.assertFinds(h.check_features(self.root, self.features(windows={"status": "gap"})), "note")
        self.assertFinds(h.check_features(self.root, self.features(mac={"status": "shipped", "anchors": ["app/A.swift#Time"]})), "Time is not in")
        self.assertFinds(h.check_features(self.root, self.features(mac={"status": "done"})), "status 'done'")
        spec = self.features()
        self.put("app/A.swift", "struct Timeline {}")
        self.assertFinds(h.check_features(self.root, spec), "enum Lane is not there any more")

    def test_automation_ids_are_held_both_ways(self):
        self.put("windows/WinUI/Core/UiLogic.cs", '"ko"')
        self.put("windows/WinUI/Views/V.cs", """
            AutomationProperties.SetAutomationId(play, "Play");
            AutomationProperties.SetAutomationId(b, kind == "x" ? "First" : "Second");
            Named(back, T("곡 목록"), "Back");
            var tab = Named(QuietButton(name, () => Go(pane)), name, "Pane." + pane);
            enum Pane { Marks }""")
        self.put("windows/WinUI/UiSmoke.cs", 'Find<Button>("Play"); Found<Button>("Pane.Marks"); Find<Button>("Pane." + pane);')
        ids = {"Play": "p", "First": "f", "Second": "s", "Back": "b", "Pane.": ["Marks"]}
        self.assertEqual(h.ids_in((self.root / "windows/WinUI/Views/V.cs").read_text(encoding="utf-8")), set(ids))
        self.assertEqual(h.check_ui_ids(self.root, {"windows": {"windows/WinUI/Views/V.cs": ids}}), [])
        for name in ids:
            less = {k: v for k, v in ids.items() if k != name}
            self.assertFinds(h.check_ui_ids(self.root, {"windows": {"windows/WinUI/Views/V.cs": less}}), f'"{name}"')
        self.assertFinds(h.check_ui_ids(self.root, {"windows": {"windows/WinUI/Views/V.cs": {**ids, "Gone": "g"}}}), '"Gone" is not in the source')
        self.put("windows/WinUI/UiSmoke.cs", 'Find<Button>("Pane.Other");')
        self.assertFinds(h.check_ui_ids(self.root, {"windows": {"windows/WinUI/Views/V.cs": ids}}), "Pane.Other")

    def test_an_invariant_needs_a_proof_that_is_there(self):
        self.put("windows/WinUI/UiSmoke.cs", 'new(\n ["W1.window", "W2.cycle"]);')
        self.put("scripts/lint-winui-xaml-safety.py", '"""\n  W01  a rule\n"""')
        self.put("tests/a.py", "def test_it(): pass")
        good = {"id": "W1", "rule": "r", "tests": ["tests/a.py#test_it"], "ui_smoke": ["W1.window", "W2.cycle"], "lint": ["W01"]}
        self.assertEqual(h.check_invariants(self.root, {"invariants": [good]}), [])
        self.assertFinds(h.check_invariants(self.root, {"invariants": [{**good, "tests": ["tests/a.py#test_gone"]}]}), "test_gone is not in")
        self.assertFinds(h.check_invariants(self.root, {"invariants": [{**good, "tests": []}]}), "nothing proves it")
        self.assertFinds(h.check_invariants(self.root, {"invariants": [{**good, "ui_smoke": ["W1.window"]}]}), "W2.cycle")
        self.assertFinds(h.check_invariants(self.root, {"invariants": [{**good, "ui_smoke": ["W1.window", "W2.cycle", "W9.x"]}]}), "W9.x")
        self.assertFinds(h.check_invariants(self.root, {"invariants": [{**good, "lint": []}]}), "W01")

    def test_the_smoke_expects_the_macs_colours(self):
        self.put("app/Sources/AfterTake/UI/Theme.swift", "static let canvas = dyn(0xFFFFFF, 0x1C1C1E)\nstatic let well = dyn(0xF6F6F8, 0x2C2C2E)")
        self.put("windows/WinUI/UiSmoke.cs", '["light"] = ("#FFFFFF", "#F6F6F8"), ["dark"] = ("#1C1C1E", "#2C2C2E"),')
        self.assertEqual(h.check_theme(self.root), [])
        self.put("app/Sources/AfterTake/UI/Theme.swift", "static let canvas = dyn(0xFFFFFF, 0x000000)\nstatic let well = dyn(0xF6F6F8, 0x2C2C2E)")
        self.assertFinds(h.check_theme(self.root), "dark canvas")

    def test_the_table_has_every_feature(self):
        features = h.load(h.ROOT, "features")
        table = h.parity_table(features)
        for f in features["features"]:
            self.assertIn(f["title"], table)
        self.assertIn("**no**", table)


class Files(Folder):
    def test_a_name_nobody_wrote_down_is_found(self):
        apart = h.load(h.ROOT, "gates")["environment"]["isolated"]
        names = [*apart["names"], "APPDATA", "LOCALAPPDATA", "TEMP", "TMP"]
        live, smoke = "\n".join(f"    {n} = Join-Path $Root 'x'" for n in names), "\n".join(f'("{n}", root),' for n in names)
        self.repository(**{"scripts/qa-win-live.ps1": live, "windows/WinUI/UiSmoke.cs": "// %TEMP%", "windows/WinUI/Core/SmokeReport.cs": smoke, "a.py": "AFTERTAKE_NEW"})
        gates = {"environment": {"isolated": apart, "user": {"names": ["AFTERTAKE_NEW"]}}}
        self.assertEqual(h.check_environment(self.root, gates)[0], [])
        self.assertFinds(h.check_environment(self.root, {"environment": {"isolated": apart}})[0], "AFTERTAKE_NEW (a.py): not in gates.json")
        self.assertFinds(h.check_environment(self.root, {"environment": {**gates["environment"], "old": {"names": ["AFTERTAKE_OLD"]}}})[0], "nowhere in the source")
        more = {"names": [*apart["names"], "AFTERTAKE_NEW"]}
        self.assertFinds(h.check_environment(self.root, {"environment": {"isolated": more}})[0], "harness.py does not isolate", "qa-win-live.ps1 does not isolate AFTERTAKE_NEW")
        self.put("windows/WinUI/Core/SmokeReport.cs", smoke.replace('("TEMP", root),', ""))
        self.put("scripts/qa-win-live.ps1", live.replace("    TMP = ", "    # TMP "))
        self.assertFinds(h.check_environment(self.root, gates)[0], "UiSmoke.cs does not isolate TEMP", "qa-win-live.ps1 does not isolate TMP")

    RELEASE = """
          $proc = Start-Process -FilePath $exe -ArgumentList '--self-check' -Wait -PassThru
          if ($proc.ExitCode -ne 0) { throw "AfterTake.exe --self-check exited $($proc.ExitCode)" }
          python scripts/harness.py ui-smoke --exe $exe --out build/zip.json --commit (git rev-parse HEAD) --require-pass
          if ($LASTEXITCODE -ne 0) { throw "win.gui is not PASS (zip): exit $LASTEXITCODE" }
          if ((Get-Content -Raw build/zip.json | ConvertFrom-Json).status -ne 'pass') { throw 'no pass' }
          $sc = Start-Process -FilePath $installedExe -ArgumentList '--self-check' -Wait -PassThru
          python scripts/harness.py ui-smoke --exe $installedExe --out build/installed.json --require-pass
          if ($LASTEXITCODE -ne 0) { throw "win.gui is not PASS (installed): exit $LASTEXITCODE" }
          if ((Get-Content -Raw build/installed.json | ConvertFrom-Json).status -ne 'pass') { throw 'no pass' }
      - uses: actions/upload-artifact@v4
        with:
          if-no-files-found: error
"""

    def test_a_release_goes_on_only_after_a_pass(self):
        def found(text: str) -> list:
            return h.check_release("windows-release.yml", text)
        self.assertEqual(found(self.RELEASE), [])
        self.assertEqual(found(self.RELEASE.replace(" --commit (git rev-parse HEAD) --require-pass", " `\n            --require-pass")), [])
        for was, now, words in (
            (" --commit (git rev-parse HEAD) --require-pass", "", "ui-smoke 1 has no --require-pass"),
            ("--out build/installed.json --require-pass", "--out build/installed.json", "ui-smoke 2 has no --require-pass"),
            ("if ($LASTEXITCODE -ne 0) { throw \"win.gui is not PASS (zip): exit $LASTEXITCODE\" }", "Write-Host fine", "ui-smoke 1: its exit code"),
            ("(Get-Content -Raw build/installed.json | ConvertFrom-Json)", "(Get-Content -Raw build/zip.json | ConvertFrom-Json)", "ui-smoke 2: nothing checks"),
            (".status -ne 'pass') { throw 'no pass' }\n          $sc", ".status -eq 'fail') { throw 'no pass' }\n          $sc", "ui-smoke 1: nothing checks"),
            ("if-no-files-found: error", "if-no-files-found: warn", "1 uploads, 0 with if-no-files-found: error"),
            ("      - uses:", "        continue-on-error: true\n      - uses:", "continue-on-error"),
        ):
            self.assertEqual(self.RELEASE.count(was), 1, was)
            self.assertFinds(found(self.RELEASE.replace(was, now)), words)
        # a start of the app whose smoke was taken out with all of its checks
        gone = self.RELEASE.split("          python scripts/harness.py ui-smoke --exe $installedExe")[0]
        self.assertFinds(found(gone), "starts the app 2 times and shows its window 1 times")
        self.assertFinds(found("run: nothing"), "shows its window 0 times")

    def test_this_checkouts_release_goes_on_only_after_a_pass(self):
        text = (h.ROOT / ".github" / "workflows" / h.RELEASE).read_text(encoding="utf-8")
        self.assertEqual(text.count("harness.py ui-smoke"), text.count("--require-pass"))
        self.assertGreaterEqual(text.count("harness.py ui-smoke"), 4)              # the ZIP and the installed app, in both signing lanes
        self.assertEqual(h.check_workflows(h.ROOT), [])

    def test_workflows(self):
        self.put(".github/workflows/windows-release.yml", self.RELEASE)
        self.put(".github/workflows/mac-app.yml", "runs-on: macos-15\nrun: python3 scripts/harness.py tier0")
        self.put(".github/workflows/windows-core.yml", "run: python3 scripts/harness.py tier0\nrun: AfterTake.exe --self-check\nrun: harness.py ui-smoke")
        self.assertEqual(h.check_workflows(self.root), [])
        self.put(".github/workflows/windows-core.yml", "run: AfterTake.exe --self-check\n# harness.py tier0, harness.py ui-smoke")
        self.assertFinds(h.check_workflows(self.root), "does not run tier0", "never shows its window")
        self.put(".github/workflows/gpu.yml", "runs-on: [self-hosted, gpu]")
        self.assertFinds(h.check_workflows(self.root), "gpu.yml: a self-hosted runner")
        self.put(".github/workflows/windows-release.yml", self.RELEASE.replace(" --require-pass", "  # --require-pass"))
        self.assertFinds(h.check_workflows(self.root), "windows-release.yml: ui-smoke 1 has no --require-pass")
        (self.root / ".github/workflows/windows-release.yml").unlink()
        self.assertFinds(h.check_workflows(self.root), "windows-release.yml is not there")

    def test_scripts_that_do_not_parse(self):
        self.repository(**{"a.sh": "if true; then echo; fi\n", "b.ps1": "Write-Host 'x'\n"})
        self.assertEqual(h.shell_step(self.root).status, h.PASS)
        self.assertEqual(h.powershell_step(self.root).status, h.PASS)
        self.put("a.sh", "if true; then echo\n")
        self.put("b.ps1", "# fine\nWrite-Host '가'\n")
        self.assertEqual(h.shell_step(self.root).status, h.FAIL)
        self.assertIn("b.ps1:2", h.powershell_step(self.root).detail)


def smoke(**more) -> dict:
    return {"status": "pass", "exit_code": 0, "checks": [{"id": "W1.window", "status": "pass"}], "unhandled_exceptions": 0, "crash_log_lines": 0, **more}


class SmokeCommand(Folder):
    """`harness.py ui-smoke` as a workflow calls it: an app that ends as told and writes that result."""

    def exit_code(self, code: int, result: dict, *more: str) -> tuple:
        exe, out = self.root / "AfterTake.exe", self.root / "out.json"
        exe.write_bytes(b"an app")

        def app(command, said, cwd, env, timeout):
            Path(command[-1]).write_text(json.dumps({**result, "exe_sha256": h.sha256(exe)}), encoding="utf-8")
            return code, ""
        ids = [c["id"] for c in result["checks"]]
        with mock.patch.object(h, "start_and_wait", app), mock.patch.object(h, "smoke_checks", lambda root: ids), \
                mock.patch.dict("os.environ", {"GITHUB_ACTIONS": "true"}), contextlib.redirect_stdout(io.StringIO()) as said:
            for name in ("GITHUB_STEP_SUMMARY", "GITHUB_OUTPUT"):
                h.os.environ.pop(name, None)
            ended = h.main(["ui-smoke", "--exe", str(exe), "--out", str(out), *more])
        return ended, json.loads(out.read_text(encoding="utf-8"))["status"], said.getvalue()

    def test_a_release_needs_a_pass_and_a_build_only_no_failure(self):
        ended, status, said = self.exit_code(2, BLOCKED)
        self.assertEqual((ended, status), (0, "blocked_env"))                      # every push: a warning, and the file says it
        self.assertIn("::warning title=win.gui=BLOCKED_ENV", said)
        ended, status, said = self.exit_code(2, BLOCKED, "--require-pass")
        self.assertEqual((ended, status), (3, "blocked_env"))                      # a release: nobody saw the window
        self.assertIn("::error title=win.gui=BLOCKED_ENV", said)
        self.assertNotIn("win.gui=PASS", said)
        for more in ((), ("--require-pass",)):
            self.assertEqual(self.exit_code(0, smoke(), *more)[:2], (0, "pass"))
            self.assertEqual(self.exit_code(1, smoke(status="fail", exit_code=1), *more)[:2], (1, "fail"))

    def test_only_a_pass_is_a_pass(self):
        self.assertEqual([h.smoke_exit(status, True) for status in (h.PASS, h.FAIL, h.BLOCKED, h.SKIP)], [0, 1, 3, 3])
        self.assertEqual([h.smoke_exit(status, False) for status in (h.PASS, h.FAIL, h.BLOCKED, h.SKIP)], [0, 1, 0, 0])


BLOCKED = {"status": "blocked_env", "exit_code": 2, "checks": [{"id": "W1.window", "status": "not_run"}], "unhandled_exceptions": 0, "crash_log_lines": 0,
           "blocked_reason": "no desktop", "probe": {"window_shown": False, "interactive_desktop": False}}


class Verdicts(unittest.TestCase):
    def test_the_window_smoke(self):
        self.assertEqual(h.judge_smoke(0, smoke(), ["W1.window"]).status, h.PASS)
        for code, result in ((1, smoke()), (0, None), (None, smoke()), (0, smoke(checks=[])), (0, smoke(status="fail")), (0, smoke(problem="timed out")),
                             (0, smoke(checks=[{"id": "W1.window", "status": "not_run"}])), (1, smoke(status="fail", exit_code=1)), (3, None)):
            self.assertEqual(h.judge_smoke(code, result, ["W1.window"]).status, h.FAIL, (code, result))
        self.assertEqual(h.judge_smoke(0, smoke(), ["W1.window", "W4.theme"]).status, h.FAIL)

    def test_a_crash_beside_a_pass_is_a_failure(self):
        self.assertEqual(h.judge_smoke(0, smoke(unhandled_exceptions=1)).status, h.FAIL)
        self.assertEqual(h.judge_smoke(0, smoke(crash_log_lines=2)).status, h.FAIL)
        e = evidence({"win-ui-smoke": "pass"}, tier=1)
        e["steps"][0]["result"] = {"status": "pass", "exit_code": 0, "unhandled_exceptions": 0, "crash_log_lines": 1}
        self.assertEqual(h.judge_evidence([e], HEAD, GATES)[0], "FAIL")

    def test_only_an_empty_window_says_blocked(self):
        self.assertEqual(h.judge_smoke(2, BLOCKED, ["W1.window"]).status, h.BLOCKED)
        for more in ({"probe": {"window_shown": True, "interactive_desktop": False}}, {"probe": {"window_shown": False, "interactive_desktop": True}}, {"probe": None},
                     {"checks": [{"id": "W1.window", "status": "fail"}]}, {"unhandled_exceptions": 1}):
            self.assertEqual(h.judge_smoke(2, {**BLOCKED, **more}).status, h.FAIL, more)
        self.assertEqual(h.judge_smoke(1, BLOCKED).status, h.FAIL)
        with contextlib.redirect_stdout(io.StringIO()) as said:
            h.announce("win.gui", h.judge_smoke(2, BLOCKED))
        self.assertIn("win.gui=BLOCKED_ENV", said.getvalue())
        self.assertNotIn("PASS", said.getvalue())

    def test_a_skip_is_not_a_pass(self):
        verdict, why = h.judge_evidence([evidence({"engine-tests": "pass", "win-ui-smoke": "skip"}, tier=1)], HEAD, GATES)
        self.assertEqual(verdict, "INCOMPLETE")
        self.assertTrue(any("win-ui-smoke: SKIP, not tested" in w for w in why))
        self.assertEqual(h.judge_evidence([evidence({"engine-tests": "pass", "win-ui-smoke": "blocked_env"}, tier=1)], HEAD, GATES)[0], "INCOMPLETE")
        self.assertEqual(h.judge_evidence([evidence({"engine-tests": "pass"}, tier=1)], HEAD, GATES)[0], "INCOMPLETE")        # left out altogether
        rows = [{"id": "a", "status": "pass"}, {"id": "b", "status": "skip"}]
        self.assertEqual(h.code_of(rows), h.NOT_TESTED)
        self.assertEqual(h.code_of(rows, lambda step: step == "a"), h.OK)           # b belongs to another system
        self.assertEqual(h.code_of([]), h.FAILED)

    def test_two_computers_make_one_pass(self):
        there, here = evidence({"engine-tests": "pass", "win-ui-smoke": "skip"}, tier=1), evidence({"engine-tests": "pass", "win-ui-smoke": "pass"}, tier=1)
        self.assertEqual(h.judge_evidence([there, here], HEAD, GATES), ("PASS", []))
        self.assertEqual(h.judge_evidence([here, evidence({"engine-tests": "fail", "win-ui-smoke": "skip"}, tier=1)], HEAD, GATES)[0], "FAIL")

    def test_evidence_of_something_else(self):
        good = evidence({"engine-tests": "pass", "win-ui-smoke": "pass"}, tier=1)
        self.assertEqual(h.judge_evidence([good], HEAD, GATES)[0], "PASS")
        for more in ({"git_head": "b" * 40}, {"git_changed_files": 2}, {"git_changed_files": None}, {"unhandled": 1}, {"unhandled": None}, {"kind": "note"}, {"steps": []},
                     {"steps": [{"id": "engine-tests", "status": "ok"}]}, {"steps": [{"id": "other", "status": "pass"}]}):
            self.assertEqual(h.judge_evidence([{**copy.deepcopy(good), **more}], HEAD, GATES)[0], "FAIL", more)
        self.assertEqual(h.judge_evidence([], HEAD, GATES)[0], "FAIL")
        self.assertEqual(h.judge_evidence([{}], HEAD, GATES)[0], "FAIL")

    def test_a_check_that_breaks_and_a_suite_that_runs_nothing(self):
        def breaks():
            raise RuntimeError("x")
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(h.perform({"a": breaks})[0]["status"], h.FAIL)
        with h.run_folder("test") as folder:
            t = h.Tier1(folder, None, None, folder)
            say = lambda text, code=0: h.suite([sys.executable, "-c", f"import sys; print({text!r}); sys.exit({code})"], r"(\d+) passed")(t).status
            self.assertEqual(say("3 passed"), h.PASS)
            self.assertEqual(say("0 passed"), h.FAIL)
            self.assertEqual(say("nothing"), h.FAIL)
            self.assertEqual(say("3 passed, 1 failed", 1), h.FAIL)
            self.assertEqual(h.suite(["aftertake-there-is-no-such-tool"], r"(\d+)")(t).status, h.FAIL)

    @unittest.skipIf(sys.version_info < (3, 10), "Python 3.9 cannot tell")
    def test_a_script_that_reads_text_in_the_computers_own_encoding(self):
        said = lambda read: h.run(h.python("-c", f"from pathlib import Path; Path({__file__!r}).{read}"))[0]
        self.assertNotEqual(said("read_text()"), 0)
        self.assertEqual(said("read_text(encoding='utf-8')"), 0)

    def test_a_program_that_leaves_something_running_or_never_ends(self):
        with h.run_folder("test") as folder:
            # What it started still holds its output: waiting for that would wait for ever.
            leaves = "import subprocess, sys; print('said'); subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(5)']); sys.exit(3)"
            self.assertEqual(h.start_and_wait([sys.executable, "-c", leaves], folder / "a.txt", folder, dict(os.environ), 60), (3, "said"))
            self.assertEqual(h.start_and_wait([sys.executable, "-c", "import time; time.sleep(60)"], folder / "b.txt", folder, dict(os.environ), 1)[0], None)


GATES = {"tiers": [{"tier": 0, "steps": ["privacy"]}, {"tier": 1, "steps": ["engine-tests", "win-ui-smoke"]}]}


def evidence(steps: dict, tier: int) -> dict:
    return {"schema_version": 1, "kind": "evidence", "tier": tier, "git_head": HEAD, "git_changed_files": 0, "unhandled": 0, "system": "Test",
            "steps": [{"id": name, "status": status, "detail": ""} for name, status in steps.items()]}


class MacSmoke(Folder):
    """What scripts/mac-ui-smoke.py makes of a run (the run itself needs a Mac)."""

    def good(self) -> str:
        self.pictures = {name: (name.encode(), 40) for name in ("launch", "panel", "settings", "beat")}
        self.put("launch.json", json.dumps({"project": "one"}))
        self.put("settings.json", json.dumps({"windows": ["a", "b"]}))
        self.put("beat.json", json.dumps({"beat": {"sections": ["A 4"]}}))
        self.put("again.json", json.dumps({"marks": [{"id": "m1"}]}))
        return "".join(f"== {check}\nstep\n" for check in mac.CHECKS)

    def failed(self, log: str, said: str = "", code=0) -> set:
        with mock.patch.object(mac, "picture", lambda image: self.pictures[image.stem]):
            found = mac.judge(self.root, log, said, code, ("one", "two", "beat"), [])
        return {check for check, problems in found.items() if problems}

    def test_what_a_run_says(self):
        log = self.good()
        self.assertEqual(self.failed(log), set())
        self.assertEqual(self.failed(log.replace("== M.marker\n", "== M.marker\nFAILED: until marks=2 (1) after 60 s\n")), {"M.marker"})
        self.assertEqual(self.failed(log.replace("== M.panel\n", "== M.panel\nunknown step: kye down\n")), {"M.panel"})
        self.assertEqual(self.failed(log.split("== M.projects")[0]), {"M.projects", "M.settings", "M.quiet"})
        self.assertEqual(self.failed(log, code=None), {"M.quiet"})
        self.assertEqual(self.failed(log, code=-6), {"M.quiet"})
        self.assertEqual(self.failed(log, said="*** Terminating app due to uncaught exception 'NSInternal…'"), {"M.quiet"})
        self.assertEqual(self.failed(""), set(mac.CHECKS))
        self.pictures["settings"] = (b"white", 1)
        self.pictures["beat"] = self.pictures["launch"]
        self.assertEqual(self.failed(log), {"M.settings", "M.projects"})

    @unittest.skipUnless(sys.platform == "darwin", "sips is macOS")
    def test_an_empty_picture_is_empty(self):
        for name, colours, drawn in (("empty", 1, False), ("drawn", 64, True)):
            row = b"".join(bytes((x * colours // 64 * 4, 128, 128)) for x in range(64))
            chunk = lambda kind, data: struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
            png = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 64, 64, 8, 2, 0, 0, 0))
                   + chunk(b"IDAT", zlib.compress((b"\0" + row) * 64)) + chunk(b"IEND", b""))
            (self.root / f"{name}.png").write_bytes(png)
            self.assertEqual(mac.picture(self.root / f"{name}.png")[1] >= 16, drawn, name)
        self.assertEqual(mac.picture(self.root / "none.png"), (b"", 0))

    def test_the_walk_has_every_check(self):
        text = mac.walk(self.root, Path("one"), Path("two"), Path("beat"), 5)
        self.assertEqual(tuple(line[len("log == "):] for line in text.splitlines() if line.startswith("log == ")), mac.CHECKS)
        self.assertTrue(text.endswith("quit\n"))

    def test_only_this_runs_crash_reports_are_opened(self):
        def report(name: str, at: float, first: str, rest: str = "") -> Path:
            self.put(name, first + "\n" + rest)
            os.utime(self.root / name, (at, at))
            return self.root / name
        own = json.dumps({"app_name": "AfterTake", "bundleID": mac.BUNDLE_ID})
        users = json.dumps({"app_name": "AfterTake", "bundleID": "com.coden.AfterTake"})
        during = report("AfterTake-1.ips", 1005, own)
        late = report("AfterTake-2.ips", 1012, own)                                # written a moment after the app was gone
        report("AfterTake-3.ips", 1005, users, f"their own app, which names {mac.BUNDLE_ID}")
        report("AfterTake-4.ips", 1005, "no JSON")
        report("AfterTake-5.ips", 1005, "[1]")
        outside = [report("AfterTake-6.ips", 999, own), report("AfterTake-7.ips", 1010 + mac.REPORT_DELAY + 1, own), report("Other-1.ips", 1005, own)]
        opened = []

        def opening(file, *more, **how):
            opened.append(Path(file))
            return open(file, *more, **how)
        with mock.patch.object(mac, "open", opening, create=True):
            self.assertEqual(mac.crash_reports(1000, 1010, self.root), [during, late])
        self.assertFalse(set(opened) & set(outside), "a report of another time or program was opened")
        self.assertEqual(mac.crash_reports(1000, 1010, self.root / "none"), [])

    def test_an_app_that_was_given_is_of_no_known_commit(self):
        said = {("rev-parse", "HEAD"): HEAD, ("status", "--porcelain"): " M a.swift"}
        with mock.patch.object(mac.harness, "git", lambda *args: said[args]):
            self.assertEqual(mac.provenance(False), {"app_source": "built", "git_commit": HEAD, "git_dirty": True})
            self.assertEqual(mac.provenance(True), {"app_source": "given", "git_commit": None, "script_commit": HEAD})
            said["status", "--porcelain"] = ""
            self.assertFalse(mac.provenance(False)["git_dirty"])

    def test_a_pass_of_an_app_that_was_given_proves_no_commit(self):
        gates = {"tiers": [{"tier": 1, "steps": ["mac-ui-smoke"]}]}
        e = evidence({"mac-ui-smoke": "pass"}, tier=1)
        for source, verdict in (("built", "PASS"), ("given", "INCOMPLETE")):
            e["steps"][0]["result"] = {"status": "pass", "exit_code": 0, "unhandled_exceptions": 0, "app_source": source}
            self.assertEqual(h.judge_evidence([e], HEAD, gates)[0], verdict, source)
        self.assertFinds(h.judge_evidence([e], HEAD, gates)[1], "given with --app")

    def test_the_songs_are_songs(self):
        song = mac.write_song(self.root, "one", "One", 220.0, (1.0, 2.0))
        project = json.loads((song / "project.json").read_text(encoding="utf-8"))
        self.assertEqual(project["audio_sha256"], h.sha256(song / "audio.wav"))
        beat = mac.write_beat(self.root)
        self.assertEqual(json.loads((beat / "project.json").read_text(encoding="utf-8"))["kind"], "beat")
        self.assertNotIn("audio_clips", json.loads((beat / "beat.json").read_text(encoding="utf-8")))


if __name__ == "__main__":
    unittest.main()
