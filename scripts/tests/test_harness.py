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
import re
import struct
import subprocess
import sys
import tempfile
import unittest
import zipfile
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
        with open(self.root / ".git/config", "a", encoding="utf-8", newline="\n") as config:
            config.write("[user]\n\tname = Test User\n\temail = test@example.com\n[commit]\n\tgpgsign = false\n[tag]\n\tgpgsign = false\n")

    def git(self, *args: str) -> None:
        done = subprocess.run(["git", "-c", "core.autocrlf=false", "-c", "core.safecrlf=false", *args], cwd=self.root,
                              stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        if done.returncode != 0:
            raise AssertionError(f"git {' '.join(args)}: {done.stderr.decode('utf-8', 'replace').strip()}")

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

    def test_staged_secret_is_found_even_when_worktree_is_clean_or_deleted(self):
        secret = "sk-" + "ant-" + "b2" * 20
        self.repository(**{"README.md": "ok\n", "note.txt": f"k={secret}\n"})
        self.git("add", "note.txt")
        self.put("note.txt", "clean\n")
        problems, _, _ = h.privacy(self.root)
        self.assertFinds(problems, "note.txt (staged): holds an API key")
        (self.root / "note.txt").unlink()
        problems_del, _, _ = h.privacy(self.root)
        self.assertFinds(problems_del, "note.txt (staged): holds an API key")

    def test_committed_secret_removed_in_later_commit_is_found(self):
        secret = "sk-" + "ant-" + "c3" * 20
        self.repository(**{"README.md": "base\n"})
        self.git("add", "README.md")
        self.git("commit", "-q", "-m", "base")
        base_sha = h.completion.commit_of("HEAD", self.root)
        self.put("note.txt", f"token={secret}\n")
        self.git("add", "note.txt")
        self.git("commit", "-q", "-m", "add secret")
        self.put("note.txt", "clean\n")
        self.git("add", "note.txt")
        self.git("commit", "-q", "-m", "overwrite secret")
        self.git("rm", "-q", "note.txt")
        self.git("commit", "-q", "-m", "delete note")
        clean_sha = h.completion.commit_of("HEAD", self.root)
        problems, _, _ = h.privacy(self.root)
        self.assertFinds(problems, "note.txt (commit ")
        self.assertFinds(problems, "holds an API key")
        self.assertEqual(h.privacy(self.root, base=clean_sha)[0], [])
        self.assertFinds(h.privacy(self.root, base=base_sha)[0], "holds an API key")

    def test_committed_forbidden_file_removed_in_later_commit_is_found(self):
        self.repository(**{"README.md": "base\n", ".gitignore": ".env\n"})
        self.git("add", "README.md", ".gitignore")
        self.git("commit", "-q", "-m", "base")
        self.put(".env", "A=1\n")
        self.git("add", "-f", ".env")
        self.git("commit", "-q", "-m", "oops env")
        self.git("rm", "-q", ".env")
        self.git("commit", "-q", "-m", "remove env")
        problems, _, _ = h.privacy(self.root)
        self.assertFinds(problems, ".env (commit ")
        self.assertFinds(problems, "must not be in git (secrets)")

    def test_first_file_of_commit_and_root_commit_and_merge_commit_are_scanned(self):
        secret_root = "sk-" + "ant-" + "d4" * 20
        secret_merge = "sk-" + "ant-" + "e5" * 20
        self.repository(**{"aaa.txt": f"root={secret_root}\n"})
        self.git("add", "aaa.txt")
        self.git("commit", "-q", "-m", "root with secret")
        self.put("aaa.txt", "clean\n")
        self.git("add", "aaa.txt")
        self.git("commit", "-q", "-m", "clean root")
        problems_root, _, _ = h.privacy(self.root)
        self.assertFinds(problems_root, "aaa.txt (commit ")
        clean_base = h.completion.commit_of("HEAD", self.root)
        self.git("checkout", "-q", "-b", "side")
        self.put("side.txt", "side\n")
        self.git("add", "side.txt")
        self.git("commit", "-q", "-m", "side")
        self.git("checkout", "-q", "-")
        self.put("main.txt", "main\n")
        self.git("add", "main.txt")
        self.git("commit", "-q", "-m", "main")
        self.git("merge", "-q", "--no-ff", "--no-commit", "side")
        self.put("merge_only.txt", f"m={secret_merge}\n")
        self.git("add", "merge_only.txt")
        self.git("commit", "-q", "-m", "merge with evil secret")
        self.put("merge_only.txt", "clean\n")
        self.git("add", "merge_only.txt")
        self.git("commit", "-q", "-m", "clean merge")
        problems_merge, _, _ = h.privacy(self.root, base=clean_base)
        self.assertFinds(problems_merge, "merge_only.txt (commit ")
        self.assertFinds(problems_merge, "holds an API key")

    def test_a_tools_folder_in_the_source_is_a_warning(self):
        self.repository(**{".gitignore": ".omc/\n", "app/Sources/.omc/state": "x"})
        problems, warnings, _ = h.privacy(self.root)
        self.assertEqual(problems, [])
        self.assertFinds(warnings, "app/Sources/.omc/")

    def test_history_tests_ignore_host_git_identity_and_signing(self):
        with tempfile.TemporaryDirectory(prefix="aftertake-gitconfig-") as cfg_dir:
            cfg = Path(cfg_dir) / "gitconfig"
            cfg.write_text("[user]\n\tuseConfigOnly = true\n[commit]\n\tgpgsign = true\n[gpg]\n\tprogram = nonexistent-gpg-for-test\n",
                           encoding="utf-8")
            env_clean = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
            env_clean["GIT_CONFIG_NOSYSTEM"] = "1"
            env_clean["GIT_CONFIG_GLOBAL"] = str(cfg)
            with mock.patch.dict(os.environ, env_clean, clear=True):
                self.repository(**{"a.txt": "base\n"})
                self.git("add", "a.txt")
                self.git("commit", "-q", "-m", "base")
                self.git("checkout", "-q", "-b", "side")
                self.put("side.txt", "side\n")
                self.git("add", "side.txt")
                self.git("commit", "-q", "-m", "side")
                self.git("checkout", "-q", "-")
                self.put("main.txt", "main\n")
                self.git("add", "main.txt")
                self.git("commit", "-q", "-m", "main")
                self.git("merge", "-q", "--no-ff", "--no-commit", "side")
                self.git("commit", "-q", "-m", "merge side")
                self.assertEqual(h.privacy(self.root)[0], [])

    def test_privacy_counts_and_git_scan_errors_are_distinguished(self):
        secret = "sk-" + "ant-" + "f6" * 20
        self.repository(**{"note.txt": f"k={secret}\n"})
        self.git("add", "note.txt")
        (self.root / "note.txt").unlink()
        problems, _, counts = h.privacy(self.root)
        self.assertFinds(problems, "note.txt (staged): holds an API key")
        self.assertEqual(counts, h.PrivacyCounts(worktree_files=0, git_blobs=1, skipped_oversized=0))

        self.put("big.txt", "x" * 32)
        self.git("rm", "-q", "--cached", "note.txt")
        self.git("add", "big.txt")
        with mock.patch.object(h, "PRIVACY_MAX_BYTES", 16):
            problems_big, _, counts_big = h.privacy(self.root)
        self.assertEqual(problems_big, [])
        self.assertEqual(counts_big, h.PrivacyCounts(worktree_files=0, git_blobs=0, skipped_oversized=2))

        self.put("small.txt", "ok\n")
        self.git("add", "small.txt")
        self.git("commit", "-q", "-m", "init")
        real_git = h.completion.git

        def fail_ls(*args, **kwargs):
            if args[:2] == ("ls-files", "-s"):
                raise LookupError("index unreadable")
            return real_git(*args, **kwargs)

        with mock.patch.object(h.completion, "git", side_effect=fail_ls):
            self.assertFinds(h.privacy(self.root)[0], "git index scan failed (privacy check incomplete)")

        sha = "1" * 40

        def missing_obj(*args, **kwargs):
            if args and args[0] == "cat-file" and "--batch-check=%(objectname) %(objecttype) %(objectsize)" in args:
                return f"{sha} missing\n".encode("ascii")
            return real_git(*args, **kwargs)

        with mock.patch.object(h, "_staged_text_blobs", return_value=[(sha, "small.txt")]):
            with mock.patch.object(h.completion, "git", side_effect=missing_obj):
                self.assertFinds(h.privacy(self.root)[0], "could not find 1 staged/history object(s) (privacy check incomplete)")

        def fail_log(*args, **kwargs):
            if args and args[0] == "log":
                raise LookupError("log broke")
            return real_git(*args, **kwargs)

        with mock.patch.object(h.completion, "git", side_effect=fail_log):
            self.assertFinds(h.privacy(self.root)[0], "git history scan failed (privacy check incomplete)")

    def test_git_blobs_are_batched_by_byte_budget(self):
        blobs = {f"{i:040x}": bytes([65 + i]) * 64 for i in range(1, 5)}
        wanted = [(sha, len(data)) for sha, data in blobs.items()]
        calls: list[list[str]] = []

        def fake_git(*args, root, stdin=None, **kwargs):
            self.assertEqual(args, ("cat-file", "--batch"))
            shas = [line for line in stdin.decode("ascii").splitlines() if line]
            calls.append(shas)
            return b"".join(f"{s} blob {len(blobs[s])}\n".encode("ascii") + blobs[s] + b"\n" for s in shas)

        with mock.patch.object(h.completion, "git", side_effect=fake_git):
            got = {sha: bytes(chunk) for sha, chunk in h._iter_git_blobs(self.root, wanted, batch_bytes=128)}
        self.assertEqual([len(c) for c in calls], [2, 2])
        self.assertEqual(got, blobs)

    def test_privacy_base_error_handling_explicit_vs_auto(self):
        secret = "sk-" + "ant-" + "78" * 20
        self.repository(**{"note.txt": f"k={secret}\n"})
        self.git("add", "note.txt")
        self.git("commit", "-q", "-m", "secret commit")
        self.put("note.txt", "clean\n")
        self.git("add", "note.txt")
        self.git("commit", "-q", "-m", "clean commit")

        with self.assertRaises(h.PrivacyBaseError):
            h.privacy(self.root, base="refs/heads/does-not-exist")

        err = io.StringIO()
        with mock.patch.object(h, "ROOT", self.root), contextlib.redirect_stderr(err):
            code = h.main(["privacy-check", "--base", "refs/heads/does-not-exist"])
        self.assertEqual(code, h.FAILED)
        err_text = err.getvalue().strip()
        self.assertEqual(len(err_text.splitlines()), 1)
        self.assertIn("does-not-exist", err_text)
        self.assertNotIn("Traceback", err_text)

        self.assertFinds(h.privacy(self.root)[0], "holds an API key")
        with mock.patch.dict(os.environ, {"GITHUB_ACTIONS": "true", "GITHUB_REF": "refs/heads/feature", "GITHUB_EVENT_PATH": ""}):
            self.assertFinds(h.privacy(self.root)[0], "holds an API key")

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
        self.put("windows/WinUI/UiSmoke.cs", 'new(\n ["W1.window", "W1.window"]);')
        self.assertFinds(h.check_invariants(self.root, {"invariants": [good]}), "duplicate check IDs")
        self.put("windows/WinUI/UiSmoke.cs", 'new(\n ["W1.window", "W2.cycle"]);')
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

    def test_release_notes_catalog_is_held_to_versions_and_localized_items(self):
        self.assertEqual(h.check_release_notes(h.ROOT), [])
        good = '''// Reference: https://example.com
/* outer /* ReleaseNoteEntry(version: "9.9.9", summary: String(localized: "ghost"), items: []) */ still comment */
let rawDecoy = #"ReleaseNoteEntry(version: "8.8.8", summary: String(localized: "ghost"), items: [])"#
let multiDecoy = """
ReleaseNoteItem(id: "ghost", symbol: "x", title: String(localized: "x"), detail: String(localized: "x"))
"""
enum ReleaseNotesCatalog {
    static let baselineVersion = "0.1.0"
    static let latestNotesVersion = "0.2.0"
    static func catalogEntries() -> [ReleaseNoteEntry] {
        let v020 = ReleaseNoteEntry(
            version: "0.2.0",
            summary: String(localized: "요약 (GPU FP16) https://example.com"),
            items: [
                ReleaseNoteItem(id: "one", symbol: "sparkles", title: String(localized: "하나 (A)"), detail: String(localized: "설명 하나")),
                ReleaseNoteItem(id: "two", symbol: "timer", title: String(localized: "둘"), detail: String(localized: "설명 둘")),
                ReleaseNoteItem(id: "three", symbol: "bolt.fill", title: String(localized: "셋"), detail: String(localized: "설명 셋")),
            ]
        )
        let v010 = ReleaseNoteEntry(
            version: "0.1.0",
            summary: String(localized: "첫 릴리스"),
            items: [
                ReleaseNoteItem(id: "v010-one", symbol: "waveform", title: String(localized: "기본"), detail: String(localized: "기본 설명")),
            ]
        )
        return [v020, v010]
    }
}
'''
        path = h.RELEASE_NOTES_SWIFT
        self.put(path, good)
        self.assertEqual(h.check_release_notes(self.root), [])
        for old, new, word in (
            ('latestNotesVersion = "0.2.0"', 'latestNotesVersion = "0.1.0"', "must be greater than baselineVersion"),
            ('latestNotesVersion = "0.2.0"', 'latestNotesVersion = "0.3.0"', "must match latestNotesVersion"),
            ('baselineVersion = "0.1.0"', 'baselineVersion = "0.0.9"', "must match baselineVersion"),
            ('version: "0.2.0"', 'version: "0.0.5"', "strictly descending"),
            ('                ReleaseNoteItem(id: "three", symbol: "bolt.fill", title: String(localized: "셋"), detail: String(localized: "설명 셋")),\n', "", "at least 3 ReleaseNoteItem"),
            ('id: "two"', 'id: "one"', "duplicates id"),
            ('title: String(localized: "하나 (A)")', 'title: "Raw text"', "title must use non-empty String(localized"),
            ('ReleaseNoteItem(id: "v010-one"', '.init(id: "v010-one"', "explicit ReleaseNoteItem"),
            ('return [v020, v010]', 'return [v010, v020]', "strictly descending"),
            ('String(localized: "설명 둘")', r'String(localized: "\n\t")', "detail must use non-empty String(localized"),
            ('String(localized: "설명 둘")', r'String(localized: "\u{200B}")', "detail must use non-empty String(localized"),
            ('version: "0.2.0"', 'version: "0.02.0"', "canonical literal semver"),
            ('version: "0.2.0"', 'version: "0.2\uff12.0"', "canonical literal semver"),
            ('latestNotesVersion = "0.2.0"', 'latestNotesVersion = "0.2\uff12.0"', "canonical semver literal"),
            ('version: "0.1.0"', 'version: baselineVersion', "canonical literal semver"),
            ('*/ still comment */', 'still unclosed', "unclosed block comment"),
        ):
            self.put(path, good.replace(old, new, 1))
            self.assertFinds(h.check_release_notes(self.root), word)

    def test_the_table_has_every_feature(self):
        features = h.load(h.ROOT, "features")
        table = h.parity_table(features)
        for f in features["features"]:
            self.assertIn(f["title"], table)
        self.assertIn("**no**", table)
        self.assertIn("| E2E |", table)

    def test_e2e_coverage_and_plan_hints(self):
        real_features = h.load(h.ROOT, "features")
        real_invariants = h.load(h.ROOT, "invariants")
        self.assertEqual(h.check_e2e_coverage(h.ROOT, real_features, real_invariants), [])
        self.assertIn("M.master", h.mac_smoke_checks(h.ROOT))
        self.assertIn("M.lyrics", h.mac_smoke_checks(h.ROOT))
        self.assertIn("M.archive", h.mac_smoke_checks(h.ROOT))

        self.put("scripts/mac-ui-smoke.py", 'CHECKS = ("M.launch", "M.orphan")\n')
        self.put("windows/WinUI/UiSmoke.cs", 'new(\n ["W1.window"]);')
        base_f = {
            "features": [
                {
                    "id": "demo",
                    "mac": {"status": "shipped", "anchors": ["app/Demo.swift#Demo"]},
                    "windows": {"status": "shipped", "anchors": ["windows/Demo.cs#Demo"]},
                    "e2e": {"mac": ["M.launch"], "windows": ["W1.window"]},
                }
            ]
        }
        base_i = {"invariants": [{"id": "INV1", "mac_ui_smoke": ["M.orphan"]}]}
        self.assertEqual(h.check_e2e_coverage(self.root, base_f, base_i), [])
        self.assertFinds(h.check_e2e_coverage(self.root, base_f, {"invariants": []}), "M.orphan")
        self.assertFinds(
            h.check_e2e_coverage(self.root, {"features": [{k: v for k, v in base_f["features"][0].items() if k != "e2e"}]}, base_i),
            "has no e2e mapping",
        )
        unknown = copy.deepcopy(base_f)
        unknown["features"][0]["e2e"]["mac"] = ["M.missing"]
        self.assertFinds(h.check_e2e_coverage(self.root, unknown, base_i), "unknown check 'M.missing'")
        no_reason = copy.deepcopy(base_f)
        no_reason["features"][0]["e2e"]["windows"] = []
        self.assertFinds(h.check_e2e_coverage(self.root, no_reason, base_i), "add e2e.windows_reason or e2e.reason")
        gap_claim = copy.deepcopy(base_f)
        gap_claim["features"][0]["windows"]["status"] = "gap"
        self.assertFinds(h.check_e2e_coverage(self.root, gap_claim, base_i), "must be empty")
        self.assertFinds(
            h.check_e2e_coverage(self.root, base_f, {"invariants": [{"id": "INV1", "mac_ui_smoke": ["M.ghost"]}]}),
            "does not run",
        )
        self.assertFinds(
            h.check_e2e_coverage(self.root, base_f, {"invariants": [{"id": "INV1", "mac_ui_smoke": "M.orphan"}]}),
            "must be a list of non-empty check IDs",
        )
        self.assertFinds(
            h.check_e2e_coverage(self.root, base_f, {"invariants": [{"id": "INV1", "mac_ui_smoke": None}]}),
            "must be a list of non-empty check IDs",
        )
        dup_feature = copy.deepcopy(base_f)
        dup_feature["features"][0]["e2e"]["mac"] = ["M.launch", "M.launch"]
        self.assertFinds(h.check_e2e_coverage(self.root, dup_feature, base_i), "duplicate check IDs")
        self.put("windows/WinUI/UiSmoke.cs", 'new(\n ["W1.window", "W1.window"]);')
        self.assertFinds(h.check_e2e_coverage(self.root, base_f, base_i), "duplicate check IDs")
        self.put("windows/WinUI/UiSmoke.cs", 'new(\n ["W1.window"]);')
        (self.root / "scripts/mac-ui-smoke.py").unlink()
        self.assertFinds(h.check_e2e_coverage(self.root, base_f, base_i), "scripts/mac-ui-smoke.py is not there")
        self.put("scripts/mac-ui-smoke.py", 'CHECKS = ("M.launch", "M.orphan")\n')
        hints = h.e2e_hints(["app/Demo.swift"], base_f)
        self.assertTrue(any("E2E (demo)" in line and "M.launch" in line and "scripts/mac-ui-smoke.py" in line for line in hints), hints)
        self.assertFalse(any("scripts/mac-ui-smoke.py" in line for line in h.e2e_hints(["app/Demo.swift", "scripts/mac-ui-smoke.py"], base_f)))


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

    def test_this_checkouts_branches(self):
        """Each of these is one word in a workflow, and without it nobody is told that a check no longer runs."""
        ci, release = ((h.ROOT / ".github" / "workflows" / name).read_text(encoding="utf-8") for name in (h.CI, h.RELEASE))
        self.assertEqual(re.findall(r'(?m)^on:\n  push:\n    branches: \[([^\]]*)\]$', ci), ['main, "agent/**"'])
        self.assertEqual(re.findall(r"(?m)^ +BRANCH: (.*)$", release), ["${{ inputs.upload_to_release && 'main' || '' }}"])
        self.assertEqual(release.count('--repository "$GITHUB_REPOSITORY" --branch "$BRANCH"'), 1)

    # Around it: what comes before a release is built, and the owner's approval before it is out.
    AROUND = """
jobs:
  preflight:
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0
      - env:
          BRANCH: ${{ inputs.upload_to_release && 'main' || '' }}
        run: python3 scripts/harness.py completion-status --commit "$GITHUB_SHA" --branch "$BRANCH"
      - run: |
          previous="$(python3 scripts/harness.py previous-release --repository "$GITHUB_REPOSITORY")"
          python3 scripts/harness.py verify-done --stage release --platform windows --base "$previous"
  build:
    needs: preflight
    steps:
%s
  verify:
    needs: [build]
    if: inputs.sign
    steps:
      - run: ls
  publish:
    needs: [preflight, verify]
    environment: release
    if: >-
      always() &&
      needs.preflight.result == 'success' &&
      needs.verify.result == 'success'
    steps:
      - env:
          GH_REPO: ${{ github.repository }}
        run: |
          at="$(gh api "repos/$GH_REPO/commits/tags/$tag" --jq .sha)"
          [ "$at" = "$GITHUB_SHA" ] || exit 1
          gh release upload "$tag"
"""

    def test_the_documents_say_since_when(self):
        """Without --base the command is refused, so nobody is told to give it that way."""
        for name in ("README.md", "CLAUDE.md", "windows/SIGNING.md", "DESIGN.md"):
            text = " ".join((h.ROOT / name).read_text(encoding="utf-8").split())
            told = [part.split("`")[0] for part in text.split("--stage release")[1:]]
            self.assertTrue(told, name)
            for one in told:
                self.assertRegex(one, r"--platform mac\|windows --base <|--platform windows --base <", name)

    def test_nothing_is_released_before_preflight(self):
        good = self.AROUND % self.RELEASE

        def found(text: str) -> list:
            return h.check_preflight("windows-release.yml", text)
        self.assertEqual(found(good), [])
        for was, now, words in (
            ("  preflight:\n", "  first:\n", "no job preflight"),
            ("harness.py completion-status", "harness.py", "preflight has no harness.py completion-status"),
            (" --stage release", "", "preflight has no --stage release"),
            (' --base "$previous"', "", "preflight does not say since when"),
            (' --base "$previous"', " --base origin/main", "preflight does not say since when"),
            ("    needs: preflight\n", "", "build does not wait for preflight"),
            ("needs: [preflight, verify]", "needs: [verify]", "publish runs always() and does not look"),
            ("      needs.preflight.result == 'success' &&\n", "", "publish runs always() and does not look"),
            ("    environment: release\n", "", "publish has no `environment: release`"),
            ("gh release upload", "echo", "no job publishes"),
            (" --platform windows", "", "preflight has no --platform windows"),
            ("inputs.upload_to_release && 'main' || ''", "''", "preflight does not ask for the completion on main"),
            (" --branch \"$BRANCH\"", "", "preflight does not ask for the completion on main"),
            ("          GH_REPO: ${{ github.repository }}\n", "", "publish does not say which repository"),
            ("          [ \"$at\" = \"$GITHUB_SHA\" ] || exit 1\n", "", "publish does not look whether the tag is of the commit"),
            ("commits/tags/$tag", "commits/main", "publish does not look whether the tag is of the commit"),
        ):
            self.assertEqual(good.count(was), 1, was)
            self.assertFinds(found(good.replace(was, now)), words)

    CI = """
on:
  push:
    branches: [main, "agent/**"]
  pull_request:
  workflow_dispatch:
jobs:
  plan:
    outputs:
      mac: ${{ steps.plan.outputs.mac }}
      windows: ${{ steps.plan.outputs.windows }}
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0
      - run: python3 scripts/harness.py tier0
      - id: plan
        run: python3 scripts/harness.py plan --base auto --github-output
  mac:
    needs: plan
    if: needs.plan.outputs.mac == 'true'
    uses: ./.github/workflows/mac-app.yml
  windows:
    needs: plan
    if: needs.plan.outputs.windows == 'true'
    uses: ./.github/workflows/windows-core.yml
  completion:
    if: always()
    needs: [plan, mac, windows]
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0
      - env:
          NEEDS: ${{ toJSON(needs) }}
        run: python3 scripts/harness.py verify-done --base auto --needs "$NEEDS" --receipt-out receipt.json
      - uses: actions/upload-artifact@v4
        with:
          if-no-files-found: error
"""
    MAC = """
on:
  workflow_call:
  workflow_dispatch:
jobs:
  test:
    steps:
      - run: python3 scripts/harness.py tier0
      - run: swift test
"""
    WINDOWS = """
on:
  workflow_call:
    outputs:
      win_gui:
        value: ${{ jobs.bundle.outputs.win_gui }}
  workflow_dispatch:
jobs:
  bundle:
    outputs:
      win_gui: ${{ steps.window.outputs.verdict }}
    steps:
      - run: python3 scripts/harness.py tier0
      - run: AfterTake.exe --self-check
      - id: window
        run: python3 scripts/harness.py ui-smoke
"""
    CI_GATES = {"app-tests": {"ci": {"job": "mac"}}, "win-ui-smoke": {"ci": {"job": "windows", "output": "win_gui", "value": "PASS"}}, "tier0": {"ci": {"job": "plan"}}, "eyes": {}}

    def test_completion_waits_for_everything(self):
        good = {"ci.yml": self.CI, "mac-app.yml": self.MAC, "windows-core.yml": self.WINDOWS}
        self.assertEqual(h.check_ci(good, self.CI_GATES), [])
        self.assertEqual(sorted(h.workflow_jobs(self.CI)), ["completion", "mac", "plan", "windows"])
        for file, was, now, words in (
            ("ci.yml", "    if: always()\n", "", "completion runs only if: all before it passed"),
            ("ci.yml", "    if: always()\n", "    if: success()\n", "completion runs only if: success()"),
            ("ci.yml", "needs: [plan, mac, windows]", "needs: [plan, mac]", "completion waits for ['mac', 'plan'], not for ['mac', 'plan', 'windows']"),
            ("ci.yml", " --needs \"$NEEDS\"", "", "completion has no --needs"),
            ("ci.yml", "      - run: python3 scripts/harness.py tier0\n", "", "plan has no harness.py tier0"),
            ("ci.yml", "      mac: ${{ steps.plan.outputs.mac }}\n", "", "plan does not hand on mac"),
            ("ci.yml", "    if: needs.plan.outputs.mac == 'true'\n", "    if: false\n", "mac runs when plan's mac is 'true', and for no other reason"),
            ("ci.yml", "    uses: ./.github/workflows/mac-app.yml\n", "    uses: somebody/else/.github/workflows/mac-app.yml@main\n", "mac calls no workflow of this repository"),
            ("ci.yml", "  pull_request:\n", "", "does not run on pull_request"),
            ("ci.yml", "    branches: [main, \"agent/**\"]\n", "    branches: [main]\n    paths: [app/**]\n", "a path filter"),
            ("ci.yml", "    branches: [main, \"agent/**\"]\n", "    branches: [main]\n", "a push to agent/** does not start it"),
            ("ci.yml", "    branches: [main, \"agent/**\"]\n", "    branches: [\"agent/**\"]\n", "a push to main does not start it"),
            ("ci.yml", "    branches: [main, \"agent/**\"]\n", "    branches: [main, \"agent/*\"]\n", "a push to agent/** does not start it"),
            ("ci.yml", "    branches: [main, \"agent/**\"]\n", "    tags: [v1]\n", "a push to main does not start it"),
            ("ci.yml", "    branches: [main, \"agent/**\"]\n", "    branches: [main, \"agent/**\", \"!agent/x\"]\n", "leaves out a branch"),
            ("ci.yml", "        with:\n          if-no-files-found: error\n", "        continue-on-error: true\n", "ci.yml: continue-on-error"),
            ("mac-app.yml", "      - run: swift test\n", "", "app-tests: swift test is not in the workflow of mac"),
            ("mac-app.yml", "    steps:\n", "    if: github.ref == 'refs/heads/main'\n    steps:\n", "test may be skipped (if:)"),
            ("mac-app.yml", "  workflow_call:\n", "  push:\n", "mac-app.yml: also starts by itself"),
            ("mac-app.yml", "  workflow_call:\n", "", "ci.yml cannot call it"),
            ("mac-app.yml", "      - run: swift test\n", "      - run: swift test\n        continue-on-error: true\n", "mac-app.yml: continue-on-error"),
            ("mac-app.yml", "  test:\n", "  completion:\n", "another job called completion"),
            ("windows-core.yml", "        value: ${{ jobs.bundle.outputs.win_gui }}\n", "        value: PASS\n", "does not hand on win_gui"),
            ("windows-core.yml", "      win_gui: ${{ steps.window.outputs.verdict }}\n", "      win_gui: PASS\n", "does not hand on win_gui"),
        ):
            self.assertEqual(good[file].count(was), 1, (file, was))
            self.assertFinds(h.check_ci({**good, file: good[file].replace(was, now)}, self.CI_GATES), words)
        self.assertFinds(h.check_ci({}, {}), "has no jobs plan and completion")

    def test_workflows(self):
        self.put(".github/workflows/windows-release.yml", self.AROUND % self.RELEASE)
        for name, text in (("ci.yml", self.CI), ("mac-app.yml", self.MAC), ("windows-core.yml", self.WINDOWS)):
            self.put(f".github/workflows/{name}", text)
        self.assertEqual(h.check_workflows(self.root), [])
        self.put(".github/workflows/mac-app.yml", self.MAC + "      - uses: actions/upload-artifact@v4\n        with:\n          if-no-files-found: warn\n")
        self.assertFinds(h.check_workflows(self.root), "mac-app.yml: 1 uploads, 0 with if-no-files-found: error")
        self.put(".github/workflows/windows-core.yml", "run: AfterTake.exe --self-check\n# harness.py tier0, harness.py ui-smoke")
        self.assertFinds(h.check_workflows(self.root), "does not run tier0", "never shows its window")
        self.put(".github/workflows/gpu.yml", "runs-on: [self-hosted, gpu]")
        self.assertFinds(h.check_workflows(self.root), "gpu.yml: a self-hosted runner")
        self.put(".github/workflows/windows-release.yml", self.AROUND % self.RELEASE.replace(" --require-pass", "  # --require-pass"))
        self.assertFinds(h.check_workflows(self.root), "windows-release.yml: ui-smoke 1 has no --require-pass")
        (self.root / ".github/workflows/windows-release.yml").unlink()
        self.assertFinds(h.check_workflows(self.root), "windows-release.yml is not there")
        (self.root / ".github/workflows/ci.yml").unlink()
        self.assertFinds(h.check_workflows(self.root), "nothing says that a change is done")

    def test_scripts_that_do_not_parse(self):
        self.repository(**{"a.sh": "if true; then echo; fi\n", "b.ps1": "Write-Host 'x'\n"})
        self.assertEqual(h.shell_step(self.root).status, h.PASS)
        self.assertEqual(h.powershell_step(self.root).status, h.PASS)
        self.put("a.sh", "if true; then echo\n")
        self.put("b.ps1", "# fine\nWrite-Host '가'\n")
        self.assertEqual(h.shell_step(self.root).status, h.FAIL)
        self.assertIn("b.ps1:2", h.powershell_step(self.root).detail)
        self.put("a.sh", "true\n")
        self.put(".githooks/pre-push", "case x in\n")                                # a hook has no .sh
        self.assertIn(".githooks/pre-push", h.shell_step(self.root).detail)

    def test_a_hooks_git_does_not_reach_the_tests(self):
        with mock.patch.dict("os.environ", {"GIT_DIR": "elsewhere", "GIT_INDEX_FILE": "elsewhere"}):
            self.assertFalse([name for name in h.speaking_utf8() if name.startswith("GIT_")])


@unittest.skipIf(os.name == "nt", "a hook is a shell script, and git runs it with its own shell")
class Hook(Folder):
    """.githooks/pre-push as git runs it: the refs on its stdin, and a made-up python3 in the place of the receipt."""

    def setUp(self):
        super().setUp()
        self.repository(**{".githooks/pre-push": (h.ROOT / ".githooks/pre-push").read_text(encoding="utf-8"), ".gitignore": "bin/\n"})
        self.put("bin/python3", '#!/bin/sh\necho "receipt: $@"\ncat\nexit "$SAYS"\n')
        (self.root / "bin/python3").chmod(0o755)
        self.commits = [self.commit(n) for n in ("one", "two")]

    def commit(self, name: str) -> str:
        self.put("a.txt", name)
        self.git("add", "-A")
        self.git("-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "commit", "-q", "-m", name)
        return h.git("rev-parse", "HEAD", root=self.root)

    def push(self, *commits: str, says: int = 0) -> tuple:
        rows = "".join(f"refs/heads/b{n} {commit} refs/heads/b{n} {'0' * 40}\n" for n, commit in enumerate(commits))
        env = {**h.speaking_utf8(), "PATH": f"{self.root / 'bin'}{os.pathsep}{os.environ['PATH']}", "SAYS": str(says)}
        done = subprocess.run(["/bin/sh", str(self.root / ".githooks/pre-push"), "origin", "somewhere"], cwd=self.root, env=env, input=rows.encode("utf-8"),
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=60)
        return done.returncode, done.stdout.decode("utf-8")

    def test_what_is_checked_out_is_looked_at(self):
        receipt = "receipt: scripts/harness.py verify-done --base origin/main\n"
        for says, ended in ((0, 0), (3, 0), (1, 1), (2, 1)):
            code, said = self.push(self.commits[1], says=says)
            self.assertEqual((code, said.startswith(receipt)), (ended, True), (says, said))
        self.assertEqual(self.push(self.commits[1])[1], receipt)
        self.put("a.txt", "in no commit")
        self.assertIn("there are changes in no commit", self.push(self.commits[1])[1])

    def test_what_is_not_is_said_and_not_judged(self):
        code, said = self.push(self.commits[0], says=1)
        self.assertEqual(code, 0)
        self.assertIn(f"refs/heads/b0 ({self.commits[0]}) is not what is checked out here: not looked at", said)
        self.assertNotIn("receipt:", said)
        code, said = self.push(*self.commits, says=1)                                # one of the two is
        self.assertEqual((code, "receipt:" in said, "refs/heads/b0" in said), (1, True, True))
        for nothing in ((), ("0" * 40,)):                                            # and a branch that is taken away is nobody's to judge
            self.assertEqual(self.push(*nothing, says=1), (0, ""))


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

    def test_a_pass_of_a_commit_without_its_libraries_is_none(self):
        self.put("bundle-manifest.json", json.dumps({"git_commit": HEAD, "git_dirty": False}))
        self.assertEqual(self.exit_code(0, smoke(git_commit=HEAD))[:2], (0, "pass"))
        ended, status, said = self.exit_code(0, smoke(git_commit=HEAD), "--commit", HEAD)
        self.assertEqual((ended, status), (1, "fail"))
        self.assertIn("AfterTake.dll is not beside AfterTake.exe", said)

    def test_only_a_pass_is_a_pass(self):
        self.assertEqual([h.smoke_exit(status, True) for status in (h.PASS, h.FAIL, h.BLOCKED, h.SKIP)], [0, 1, 3, 3])
        self.assertEqual([h.smoke_exit(status, False) for status in (h.PASS, h.FAIL, h.BLOCKED, h.SKIP)], [0, 1, 0, 0])


class OfOneCommit(Folder):
    """A result is of the files that are here, made from one commit and nothing else."""

    def setUp(self):
        super().setUp()
        self.exe = self.root / "AfterTake.exe"
        for name in ("AfterTake.exe", "AfterTake.dll", "aftertake_core.dll"):
            self.put(name, name)
        self.result = {"git_commit": HEAD, "exe_sha256": h.sha256(self.exe), "app_sha256": h.sha256(self.root / "AfterTake.dll"), "core_sha256": h.sha256(self.root / "aftertake_core.dll")}
        self.manifest()

    def manifest(self, **more) -> None:
        self.put("bundle-manifest.json", json.dumps({"git_commit": HEAD, "git_dirty": False, **more}))

    def found(self, commit=HEAD, **more) -> list:
        return h.other_bundle(self.exe, {**self.result, **more}, commit)

    def test_a_stale_or_dirty_bundle_is_found(self):
        self.assertEqual(self.found(), [])
        self.assertFinds(self.found(exe_sha256="0"), "another AfterTake.exe")
        self.assertFinds(self.found(git_commit="b" * 40), f"made from {'b' * 40}, not {HEAD} (result)")
        self.manifest(git_commit="b" * 40)
        self.assertFinds(self.found(), f"made from {'b' * 40}, not {HEAD} (manifest)")
        for dirty in (True, None, "false"):
            self.manifest(git_dirty=dirty)
            self.assertFinds(self.found(), "changes that are in no commit")
        (self.root / "bundle-manifest.json").unlink()
        self.assertFinds(self.found(), "bundle-manifest.json cannot be read")
        self.assertEqual(self.found(None), [])                                       # nobody asked which commit

    def test_the_libraries_beside_it_are_the_app(self):
        self.put("AfterTake.dll", "built again since")
        self.assertFinds(self.found(None), "another AfterTake.dll")
        self.assertFinds(self.found(None, core_sha256=None), "another aftertake_core.dll")
        (self.root / "AfterTake.dll").unlink()                                       # one that is not there is not compared
        self.assertEqual(self.found(None), [])

    def test_a_bundle_of_a_commit_has_both_of_them(self):
        for names in (("AfterTake.dll",), ("aftertake_core.dll",), ("AfterTake.dll", "aftertake_core.dll")):
            for name in names:
                (self.root / name).unlink()
            self.assertFinds(self.found(), *(f"{name} is not beside AfterTake.exe" for name in names))
            self.assertEqual(self.found(None), [])                                   # nobody asked which commit
            for name in names:
                self.put(name, name)
        self.assertEqual(self.found(), [])

    def test_tier1_names_the_commit_and_its_tree(self):
        asked = {}

        def run(exe, out, folder, commit):
            asked["commit"] = commit
            return h.Outcome(h.PASS, "fine", {"status": "pass", "git_commit": commit})
        with mock.patch.object(h, "run_ui_smoke", run), contextlib.redirect_stdout(io.StringIO()):
            row = h.perform({"win-ui-smoke": lambda: h.win_smoke_step(h.Tier1(self.root, self.exe, None, self.root))})[0]
        self.assertEqual(asked["commit"], h.git("rev-parse", "HEAD"))
        self.assertEqual((row["result"]["git_commit"], row["result"]["git_tree"]), (asked["commit"], h.git("rev-parse", "HEAD^{tree}")))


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
                     {"steps": [{"id": "engine-tests", "status": "ok"}]}, {"steps": [{"id": "other", "status": "pass"}]},
                     {"schema_version": 1}, {"tree_after": "d" * 40}, {"tree_before": None, "tree_after": None}):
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
            say = lambda text, code=0: h.suite([sys.executable, "-c", f"import sys; print({text!r}); sys.exit({code})"], h.pytest_count)(t).status
            self.assertEqual(say("3 passed"), h.PASS)
            self.assertEqual(say("0 passed"), h.FAIL)
            self.assertEqual(say("nothing"), h.FAIL)
            self.assertEqual(say("3 passed, 1 failed", 1), h.FAIL)
            self.assertEqual(say("9 skipped"), h.FAIL)                               # every one of them skipped
            self.assertEqual(h.suite(["aftertake-there-is-no-such-tool"], h.pytest_count)(t).status, h.FAIL)

    def test_what_was_skipped_is_counted_beside_what_passed(self):
        self.assertEqual(h.pytest_count("812 passed, 23 skipped, 2 xfailed, 1 warning in 31.20s"), (812, 25))
        self.assertEqual(h.cargo_count("test result: ok. 40 passed; 0 failed; 2 ignored; 0 measured; 0 filtered out\ntest result: ok. 3 passed; 0 failed; 0 ignored; 0 measured"), (43, 2))
        self.assertEqual(h.xctest_count("Executed 3 tests, with 0 failures\n\t Executed 500 tests, with 4 tests skipped and 0 failures (0 unexpected) in 9 s"), (496, 4))
        self.assertEqual(h.xctest_count("Executed 1 test, with 1 test skipped and 0 failures"), (0, 1))
        with h.run_folder("test") as folder, contextlib.redirect_stdout(io.StringIO()):
            step = h.suite([sys.executable, "-c", "print('5 passed, 2 skipped')"], h.pytest_count)
            row = h.perform({"engine-tests": lambda: step(h.Tier1(folder, None, None, folder))})[0]
        self.assertEqual((row["detail"], row["tests"], "result" in row), ("5 passed, 2 skipped", {"passed": 5, "skipped": 2}, False))

    def test_the_core_does_not_skip_its_engine(self):
        """sandbox_env takes every AFTERTAKE_ name out, and without this one tests/real_engine.rs skips when it finds no engine."""
        given = []

        def run(command, env=None, timeout=0):
            given.append((command[0], env))
            return 0, "test result: ok. 1 passed; 0 failed; 0 ignored"
        with h.run_folder("test") as folder, mock.patch.object(h, "run", run):
            self.assertEqual(h.TIER1["core-tests"][1](h.Tier1(folder, None, None, folder)).status, h.PASS)
        self.assertEqual((given[0][0], given[0][1]["AFTERTAKE_REQUIRE_ENGINE"], given[0][1]["AFTERTAKE_PROJECTS"]), ("cargo", "1", str(folder / "projects")))

    def test_what_did_not_run_is_named(self):
        steps = [{"id": "engine-tests", "status": "pass"}, {"id": "win-ui-smoke", "status": "skip"}, {"id": "app-tests", "status": "skip"}, {"id": "mac-ui-smoke", "status": "blocked_env"}]
        said = h.summary(1, steps, h.NOT_TESTED, lambda step: step != "win-ui-smoke")
        self.assertIn("tier1: INCOMPLETE (완료 판정은 verify-done) - 1 passed, 0 failed; this computer cannot run: mac-ui-smoke; not run on ", said)
        self.assertTrue(said.endswith(": win-ui-smoke; left out: app-tests"), said)
        with tempfile.TemporaryDirectory() as folder, contextlib.redirect_stdout(io.StringIO()) as out:
            file = Path(folder) / "e.json"
            file.write_text(json.dumps(evidence({"privacy": "pass"}, tier=0)), encoding="utf-8")
            with mock.patch.object(h, "load", lambda root, name: GATES):
                self.assertEqual(h.main(["report", "--evidence", str(file), "--head", HEAD]), 0)
        self.assertTrue(out.getvalue().startswith("tier 0: PASS (완료 판정은 verify-done)"), out.getvalue())

    def test_evidence_is_of_the_files_before_and_after(self):
        trees = iter(["a" * 40, "b" * 40])
        with mock.patch.object(h.completion, "tree_now", lambda root: next(trees)), tempfile.TemporaryDirectory() as folder, contextlib.redirect_stdout(io.StringIO()):
            out = Path(folder) / "e.json"
            with mock.patch.object(h, "TIER0", {"privacy": lambda: h.Outcome(h.PASS, "fine")}):
                self.assertEqual(h.main(["tier0", "--evidence-out", str(out)]), 0)
            made = json.loads(out.read_text(encoding="utf-8"))
        self.assertEqual((made["schema_version"], made["tree_before"], made["tree_after"]), (2, "a" * 40, "b" * 40))
        self.assertIn("a file changed while it ran", " ".join(h.judge_evidence([made], made["git_head"], GATES)[1]))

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
    return {"schema_version": 2, "kind": "evidence", "tier": tier, "tree_before": "c" * 40, "tree_after": "c" * 40, "git_head": HEAD, "git_changed_files": 0, "unhandled": 0, "system": "Test",
            "steps": [{"id": name, "status": status, "detail": ""} for name, status in steps.items()]}


class MacSmoke(Folder):
    """What scripts/mac-ui-smoke.py makes of a run (the run itself needs a Mac)."""

    def good(self) -> str:
        self.pictures = {name: (name.encode(), 40) for name in ("launch", "panel", "master", "settings", "beat")}
        srt_lines = [
            {"text": "첫째 줄", "start": 0.5, "end": 2.0},
            {"text": "둘째 줄", "start": 2.5, "end": 4.5},
        ]
        self.put("launch.json", json.dumps({"project": "one"}))
        self.put("master.json", json.dumps({
            "master_loaded": True,
            "codec_loaded": True,
            "hooks": {
                "Master.GrPeak.0": {"text": "0:03.0", "enabled": True, "visible": True},
                "Codec.Peak.youtube_0": {"text": "0:04.0", "enabled": True, "visible": True},
                "Codec.PreviousSummary": {"text": "Previous: -0.5 dBTP → -1.0 dBTP · 0.9 dBTP → 0.3 dBTP", "enabled": True, "visible": True},
                "Codec.LowerCeiling": {"text": "Lower Ceiling to -1.5 dBTP", "enabled": True, "visible": True},
            },
        }))
        self.put("master-gr.json", json.dumps({"active_slot": 11, "playing": True, "looping": True, "loop_start": 2.0, "loop_end": 4.0}))
        self.put("master-codec.json", json.dumps({"active_slot": 13, "playing": True, "looping": True, "loop_start": 3.5, "loop_end": 4.51}))
        self.put("master-ceiling.json", json.dumps({"master_ceiling": -1.5}))
        self.put("projects/one/app.json", json.dumps({"master": {"ceiling": -1.5}}))
        self.put("lyrics.json", json.dumps({"lyrics_count": 2, "lyrics_source": "srt", "lyrics": srt_lines, "detail_stage": True, "show_lyrics": True}))
        self.put("rail-spectrum.json", json.dumps({"detail_stage": True, "spectrum_shown": True}))
        self.put("splitter-dragged.json", json.dumps({"right_panel_width": 404, "has_custom_layout": True}))
        self.put("splitter-reset.json", json.dumps({"right_panel_width": 364, "has_custom_layout": False}))
        self.put("narrow-960.json", json.dumps({
            "hooks": {
                hid: {"visible": True, "enabled": True, "text": ""}
                for hid in ("rail.detailToggle", "rail.spectrumToggle", "rail.stemsToggle", "rail.lyricsToggle", "topbar.speedControl", "topbar.moreButton")
            }
        }))
        self.put("projects/two/lyrics.json", json.dumps({"source": "srt", "lines": srt_lines}))
        self.put("projects/two/stems/vocals.wav", "vocals-bytes")
        self.put("projects/two/stems/instrumental.wav", "inst-bytes")
        self.put("projects/smoke-song-two-copy/project.json", json.dumps({"title": "Smoke Song Two"}))
        self.put("projects/smoke-song-two-copy/marks.json", json.dumps({"marks": [{"id": "m1", "start": 1.5, "end": 4.0}]}))
        self.put("projects/smoke-song-two-copy/lyrics.json", json.dumps({"source": "srt", "lines": srt_lines}))
        self.put("projects/smoke-song-two-copy/stems.json", json.dumps({"parts": []}))
        self.put("projects/smoke-song-two-copy/stems/vocals.wav", "vocals-bytes")
        self.put("projects/smoke-song-two-copy/stems/instrumental.wav", "inst-bytes")
        with zipfile.ZipFile(self.root / "exported-song.aftertake", "w") as zf:
            for entry in ("aftertake-archive.json", "project.json", "marks.json", "lyrics.json", "stems.json", "stems/vocals.wav", "stems/instrumental.wav"):
                zf.writestr(entry, "{}")
        self.put("archive.json", json.dumps({"project": "smoke-song-two-copy", "marks": [{"id": "m1", "start": 1.5, "end": 4.0}], "lyrics_count": 2, "lyrics_source": "srt", "lyrics": srt_lines}))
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
        self.put("projects/one/app.json", json.dumps({"master": {"ceiling": -1.0}}))
        self.assertEqual(self.failed(log), {"M.master"})
        self.put("projects/one/app.json", json.dumps({"master": {"ceiling": -1.5}}))
        # A2: master screenshot equal to panel screenshot must fail M.master
        orig_master_pic = self.pictures["master"]
        self.pictures["master"] = self.pictures["panel"]
        self.assertEqual(self.failed(log), {"M.master"})
        self.pictures["master"] = orig_master_pic
        # A3: codec jump keeping GR loop 2..4 or stopped playback must fail M.master
        orig_codec = (self.root / "master-codec.json").read_text(encoding="utf-8")
        self.put("master-codec.json", json.dumps({"active_slot": 13, "playing": True, "looping": True, "loop_start": 2.0, "loop_end": 4.0}))
        self.assertEqual(self.failed(log), {"M.master"})
        self.put("master-codec.json", json.dumps({"active_slot": 13, "playing": False, "looping": True, "loop_start": 3.5, "loop_end": 4.51}))
        self.assertEqual(self.failed(log), {"M.master"})
        self.put("master-codec.json", orig_codec)
        # A2: missing or disabled LowerCeiling hook must fail M.master
        orig_master = json.loads((self.root / "master.json").read_text(encoding="utf-8"))
        no_lower = copy.deepcopy(orig_master)
        del no_lower["hooks"]["Codec.LowerCeiling"]
        self.put("master.json", json.dumps(no_lower))
        self.assertEqual(self.failed(log), {"M.master"})
        disabled_lower = copy.deepcopy(orig_master)
        disabled_lower["hooks"]["Codec.LowerCeiling"]["enabled"] = False
        self.put("master.json", json.dumps(disabled_lower))
        self.assertEqual(self.failed(log), {"M.master"})
        self.put("master.json", json.dumps(orig_master))
        # A4: missing stem or wrong marker ID/range must fail M.archive
        orig_marks = (self.root / "projects/smoke-song-two-copy/marks.json").read_text(encoding="utf-8")
        self.put("projects/smoke-song-two-copy/marks.json", json.dumps({"marks": [{"id": "m2", "start": 1.5, "end": 4.0}]}))
        self.assertEqual(self.failed(log), {"M.archive"})
        self.put("projects/smoke-song-two-copy/marks.json", orig_marks)
        (self.root / "projects/smoke-song-two-copy/stems/vocals.wav").unlink()
        self.assertEqual(self.failed(log), {"M.archive"})
        self.put("projects/smoke-song-two-copy/stems/vocals.wav", "vocals-bytes")
        # B3: wrong lyric text/timestamp must fail M.lyrics
        orig_lyr = (self.root / "lyrics.json").read_text(encoding="utf-8")
        self.put("lyrics.json", json.dumps({"lyrics_count": 2, "lyrics_source": "srt", "lyrics": [{"text": "wrong", "start": 0.5, "end": 2.0}, {"text": "둘째 줄", "start": 2.5, "end": 4.5}]}))
        self.assertEqual(self.failed(log), {"M.lyrics"})
        self.put("lyrics.json", orig_lyr)
        self.assertEqual(self.failed(log.split("== M.projects")[0]), {"M.projects", "M.lyrics", "M.archive", "M.settings", "M.quiet"})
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
        text = mac.walk(self.root, Path("one"), Path("two"), Path("beat"), Path("smoke.srt"), Path("exported-song.aftertake"), 5)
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
