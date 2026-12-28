"""scripts/completion.py: each way to call a change done without proof, tried on a made-up repository.

    python3 -m unittest discover -s scripts/tests

The rules are tried with a small made-up policy, so the real one can change without touching them. `ThisCheckout` holds the
real one to what the owner decided.
"""
from __future__ import annotations

import contextlib
import copy
import datetime
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap
import types
import unittest
from pathlib import Path
from unittest import mock

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
import completion as c  # noqa: E402
import harness as h  # noqa: E402
import render  # noqa: E402

TODAY = datetime.date(2026, 12, 23)
MAC, WIN = {"system": "Darwin"}, {"system": "Windows"}
POLICY = {
    "schema_version": 1, "about": "made up", "limits": {"waiver_days": 14, "waiver_renewals": 1, "open_waivers": 2, "review_rounds": 3},
    "classes": {
        "docs": {"paths": ["*.md"], "not": ["CLAUDE.md"], "hard": [], "soft": []},
        "rules": {"paths": ["CLAUDE.md"], "hard": [], "soft": ["rules-read"]},
        "engine": {"paths": ["engine/**"], "hard": ["engine-tests.mac", "engine-tests.win"], "soft": []},
        "audio": {"paths": ["engine/src/master.py"], "hard": ["review"], "soft": ["listening"]},
        "win": {"paths": ["windows/**"], "not": ["windows/core/**"], "hard": ["win-build", "win-ui-smoke"], "soft": ["eyes", "win-live-qa"]},
        "win-core": {"paths": ["windows/core/**"], "hard": ["win-build", "win-ui-smoke"], "soft": []},
        "mac": {"paths": ["app/**"], "hard": [], "soft": ["eyes.mac"]},
        "spec": {"paths": ["contract/**"], "hard": [], "soft": []},
        "judge": {"paths": ["contract/product/completion-policy.json"], "hard": ["review"], "soft": []},
    },
    "gates": {
        "tier0": {"kind": "hard", "always": True, "ci": {"job": "plan"}, "leaves_open": "the window"},
        "engine-tests.mac": {"kind": "hard", "step": "engine-tests", **MAC, "ci": {"job": "engine"}, "leaves_open": "real songs"},
        "engine-tests.win": {"kind": "hard", "step": "engine-tests", **WIN, "ci": {"job": "engine"}, "leaves_open": "real songs"},
        "win-build": {"kind": "hard", "ci": {"job": "windows"}, "leaves_open": "a real PC"},
        "win-ui-smoke": {"kind": "hard", "step": "win-ui-smoke", **WIN, "ci": {"job": "windows", "output": "win_gui", "value": "PASS"}, "or_record": "win-live-qa",
                         "leaves_open": "sound"},
        "review": {"kind": "hard", "leaves_open": "what nobody read"},
        "listening": {"kind": "soft", "level": "OWNER_ACK", "at_release": "hard", "why_not_hard": "x"},
        "eyes": {"kind": "soft", "level": "OWNER_ACK", "at_release": "hard", "platform": "windows", "why_not_hard": "x"},
        "eyes.mac": {"kind": "soft", "level": "OWNER_ACK", "at_release": "hard", "platform": "mac", "why_not_hard": "x"},
        "win-live-qa": {"kind": "soft", "level": "OWNER_ACK", "at_release": "hard", "platform": "windows", "record": "qa-win-live", "why_not_hard": "x"},
        **{g: {"kind": "soft", "level": "WARN", "why_not_hard": "x"} for g in ("rules-read", "no-test-changed", "flaky", "scope", "waived-again", "platform-parity", "review-loop")},
    },
}
FILES = {
    "README.md": "hi\n", "CLAUDE.md": "rules\n", ".gitignore": "build/\n",
    "engine/src/lyrics.py": "a = 1\n", "engine/src/master.py": "a = 1\n",
    "engine/tests/test_a.py": "def test_one():\n    assert 1\n\ndef test_two():\n    assert 2\n",
    "app/View.swift": "struct V {}\n", "windows/View.cs": "class V {}\n", "windows/Core.Tests/Program.cs": "Check(a);\nCheck(b);\n", "windows/core/lib.rs": "#[test]\nfn holds() {}\n",
    "contract/golden/a.json": "{}\n",
    c.POLICY: json.dumps(POLICY), c.ACKS: json.dumps({"schema_version": 1, "about": "x", "acks": []}),
    "contract/product/features.json": json.dumps({"features": [{"id": "x", "mac": {"status": "shipped"}, "windows": {"status": "beta"}}]}),
    "contract/product/invariants.json": json.dumps({"invariants": [{"id": "W1", "rule": "It opens.", "tests": ["a#b", "c#d"]}]}),
    "contract/product/gates.json": json.dumps({"tiers": [{"tier": 0, "steps": ["privacy", "workflows"]}], "environment": {"isolated": {"names": ["AFTERTAKE_PROJECTS"]}}, "live_qa": {"required_steps": ["1", "2"]}}),
}


def result_of(commit: str, **more) -> dict:
    """The qa-result.json of a run on the owner's PC that passed, with the bundle of `commit`."""
    return {"schema_version": 1, "kind": "qa-win-live", "gui_status": "PASS", "bench_status": "PASS", "gpu_bench_status": "PASS", "cpu_bench_status": "PASS", "exit_code": 0, "crash_log_lines": 0,
            "git_commit": commit, "git_dirty": False, "exe_sha256": "d" * 64, "app_sha256": "e" * 64, "isolation_root": "C:\\Users\\somebody\\qa", "gui_passed": ["1. It opens", "2. It plays"],
            "gui_failed": [], "gui_skipped": [], "gui_missing": [], "error": "", **more}


def needs(gui: str = "PASS", **results: str) -> dict:
    """toJSON(needs) of ci.yml, with every job a success unless said otherwise."""
    found = {job: {"result": results.get(job, "success"), "outputs": {}} for job in ("plan", "engine", "mac", "windows")}
    found["windows"]["outputs"] = {"win_gui": gui}
    return found


class Repository(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        """One repository is made, and each test gets a copy: starting git a hundred times is slow on Windows."""
        temp = tempfile.TemporaryDirectory(prefix="aftertake-completion-")
        cls.addClassCleanup(temp.cleanup)
        cls.made = Path(temp.name).resolve() / "made"
        cls.made.mkdir()
        for path, text in FILES.items():
            (cls.made / path).parent.mkdir(parents=True, exist_ok=True)
            (cls.made / path).write_bytes(text.encode("utf-8"))
        cls.run_git(cls.made, "init", "-q", "-b", "main")
        with open(cls.made / ".git/config", "a", encoding="utf-8", newline="\n") as config:
            config.write("[user]\n\tname = Some Body\n\temail = 1+writer@users.noreply.github.com\n[core]\n\tautocrlf = false\n[commit]\n\tgpgsign = false\n[gc]\n\tauto = 0\n[maintenance]\n\tauto = false\n")
        cls.run_git(cls.made, "add", "-A")
        cls.run_git(cls.made, "commit", "-q", "-m", "first")
        cls.first = cls.run_git(cls.made, "rev-parse", "HEAD")

    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="aftertake-completion-test-")
        self.addCleanup(temp.cleanup)
        self.root, self.evidence = Path(temp.name).resolve() / "repo", Path(temp.name).resolve() / "evidence"
        shutil.copytree(self.made, self.root)
        self.evidence.mkdir()
        self.base = self.first
        self.count = 0

    @staticmethod
    def run_git(root: Path, *args: str) -> str:
        env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        done = subprocess.run(["git", *args], cwd=root, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        if done.returncode:
            raise AssertionError(f"git {' '.join(args)}: {done.stderr.decode('utf-8', 'replace')}")
        return done.stdout.decode("utf-8").strip()

    def git(self, *args: str) -> str:
        return self.run_git(self.root, *args)

    def put(self, path: str, text) -> None:
        file = self.root / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_bytes((text if isinstance(text, str) else json.dumps(text)).encode("utf-8"))

    def commit(self, *messages: str, by: str = "") -> str:
        """`by`: who wrote it, when it is not the one this repository belongs to."""
        self.git("add", "-A")
        name = ("-c", f"user.name={by}", "-c", f"user.email={by}@example.com") if by else ()
        self.git(*name, "commit", "-q", "--allow-empty", *(w for m in messages or ("x",) for w in ("-m", m)))
        return self.git("rev-parse", "HEAD")

    def tree(self) -> str:
        return c.tree_now(self.root)

    def policy(self, change) -> None:
        """The policy with a change made to it by `change`."""
        policy = copy.deepcopy(POLICY)
        change(policy)
        self.put(c.POLICY, policy)

    def ran(self, status: str = "pass", step: str = "engine-tests", system: str = "Darwin", result: dict = None, **more) -> dict:
        """What a run of tier 1 leaves behind for what is in the folder now."""
        self.count += 1
        tree = self.tree()
        row = {"id": step, "status": status, "detail": "3 passed, 1 skipped", "tests": {"passed": 3, "skipped": 1}, **({"result": result} if result else {})}
        record = {"schema_version": c.EVIDENCE_VERSION, "kind": "evidence", "tier": 1, "system": system, "made": f"2026-12-23T00:00:{self.count:02}Z",
                  "tree_before": tree, "tree_after": tree, "steps": [row], **more}
        (self.evidence / f"{self.count}.json").write_text(json.dumps(record), encoding="utf-8")
        return record

    def review(self, by: str = "reviewer", author: str = "writer", verdict: str = "approve", tree: str = "", *more: str) -> str:
        return self.commit("A review", "\n".join([f"Reviewed-Tree: {tree or self.tree()} {verdict} by={by} author={author}", *more]))

    def acks(self, *records: dict) -> None:
        self.put(c.ACKS, {"schema_version": 1, "about": "x", "acks": list(records)})

    def change(self, base: str = "") -> c.Change:
        return c.Change(self.root, c.start_of(base or self.base, self.root))

    def verify(self, base: str = "", **more) -> dict:
        ci = {"needs": more["needs"], "trusted": True} if "needs" in more else {"tier0": c.Look("pass", "ran"), "records": c.read_records(self.evidence)}
        return c.verify(more.pop("change", None) or self.change(base), **{**ci, "today": TODAY, **more})

    def qa(self, commit: str = "HEAD", gate: str = "win-live-qa", **more) -> dict:
        """What `ack --file` writes down of a run on the owner's PC that passed, with the bundle of `commit`."""
        commit = self.git("rev-parse", commit)
        return {**c.ack(gate, "ran it", self.git("rev-parse", commit + "^{tree}"), TODAY, c.proof_of(gate, "qa-result.json", "b" * 64, result_of(commit))), **more}

    def of(self, receipt: dict, gate: str) -> dict:
        return next((x for part in ("hard", "left_to_ci", "soft") for x in receipt[part] if x["gate"] == gate), {})

    def assertSays(self, rows: list, *words: str) -> None:
        for word in words:
            self.assertTrue(any(word in row for row in rows), f"{word!r} is not in {rows}")


class Runs(Repository):
    """What counts as a run of the tests, and for which files."""

    def test_a_change_to_words_needs_only_tier0(self):
        self.put("README.md", "ho\n")
        receipt = self.verify()
        self.assertEqual((receipt["verdict"], receipt["exit_code"], [r["gate"] for r in receipt["hard"]], receipt["soft"]), ("READY", 0, ["tier0"], []))
        self.assertEqual(self.verify(tier0=c.Look("fail", "privacy"))["verdict"], "FAIL")
        self.assertEqual(self.verify(tier0=None)["verdict"], "INCOMPLETE")
        self.put("CLAUDE.md", "other rules\n")                                    # words that are rules are shown
        self.assertEqual(self.of(self.verify(), "rules-read")["status"], "WARN")

    def test_a_change_to_code_is_not_done_by_tier0(self):
        self.put("engine/src/lyrics.py", "a = 2\n")
        receipt = self.verify()
        self.assertEqual((receipt["verdict"], receipt["exit_code"]), ("INCOMPLETE", 3))
        self.assertEqual(self.of(receipt, "engine-tests.mac"), {"gate": "engine-tests.mac", "status": "not_run", "why": "안 돌림"})

    def test_a_run_before_the_commit_counts_after_it_and_for_one_system(self):
        self.put("engine/src/lyrics.py", "a = 2\n")
        self.ran()
        before = self.verify()
        self.assertEqual((before["verdict"], before["committed"]), ("READY", False))
        self.commit()
        after = self.verify()
        self.assertEqual((after["verdict"], after["committed"], after["tree"]), ("READY", True, before["tree"]))
        self.assertEqual([x["gate"] for x in after["left_to_ci"]], ["engine-tests.win"])     # by name, and no pass
        self.assertEqual(self.of(after, "engine-tests.mac")["tests"], {"passed": 3, "skipped": 1})

    def test_a_run_goes_stale_by_the_files_it_covers_and_no_others(self):
        self.put("engine/src/lyrics.py", "a = 2\n")
        self.ran()
        self.put("README.md", "ho\n")
        self.assertEqual(self.verify()["verdict"], "READY")
        self.put("engine/src/lyrics.py", "a = 3\n")
        self.assertEqual(self.of(self.verify(), "engine-tests.mac")["why"], "마지막 변경보다 오래된 증거")
        self.assertEqual(self.verify()["verdict"], "INCOMPLETE")

    def test_a_run_during_which_a_file_changed_counts_for_nothing(self):
        self.put("engine/src/lyrics.py", "a = 2\n")
        for more, why in (({"tree_before": "b" * 40}, "도는 동안 파일이 바뀜"), ({"schema_version": 1}, "옛 형식의 증거"), ({"tree_before": None}, "어느 파일로 돌렸는지 없음")):
            self.ran(**more)
            receipt = self.verify()
            self.assertEqual((receipt["verdict"], self.of(receipt, "engine-tests.mac")["why"]), ("INCOMPLETE", why))
        # and no failure either: nobody knows what failed
        self.ran("fail", tree_before="b" * 40)
        self.assertEqual(self.verify()["verdict"], "INCOMPLETE")

    def test_a_failure_stays_until_a_newer_run_and_is_told(self):
        self.put("engine/src/lyrics.py", "a = 2\n")
        self.ran("fail")
        self.assertEqual((self.verify()["verdict"], self.verify()["exit_code"]), ("FAIL", 1))
        self.ran()
        receipt = self.verify()
        self.assertEqual((receipt["verdict"], self.of(receipt, "flaky")["status"]), ("READY", "WARN"))
        self.ran(result={"status": "pass", "exit_code": 0, "unhandled_exceptions": 1})        # it says pass over a crash
        self.assertEqual(self.verify()["verdict"], "FAIL")

    def test_an_app_nobody_knows_the_source_of(self):
        self.put("windows/View.cs", "class W {}\n")
        head_tree = self.git("rev-parse", "HEAD^{tree}")
        for result, status in (({"git_tree": self.tree()}, "pass"), ({"git_tree": head_tree}, "not_run"), ({}, "not_run"), ({"git_tree": self.tree(), "app_source": "given"}, "not_run")):
            shutil.rmtree(self.evidence)
            self.evidence.mkdir()
            self.ran(step="win-ui-smoke", system="Windows", result={"status": "pass", **result})
            self.assertEqual(self.of(self.verify(system="Windows"), "win-ui-smoke")["status"], status, result)
        self.commit()                                                            # the bundle was made from the commit before it
        self.assertEqual(self.of(self.verify(system="Windows"), "win-ui-smoke")["status"], "not_run")

    def test_a_window_nobody_saw_is_incomplete(self):
        self.put("windows/View.cs", "class W {}\n")
        self.ran("blocked_env", step="win-ui-smoke", system="Windows")
        self.assertIn("못 돌림", self.of(self.verify(system="Windows"), "win-ui-smoke")["why"])
        self.commit()
        self.assertEqual(self.verify(needs=needs("PASS"))["verdict"], "DONE")
        blocked = self.verify(needs=needs("BLOCKED_ENV"))
        self.assertEqual((blocked["verdict"], blocked["exit_code"], self.of(blocked, "win-ui-smoke")["why"]), ("INCOMPLETE", 3, "job windows: win_gui=BLOCKED_ENV"))
        self.assertEqual(self.of(blocked, "win-build")["status"], "pass")

    def window(self, gui: str = "BLOCKED_ENV", **more) -> tuple:
        """What the window's gate came to, and the whole verdict."""
        receipt = self.verify(needs=needs(gui), **more)
        return self.of(receipt, "win-ui-smoke")["status"], receipt["verdict"]

    def test_the_owners_pc_stands_in_for_a_runner_without_a_desktop(self):
        self.put("windows/View.cs", "class W {}\n")
        self.commit()
        self.acks(self.qa())
        self.commit()
        self.assertEqual(self.window(), ("pass", "DONE"))
        self.assertIn("주인 PC의 win-live-qa (qa-result.json bbbbbbbbbbbb)", self.of(self.verify(needs=needs("BLOCKED_ENV")), "win-ui-smoke")["why"])
        # only for a runner that said it had none: not for one that failed, and not for one that said nothing
        self.assertEqual(self.window("FAIL"), ("fail", "FAIL"))
        self.assertEqual(self.of(self.verify(needs=needs("BLOCKED_ENV", windows="failure")), "win-ui-smoke")["status"], "fail")
        for said in ({"result": "success", "outputs": {}}, {"result": "success"}, {"result": "success", "outputs": {"win_gui": ""}}, {"result": "success", "outputs": {"win_gui": "BLOCKED"}},
                     {"result": "skipped", "outputs": {"win_gui": "BLOCKED_ENV"}}, {"result": "cancelled"}, {}):
            receipt = self.verify(needs={**needs(), "windows": said})
            self.assertEqual((self.of(receipt, "win-ui-smoke")["status"], receipt["verdict"]), ("not_run", "INCOMPLETE"), said)

    def test_the_owners_run_is_of_these_files_and_has_its_result(self):
        self.put("windows/View.cs", "class W {}\n")
        ran = self.commit()
        tree = self.git("rev-parse", "HEAD^{tree}")
        bare, good = c.ack("win-live-qa", "written by hand", tree, TODAY), self.qa()["proof"]
        self.git("tag", "-a", "looked-at", "-m", "a tag with a name of its own")

        def said(**more) -> dict:
            return {**bare, "proof": {k: v for k, v in {**good, **more}.items() if v is not None}}
        self.assertTrue(c.is_proven(said(), self.root))
        for key, values in {**dict.fromkeys(("qa_sha256", "exe_sha256", "app_sha256"), (None, "0" * 64, "b" * 63, "b" * 65, "B" * 64, "x" * 64)), "file": (None, ""), "commit": (None, ran[:12], "HEAD"),
                            "gui_status": (None, "PARTIAL", "FAIL"), "gui_passed": (None, 0, -1, "2", True), "gui_failed": (None, 1, False, "0"), "gui_skipped": (None, 1, []), "gui_missing": (None, 1, []), "crash_log_lines": (None, 2)}.items():
            for value in values:
                self.assertFalse(c.is_proven(said(**{key: value}), self.root), (key, value))
        for name, record in {
            "put off": c.waiver("win-live-qa", "the PC is off", 3, TODAY), "no result": bare, "a day to come": self.qa(made="2026-12-24"),
            "a result of another commit": self.qa(tree=self.git("rev-parse", self.base + "^{tree}")), "only a name, a hash and a commit": {**bare, "proof": {"file": "missing.json", "qa_sha256": "b" * 64, "commit": ran}},
            # what git also calls a tree, and what is no commit of this repository
            "a commit nobody has": said(commit="c" * 40), "a tree": said(commit=tree), "a tag": said(commit=self.git("rev-parse", "looked-at")), "zeros for a commit": said(commit="0" * 40),
            "zeros for a hash": said(qa_sha256="0" * 64), "a step that failed": said(gui_failed=1),
        }.items():
            self.acks(record)
            self.commit()
            self.assertEqual(self.window(), ("not_run", "INCOMPLETE"), name)
            if name != "put off":
                self.assertEqual(self.of(self.verify(needs=needs()), "win-live-qa")["status"], "NEEDS_OWNER_ACK", name)
        self.acks(self.qa(ran), c.waiver("win-live-qa", "again", 3, TODAY))      # the newest word is the one that counts
        self.commit()
        self.assertEqual(self.window(), ("not_run", "INCOMPLETE"))
        # A change to the core asks for the window, and not for the owner's PC: what the owner ran had another core
        self.acks(self.qa(ran))
        self.commit()
        self.assertEqual(self.window(), ("pass", "DONE"))
        self.put("windows/core/lib.rs", "#[test]\nfn holds() { work(); }\n")
        self.commit()
        self.assertEqual((self.of(self.verify(needs=needs()), "win-live-qa")["status"], self.window()), ("ACKED", ("not_run", "INCOMPLETE")))
        self.acks(self.qa(ran), self.qa())
        self.commit()
        self.assertEqual(self.window(), ("pass", "DONE"))
        # and on a computer: only a run that still counts may say that there was no desktop
        self.ran("blocked_env", step="win-ui-smoke", system="Windows")
        self.assertEqual(self.of(self.verify(system="Windows"), "win-ui-smoke")["status"], "pass")
        self.ran("blocked_env", step="win-ui-smoke", system="Windows", tree_before="b" * 40)
        self.assertEqual(self.of(self.verify(system="Windows"), "win-ui-smoke")["status"], "not_run")

    def test_a_file_git_was_told_not_to_look_at(self):
        for flag, letter in (("--assume-unchanged", "h"), ("--skip-worktree", "S")):
            self.git("update-index", flag, "engine/src/master.py", "app/View.swift")
            self.put("engine/src/master.py", f"a = '{flag}'\n")
            (self.root / "app/View.swift").unlink()
            self.assertEqual(self.git("status", "--porcelain"), "")              # git says that nothing changed
            change = self.change()
            self.assertEqual(sorted(change.changed), ["app/View.swift", "engine/src/master.py"], flag)
            self.assertIn("review", change.needs())
            self.assertTrue(self.git("ls-files", "-v", "app/View.swift").startswith(letter))     # and is still told not to look
            self.git("update-index", flag.replace("--", "--no-"), "engine/src/master.py", "app/View.swift")
            self.git("checkout", "-q", "--", "engine/src/master.py", "app/View.swift")
            self.assertEqual(self.change().changed, ())

    def test_the_folder_is_left_as_it_was(self):
        self.put("engine/src/lyrics.py", "a = 2\n")
        self.git("add", "engine/src/lyrics.py")
        self.put("engine/src/lyrics.py", "a = 3\n")
        self.put("new.md", "loose\n")
        self.put("build/out.md", "ignored\n")
        status = self.git("status", "--porcelain")                               # first: status itself writes the index anew
        index = (self.root / ".git/index").read_bytes()
        tree = self.tree()
        self.assertEqual((self.root / ".git/index").read_bytes(), index)
        self.assertEqual(self.git("status", "--porcelain"), status)
        self.assertEqual(self.git("show", f"{tree}:engine/src/lyrics.py"), "a = 3")
        self.assertEqual(self.git("ls-tree", "--name-only", tree, "new.md", "build"), "new.md")
        with mock.patch.dict("os.environ", {"GIT_DIR": str(self.made / ".git"), "GIT_INDEX_FILE": "elsewhere"}):       # as in a hook
            self.assertEqual(self.tree(), tree)


class InCi(Repository):
    def test_only_github_says_done(self):
        self.put("engine/src/lyrics.py", "a = 2\n")
        self.commit()
        self.assertEqual((self.verify(needs=needs())["verdict"], self.verify(needs=needs())["issuer"]), ("DONE", "ci"))
        self.assertEqual(self.verify(needs=needs(), trusted=False)["verdict"], "READY")        # the same words typed on a computer
        self.ran()
        self.ran(system="Windows")
        self.assertEqual(self.verify()["verdict"], "READY")

    def test_a_job_that_did_not_end_well_is_no_pass(self):
        self.put("engine/src/lyrics.py", "a = 2\n")
        self.commit()
        for result, verdict in (("failure", "FAIL"), ("cancelled", "INCOMPLETE"), ("skipped", "INCOMPLETE")):
            self.assertEqual(self.verify(needs=needs(engine=result))["verdict"], verdict, result)
        self.assertEqual(self.verify(needs={"plan": {"result": "success"}})["verdict"], "INCOMPLETE")
        self.assertEqual(self.verify(needs={})["verdict"], "INCOMPLETE")
        self.assertEqual(self.verify(needs=needs(plan="failure", engine="skipped", mac="skipped", windows="skipped"))["verdict"], "FAIL")
        self.assertEqual(self.verify(needs=needs(mac="skipped", windows="skipped"))["verdict"], "DONE")       # nothing asked for them
        self.assertEqual(self.verify(needs=needs(mac="failure"))["verdict"], "FAIL")                          # nor for this one, and it failed

    def test_records_in_the_checkout_mean_nothing_there(self):
        self.put("engine/src/master.py", "a = 2\n")
        self.commit()
        self.assertEqual([h["gate"] for h in self.verify(needs=needs())["hard"] if h["status"] != "pass"], ["review"])
        record = {"kind": "review", "tree": self.tree(), "verdict": "approve", "reviewer": "somebody", "author": "writer", "made": "2026"}
        self.assertEqual(self.of(self.verify(needs=needs(), records=[record]), "review")["status"], "not_run")
        self.put("loose.md", "x\n")
        self.assertEqual(self.of(self.verify(needs=needs()), "tree")["status"], "fail")

    def test_on_main_everything_is_asked_for(self):
        self.put("README.md", "ho\n")
        self.commit()
        event = Path(self.evidence / "event.json")
        event.write_text(json.dumps({"before": self.base}), encoding="utf-8")
        env = {"GITHUB_EVENT_NAME": "push", "GITHUB_REF": "refs/heads/main", "GITHUB_EVENT_PATH": str(event)}
        change = c.Change(self.root, c.start_of("auto", self.root, env))
        self.assertEqual(set(change.needs()), {"tier0", "engine-tests.mac", "engine-tests.win", "win-build", "win-ui-smoke"})
        self.assertEqual(set(self.change().needs()), {"tier0"})
        self.assertEqual(set(self.change().needs(everything=True)), set(change.needs()))

    def test_where_a_change_began(self):
        event = self.evidence / "event.json"

        def start(name: str, ref: str, **said) -> c.Start:
            event.write_text(json.dumps(said), encoding="utf-8")
            return c.start_of("auto", self.root, {"GITHUB_EVENT_NAME": name, "GITHUB_REF": ref, "GITHUB_EVENT_PATH": str(event)})
        main, branch, zero = "refs/heads/main", "refs/heads/agent/x", "0" * 40
        self.put("engine/src/master.py", "a = 2\n")
        second = self.commit("Louder, and nobody reviewed it")
        self.put("README.md", "ho\n")
        third = self.commit("Words")
        self.git("update-ref", "refs/remotes/origin/main", second)
        self.assertEqual(start("push", main, before=self.base), (self.base, True, ()))
        # Nobody says where it began: then it is of everything, and not of the commit before HEAD, nor of the last tag. Anybody can
        # put one on the sound that nobody reviewed.
        everything = [("push", said) for said in ({"before": zero}, {"before": ""}, {"before": None}, {})] + [("workflow_dispatch", {}), ("workflow_dispatch", {"before": second})]
        for tag, at in (("", ""), ("v0.1.0", self.base), ("v0.2.0-rc1", second), ("v0.3.0", third)):
            if tag:
                self.git("tag", tag, at)
            for name, said in everything:
                began = start(name, main, **said)
                self.assertEqual(began, (c.EMPTY_TREE, True, ()), (tag, name, said))
            receipt = c.verify(c.Change(self.root, began), needs=needs(), trusted=True, today=TODAY)
            self.assertEqual((receipt["verdict"], self.of(receipt, "review")["status"]), ("INCOMPLETE", "not_run"), tag)
        self.assertEqual(c.verify(c.Change(self.root, start("push", main, before=second)), needs=needs(), trusted=True, today=TODAY)["verdict"], "DONE")
        # a branch that main has already: a change of nothing would be done with nothing
        self.git("update-ref", "refs/remotes/origin/main", third)
        for name in ("push", "workflow_dispatch"):
            self.assertEqual(start(name, branch, before=zero), (c.EMPTY_TREE, True, ()))
        self.git("update-ref", "refs/remotes/origin/main", second)
        for name in ("push", "workflow_dispatch"):
            self.assertEqual(start(name, branch, before=zero), (second, False, ()))
        self.assertEqual(start("pull_request", "refs/pull/1/merge", pull_request={"base": {"sha": self.base}}), (self.base, False, ()))
        self.assertEqual(c.start_of("auto", self.root, {}), (second, False, ()))                # on a computer
        self.assertEqual(c.start_of(third, self.root).base, third)
        # main was written over: the commit it was at is gone, or is no part of it any more
        self.git("checkout", "-q", "-b", "other", self.base)
        aside = self.commit("aside")
        self.git("checkout", "-q", "main")
        for before in ("f" * 40, aside):
            odd = start("push", main, before=before)
            self.assertEqual((odd.base, odd.everything), (c.EMPTY_TREE, True))
            self.assertSays(list(odd.odd), before[:7])
            self.assertIn("review", c.Change(self.root, odd).needs())
        # a repository with one commit
        self.git("checkout", "-q", self.base)
        only = start("push", main, before=zero)
        self.assertEqual(only, (c.EMPTY_TREE, True, ()))
        change = c.Change(self.root, only)
        self.assertEqual((len(change.changed), change.less), (len(FILES), []))
        self.assertEqual(c.verify(change, needs=needs(), trusted=True, today=TODAY)["verdict"], "INCOMPLETE")   # master.py wants a review


class Policy(Repository):
    """A change is held to the policy it started from, and to its own."""

    def test_a_file_in_no_class_asks_for_everything(self):
        self.put("Makefile", "all:\n")
        self.assertEqual({g for g in self.change().needs() if self.change().rules.hard(g)}, {g for g, a in POLICY["gates"].items() if a["kind"] == "hard"})
        self.assertEqual(self.verify()["classes"], ["(분류 없음)"])

    def test_a_change_cannot_take_out_its_own_gate(self):
        def soften(p):
            p["gates"]["engine-tests.mac"] = {"kind": "soft", "level": "WARN", "why_not_hard": "x"}

        def drop(p):
            del p["gates"]["engine-tests.mac"]
            p["classes"]["engine"]["hard"].remove("engine-tests.mac")
        changes = {
            "engine: hard에서 engine-tests.mac 빠짐": lambda p: p["classes"]["engine"]["hard"].remove("engine-tests.mac"),
            "분류 engine 없어짐": lambda p: p["classes"].pop("engine"),
            "engine: paths에서 engine/** 빠짐": lambda p: p["classes"]["engine"].update(paths=["engine/tests/**"]),
            "engine: engine/src/**은 이제 예외": lambda p: p["classes"]["engine"].update({"not": ["engine/src/**"]}),
            "engine-tests.mac: kind hard → soft": soften,
            "게이트 engine-tests.mac 없어짐": drop,
        }
        for row, change in changes.items():
            self.policy(change)
            self.put("engine/src/lyrics.py", "a = 2\n")
            receipt = self.verify()
            self.assertEqual(self.of(receipt, "engine-tests.mac")["status"], "not_run", row)
            self.assertEqual(self.of(receipt, "review")["status"], "not_run", row)
            self.assertSays(receipt["weaker"], f"completion-policy.json: {row}")
        (self.root / c.POLICY).unlink()                                         # nor by taking out the whole of it
        receipt = self.verify()
        self.assertEqual(self.of(receipt, "engine-tests.mac")["status"], "not_run")
        self.assertSays(receipt["weaker"], "completion-policy.json 없어짐")

    def test_a_gate_is_judged_by_its_stricter_form(self):
        self.put("windows/View.cs", "class W {}\n")
        self.policy(lambda p: p["gates"]["win-ui-smoke"].update(ci={"job": "windows"}))             # success without the word PASS
        self.review()
        receipt = self.verify(needs=needs("BLOCKED_ENV"))
        self.assertEqual((receipt["verdict"], self.of(receipt, "win-ui-smoke")["status"]), ("INCOMPLETE", "not_run"))
        self.assertEqual(self.verify(needs=needs("PASS"))["verdict"], "DONE")
        self.policy(lambda p: p["gates"]["engine-tests.mac"].update(or_record="listening"))
        self.assertSays(self.change().less, "engine-tests.mac: or_record 없음 → listening")
        self.policy(lambda p: p["gates"]["rules-read"].update(kind="hard", ci={"job": "plan"}, leaves_open="x"))
        self.assertEqual(self.change().less, [])                                 # asking for more is no weakening
        self.assertTrue(self.change().rules.hard("rules-read"))

    def test_a_release_waits_for_what_either_policy_has_it_wait_for(self):
        self.put("app/View.swift", "struct W {}\n")

        def machine(p):
            p["gates"]["eyes.mac"] = {"kind": "hard", "ci": {"job": "plan"}, "leaves_open": "x"}

        def warning(p):
            p["gates"]["eyes.mac"].update(level="WARN")

        def dropped(p):
            p["gates"]["eyes.mac"].pop("at_release")

        def others(p):
            p["gates"]["eyes.mac"].update(platform="windows")
        for change, row in ((lambda p: None, ""), (warning, "eyes.mac: level OWNER_ACK → WARN"), (dropped, "eyes.mac: at_release hard → 없음"), (machine, "eyes.mac: at_release hard → 없음"),
                            (others, "eyes.mac: platform mac → windows"), (lambda p: (warning(p), dropped(p)), "eyes.mac: at_release hard → 없음")):
            self.policy(change)
            head = self.commit()
            self.review()
            if row:
                self.assertSays(self.change().less, row)
            self.assertEqual(self.of(self.verify(needs=needs(), stage="release"), "eyes.mac")["status"], "not_run", row)
            mac = self.verify(change=c.Change(self.root, c.start_of(self.base, self.root), "mac"), stage="release")
            self.assertEqual((self.of(mac, "review").get("status"), self.of(mac, "eyes.mac")["status"], mac["exit_code"]), ("pass" if row else None, "not_run", 3), row)
            self.git("reset", "-q", "--hard", head)
        # the same the other way round: a change that asks for more is held to it
        self.assertEqual(c.Rules({**POLICY, "gates": {**POLICY["gates"], "eyes": {"kind": "soft", "level": "WARN", "why_not_hard": "x"}}}, POLICY).said("eyes", "level"), "OWNER_ACK")
        self.policy(lambda p: p["gates"]["listening"].update(platform="mac"))       # a gate both wait for, and now only one
        self.assertSays(self.change().less, "listening: platform 없음 → mac")
        self.assertTrue(self.change().rules.concerns("listening", "windows"))

    def test_a_branch_is_held_to_what_main_asks_for_now(self):
        self.git("checkout", "-q", "-b", "agent/x")
        self.put("engine/src/lyrics.py", "a = 2\n")
        self.commit()
        self.git("checkout", "-q", "main")
        self.policy(lambda p: p["classes"]["engine"]["hard"].append("review"))
        main = self.commit()
        self.git("checkout", "-q", "agent/x")
        receipt = self.verify(base=main)
        self.assertEqual(self.of(receipt, "review")["status"], "not_run")
        self.assertEqual((receipt["changed_files"], receipt["weaker"]), (1, []))    # what main did is not this change's

    def test_a_start_without_a_policy_is_said(self):
        self.git("rm", "-q", c.POLICY)
        base = self.commit()
        self.put(c.POLICY, POLICY)
        self.assertSays(self.verify(base=base)["open"], "이 변경의 정책으로만 봄")
        self.assertFalse(any("정책" in o for o in self.verify()["open"]))


class Weaker(Repository):
    """What a change takes away calls a reviewer, and is on the receipt."""

    def less(self) -> list:
        return self.change().less

    def test_what_is_taken_away_is_found(self):
        skip = "import pytest\n@pytest.mark." + "skip\n"
        for path, text, row in (
            ("engine/tests/test_a.py", "def test_one():\n    assert 1\n", "engine/tests/test_a.py: 시험 test_two 없어짐"),
            ("engine/tests/test_a.py", None, "시험 test_one 없어짐"),
            ("engine/tests/test_a.py", skip + FILES["engine/tests/test_a.py"], "engine/tests/test_a.py: test_one: 건너뛰는 곳 1개 늘어남"),
            ("windows/core/lib.rs", "#[test]\n#[ignore]\nfn holds() {}\n", "windows/core/lib.rs: holds: 건너뛰는 곳 1개 늘어남"),
            ("windows/core/lib.rs", "fn holds() {}\n", "시험 holds 없어짐"),
            ("windows/Core.Tests/Program.cs", "Check(a);\n", "Program.cs: 점검 1개 줄어듦"),
            ("contract/golden/a.json", "{\"a\": 1}\n", "contract/golden/a.json: 정답 파일이 바뀜"),
            ("contract/golden/a.json", None, "contract/golden/a.json: 정답 파일이 없어짐"),
            ("contract/product/features.json", {"features": [{"id": "x", "mac": {"status": "beta"}, "windows": {"status": "gap"}}]}, "features.json: x (mac) shipped → beta"),
            ("contract/product/features.json", {"features": [{"id": "x", "mac": {"status": "shipped"}, "windows": {"status": "gap"}}]}, "features.json: x (windows) beta → gap"),
            ("contract/product/features.json", {"features": []}, "features.json: x (mac) shipped → 없음"),
            ("contract/product/invariants.json", {"invariants": [{"id": "W1", "rule": "It opens.", "tests": ["a#b"]}]}, "invariants.json: W1에서 c#d 빠짐"),
            ("contract/product/invariants.json", {"invariants": [{"id": "W1", "rule": "It may open.", "tests": ["a#b", "c#d"]}]}, "invariants.json: W1의 글이 바뀜"),
            ("contract/product/invariants.json", {"invariants": []}, "invariants.json: W1 없어짐"),
            ("contract/product/gates.json", {"tiers": [{"tier": 0, "steps": ["privacy"]}]}, "gates.json: tier 0에서 workflows 빠짐"),
            ("contract/product/gates.json", {"tiers": [{"tier": 0, "steps": ["privacy", "workflows"]}]}, "gates.json: AFTERTAKE_PROJECTS을 이제 떼어 놓지 않음"),
            ("contract/product/gates.json", {"tiers": [{"tier": 0, "steps": ["privacy", "workflows"]}], "environment": {"isolated": {"names": ["AFTERTAKE_PROJECTS"]}}, "live_qa": {"required_steps": ["1"]}}, "gates.json: live_qa.required_steps에서 2 빠짐"),
            (c.POLICY, {**POLICY, "limits": {**POLICY["limits"], "waiver_days": 90}}, "completion-policy.json: 한도 waiver_days: 14 → 90"),
        ):
            if text is None:
                (self.root / path).unlink()
            else:
                self.put(path, text)
            self.assertSays(self.less(), row)
            receipt = self.verify()
            self.assertEqual(self.of(receipt, "review")["status"], "not_run", row)
            self.assertSays(receipt["weaker"], row)
            self.git("checkout", "-q", "HEAD", "--", path)
        self.assertEqual(self.less(), [])

    def test_what_is_added_or_moved_is_not(self):
        self.put("engine/tests/test_a.py", "def test_one():\n    assert 1\n\ndef test_new():\n    assert 3\n")
        self.put("engine/tests/test_b.py", "def test_two():\n    assert 2\n")
        self.put("engine/tests/test_c.py", "import pytest\n@pytest.mark." + "skipif(True, reason='')\ndef test_more():\n    pass\n")
        self.put("contract/golden/new.json", "{}\n")
        self.put("contract/product/features.json", {"features": [{"id": "x", "mac": {"status": "shipped"}, "windows": {"status": "shipped"}}, {"id": "y", "mac": {"status": "gap"}, "windows": {"status": "gap"}}]})
        self.assertEqual(self.less(), [])
        self.assertNotIn("review", self.change().needs())
        # moved, and skipped where it went
        self.put("engine/tests/test_b.py", "import pytest\n@pytest.mark." + "skip\ndef test_two():\n    assert 2\n")
        self.assertSays(self.less(), "engine/tests/test_b.py: test_two: 건너뛰는 곳 1개 늘어남")

    def test_a_test_nobody_runs_any_more_is_gone(self):
        two = FILES["engine/tests/test_a.py"].split("\n\n")[1]
        self.put("engine/tests/test_a.py", FILES["engine/tests/test_a.py"].replace(two, ""))
        self.put("engine/tests/helper.py", two)
        self.assertEqual(self.less(), ["engine/tests/test_a.py: 시험 test_two 없어짐"])
        self.commit()
        self.assertEqual((self.verify(needs=needs())["verdict"], self.of(self.verify(needs=needs()), "review")["status"]), ("INCOMPLETE", "not_run"))
        live = "windows/WinUI/Core.Tests/LiveQa.ps1"
        self.put(live, "Assert ($a) 'one'\nAssert ($b) 'two'\n")
        self.base = self.commit()
        self.put(live, "Assert ($a) 'one'\n# Assert ($b) 'two'\n")
        self.assertEqual(self.less(), [f"{live}: 점검 1개 줄어듦"])

    def test_a_helper_beside_it_that_did_not_change(self):
        """The files of a commit are looked at with those around them (fewer.py has the rest of the ways)."""
        self.put("engine/tests/test_b.py", "import oshelp\n\ndef test_three():\n    oshelp.needs_uv()\n")
        self.put("engine/tests/oshelp.py", "def needs_uv():\n    pass\n")
        self.base = self.commit()
        self.put("engine/tests/oshelp.py", "import pytest\n\ndef needs_uv():\n    pytest." + "skip('no')\n")
        self.assertEqual(self.less(), ["engine/tests/test_b.py: test_three: 건너뛰는 곳 1개 늘어남"])

    def test_an_answer_of_the_owners_does_not_vanish(self):
        waiver = c.waiver("eyes", "later", 3, TODAY)
        self.acks(waiver)
        self.base = self.commit()
        self.acks()
        self.assertSays(self.less(), "acks.json: eyes의 2026-12-23 기록이 없어지거나 바뀜")
        self.acks({**waiver, "until": "2027-01-06"})
        self.assertSays(self.less(), "acks.json: eyes의")
        self.acks(waiver, c.ack("eyes", "fine", self.tree(), TODAY))
        self.assertEqual(self.less(), [])

    def test_code_without_a_test_is_a_warning(self):
        self.assertEqual(c.no_test_changed(["engine/src/a.py", "README.md"]), ["engine/src/a.py"])
        self.assertEqual(c.no_test_changed(["engine/src/a.py", "engine/tests/test_a.py"]), [])
        self.assertEqual(c.no_test_changed(["README.md"]), [])
        self.put("engine/src/lyrics.py", "a = 2\n")
        self.assertEqual(self.of(self.verify(), "no-test-changed"), {"gate": "no-test-changed", "status": "WARN", "why": "engine/src/lyrics.py"})


class Review(Repository):
    def setUp(self):
        super().setUp()
        self.put("engine/src/master.py", "a = 2\n")
        self.commit("Louder", "Co-Authored-By: Claude Opus 5.6 <noreply@example.com>")

    def look(self, **more) -> tuple:
        row = self.of(self.verify(needs=needs(), **more), "review")
        return row["status"], row["why"]

    def ends(self) -> tuple:
        """What the review came to, and the verdict, in one go."""
        receipt = self.verify(needs=needs())
        row = self.of(receipt, "review")
        return row["status"], row["why"], receipt["verdict"], receipt["exit_code"]

    def test_the_sound_asks_for_a_review(self):
        self.assertEqual(self.look(), ("not_run", "검토 기록 없음"))
        self.review()
        self.assertEqual(self.look(), ("pass", "reviewer"))
        self.assertEqual(self.verify(needs=needs())["verdict"], "DONE")

    def test_nobody_reviews_their_own_work(self):
        for by, author in (("stranger", "stranger"), ("writer", "somebody"), ("Writer", "somebody"), ("some-body", "claude"), ("claude-opus-5.6", "somebody"), ("opus-5.6", "somebody")):
            self.review(by, author)
            self.assertEqual(self.look(), ("not_run", "쓴 쪽이 스스로 검토함"), (by, author))
            self.assertEqual(self.verify(needs=needs())["verdict"], "INCOMPLETE")
        # A reviewer's own commit, which carries the review and nothing else, does not make a writer of them.
        self.review("astra-6.3", "claude-opus-5.6", "approve", "", "", "Co-Authored-By: Astra 6.3 <astra@example.com>")
        self.assertEqual(self.look(), ("pass", "astra-6.3"))
        self.assertTrue(c.same_name("Claude Opus 5.6", "claude-opus-5.6") and not c.same_name("devin", "claude-opus-5.6") and not c.same_name("", "x"))

    def test_who_wrote_it_is_what_git_says(self):
        """Not what the line says of itself (`author=`), and no `--author` is given in CI."""
        self.git("reset", "-q", "--hard", self.base)
        self.put("engine/src/master.py", "a = 't'\n")
        self.commit("Louder", by="t")
        head = self.git("rev-parse", "HEAD")
        self.review("t", "other")
        self.assertEqual(self.look(), ("not_run", "쓴 쪽이 스스로 검토함"))
        self.assertEqual(self.verify(needs=needs())["verdict"], "INCOMPLETE")
        self.git("reset", "-q", "--hard", head)
        self.review("gpt-6.3-astra", "claude-opus-5.6")
        self.assertEqual((self.look(), self.verify(needs=needs())["verdict"]), (("pass", "gpt-6.3-astra"), "DONE"))
        # The owner's own computer: `ictechgy` in git, Claude at the keys, Astra at the review
        self.git("reset", "-q", "--hard", self.base)
        self.put("engine/src/master.py", "a = 'i'\n")
        self.commit("Louder", "Co-Authored-By: Claude Opus 5.6 <noreply@example.com>", by="ictechgy")
        head = self.git("rev-parse", "HEAD")
        for by, status in (("gpt-6.3-astra", "pass"), ("ictechgy", "not_run"), ("claude-opus-5-6", "not_run")):
            self.review(by, "claude-opus-5.6" if by != "claude-opus-5-6" else "ictechgy")
            self.assertEqual(self.look()[0], status, by)
            self.git("reset", "-q", "--hard", head)
        # who only committed it (a rebase, an applied patch) had a hand in it, and so has everybody who wrote after the review
        self.put("README.md", "ho\n")
        self.git("add", "-A")
        self.git("-c", "user.name=devin", "-c", "user.email=d@example.com", "commit", "-q", "-m", "x", "--author", "Some Body <1+writer@users.noreply.github.com>")
        self.review("devin", "claude")
        self.assertEqual(self.look()[0], "not_run")
        self.git("reset", "-q", "--hard", head)
        self.review("devin", "claude")
        self.assertEqual(self.look()[0], "pass")
        self.put("README.md", "hey\n")
        self.commit(by="devin")
        self.assertEqual(self.look()[0], "not_run")

    def test_an_approval_of_something_else_takes_no_word_back(self):
        """Each approval here counts for nothing, so it does not answer the one who asked for changes either."""
        before = self.git("rev-parse", "HEAD^{tree}")
        self.put("engine/src/master.py", "a = 3\n")
        self.commit()
        self.review("devin", verdict="changes")
        for tree in ("e" * 40, self.git("rev-parse", self.base + "^{tree}"), before, self.git("rev-parse", "HEAD")):       # nobody's, main's, an older one, a commit
            self.review("devin", tree=tree)
            self.assertEqual(self.look(), ("fail", "devin: 고치라고 함"), tree)
            self.review("astra")
            self.assertEqual((self.look()[0], self.verify(needs=needs())["verdict"]), ("fail", "FAIL"), tree)
        self.put("engine/src/master.py", "a = 4\n")
        self.commit()
        self.review("devin")
        self.assertEqual(self.look(), ("pass", "devin"))
        # what they turn down now is the words: the tree before them has the same sound, and is no answer all the same
        sound = self.git("rev-parse", "HEAD^{tree}")
        self.put("README.md", "ho\n")
        self.commit()
        self.review("devin", verdict="changes")
        self.review("devin", tree=sound)
        self.assertEqual(self.look(), ("fail", "devin: 고치라고 함"))

    def test_an_approval_that_was_out_of_date_takes_no_word_back(self):
        """devin turns the first sound down. astra approves the second one, and devin the first one after all, which nobody has now."""
        first = self.git("rev-parse", "HEAD^{tree}")
        self.review("devin", verdict="changes")
        self.put("engine/src/master.py", "a = 3\n")
        self.commit()
        self.review("astra")
        self.assertEqual(self.look(), ("fail", "devin: 고치라고 함"))
        self.review("devin", tree=first)
        self.assertEqual((self.look(), self.verify(needs=needs())["verdict"]), (("fail", "devin: 고치라고 함"), "FAIL"))
        second = self.git("rev-parse", "HEAD^{tree}")
        self.put("engine/tests/test_a.py", "")                                   # no file under review, and less than devin reads
        self.commit()
        self.review("devin", tree=second)
        self.assertEqual(self.look()[0], "fail")
        self.review("devin")
        self.assertEqual((self.look(), self.verify(needs=needs())["verdict"]), (("pass", "devin"), "DONE"))
        # what they said is fine now, and what came after that is somebody's to approve
        self.put("engine/src/master.py", "a = 4\n")
        self.commit()
        self.assertEqual(self.look(), ("not_run", "마지막 변경 전에 검토함"))
        self.review("astra")
        self.assertEqual(self.look(), ("pass", "astra"))
        # but not when it is the very sound they turned down
        self.put("engine/src/master.py", "a = 2\n")
        self.commit()
        self.review("astra")
        self.assertEqual(self.look(), ("fail", "devin: 고치라고 함"))
        self.review("devin")
        self.assertEqual(self.look()[0], "pass")

    def test_an_approval_from_before_a_file_nobody_reviews_changed(self):
        """devin turns the sound down, and then the window changes. No review is asked for that, but it is not what devin approves."""
        before = self.tree()
        self.review("devin", verdict="changes")
        for path, text in (("windows/View.cs", "class W {}\n"), ("app/View.swift", "struct W {}\n"), ("engine/src/lyrics.py", "a = 2\n"), ("README.md", "ho\n")):
            self.put(path, text)
            self.commit()
            self.review("devin", tree=before)
            self.assertEqual(self.ends(), ("fail", "devin: 고치라고 함", "FAIL", 1), path)
            self.review("astra")
            self.assertEqual(self.ends(), ("fail", "devin: 고치라고 함", "FAIL", 1), path)
            before = self.tree()
        self.review("devin")
        self.assertEqual(self.ends(), ("pass", "devin", "DONE", 0))

    def test_what_was_turned_down_is_here_again(self):
        """T1 is turned down by devin, T2 is approved by devin, and then T1 is back: astra's approval is not devin's."""
        start, tests = self.git("rev-parse", "HEAD"), FILES["engine/tests/test_a.py"]
        without = tests.replace("def test_two():\n    assert 2\n", "")
        no, yes = ("fail", "devin: 고치라고 함", "FAIL", 1), lambda who: ("pass", who, "DONE", 0)
        for path, bad, good, like_it in (
            ("engine/tests/test_a.py", without, tests, without + "def test_three():\n    assert 3\n"),       # a test is taken away, and again in another way
            ("engine/src/master.py", "a = 3\n", "a = 4\n", ""), ("windows/View.cs", "class Bad {}\n", "class Good {}\n", ""), ("README.md", "bad\n", "good\n", ""),
        ):
            self.git("reset", "-q", "--hard", start)
            self.put(path, bad)
            self.commit()
            first = self.tree()
            self.review("devin", verdict="changes")
            self.put(path, good)
            self.commit()
            self.review("devin")
            self.assertEqual(self.ends(), yes("devin"), path)
            fine = self.git("rev-parse", "HEAD")
            for again, beside in ((bad, ""), *([(bad, "a = 5\n"), (like_it, "")] if like_it else [])):
                self.git("reset", "-q", "--hard", fine)
                self.put(path, again)
                self.put("engine/src/lyrics.py", beside or FILES["engine/src/lyrics.py"])                 # with something else beside it, or without
                self.commit()
                self.assertEqual(self.tree() == first, not beside and again == bad)
                self.review("astra")
                self.assertEqual(self.ends(), no, (path, again, beside))
            self.review("devin")
            self.assertEqual(self.ends(), yes("devin"), path)
            # what is neither the one nor the other is astra's to approve
            self.git("reset", "-q", "--hard", fine)
            self.put(path, good + "\n")
            self.commit()
            self.review("astra")
            self.assertEqual(self.ends(), yes("astra"), path)

    def script(self, path: str, mode: str, text: str) -> str:
        """A commit with the script and whether it may run (+x, -x), and its tree. The index says who may: Windows has no such bit."""
        self.git("config", "core.fileMode", "false")
        self.put(path, text)
        self.git("add", path)
        self.git("update-index", f"--chmod={mode}", path)
        self.commit()
        self.assertEqual(self.git("ls-tree", "HEAD", path).split()[0], {"+x": "100755", "-x": "100644"}[mode])
        return self.git("rev-parse", "HEAD^{tree}")

    def test_a_script_that_is_back_and_may_run_now(self):
        """devin turns a script down, approves another one that may run, and then the first one is back, which may run too."""
        path, out = "scripts/package-dmg.sh", self.evidence / "receipt.json"

        def released() -> int:
            with mock.patch.object(h, "ROOT", self.root), contextlib.redirect_stdout(io.StringIO()):
                return h.main(["verify-done", "--stage", "release", "--platform", "mac", "--base", self.base, "--receipt-out", str(out)])
        for good, last, came, code in (
            ("VERSION=0.1.1\n", "VERSION=0.0.9\n", ("fail", "devin: 고치라고 함", "FAIL", 1), 1),
            ("VERSION=0.0.9\n", "VERSION=0.0.9\n", ("pass", "astra", "DONE", 0), 0),       # only the mode was wrong, and it is right since
        ):
            self.git("reset", "-q", "--hard", self.base)
            self.script(path, "-x", "VERSION=0.0.9\n")
            self.review("devin", verdict="changes")
            self.assertEqual((self.ends()[2:], released()), (("FAIL", 1), 1))
            self.script(path, "+x", good)
            self.review("devin")
            self.assertEqual((self.ends(), released()), (("pass", "devin", "DONE", 0), 0))
            self.script(path, "+x", last)
            self.review("astra")
            self.assertEqual((self.ends(), released()), (came, code), good)
            self.assertEqual(json.loads(out.read_text(encoding="utf-8"))["verdict"], {0: "READY", 1: "FAIL"}[code])

    def test_the_content_of_a_file_and_its_mode_are_two_things(self):
        path = "scripts/package-dmg.sh"
        trees = {"none": self.tree(), **{f"{mode} {text}": self.script(path, mode, f"{text}\n") for text in ("bad", "good", "other") for mode in ("-x", "+x")}}
        for no, fine, here, back in (
            ("-x bad", "+x good", "+x bad", True), ("+x bad", "-x good", "-x bad", True),      # the content is back, with the mode of the approved one
            ("-x bad", "+x good", "-x bad", True), ("-x bad", "-x good", "-x bad", True), ("-x bad", "-x good", "+x bad", True),
            ("-x bad", "+x bad", "+x bad", False), ("-x bad", "+x bad", "+x other", False),    # only the mode was put right, and it stays
            ("-x bad", "+x bad", "-x bad", True), ("-x bad", "+x bad", "-x other", True), ("-x bad", "+x good", "-x other", True),       # and here it does not
            ("-x bad", "-x good", "-x other", False), ("-x bad", "+x good", "+x other", False), ("-x bad", "+x good", "+x good", False),
            ("-x bad", "none", "+x bad", True), ("-x bad", "none", "-x other", False), ("none", "-x good", "none", True), ("none", "-x good", "+x other", False),
            ("-x bad", "-x bad", "-x bad", False),                                             # they thought better of it
        ):
            self.assertIs(c.is_back(trees[no], trees[fine], types.SimpleNamespace(tree=trees[here], root=self.root)), back, (no, fine, here))

    def test_everything_they_ever_turned_down_counts(self):
        self.put("engine/src/master.py", "a = 3\n")
        self.commit()
        self.review("devin", verdict="changes")
        self.put("engine/src/master.py", "a = 4\n")
        self.put("windows/View.cs", "class Bad {}\n")
        self.commit()
        self.review("devin", tree="e" * 40, verdict="changes")                   # of a tree from before a rebase: it is said of what is there then
        self.put("windows/View.cs", "class Good {}\n")
        self.commit()
        self.review("devin")
        fine = self.git("rev-parse", "HEAD")
        self.assertEqual(self.look(), ("pass", "devin"))
        no = ("fail", "devin: 고치라고 함")
        for path, text, came in (("engine/src/master.py", "a = 3\n", no), ("windows/View.cs", "class Bad {}\n", no), ("windows/View.cs", "class Other {}\n", ("pass", "astra"))):
            self.git("reset", "-q", "--hard", fine)
            self.put(path, text)
            self.commit()
            self.review("astra")
            self.assertEqual(self.look(), came, (path, text))

    def test_one_who_asked_for_changes_and_then_wrote_some(self):
        self.review("devin", verdict="changes")
        self.put("README.md", "ho\n")
        self.commit("Words", "Co-authored-by: Devin <devin@example.com>")
        self.assertEqual(self.look(), ("fail", "devin: 고치라고 함"))             # it does not go away by itself
        for by, tree in (("astra", "e" * 40), ("astra", ""), ("some-model", "")):    # nor by anybody else's word
            self.review(by, tree=tree)
            self.assertEqual((self.look(), self.verify(needs=needs())["verdict"]), (("fail", "devin: 고치라고 함"), "FAIL"), by)
        self.git("reset", "-q", "--hard", "HEAD~3")
        self.review("devin")                                                     # they take it back, and approve nothing: some of it is theirs now
        self.assertEqual((self.look(), self.verify(needs=needs())["verdict"]), (("not_run", "쓴 쪽이 스스로 검토함"), "INCOMPLETE"))
        self.review("astra")
        self.assertEqual((self.look(), self.verify(needs=needs())["verdict"]), (("pass", "astra"), "DONE"))
        self.review("devin", verdict="changes")                                  # who wrote some of it is still heard
        self.review("astra")
        self.assertEqual(self.look()[0], "fail")

    def test_somebody_nobody_asked_is_heard(self):
        self.git("reset", "-q", "--hard", self.base)
        self.put("README.md", "ho\n")
        self.commit()
        self.assertEqual(self.verify(needs=needs())["verdict"], "DONE")
        self.review("devin", verdict="changes")
        receipt = self.verify(needs=needs())
        self.assertEqual((receipt["verdict"], receipt["exit_code"], self.of(receipt, "review")["why"]), ("FAIL", 1, "devin: 고치라고 함"))
        self.review("devin")
        self.assertEqual(self.verify(needs=needs())["verdict"], "DONE")

    def test_a_reviewer_who_wants_changes_has_to_come_back(self):
        self.review("devin", verdict="changes")
        self.assertEqual(self.look()[0], "fail")
        self.assertEqual(self.verify(needs=needs())["verdict"], "FAIL")
        self.review("astra")                                                     # somebody else's approval does not answer it
        self.assertEqual(self.look()[0], "fail")
        self.review("devin")
        self.assertEqual(self.look()[0], "pass")

    def test_a_review_is_of_the_files_it_read(self):
        self.review()
        self.put("README.md", "ho\n")
        self.commit()
        self.assertEqual(self.look()[0], "pass")
        self.put("engine/src/master.py", "a = 3\n")
        self.commit()
        self.assertEqual(self.look(), ("not_run", "마지막 변경 전에 검토함"))
        self.review()
        self.assertEqual(self.look()[0], "pass")
        self.put("engine/tests/test_a.py", "")                                   # no file under review, and less than was read
        self.commit()
        self.assertEqual(self.look(), ("not_run", "검토한 뒤에 또 약해짐"))
        self.git("reset", "-q", "--hard", self.base)
        self.put("engine/src/master.py", "a = 4\n")
        self.commit()
        for tree in ("e" * 40, self.git("rev-parse", self.base + "^{tree}")):    # a tree nobody has, and the one before the change
            self.review(tree=tree)
            self.assertEqual(self.look(), ("not_run", f"이 변경에 없는 트리를 검토함 ({tree[:12]})"))

    def test_a_line_that_cannot_be_read_is_said(self):
        self.commit("x", "Reviewed-Tree: abc approve by=devin author=writer")
        self.assertEqual(self.look()[0], "not_run")
        self.assertIn("못 읽는 검토 줄", self.look()[1])

    def test_a_record_counts_on_the_computer_it_is_on(self):
        with mock.patch.object(h, "ROOT", self.root), contextlib.redirect_stdout(io.StringIO()) as said:
            with self.assertRaises(SystemExit):
                h.main(["review", "--verdict", "approve", "--by", "claude-opus-5.6", "--author", "Claude-Opus-5.6", "--evidence-dir", str(self.evidence)])
            self.assertEqual(h.main(["review", "--verdict", "approve", "--by", "devin", "--author", "writer", "--evidence-dir", str(self.evidence)]), 0)
        line = said.getvalue().splitlines()[-1]
        self.assertEqual(line, f"Reviewed-Tree: {self.tree()} approve by=devin author=writer")
        self.assertEqual(self.of(self.verify(), "review")["why"], "devin")
        self.assertEqual(self.look()[0], "not_run")                               # and not in CI, until it is in a message
        self.commit("x", line)
        self.assertEqual(self.look()[0], "pass")

    def test_records_and_commits_are_read_in_the_order_they_were_made(self):
        def left(by: str, verdict: str, made: str, tree: str = "") -> None:
            record = {"kind": "review", "tree": tree or self.tree(), "verdict": verdict, "reviewer": by, "author": "claude", "made": made}
            (self.evidence / f"review-{by}-{made[:4]}.json").write_text(json.dumps(record), encoding="utf-8")

        def look() -> str:
            return self.of(self.verify(), "review")["status"]
        self.put("engine/src/master.py", "a = 5\n")
        left("devin", "changes", "2001-01-01T00:00:00Z")                         # of what was in no commit yet
        self.assertEqual(look(), "fail")
        self.put("engine/src/master.py", "a = 6\n")
        self.commit()
        left("devin", "approve", "2002-01-01T00:00:00Z", "e" * 40)
        self.assertEqual(look(), "fail")
        self.review("devin")
        self.assertEqual(look(), "pass")
        left("writer", "approve", "2999-01-01T00:00:00Z")
        self.assertEqual(look(), "pass")
        left("astra", "changes", "2999-01-01T00:00:00Z")
        self.assertEqual(look(), "fail")


class Owner(Repository):
    def setUp(self):
        super().setUp()
        self.put("windows/View.cs", "class W {}\n")
        self.commit()

    def state(self, gate: str = "eyes", **more) -> tuple:
        row = self.of(self.verify(**more), gate)
        return row["status"], row["why"]

    def refused(self, *records: dict) -> str:
        return " ".join(c.check_acks(list(records), c.Rules(POLICY)))

    def test_an_ack_lasts_until_the_file_changes(self):
        self.assertEqual(self.state(), ("NEEDS_OWNER_ACK", "아직 확인 전"))
        self.acks(c.ack("eyes", "looked at both themes", self.tree(), TODAY))
        self.assertEqual(self.state(), ("ACKED", "looked at both themes"))
        self.put("engine/src/lyrics.py", "a = 2\n")
        self.assertEqual(self.state()[0], "ACKED")
        self.put("windows/View.cs", "class X {}\n")
        self.assertEqual(self.state(), ("NEEDS_OWNER_ACK", "확인한 뒤에 바뀜"))

    def test_a_waiver_runs_out_and_breaks_nothing(self):
        self.acks(c.waiver("eyes", "on Friday", 3, TODAY))
        self.commit()
        self.assertEqual(self.state(needs=needs()), ("WAIVED", "2026-12-26까지: on Friday"))
        self.assertEqual(self.state(needs=needs(), today=datetime.date(2026, 12, 26))[0], "WAIVED")
        late = self.verify(needs=needs(), today=datetime.date(2026, 12, 27))
        self.assertEqual((self.of(late, "eyes")["status"], self.of(late, "eyes")["why"]), ("NEEDS_OWNER_ACK", "2026-12-26에 미룬 기한이 끝남"))
        self.assertEqual(late["verdict"], "DONE")                                 # the calendar stops nobody's work
        self.assertEqual(self.refused(c.waiver("eyes", "x", 3, datetime.date(2020, 1, 1))), "")

    def test_a_waiver_of_a_day_to_come(self):
        later = c.waiver("eyes", "next year", 14, datetime.date(2027, 6, 1))
        self.acks(later)
        self.commit()
        self.assertEqual(self.state(needs=needs()), ("NEEDS_OWNER_ACK", "acks.json이 규칙에 안 맞음"))
        self.assertEqual(c.open_waivers([later], TODAY), [])
        self.assertEqual(c.open_waivers([later], datetime.date(2027, 6, 1)), [later])
        self.assertIn("made on 2027-06-01, and today is 2026-12-23", " ".join(c.check_acks([later], c.Rules(POLICY), TODAY)))
        self.assertEqual(c.check_acks([c.waiver("eyes", "x", 3, TODAY)], c.Rules(POLICY), TODAY), [])
        ahead = c.ack("eyes", "looked", self.tree(), TODAY + datetime.timedelta(days=1))
        self.assertTrue(c.check_acks([ahead], c.Rules(POLICY), TODAY))

    def test_an_ack_written_by_hand_has_no_result(self):
        """tier0 says so by itself, before anybody asks what the record is good for."""
        bare = c.ack("win-live-qa", "it ran", "a" * 40, TODAY)
        proof = c.proof_of("win-live-qa", "qa-result.json", "b" * 64, result_of("c" * 40))
        self.assertEqual(self.refused({**bare, "proof": proof}), "")
        for wrong in ({}, {"file": "qa-result.json", "commit": "c" * 40}, {**proof, "qa_sha256": "0" * 64}, {**proof, "gui_passed": 0}, {**proof, "gui_failed": 1}, {**proof, "gui_status": "PARTIAL"}, "qa-result.json"):
            self.assertIn("win-live-qa is answered with a result that passed", self.refused({**bare, "proof": wrong}), wrong)
        self.assertIn("win-live-qa is answered with a result that passed", self.refused(bare))
        gpu = c.proof_of("win-gpu-stems", "qa-result.json", "b" * 64, result_of("c" * 40))
        self.assertTrue(c.is_proof("win-gpu-stems", gpu) and not c.is_proof("win-gpu-stems", proof))        # the window's pass says nothing of the GPU
        self.assertFalse(c.is_proof("win-gpu-stems", {**gpu, "gpu_bench_status": "SKIPPED"}) or c.is_proof("win-gpu-stems", {**gpu, "gui_failed": 1}))
        self.assertEqual(self.refused(c.ack("eyes", "looked", "a" * 40, TODAY)), "")

    def test_only_the_newest_word_counts(self):
        """A short renewal that ran out does not bring back the long one before it."""
        long, short = c.waiver("eyes", "long", 14, TODAY), c.waiver("eyes", "short", 1, TODAY + datetime.timedelta(days=1))
        self.acks(long, short)
        self.commit()
        for day, state in ((2, "WAIVED"), (3, "NEEDS_OWNER_ACK"), (10, "NEEDS_OWNER_ACK")):
            today = TODAY + datetime.timedelta(days=day)
            self.assertEqual((self.state(needs=needs(), today=today)[0], bool(c.open_waivers([long, short], today))), (state, state == "WAIVED"), day)
        self.assertEqual(self.state(needs=needs(), today=TODAY + datetime.timedelta(days=3))[1], "2026-12-25에 미룬 기한이 끝남")

    def test_a_hard_gate_has_no_waiver(self):
        for gate in ("engine-tests.mac", "review", "tier0"):
            self.assertIn("nothing waives it", self.refused(c.waiver(gate, "please", 1, TODAY)))
            self.assertIn("nothing waives it", self.refused(c.ack(gate, "please", "a" * 40, TODAY)))
            with mock.patch.object(h, "ROOT", self.root), contextlib.redirect_stdout(io.StringIO()), self.assertRaises(SystemExit) as stopped:
                h.main(["waive", gate, "--reason", "please", "--days", "1", "--base", self.base])
            self.assertIn(f"{gate} is hard", str(stopped.exception.code))
        self.acks(c.waiver("engine-tests.mac", "written by hand", 14, TODAY), c.waiver("eyes", "x", 3, TODAY))
        self.put("engine/src/lyrics.py", "a = 2\n")
        self.assertEqual(self.of(self.verify(), "engine-tests.mac")["status"], "not_run")
        self.assertEqual(self.state()[0], "NEEDS_OWNER_ACK")                      # and one bad record makes all of them say nothing

    def test_how_long_how_often_and_how_many(self):
        one, two = c.waiver("eyes", "x", 14, TODAY), c.waiver("eyes", "x", 14, TODAY + datetime.timedelta(days=15))
        three = c.waiver("eyes", "x", 14, TODAY + datetime.timedelta(days=30))
        self.assertEqual(self.refused(one, two), "")
        self.assertIn("put off 2 times already", self.refused(one, two, three))
        self.assertEqual(self.refused(one, two, c.ack("eyes", "looked", "a" * 40, TODAY + datetime.timedelta(days=29)), three), "")
        for days in (0, 15, -1):
            self.assertIn("lasts 1 to 14 days", self.refused(c.waiver("eyes", "x", days, TODAY)))
        self.assertIn("2 waivers were open already", self.refused(one, c.waiver("listening", "x", 3, TODAY), c.waiver("win-live-qa", "x", 3, TODAY)))
        self.assertEqual(self.refused(one, c.waiver("listening", "x", 3, TODAY), c.waiver("win-live-qa", "x", 3, TODAY + datetime.timedelta(days=4))), "")
        for record, words in ((c.waiver("eyes", " ", 3, TODAY), "why"), (c.waiver("rules-read", "x", 3, TODAY), "is a warning"), (c.waiver("nothing", "x", 3, TODAY), "no such gate"),
                              ({"gate": "eyes", "what": "ack", "made": "2026-12-23", "note": "x"}, "of a tree"), ({"gate": "eyes"}, "not a record"), ("x", "not a record")):
            self.assertIn(words, self.refused(record), record)
        self.assertIn("added at the end", self.refused(two, one))

    def test_putting_it_off_again_is_shown(self):
        first = c.waiver("eyes", "x", 1, TODAY - datetime.timedelta(days=5))
        self.acks(first)
        with mock.patch.object(h, "ROOT", self.root), mock.patch.object(c, "today_utc", lambda: TODAY), contextlib.redirect_stdout(io.StringIO()) as said:
            self.assertEqual(h.main(["waive", "eyes", "--reason", "the PC is off", "--days", "3", "--base", self.base]), 0)
        self.assertIn("put off 2 times", said.getvalue())
        acks = json.loads((self.root / c.ACKS).read_text(encoding="utf-8"))["acks"]
        self.assertEqual(acks, [first, c.waiver("eyes", "the PC is off", 3, TODAY)])
        receipt = self.verify()
        self.assertEqual((self.of(receipt, "eyes")["status"], self.of(receipt, "waived-again")["status"]), ("WAIVED", "WARN"))

    def test_an_ack_is_of_a_commit_and_of_a_run_that_passed(self):
        commit = self.git("rev-parse", "HEAD")
        good = result_of(commit)
        for gate in ("win-live-qa", "win-gpu-stems"):
            self.assertEqual(c.live_qa_problems(gate, good), [])
            for key, values in {"gui_status": ("PARTIAL", None), "exit_code": (1, None, False), "crash_log_lines": (2, None), "git_dirty": (True, None), "git_commit": (None, "HEAD"), "kind": ("evidence", None),
                                "gui_passed": ([], None, 12, [None], [""], [" "], [7], ["1. It opens", None], ["1. It opens", ""]), "gui_failed": (["3. It saves"], None, 0), "gui_skipped": (["mic"], [None], None, 0),
                                "gui_missing": (["4b"], None), "exe_sha256": (None, "0" * 64, ""), "app_sha256": (None, "0" * 64)}.items():
                for value in values:
                    self.assertTrue(c.live_qa_problems(gate, {**good, key: value}), (gate, key, value))
                self.assertTrue(c.live_qa_problems(gate, {k: v for k, v in good.items() if k != key}), (gate, key))
        self.assertEqual(c.live_qa_problems("win-gpu-stems", {**good, "gpu_bench_status": "SKIPPED"}), ["gpu_bench_status is SKIPPED"])
        self.assertEqual((c.live_qa_problems("win-live-qa", {**good, "gpu_bench_status": "SKIPPED"}), len(c.live_qa_problems("win-live-qa", [good]))), ([], 1))
        file = self.evidence / "qa-result.json"

        def ack(*more: str) -> str:
            with mock.patch.object(h, "ROOT", self.root), mock.patch.object(c, "today_utc", lambda: TODAY), contextlib.redirect_stdout(io.StringIO()):
                try:
                    return str(h.main(["ack", *more, "--note", "ran it", "--base", self.base]))
                except SystemExit as stopped:
                    return str(stopped.code)
        self.assertIn("qa-result.json", ack("win-live-qa"))
        file.write_text(json.dumps({**good, "gui_status": "PARTIAL"}), encoding="utf-8")
        self.assertIn("gui_status is PARTIAL", ack("win-live-qa", "--file", str(file)))
        # it says PASS over a step that failed and one that never came, or is of a tree and not of a commit
        for more, why in (({"gui_failed": ["3. It saves"], "gui_missing": ["4b"], "gui_passed": []}, "gui_failed is"), ({"gui_passed": [None]}, "one without a name"), ({"gui_skipped": ["mic"]}, 'gui_skipped is ["mic"]'), ({"git_commit": self.git("rev-parse", "HEAD^{tree}")}, "no commit of this repository"), ({"git_commit": "c" * 40}, "no commit of this repository")):
            file.write_text(json.dumps({**good, **more}), encoding="utf-8")
            self.assertIn(why, ack("win-live-qa", "--file", str(file)))
        self.assertEqual(json.loads((self.root / c.ACKS).read_text(encoding="utf-8"))["acks"], [])
        file.write_text(json.dumps({**good, "git_commit": self.base}), encoding="utf-8")
        self.assertIn("have changed since", ack("win-live-qa", "--file", str(file)))
        file.write_text(json.dumps(good), encoding="utf-8")
        self.assertEqual(ack("win-live-qa", "--file", str(file)), "0")
        self.assertEqual(ack("eyes"), "0")                                        # acks.json itself may be ahead of the commit
        self.assertEqual((self.state("win-live-qa")[0], self.state()[0]), ("ACKED", "ACKED"))
        proof = json.loads((self.root / c.ACKS).read_text(encoding="utf-8"))["acks"][0]["proof"]
        self.assertEqual(proof, {"file": "qa-result.json", "qa_sha256": h.sha256(file), "commit": commit, "exe_sha256": "d" * 64, "app_sha256": "e" * 64, "gui_status": "PASS",
                                 "gui_passed": 2, "gui_failed": 0, "gui_skipped": 0, "gui_missing": 0, "gui_step_ids": ["1", "2"], "crash_log_lines": 0})         # and nothing of the PC: the file is public
        self.put("README.md", "ho\n")
        self.assertIn("commit first: README.md", ack("eyes"))


class Release(Repository):
    def test_the_owners_checks_since_the_last_release(self):
        self.git("tag", "v0.1.0")
        self.put("engine/src/master.py", "a = 2\n")
        self.commit()
        self.review()
        self.put("README.md", "ho\n")                                             # the last push touched only words
        head = self.commit()
        receipt = self.verify(base="v0.1.0", stage="release")
        self.assertEqual((receipt["verdict"], receipt["exit_code"]), ("INCOMPLETE", 3))
        self.assertEqual({r["gate"]: r["status"] for r in receipt["hard"]}, {"review": "pass", "listening": "not_run"})
        self.assertSays(receipt["open"], "completion 체크가 말함")
        self.acks(c.waiver("listening", "no time", 3, TODAY))
        self.assertEqual(self.of(self.verify(base="v0.1.0", stage="release"), "listening"), {"gate": "listening", "status": "not_run", "why": "미룬 것은 출시에서 안 받음"})
        self.acks(c.ack("listening", "three made-up songs", self.tree(), TODAY))
        self.assertEqual((self.verify(base="v0.1.0", stage="release")["verdict"], self.verify(base="v0.1.0", stage="release")["exit_code"]), ("READY", 0))
        # a release of nothing: nobody was asked, and that is no answer
        empty = self.verify(base="HEAD", stage="release", change=c.Change(self.root, c.start_of(self.commit(), self.root)))
        self.assertEqual((empty["verdict"], empty["exit_code"], [(r["gate"], r["status"]) for r in empty["hard"]]), ("INCOMPLETE", 3, [("base", "not_run")]))
        self.assertNotEqual(head, empty["git_head"])

    def test_a_mac_release_needs_updated_and_freshly_acked_release_notes(self):
        v020_notes = '''enum ReleaseNotesCatalog {
    static let baselineVersion = "0.1.0"
    static let latestNotesVersion = "0.2.0"
    static func catalogEntries() -> [ReleaseNoteEntry] {
        let v020 = ReleaseNoteEntry(
            version: "0.2.0",
            summary: String(localized: "v0.2.0 summary"),
            items: [
                ReleaseNoteItem(id: "a", symbol: "sparkles", title: String(localized: "A"), detail: String(localized: "desc A")),
                ReleaseNoteItem(id: "b", symbol: "timer", title: String(localized: "B"), detail: String(localized: "desc B")),
                ReleaseNoteItem(id: "c", symbol: "bolt", title: String(localized: "C"), detail: String(localized: "desc C")),
            ]
        )
        let v010 = ReleaseNoteEntry(
            version: "0.1.0",
            summary: String(localized: "v0.1.0 summary"),
            items: [
                ReleaseNoteItem(id: "v010-a", symbol: "waveform", title: String(localized: "Base"), detail: String(localized: "desc base")),
            ]
        )
        return [v020, v010]
    }
}
'''
        v030_notes = v020_notes.replace(
            'latestNotesVersion = "0.2.0"', 'latestNotesVersion = "0.3.0"', 1
        ).replace(
            '        let v020 = ReleaseNoteEntry(',
            '''        let v030 = ReleaseNoteEntry(
            version: "0.3.0",
            summary: String(localized: "v0.3.0 summary"),
            items: [
                ReleaseNoteItem(id: "d", symbol: "sparkles", title: String(localized: "D"), detail: String(localized: "desc D")),
                ReleaseNoteItem(id: "e", symbol: "timer", title: String(localized: "E"), detail: String(localized: "desc E")),
                ReleaseNoteItem(id: "f", symbol: "bolt", title: String(localized: "F"), detail: String(localized: "desc F")),
            ]
        )
        let v020 = ReleaseNoteEntry(''',
            1,
        ).replace('return [v020, v010]', 'return [v030, v020, v010]', 1)

        self.policy(lambda p: (
            p["classes"].update({"mac-release-notes": {"paths": ["app/**", "engine/**"], "hard": [], "soft": ["release-notes.mac"]}}),
            p["gates"].update({"release-notes.mac": {"kind": "soft", "level": "OWNER_ACK", "at_release": "hard", "platform": "mac", "why_not_hard": "x"}}),
        ))
        self.put(c.RELEASE_NOTES_MAC, v020_notes)
        self.put("app/translations.py", "T = {}\n")
        self.commit()
        self.git("tag", "v0.1.0")
        self.put("app/View.swift", "struct V { var changed = true }\n")
        self.commit()

        # Normal done and Windows release are not blocked by missing Mac release notes.
        done = self.verify(base="v0.1.0")
        self.assertEqual(done["verdict"], "READY")
        self.assertEqual(self.of(done, "release-notes.mac")["status"], "NEEDS_OWNER_ACK")
        win_rel = self.verify(change=c.Change(self.root, c.start_of("v0.1.0", self.root), "windows"), stage="release")
        self.assertEqual(win_rel["verdict"], "READY")

        # Even with an owner ack, Mac release fails until ReleaseNotesSheet.swift changes.
        self.acks(
            c.ack("eyes.mac", "looked", self.tree(), TODAY),
            c.ack("release-notes.mac", "acked too early", self.tree(), TODAY),
        )
        mac_missing = self.verify(change=c.Change(self.root, c.start_of("v0.1.0", self.root), "mac"), stage="release")
        self.assertEqual(mac_missing["verdict"], "FAIL")
        self.assertEqual(self.of(mac_missing, "release-notes.mac")["status"], "fail")

        # A comment-only edit still fails even with fresh ACKs.
        self.put(c.RELEASE_NOTES_MAC, v020_notes + '// version: "0.3.0", latestNotesVersion = "0.3.0"\n')
        self.commit()
        self.acks(
            c.ack("eyes.mac", "looked", self.tree(), TODAY),
            c.ack("release-notes.mac", "acked comment only", self.tree(), TODAY),
        )
        mac_comment = self.verify(change=c.Change(self.root, c.start_of("v0.1.0", self.root), "mac"), stage="release")
        self.assertEqual(mac_comment["verdict"], "FAIL")
        self.assertEqual(self.of(mac_comment, "release-notes.mac")["status"], "fail")

        # Update the real Swift catalog and ack both gates on that tree.
        self.put(c.RELEASE_NOTES_MAC, v030_notes)
        self.commit()
        self.acks(
            c.ack("eyes.mac", "looked", self.tree(), TODAY),
            c.ack("release-notes.mac", "checked notes", self.tree(), TODAY),
        )
        self.assertEqual(self.verify(change=c.Change(self.root, c.start_of("v0.1.0", self.root), "mac"), stage="release")["verdict"], "READY")

        # Any later translation edit makes release-notes.mac stale until re-acked.
        self.put("app/translations.py", "T = {'k': ('en', 'ja', 'zh')}\n")
        self.commit()
        mac_stale = self.verify(change=c.Change(self.root, c.start_of("v0.1.0", self.root), "mac"), stage="release")
        self.assertEqual(mac_stale["verdict"], "INCOMPLETE")
        self.assertEqual(self.of(mac_stale, "release-notes.mac"), {"gate": "release-notes.mac", "status": "not_run", "why": "확인한 뒤에 바뀜"})

        # Re-acking the final tree unblocks the Mac release.
        self.acks(
            c.ack("eyes.mac", "looked", self.tree(), TODAY),
            c.ack("release-notes.mac", "re-checked notes", self.tree(), TODAY),
        )
        self.assertEqual(self.verify(change=c.Change(self.root, c.start_of("v0.1.0", self.root), "mac"), stage="release")["verdict"], "READY")

    def test_a_release_says_since_when(self):
        """origin/main is the commit that is released, as it is on the day: without --base there would be nothing to look at."""
        self.put("engine/src/master.py", "a = 2\n")
        self.git("update-ref", "refs/remotes/origin/main", self.commit())
        out = self.evidence / "receipt.json"

        def run(*more: str) -> tuple:
            with mock.patch.object(h, "ROOT", self.root), contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()) as said:
                try:
                    return h.main(["verify-done", "--stage", "release", *more, "--receipt-out", str(out)]), said.getvalue()
                except SystemExit as stopped:
                    return stopped.code, said.getvalue()
        for more in ((), ("--platform", "mac"), ("--platform", "windows"), ("--base", ""), ("--base", " "), ("--base", "auto")):
            code, said = run(*more)
            self.assertEqual((code, out.exists()), (2, False), more)
            self.assertIn("--stage release needs --base, the commit of the last release", said)
        self.assertEqual(run("--base", "origin/main")[0], 3)                      # said, and of nothing
        self.assertEqual(run("--base", self.base)[0], 3)
        self.assertEqual({r["gate"] for r in json.loads(out.read_text(encoding="utf-8"))["hard"]}, {"review", "listening"})

    def test_the_first_release_is_of_everything(self):
        self.assertEqual({r["gate"] for r in self.verify(base=c.EMPTY_TREE, stage="release")["hard"]}, {"review", "listening", "eyes", "eyes.mac", "win-live-qa"})

    def asked(self, platform: str) -> set:
        """What a release of a platform waits for."""
        receipt = self.verify(change=c.Change(self.root, c.start_of("v0.1.0", self.root), platform), stage="release")
        self.assertEqual((receipt["platform"], receipt["stage"]), (platform, "release"))
        return {r["gate"] for r in receipt["hard"]}

    def test_a_platform_is_released_without_the_other_ones_checks(self):
        self.git("tag", "v0.1.0")
        for path, text, mac, windows in (
            ("windows/View.cs", "class W {}\n", set(), {"eyes", "win-live-qa"}), ("app/View.swift", "struct W {}\n", {"eyes.mac"}, set()),
            ("engine/src/master.py", "a = 2\n", {"review", "listening"}, {"review", "listening"}), ("engine/src/lyrics.py", "a = 2\n", set(), set()),
        ):
            self.put(path, text)
            self.assertEqual((self.asked("mac"), self.asked("windows"), self.asked("all")), (mac, windows, mac | windows), path)
            self.git("checkout", "-q", "--", path)
        self.put("windows/View.cs", "class W {}\n")                              # done is done on both: only a release has a platform
        self.assertEqual(self.of(self.verify(), "eyes")["status"], "NEEDS_OWNER_ACK")
        change = c.Change(self.root, c.start_of("v0.1.0", self.root), "mac")
        receipt = c.verify(change, stage="release", today=TODAY)
        self.assertSays(receipt["open"], "platform: mac 출시만 봄")
        self.assertIn("출시: Mac", render.text(receipt).splitlines()[0])
        self.assertIn("출시: Mac, Windows", render.markdown(self.verify(base="v0.1.0", stage="release")))
        with mock.patch.object(h, "ROOT", self.root), contextlib.redirect_stdout(io.StringIO()) as said:
            out = self.evidence / "receipt.json"
            self.assertEqual(h.main(["verify-done", "--stage", "release", "--platform", "mac", "--base", "v0.1.0", "--receipt-out", str(out)]), 0)
            self.assertEqual(json.loads(out.read_text(encoding="utf-8"))["platform"], "mac")
            self.assertEqual(h.main(["verify-done", "--stage", "release", "--platform", "windows", "--base", "v0.1.0", "--receipt-out", str(out)]), 3)
            self.assertEqual(h.main(["verify-done", "--stage", "release", "--base", "v0.1.0", "--receipt-out", str(out)]), 3)      # both, unless said otherwise
            self.assertEqual(h.main(["verify-done", "--platform", "mac", "--base", "v0.1.0", "--receipt-out", str(out)]), 1)
        self.assertIn("--platform goes with --stage release", said.getvalue())

    def test_the_last_release_of_a_platform(self):
        """A release of the Mac app alone did not ask for the Windows checks: the next Windows release does."""
        at = {}
        for tag in ("v0.1.0", "v0.2.0", "v0.3.0", "v0.4.0"):
            at[tag] = self.git("rev-parse", "HEAD")
            self.commit()
        size = {"state": "uploaded", "size": 9}
        rows = [{"tag_name": "v0.1.0", "published_at": "2026-01-01T00:00:00Z", "assets": [{"name": "AfterTake-0.1.0-arm64.dmg", **size}, {"name": "AfterTake-0.1.0-win-x64-setup.exe", **size}]},
                {"tag_name": "v0.2.0", "published_at": "2026-02-01T00:00:00Z", "assets": [{"name": "AfterTake-0.2.0-arm64.dmg", "size": 9}, {"name": "ffmpeg-8.1.4.tar.xz", **size}]},
                {"tag_name": "v0.3.0", "published_at": None, "draft": True, "assets": [{"name": "AfterTake-win-x64.zip", **size}]},
                # an upload that broke off: GitHub keeps its name
                {"tag_name": "v0.4.0", "published_at": "2026-04-01T00:00:00Z", "assets": [{"name": "AfterTake-win-x64.zip", "state": "starter", "size": 0}, {"name": "AfterTake-0.4.0-arm64.dmg", "state": "uploaded", "size": 0},
                                                                                        {"name": "AfterTake-0.4.0-win-x64-setup.exe", "state": "starter", "size": 9}]}]
        asked: list = []

        def ask(path: str) -> object:
            asked.append(path)
            return rows if "/releases?" in path else {"sha": at[path.rsplit("/", 1)[1]]}
        last = lambda platform, tag="", ask=ask: c.previous_release(self.root, "o/n", platform, tag, ask)
        self.assertEqual({p: c.published(p, "o/n", ask) for p in ("mac", "windows")}, {"mac": ["v0.2.0", "v0.1.0"], "windows": ["v0.1.0"]})
        asked.clear()
        self.assertEqual((last("mac"), asked), (at["v0.2.0"], ["repos/o/n/releases?per_page=100&page=1", "repos/o/n/commits/tags/v0.2.0"]))
        self.assertEqual((last("windows"), last("all"), last("mac", "v0.2.0"), last("windows", "v0.1.0")), (at["v0.1.0"], at["v0.1.0"], at["v0.1.0"], c.EMPTY_TREE))
        self.assertEqual((last("all", "v0.2.0"), last("all", "v0.1.0")), (at["v0.1.0"], c.EMPTY_TREE))      # the one being made is not the last one of either
        # What this clone calls v0.1.0 is somewhere else, after the sound that nobody listened to: GitHub's is asked, and is said by its commit
        self.put("engine/src/master.py", "a = 2\n")
        self.git("tag", "v0.1.0", self.commit())
        self.git("tag", "v0.9.0")
        self.put("README.md", "ho\n")
        self.commit()
        self.assertEqual(last("windows"), at["v0.1.0"])
        self.assertEqual({r["gate"] for r in self.verify(base=last("windows"), stage="release")["hard"]}, {"review", "listening"})
        # the commit that is released now, one that is no part of it, and one this clone has never seen: the one before counts
        aside, here = self.git("commit-tree", "HEAD^{tree}", "-m", "aside"), self.git("rev-parse", "HEAD")
        for other in (here, aside, "c" * 40, self.git("rev-parse", "HEAD^{tree}")):
            self.assertEqual(last("mac", ask=lambda path: rows if "/releases?" in path else {"sha": other if path.endswith("v0.2.0") else at["v0.1.0"]}), at["v0.1.0"], other)
        for other in (None, "", "v0.2.0", at["v0.2.0"][:12]):
            with self.assertRaises(LookupError):
                last("mac", ask=lambda path: rows if "/releases?" in path else {"sha": other})
        pages = {"1": [{"tag_name": f"v0.0.{n}", "assets": []} for n in range(100)], "2": rows}
        self.assertEqual(c.published("windows", "o/n", lambda path: pages[path.rsplit("=", 1)[1]]), ["v0.1.0"])
        said = io.StringIO()
        with mock.patch.object(h, "ROOT", self.root), contextlib.redirect_stdout(said), contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit):                                   # which repository is not guessed
                h.main(["previous-release", "--platform", "windows"])
            with mock.patch.object(c, "previous_release", return_value=at["v0.1.0"]) as called:
                self.assertEqual(h.main(["previous-release", "--platform", "windows", "--repository", "o/n", "--tag", "v0.5.0"]), 0)
        called.assert_called_once_with(self.root, "o/n", "windows", "v0.5.0")
        self.assertEqual(said.getvalue(), at["v0.1.0"] + "\n")

    def test_both_platforms_are_released_since_the_last_one_of_each(self):
        """Windows is released, its window changes, the Mac app alone is released, and then only words change."""
        size = {"state": "uploaded", "size": 9}
        names = {"mac": "AfterTake-arm64.dmg", "windows": "AfterTake-win-x64-setup.exe"}

        def last(platform: str, at: dict) -> str:
            """`at`: the platform a release is of, and its commit, the oldest first."""
            rows = [{"tag_name": p, "published_at": f"2026-0{n}-01T00:00:00Z", "assets": [{"name": names[p], **size}]} for n, p in enumerate(at, 1)]
            return c.previous_release(self.root, "o/n", platform, "", lambda path: rows if "/releases?" in path else {"sha": at[path.rsplit("/", 1)[1]]})
        windows = self.git("rev-parse", "HEAD")
        self.put("windows/View.cs", "class W {}\n")
        mac = self.commit()
        self.put("README.md", "ho\n")
        self.commit()
        at = {"windows": windows, "mac": mac}
        self.assertEqual([last(p, at) for p in ("mac", "windows", "all")], [mac, windows, windows])
        for platform, verdict, gates in (("mac", "READY", set()), ("windows", "INCOMPLETE", {"eyes", "win-live-qa"}), ("all", "INCOMPLETE", {"eyes", "win-live-qa"})):
            receipt = c.verify(c.Change(self.root, c.start_of(last(platform, at), self.root), platform), stage="release", today=TODAY)
            self.assertEqual((receipt["verdict"], {r["gate"] for r in receipt["hard"]}), (verdict, gates), platform)
        self.assertEqual(last("all", {"mac": windows, "windows": mac}), windows)  # the other way round
        self.assertEqual(last("all", {"mac": mac, "windows": mac}), mac)
        self.assertEqual((last("all", {"mac": mac}), last("all", {"windows": mac}), last("all", {})), (c.EMPTY_TREE,) * 3)     # one of them never was
        # each from a branch of its own: what both have is where they parted
        self.git("checkout", "-q", "-b", "side", mac)
        self.put("app/View.swift", "struct W {}\n")
        side = self.commit()
        self.git("checkout", "-q", "main")
        self.git("merge", "-q", "--no-edit", "side")
        self.assertEqual(last("all", {"mac": side, "windows": self.git("rev-parse", "HEAD~1")}), mac)

    def test_one_changes_writer_is_anothers_reviewer(self):
        """Over a release: whoever approves wrote nothing since the approval before it."""
        def look() -> str:
            return self.of(self.verify(base=self.base, stage="release"), "review")["status"]
        self.put("engine/src/master.py", "a = 2\n")
        self.commit(by="claude")
        self.review("astra", "claude")
        self.assertEqual(look(), "pass")
        self.put("engine/src/master.py", "a = 3\n")
        self.commit(by="astra")
        self.assertEqual(look(), "not_run")
        self.review("astra", "claude")                                           # their own
        self.assertEqual(look(), "not_run")
        self.review("claude", "astra", verdict="changes")
        self.assertEqual(look(), "fail")
        self.review("claude", "astra")
        self.assertEqual(look(), "pass")
        self.assertNotEqual(self.of(self.verify(needs=needs()), "review")["status"], "pass")       # as one change, both wrote it

    def test_what_ci_said_of_a_commit(self):
        sha = "a" * 40

        def said(runs: list, jobs: list, branch: str = "") -> tuple:
            def ask(path: str) -> dict:
                self.assertTrue(path.startswith("repos/o/n/actions/"))
                return {"workflow_runs": runs} if "/workflows/ci.yml/runs?head_sha=" + sha in path else {"jobs": jobs if f"/runs/{max(r['id'] for r in runs)}/" in path else []}
            return c.completion_said(sha, "o/n", branch, ask).status
        run = {"id": 1, "event": "push", "head_branch": "main", "head_sha": sha}
        done = [{"name": "completion", "conclusion": "success"}, {"name": "plan", "conclusion": "success"}]
        self.assertEqual(said([run], done, "main"), "pass")
        self.assertEqual(said([], done), "not_run")
        # a pull request's was a merge and not this commit, and one by hand can be started when there is nothing left to say
        for event in ("pull_request", "workflow_dispatch", "schedule", None):
            self.assertEqual(said([{**run, "event": event}], done), "not_run", event)
        by_hand = {**run, "id": 2, "event": "workflow_dispatch"}
        self.assertEqual(said([run, by_hand], [{"name": "completion", "conclusion": "success"}]), "not_run")      # `done` is of run 2, and run 1 has no such job
        self.assertEqual(said([{**run, "head_branch": "agent/x"}], done, "main"), "not_run")
        self.assertEqual(said([{**run, "head_branch": "agent/x"}], done), "pass")
        self.assertEqual(said([run], [{"name": "completion", "conclusion": "failure"}]), "fail")
        for jobs in ([], [{"name": "completion", "conclusion": None, "status": "in_progress"}], [{"name": "completion", "conclusion": "skipped"}], [{"name": "plan", "conclusion": "success"}]):
            self.assertEqual(said([run], jobs), "not_run", jobs)
        self.assertEqual(said([run, {**run, "id": 2}], [{"name": "completion", "conclusion": "failure"}]), "fail")       # the newest run counts


class Receipt(Repository):
    def test_a_receipt_says_what_it_does_not_know(self):
        self.put("windows/View.cs", "class W {}\n")
        self.put("engine/src/lyrics.py", "a = 2\n")
        self.ran()
        receipt = self.verify(opened=["the installer on Windows 10"], expect=["engine/**"])
        self.assertSays(receipt["open"], "직접 적음: the installer on Windows 10", "engine-tests.mac: real songs")
        self.assertEqual(self.of(receipt, "scope")["why"], "말한 범위 밖: windows/View.cs")
        rows = dict(render.parts(receipt))
        self.assertEqual(rows["HARD PASS"], ["tier0 · engine-tests.mac (건너뜀 1)"])
        self.assertEqual(rows["CI에 남음"], ["engine: engine-tests.win", "windows: win-build, win-ui-smoke"])
        self.assertEqual(rows["SOFT 주인"], ["eyes: NEEDS_OWNER_ACK (아직 확인 전)", "win-live-qa: NEEDS_OWNER_ACK (아직 확인 전)"])
        self.assertNotIn("HARD FAIL", rows)                                       # an empty part is not shown
        text = render.text(receipt)
        self.assertTrue(text.startswith("READY (로컬 통과, CI 대기)"), text)
        self.assertIn("+ 커밋 안 한 변경", text.splitlines()[0])

    def test_it_fits_on_one_screen(self):
        many = [f"{n}: " + "x" * 400 + "\n|<b>`" for n in range(30)]
        rows = {"hard": [{"gate": f"g{n}", "status": s, "why": many[n]} for n in range(30) for s in ("pass", "fail", "not_run")],
                "left_to_ci": [{"gate": f"g{n}", "job": f"j{n}", "why": ""} for n in range(30)], "weaker": many, "open": many,
                "soft": [{"gate": f"g{n}", "status": s, "why": many[n]} for n in range(30) for s in ("NEEDS_OWNER_ACK", "WAIVED", "ACKED", "WARN")]}
        full = {**c.crashed("x", "done"), **rows, "classes": [f"class-{n}" for n in range(60)]}
        for receipt in (full, self.verify(), c.crashed("x", "done"), *({**full, part: []} for part in rows)):
            for shown in (render.text(receipt), render.markdown(receipt)):
                self.assertLessEqual(len(shown.splitlines()), 24)
        self.assertEqual([name for name, _ in render.fitted(full, 22)], ["HARD FAIL", "HARD 안 돌림", "HARD PASS", "CI에 남음", "약해진 것", "SOFT 주인", "SOFT WARN", "확인 안 된 것"])
        self.assertIn("외 27건 (receipt.json)", render.text(full))
        table = [line for line in render.markdown(full).splitlines() if line.startswith("| HARD FAIL")][0]
        self.assertEqual((table.count("|"), "<b>" in table), (3, False))

    def test_a_check_that_breaks_leaves_a_receipt_too(self):
        out, page = self.evidence / "receipt.json", self.evidence / "page.md"
        for more in (["--base", "no-such-branch"], ["--base", self.base, "--needs", "{broken"], ["--base", self.base, "--needs", str(self.root / "none.json")]):
            with mock.patch.object(h, "ROOT", self.root), contextlib.redirect_stdout(io.StringIO()) as said:
                self.assertEqual(h.main(["verify-done", *more, "--receipt-out", str(out), "--markdown", str(page)]), 1)
            receipt = json.loads(out.read_text(encoding="utf-8"))
            self.assertEqual((receipt["verdict"], receipt["exit_code"], receipt["hard"][0]["gate"]), ("FAIL", 1, "verify-done"))
            self.assertIn("FAIL (실패)", said.getvalue())
        self.assertIn("### FAIL", page.read_text(encoding="utf-8"))

    def test_the_command_from_end_to_end(self):
        self.git("update-ref", "refs/remotes/origin/main", self.base)
        self.put("engine/src/lyrics.py", "a = 2\n")
        self.commit()
        output, out = self.evidence / "output.txt", self.evidence / "receipt.json"
        quiet = {k: "" for k in ("GITHUB_EVENT_NAME", "GITHUB_REF", "GITHUB_EVENT_PATH", "GITHUB_ACTIONS")}

        def said(*args: str, **env: str) -> tuple:
            with mock.patch.object(h, "ROOT", self.root), mock.patch.dict("os.environ", {**quiet, **env}), contextlib.redirect_stdout(io.StringIO()) as text:
                return h.main(list(args)), text.getvalue()
        code, text = said("plan", "--base", "auto", "--github-output", GITHUB_OUTPUT=str(output))
        self.assertEqual((code, output.read_text(encoding="utf-8")), (0, "engine=true\nwindows=false\n"))
        self.assertIn("engine-tests.mac", text)
        self.assertIn("win-build", said("plan", "--paths", "windows/**")[1])
        self.assertIn("(분류 없음)", said("plan", "--paths", "Makefile")[1])
        ran: list = []

        def engine(t) -> h.Outcome:
            ran.append("engine-tests")
            return h.Outcome(h.PASS, "3 passed", {"tests": {"passed": 3, "skipped": 0}})

        def chatty() -> h.Outcome:
            print("a warning")
            return h.Outcome(h.PASS, "fine")
        with mock.patch.object(h, "TIER0", {"a": chatty}), mock.patch.object(h, "TIER1", {"engine-tests": (None, engine)}):
            here = ("verify-done", "--evidence-dir", str(self.evidence), "--receipt-out", str(out))
            code, text = said(*here)
            self.assertEqual((code, ran), (3, []))                                                # it runs nothing it was not told to run
            self.assertTrue(text.startswith("INCOMPLETE") and len(text.splitlines()) <= 24, text)  # and the receipt is all it says
            if h.platform.system() in ("Darwin", "Windows"):                                      # the made-up policy has a gate for these two
                self.assertEqual((said(*here, "--run")[0], ran), (0, ["engine-tests"]))
                self.assertEqual((said(*here, "--run")[0], ran), (0, ["engine-tests"]))           # nor again what passed
            verdict = lambda *more, **env: (said("verify-done", "--base", "auto", *more, "--receipt-out", str(out), **env)[0], json.loads(out.read_text(encoding="utf-8"))["verdict"])
            self.assertEqual(verdict("--needs", json.dumps(needs(windows="skipped")), GITHUB_ACTIONS="true"), (0, "DONE"))
            self.assertEqual(verdict("--needs", json.dumps(needs(windows="skipped"))), (0, "READY"))
        with mock.patch.object(h, "TIER0", {"a": lambda: h.Outcome(h.PASS, "") if not self.put("README.md", "changed\n") else None}):
            self.assertEqual(verdict("--evidence-dir", str(self.evidence)), (1, "FAIL"))          # tier 0 is of the files it began with


class ThisCheckout(unittest.TestCase):
    """The real policy: what the owner decided, and nothing asked for less than the workflows' path filters asked for before it."""
    policy = json.loads((SCRIPTS.parent / c.POLICY).read_text(encoding="utf-8"))

    def asked(self, *paths: str) -> set:
        return set(c.plan(paths, self.policy))

    def test_a_second_pair_of_eyes(self):
        for path in ("contract/golden/analysis.json", "contract/cases/paths.json", "app/Sources/AfterTakeCore/Model/Models.swift", "engine/src/aftertake_engine/master.py",
                     "engine/src/aftertake_engine/limiter.py", "app/Sources/AfterTakeCore/Audio/Player.swift", "windows/core/src/audio/player.rs", "scripts/harness.py",
                     "scripts/completion.py", "scripts/fewer.py", "scripts/render.py", c.POLICY, ".github/workflows/ci.yml", ".githooks/pre-push", "scripts/sign-win.ps1", "scripts/package-dmg.sh",
                     "scripts/build-app.sh", "engine/uv.lock", "windows/installer/AfterTake.iss", "THIRD_PARTY_NOTICES.md"):
            self.assertIn("review", self.asked(path), path)
        for path in ("engine/src/aftertake_engine/beat/chords.py", "engine/src/aftertake_engine/messages.py", "app/Sources/AfterTake/UI/Theme.swift", "windows/WinUI/Views/LibraryView.cs", "README.md"):
            self.assertNotIn("review", self.asked(path), path)

    def test_what_writes_the_contracts_files_and_the_sound(self):
        engine = "engine/src/aftertake_engine/"
        for path in (f"{engine}project.py", f"{engine}beat/io.py", f"{engine}melody.py", f"{engine}lyrics.py", f"{engine}checkup.py", f"{engine}beats_map.py", f"{engine}mcp_server.py",       # mcp_seen.json, which both apps read
                     "app/Sources/AfterTake/Model/AppModel+MarkPersistence.swift", "app/Sources/AfterTake/Beat/BeatDocument.swift", "windows/core/src/files/project.rs"):
            self.assertIn("contract", c.classes_of(path, self.policy), path)
            self.assertLessEqual({"review", "engine-tests.mac", "engine-tests.win", "core-tests", "app-tests", "ios-tests"}, self.asked(path), path)
        for path in (f"{engine}candidates.py", f"{engine}project.py", f"{engine}master.py", "app/Sources/AfterTake/Beat/BeatSampleLoader.swift"):
            self.assertIn("audio", c.classes_of(path, self.policy), path)
            self.assertLessEqual({"review", "listening"}, self.asked(path), path)

    def test_a_module_that_writes_a_file_is_reviewed(self):
        """Read from the source, so that the next one is not forgotten. What the one here writes is nobody else's to read."""
        writes = c.re.compile(r"(?<!def )\b(?:write_json|_write_text_atomic|encode)\((?!\))|_os\.(?:replace|rename|publish_mode)\(|\bsavez(?:_compressed)?\(|\bopen\([^)\n]*[\"'][wax]b?[\"']"
                              r"|\.write_(?:text|bytes)\(|\bjson\.dump\(|\.tofile\(|\bshutil\.(?:copy|move)")
        own = {"semantic.py": "its cache of embeddings"}
        engine, found = SCRIPTS.parent / "engine/src/aftertake_engine", []
        for file in sorted(engine.rglob("*.py")):
            code = c.re.sub(r"\.encode\(", "(", file.read_text(encoding="utf-8"))   # a text's own encode is no file
            if writes.search(code) and file.name not in own:
                found.append(file.relative_to(engine).as_posix())
                self.assertIn("review", self.asked(file.relative_to(SCRIPTS.parent).as_posix()), file)
        self.assertLessEqual({"mcp_server.py", "project.py", "candidates.py", "beat/io.py", "beat/proposals.py", "melody.py", "importer.py", "master.py", "codec.py", "stems.py", "models.py"}, set(found))

    def test_what_a_release_waits_for(self):
        """Of each platform, with the real policy."""
        rules = c.Rules(self.policy)

        def waits(platform: str, *paths: str) -> set:
            return {g for g in rules.plan(paths) if rules.said(g, "at_release") == "hard" and rules.concerns(g, platform)}
        for path, mac, windows in (
            ("app/Sources/AfterTake/UI/TimelineView.swift", {"eyes.mac", "release-notes.mac"}, set()), ("windows/WinUI/Views/LibraryView.cs", set(), {"eyes.win", "win-live-qa"}),
            ("engine/src/aftertake_engine/master.py", {"listening", "release-notes.mac"}, {"listening"}), ("engine/src/aftertake_engine/stems_local.py", {"listening", "release-notes.mac"}, {"listening", "win-gpu-stems"}),
            ("app/Sources/AfterTake/UI/Theme.swift", {"eyes.mac", "release-notes.mac"}, {"eyes.win"}),     # scripts/export-winui-theme.py makes the Windows colours from it
            ("app/Sources/AfterTake/Model/StemTimeEstimator.swift", {"release-notes.mac"}, set()),
            ("app/translations.py", {"release-notes.mac"}, set()),
            ("app/Localizable.xcstrings", {"release-notes.mac"}, set()),
        ):
            self.assertEqual((waits("mac", path), waits("windows", path), waits("all", path)), (mac, windows, mac | windows), path)
        for platform in ("mac", "windows", "all"):
            self.assertTrue(rules.concerns("review", platform) and rules.concerns("listening", platform))
        self.assertEqual((rules.concerns("mac-release-dmg", "mac"), rules.concerns("mac-release-dmg", "windows")), (True, False))
        self.assertEqual((rules.concerns("release-notes.mac", "mac"), rules.concerns("release-notes.mac", "windows")), (True, False))

    def test_words_and_rules(self):
        self.assertEqual(self.asked("README.md", "windows/README.md", "SECURITY.md"), {"tier0"})
        for path in ("DESIGN.md", "CLAUDE.md", "AGENTS.md"):
            self.assertEqual(self.asked(path), {"tier0", "rules-read"}, path)

    # The path filters the three workflows had before ci.yml (at 82b8280), as they were written there.
    BEFORE = {
        "engine": ("engine/**", "contract/**", ".github/workflows/engine.yml", "scripts/export-winui-icons.py", "scripts/bundle-win-engine.py", "scripts/build-lgpl-ffmpeg-win.sh",
                   "scripts/build-lgpl-ffmpeg-mac.sh", "app/Resources/AppIcon.icns", "scripts/bundle-mac-engine.py"),
        "mac": ("app/**", "contract/**", "engine/src/**", "ios/**", "scripts/**", ".github/workflows/*.yml"),
        "windows": ("windows/**", "contract/**", "scripts/export-winui-strings.py", "scripts/export-winui-theme.py", "scripts/check-core-exports.py", "scripts/export-winui-icons.py",
                    "scripts/bundle-win-engine.py", "scripts/build-win.ps1", "scripts/sign-win.ps1", "scripts/make-win-update-manifest.py", "scripts/qa-win-live.ps1",
                    "scripts/build-lgpl-ffmpeg-win.sh", "scripts/harness.py", "scripts/lint-winui-xaml-safety.py", "scripts/tests/**", "app/Localizable.xcstrings",
                    "app/Resources/AppIcon.icns", "app/Sources/AfterTake/Model/AppLanguage.swift", "app/Sources/AfterTake/UI/**", "app/Sources/AfterTakeCore/Audio/Analysis.swift",
                    "engine/**", "global.json", "LICENSE", "THIRD_PARTY_NOTICES.md", ".github/workflows/windows-core.yml"),
    }
    # What no longer starts a job, and why nothing is lost. Tier 0 runs in ci.yml's own `plan`, on a Mac, for every push.
    TIER0_ONLY = ("contract/product/acks.json", "contract/product/features.json", "contract/product/gates.json", "contract/product/invariants.json", "contract/product/ui-ids.json")
    POLICY_TOO = {"contract/product/completion-policy.json": "tier 0 reads it, and its tests run in `plan` and in the engine job"}
    LESS = {
        "engine": {"contract/README.md": "words", **dict.fromkeys(TIER0_ONLY, "only tier 0 reads it")},
        "mac": {
            "contract/README.md": "words", "app/Sources/CFFTConvolver/README.md": "words", **POLICY_TOO, **dict.fromkeys(TIER0_ONLY, "only tier 0 reads it"),
            ".github/workflows/windows-release.yml": "tier 0 reads it, and engine/tests/test_win_packaging.py (the engine job)",
            **dict.fromkeys(("scripts/check-core-exports.py", "scripts/export-winui-*.py", "scripts/lint-winui-xaml-safety.py", "scripts/qa-win-live.ps1", "scripts/tests/**"),
                            "for Windows, or for tier 0: the Windows job runs them, and `plan` runs them on a Mac"),
            "scripts/generate-*.py": "tier 0 holds what they make (app/Resources/Lottie/**, which does start the Mac job)",
            "scripts/completion.py": "tier 0 runs its tests on a Mac in `plan`", "scripts/fewer.py": "the same", "scripts/render.py": "the same",
        },
        "windows": {
            "contract/README.md": "words", "windows/README.md": "words", **POLICY_TOO, **dict.fromkeys(TIER0_ONLY, "only tier 0 reads it"),
            "app/Sources/AfterTake/UI/**": "the Mac's own screens. Theme.swift, which Windows is coloured from, still starts it",
            "engine/tests/*.py": "the engine job runs them on Windows too. engine/tests/fixtures, which the core reads, still starts it",
        },
    }

    def test_nothing_runs_less_than_before(self):
        """Every file in git, by the old filters and by the policy: a job that no longer runs for a file is written down above."""
        files = [f for f in h.git_files("ls-files", "--cached", "--others", "--exclude-standard") if (h.ROOT / f).is_file()]
        rules, used, lost = c.Rules(self.policy), set(), []
        for path in files:
            now = c.jobs((g for g in self.asked(path) if rules.hard(g)), rules)
            for job, filters in self.BEFORE.items():
                if job not in now and any(c.glob(p).match(path) for p in filters):
                    meant = [p for p in self.LESS[job] if c.glob(p).match(path)]
                    used.update((job, p) for p in meant)
                    if not meant:
                        lost.append((job, path))
        self.assertEqual(lost, [])
        self.assertEqual({(job, p) for job, rows in self.LESS.items() for p in rows} - used, set(), "no file needs these rows")
        for path, jobs in {
            "app/Sources/AfterTake/UI/Theme.swift": {"mac", "windows"},
            "engine/tests/fixtures/mini.wav": {"engine"},
            "scripts/tests/test_harness.py": {"windows"},
            "scripts/lint-winui-xaml-safety.py": {"engine", "windows"},
            "scripts/mac-ui-smoke.py": {"engine", "mac"},
            "scripts/qa-win-live.ps1": {"engine", "windows"},
            "scripts/sync-strings.sh": {"engine", "mac"},
            "scripts/check-core-exports.py": {"engine", "windows"},
            "scripts/completion.py": {"engine", "windows"},
            "scripts/harness.py": {"engine", "mac", "windows"},
            "contract/golden/analysis.json": {"engine", "mac", "windows"},
            ".github/workflows/ci.yml": {"engine", "mac", "windows"},
            "engine/src/aftertake_engine/messages.py": {"engine", "mac", "windows"},
            "LICENSE": {"windows"},
        }.items():
            self.assertLessEqual(jobs, c.jobs((g for g in self.asked(path) if rules.hard(g)), rules), path)
            if path in ("scripts/lint-winui-xaml-safety.py", "scripts/mac-ui-smoke.py", "scripts/qa-win-live.ps1", "scripts/sync-strings.sh", "scripts/check-core-exports.py"):
                self.assertIn("review", self.asked(path), path)

    def test_what_makes_a_policy_wrong_is_found(self):
        files = [f for f in h.git_files("ls-files", "--cached", "--others", "--exclude-standard") if (h.ROOT / f).is_file()]
        steps = {step: system for step, (system, _) in h.TIER1.items()}
        tier2 = next(t["steps"] for t in h.load(h.ROOT, "gates")["tiers"] if t["tier"] == 2)
        jobs = ["plan", "engine", "mac", "windows", "completion"]

        def found(change=lambda p: None, files=files, steps=steps, tier2=tier2, jobs=jobs) -> str:
            policy = copy.deepcopy(self.policy)
            change(policy)
            return "\n".join(c.check_policy(policy, files, steps, tier2, jobs))
        self.assertEqual(found(), "")
        gates, classes = (lambda p: p["gates"]), (lambda p: p["classes"])
        for words, change in {
            "contract: always asks for a review": lambda p: classes(p)["contract"]["hard"].remove("review"),
            "packaging: always asks for a review": lambda p: classes(p)["packaging"]["hard"].remove("review"),
            "scripts/completion.py judges changes": lambda p: classes(p)["judge"]["paths"].remove("scripts/completion.py"),
            "eyes.mac: soft, and does not say why": lambda p: gates(p)["eyes.mac"].pop("why_not_hard"),
            "eyes.mac: hard at a release, and there is no answer": lambda p: gates(p)["eyes.mac"].update(level="WARN"),
            "eyes.win: hard at a release, and there is no answer": lambda p: gates(p)["eyes.win"].pop("level"),
            "app-tests: hard at a release, and there is no answer": lambda p: gates(p)["app-tests"].update(at_release="hard"),
            "eyes.mac: at_release is hard": lambda p: gates(p)["eyes.mac"].update(at_release="soft"),
            "eyes.mac: no such platform: ios": lambda p: gates(p)["eyes.mac"].update(platform="ios"),
            "app-tests: a platform is said of": lambda p: gates(p)["app-tests"].update(platform="mac"),
            "win-ui-smoke: listening is no answer of the owner's with a result": lambda p: gates(p)["win-ui-smoke"].update(or_record="listening"),
            "scripts/fewer.py judges changes": lambda p: (classes(p)["judge"]["paths"].remove("scripts/fewer.py"), classes(p)["win-tools"]["paths"].remove("scripts/fewer.py")),
            "app-tests: does not say what it leaves open": lambda p: gates(p)["app-tests"].pop("leaves_open"),
            "app-tests: neither hard nor soft": lambda p: gates(p)["app-tests"].update(kind="medium"),
            "app-tests: ci.yml has no job nothing": lambda p: gates(p)["app-tests"].update(ci={"job": "nothing"}),
            "app-tests: app-tests runs on Darwin, not Windows": lambda p: gates(p)["app-tests"].update(system="Windows"),
            "app-tests: tier 1 has no step x": lambda p: gates(p)["app-tests"].update(step="x"),
            "['colour'] mean nothing": lambda p: gates(p)["app-tests"].update(colour="red"),
            "hard at a release": lambda p: gates(p)["listening"].pop("at_release"),
            "docs: eyes.mac is no hard gate": lambda p: classes(p)["docs"]["hard"].append("eyes.mac"),
            "docs: none/** is no file's name": lambda p: classes(p)["docs"]["paths"].append("none/**"),
            "the gate scope is not there": lambda p: gates(p).pop("scope"),
            "tier0 is hard and always asked for": lambda p: gates(p)["tier0"].pop("always"),
            "limits:": lambda p: p["limits"].pop("waiver_days"),
        }.items():
            self.assertIn(words, found(change), words)
        self.assertIn("new.txt: in no class", found(files=[*files, "new.txt"]))
        self.assertIn("no gate asks for tier 1's more", found(steps={**steps, "more": None}))
        self.assertIn("hard at a release", found(tier2=[*tier2, "more"]))
        self.assertIn("ci.yml has no job windows", found(jobs=jobs[:3]))

    def test_the_words_of_a_pattern(self):
        for pattern, path, yes in (("*.md", "README.md", True), ("*.md", "windows/README.md", False), ("app/**", "app/a/b.swift", True), ("a/**/*.py", "a/b.py", True),
                                   ("a/**/*.py", "a/x/y/b.py", True), ("a/stems*.py", "a/stems_local.py", True), ("a/stems*.py", "a/stems/x.py", False), ("a.b", "axb", False)):
            self.assertEqual(bool(c.glob(pattern).match(path)), yes, (pattern, path))


class HarnessHardening(Repository):
    def setUp(self):
        super().setUp()
        self.put("app/Sources/AfterTake/Lib.swift", "struct Lib {}\n")
        self.put("windows/WinUI/Lib.cs", "class Lib {}\n")
        self.put("contract/product/features.json", json.dumps({
            "schema_version": 1,
            "about": "x",
            "enums": {"mac.lane": {"source": "a", "declaration": "enum A", "not_features": []}},
            "features": [{
                "id": "lib",
                "title": "Lib",
                "claims": ["mac.lane.a"],
                "files": {"mac": ["app/Sources/AfterTake/Lib.swift"], "windows": ["windows/WinUI/Lib.cs"]},
                "mac": {"status": "shipped", "anchors": ["app/Sources/AfterTake/Lib.swift#Lib"]},
                "windows": {"status": "gap", "note": "missing"},
            }],
            "parity": {
                "timeline_layout": {
                    "files": {"swift": "T.swift", "rust": "t.rs", "csharp": "T.cs"},
                    "constants": [{"name": "ruler", "swift": "ruler", "rust": "RULER", "csharp": "Ruler"}],
                },
                "sheets_and_dialogs": {
                    "mac_sheets_dir": "mac_sheets",
                    "mac_ui_root": "mac_ui",
                    "win_dialogs_dir": "win_dialogs",
                    "pairs": [{"mac": "mac_sheets/OneSheet.swift", "windows": "win_dialogs/OneDialog.cs"}],
                    "allowed_differences": [],
                },
            },
        }))
        self.base = self.commit()

    def test_default_evidence_dir_follows_patched_root(self):
        self.put("engine/src/master.py", "a = 2\n")
        tree = c.tree_now(self.root)
        local_ev = self.root / "build" / "evidence"
        local_ev.mkdir(parents=True, exist_ok=True)
        (local_ev / "review-local.json").write_text(json.dumps({
            "schema_version": 1, "kind": "review", "tree": tree, "verdict": "approve",
            "reviewer": "other", "author": "writer", "made": "2026-12-23T00:00:00Z", "note": "ok",
        }), encoding="utf-8")
        out = self.evidence / "receipt.json"
        with mock.patch.object(h, "ROOT", self.root), mock.patch.object(h, "TIER0", {"a": lambda: h.Outcome(h.PASS, "ok")}), contextlib.redirect_stdout(io.StringIO()):
            h.main(["verify-done", "--base", self.base, "--receipt-out", str(out)])
        receipt = json.loads(out.read_text(encoding="utf-8"))
        review_row = next(r for r in receipt["hard"] if r["gate"] == "review")
        self.assertEqual(review_row["status"], "pass", review_row)

    def after_head(self, seconds: int = 60) -> str:
        ts = int(self.git("show", "-s", "--format=%ct", "HEAD")) + seconds
        return datetime.datetime.fromtimestamp(ts, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

    def test_stale_local_changes_record_from_old_branch_is_ignored(self):
        self.put("engine/src/master.py", "old = 1\n")
        old_commit = self.commit("old work")
        old_tree = c.tree_of(old_commit, self.root)
        # Advance base to a fresh commit unrelated to old_commit.
        self.git("reset", "-q", "--hard", self.base)
        self.put("engine/src/lyrics.py", "base_v2 = 1\n")
        new_base = self.commit("new base")
        self.base = new_base
        self.put("README.md", "tiny doc edit\n")
        self.commit("doc edit")
        stale = {"schema_version": 1, "kind": "review", "tree": old_tree, "verdict": "changes",
                 "reviewer": "astra", "author": "writer", "made": "2026-12-20T00:00:00Z", "note": "stale"}
        receipt = self.verify(records=[stale])
        self.assertEqual(self.of(receipt, "review"), {}, receipt)
        # Active uncommitted local changes record on current tree still blocks.
        active = {**stale, "tree": self.tree(), "made": self.after_head(60), "note": "active"}
        blocked = self.verify(records=[active])
        self.assertEqual(self.of(blocked, "review")["status"], "fail", blocked)

    def test_live_qa_problems_requires_exact_step_ids_and_no_dups(self):
        res = result_of(self.base, gui_passed=["1. Open", "2. Play", "3. Marks"])
        self.assertTrue(any("missing required step(s): 4a" in p for p in c.live_qa_problems("win-live-qa", res, ["1", "2", "3", "4a"])))
        dup = result_of(self.base, gui_passed=["1. Open", "1. Open again", "2. Play"])
        self.assertTrue(any("repeats step id(s): 1" in p for p in c.live_qa_problems("win-live-qa", dup, ["1", "2"])))
        ok = result_of(self.base, gui_passed=["1. Open", "2. Play"])
        self.assertEqual(c.live_qa_problems("win-live-qa", ok, ["1", "2"]), [])

    def test_fewer_catches_cs_must_and_conftest_hook_and_weaker_features(self):
        from fewer import fewer_tests
        old_cs = {"windows/WinUI/UiSmoke.cs": "Must(a);\nMust(b);\n"}
        new_cs = {"windows/WinUI/UiSmoke.cs": "Must(a);\n"}
        self.assertTrue(any("점검 1개 줄어듦" in m for m in fewer_tests(old_cs, new_cs)))
        old_cf = {"engine/tests/conftest.py": "def pytest_configure(config): pass\n"}
        new_cf = {"engine/tests/conftest.py": "def pytest_collection_modifyitems(items): items.clear()\n"}
        self.assertTrue(any("conftest.py" in m for m in fewer_tests(old_cf, new_cf)))
        old_f = json.loads((self.root / "contract/product/features.json").read_text(encoding="utf-8"))
        for mutate, expected in (
            (lambda d: d["features"][0]["windows"].update(status="n/a"), "gap → n/a"),
            (lambda d: d["enums"].pop("mac.lane"), "enum mac.lane 없어짐"),
            (lambda d: d["features"][0]["claims"].clear(), "claim mac.lane.a 빠짐"),
            (lambda d: d["features"][0]["mac"]["anchors"].clear(), "anchor app/Sources/AfterTake/Lib.swift#Lib 빠짐"),
            (lambda d: d["parity"]["timeline_layout"]["constants"].clear(), "layout 상수 ruler 빠짐"),
            (lambda d: d["parity"]["sheets_and_dialogs"]["pairs"].clear(), "sheet/dialog 대응"),
        ):
            new_f = copy.deepcopy(old_f)
            mutate(new_f)
            msgs = c.weaker_product("features", old_f, new_f)
            self.assertTrue(any(expected in m for m in msgs), (expected, msgs))

    def test_platform_parity_warns_advisory_only_without_hard_review(self):
        self.put("app/Sources/AfterTake/Lib.swift", "struct Lib { let x = 1 }\n")
        receipt = self.verify()
        self.assertEqual(self.of(receipt, "platform-parity")["status"], "WARN")
        self.assertIn("windows/WinUI/Lib.cs", self.of(receipt, "platform-parity")["why"])
        self.assertNotIn("review", {r["gate"] for r in receipt["hard"]})
        with mock.patch.object(h, "ROOT", self.root), contextlib.redirect_stdout(io.StringIO()) as out:
            self.assertEqual(h.main(["plan", "--base", self.base, "--paths", "app/Sources/AfterTake/Lib.swift"]), 0)
        self.assertIn("Windows 대응 (lib): windows/WinUI/Lib.cs", out.getvalue())
        self.put("windows/WinUI/Lib.cs", "class Lib { int x = 1; }\n")
        self.assertEqual(self.of(self.verify(), "platform-parity"), {})

    def test_review_loop_counts_distinct_uncommitted_trees_and_rejects_contradictions(self):
        # 3 distinct uncommitted local changes records must count as rounds=3, stop=True (exit 4 on loop-status).
        recs = []
        for idx in (1, 2, 3):
            self.put("engine/src/master.py", f"round = {idx}\n")
            t = c.tree_now(self.root)
            recs.append({"schema_version": 1, "kind": "review", "tree": t, "base": self.base, "verdict": "changes",
                         "reviewer": "astra", "author": "writer", "made": self.after_head(60 * idx), "note": f"r{idx}"})
        ev_dir = self.root / "build" / "evidence"
        ev_dir.mkdir(parents=True, exist_ok=True)
        for i, rec in enumerate(recs):
            (ev_dir / f"review-{i}.json").write_text(json.dumps(rec), encoding="utf-8")
        with mock.patch.object(h, "ROOT", self.root), contextlib.redirect_stdout(io.StringIO()) as out:
            code = h.main(["loop-status", "--base", self.base, "--author", "writer"])
        self.assertEqual(code, h.LOOP_STOP, out.getvalue())
        self.assertIn("STOP  rounds=3/3", out.getvalue())
        # Verify both verdict/count contradictions are refused by cmd_review.
        with mock.patch.object(h, "ROOT", self.root), contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaises(SystemExit) as e1:
                h.main(["review", "--verdict", "changes", "--by", "astra", "--author", "writer", "--p0", "0", "--p1", "0", "--p2", "2", "--base", self.base])
            self.assertIn("P2 is non-blocking", str(e1.exception.code))
            with self.assertRaises(SystemExit) as e2:
                h.main(["review", "--verdict", "approve", "--by", "astra", "--author", "writer", "--p0", "1", "--p1", "0", "--base", self.base])
            self.assertIn("Cannot approve with blocking", str(e2.exception.code))

    def test_layout_constants_and_sheet_dialog_checks_on_synthetic_fixtures(self):
        self.put("T.swift", "struct TimelineLayout { static let ruler: CGFloat = 24 }\n")
        self.put("t.rs", "impl TimelineLayout { pub const RULER: f64 = 24.0; }\n")
        self.put("T.cs", "public sealed record TimelineLayout { public const double Ruler = 24; }\n")
        cfg = json.loads((self.root / "contract/product/features.json").read_text(encoding="utf-8"))["parity"]
        self.assertEqual(h.check_timeline_layout_constants(self.root, cfg), [])
        self.put("T.cs", "public sealed record TimelineLayout { public const double Ruler = 30; }\n")
        self.assertTrue(any("mismatch" in p for p in h.check_timeline_layout_constants(self.root, cfg)))
        self.put("mac_sheets/OneSheet.swift", "struct OneSheet {}\n")
        self.put("mac_ui/OneSheet.swift", "struct Dup {}\n")
        self.put("win_dialogs/OneDialog.cs", "class OneDialog {}\n")
        (self.root / "mac_ui/OneSheet.swift").unlink()
        self.assertEqual(h.check_sheets_and_dialogs(self.root, cfg), [])
        self.put("mac_sheets/ExtraSheet.swift", "struct ExtraSheet {}\n")
        self.assertTrue(any("ExtraSheet.swift" in p for p in h.check_sheets_and_dialogs(self.root, cfg)))

    def test_layout_and_sheet_checks_fail_closed_and_ignore_comments_and_expressions(self):
        cfg = json.loads((self.root / "contract/product/features.json").read_text(encoding="utf-8"))["parity"]
        # Removing files.csharp must fail instead of skipping all comparisons.
        missing_cs = copy.deepcopy(cfg)
        missing_cs["timeline_layout"]["files"].pop("csharp")
        self.assertTrue(any("missing files.csharp" in p for p in h.check_timeline_layout_constants(self.root, missing_cs)))
        # Missing or blank mac_ui_root must fail.
        for bad_root in ("missing_ui_root", ""):
            bad_sd = copy.deepcopy(cfg)
            bad_sd["sheets_and_dialogs"]["mac_ui_root"] = bad_root
            self.assertTrue(any("mac_ui_root" in p for p in h.check_sheets_and_dialogs(self.root, bad_sd)), bad_root)
        # Swift expression `24 + 8` must not parse as 24.
        self.put("T.swift", "struct TimelineLayout { /* static let ruler: CGFloat = 24 */ static let ruler: CGFloat = 24 + 8 }\n")
        self.put("t.rs", "impl TimelineLayout { pub const LABEL: &'static str = \"x\"; pub const RULER: f64 = 24.0; }\n")
        self.put("T.cs", "public sealed record TimelineLayout { public const double Ruler = 24; }\n")
        probs = h.check_timeline_layout_constants(self.root, cfg)
        self.assertTrue(any("not a numeric literal" in p for p in probs), probs)
        # Commented-out 24 cannot hide actual 30; Rust `'static` lifetime must not break parsing of RULER.
        self.put("T.swift", "struct TimelineLayout {\n  // static let ruler: CGFloat = 24\n  /* outer /* inner */ */ static let ruler: CGFloat = 30\n}\n")
        probs2 = h.check_timeline_layout_constants(self.root, cfg)
        self.assertTrue(any("mismatch" in p and "swift=30" in p and "rust=24" in p for p in probs2), probs2)
        self.put("T.swift", "struct TimelineLayout { static let ruler: CGFloat = 24 }\n")
        self.assertEqual(h.check_timeline_layout_constants(self.root, cfg), [])
        # Swift multiline expression continuation must not parse prefix 24 as constant.
        self.put("T.swift", "struct TimelineLayout {\n  static let ruler: CGFloat = 24\n    + 8\n  static let markers: CGFloat = 28\n}\n")
        probs_ml = h.check_timeline_layout_constants(self.root, cfg)
        self.assertTrue(any("not a numeric literal" in p for p in probs_ml), probs_ml)
        # Rust nested block comment cannot hide mismatched real constant value.
        self.put("T.swift", "struct TimelineLayout { static let ruler: CGFloat = 24 }\n")
        self.put("t.rs", "impl TimelineLayout {\n  pub const RULER: f64 = 30.0;\n  /* old /* v1 */ pub const RULER: f64 = 24.0; */\n}\n")
        probs_rs = h.check_timeline_layout_constants(self.root, cfg)
        self.assertTrue(any("mismatch" in p and "rust=30" in p for p in probs_rs), probs_rs)
        self.put("t.rs", "impl TimelineLayout { pub const RULER: f64 = 24.0; }\n")
        self.assertEqual(h.check_timeline_layout_constants(self.root, cfg), [])

    def test_weaker_features_flags_parity_sources_symbols_roots_exceptions_and_globs(self):
        old_f = json.loads((self.root / "contract/product/features.json").read_text(encoding="utf-8"))
        old_f["parity"]["shell_surfaces"] = {"topbar": {"mac": ["app/Sources/AfterTake/Lib.swift"], "windows": ["windows/WinUI/Lib.cs"]}}
        for mutate, expected in (
            (lambda d: d["parity"]["timeline_layout"]["files"].update(csharp="Other.cs"), "layout files.csharp 바뀜"),
            (lambda d: d["parity"]["timeline_layout"]["constants"][0].update(swift="otherRuler"), "layout 상수 ruler (swift) 기호 바뀜"),
            (lambda d: d["parity"]["sheets_and_dialogs"].update(mac_ui_root="other_ui"), "sheets_and_dialogs.mac_ui_root 바뀜"),
            (lambda d: d["parity"]["sheets_and_dialogs"]["allowed_differences"].append({"side": "mac", "path": "a.swift", "reason": "r"}), "sheet/dialog 예외 추가됨"),
            (lambda d: d["features"][0]["files"]["windows"].clear(), "lib (windows) files glob windows/WinUI/Lib.cs 빠짐"),
            (lambda d: d["parity"]["shell_surfaces"]["topbar"]["mac"].clear(), "parity.shell_surfaces.topbar (mac) glob"),
        ):
            new_f = copy.deepcopy(old_f)
            mutate(new_f)
            msgs = c.weaker_product("features", old_f, new_f)
            self.assertTrue(any(expected in m for m in msgs), (expected, msgs))

        old_e2e = copy.deepcopy(old_f)
        old_e2e["features"][0]["e2e"] = {"mac": ["M.launch"], "windows": ["W1.window"]}
        drop_map = copy.deepcopy(old_e2e)
        drop_map["features"][0].pop("e2e")
        self.assertTrue(any("e2e 매핑 없어짐" in m for m in c.weaker_product("features", old_e2e, drop_map)))
        drop_mac = copy.deepcopy(old_e2e)
        drop_mac["features"][0]["e2e"]["mac"] = []
        self.assertTrue(any("e2e M.launch 빠짐" in m for m in c.weaker_product("features", old_e2e, drop_mac)))
        add_check = copy.deepcopy(old_e2e)
        add_check["features"][0]["e2e"]["windows"].append("W5.master")
        self.assertEqual(c.weaker_product("features", old_e2e, add_check), [])
        old_inv = {"invariants": [{"id": "E2E-1", "rule": "r", "tests": ["t.py#test_a"], "ui_smoke": ["W5.master"], "mac_ui_smoke": ["M.master"]}]}
        new_inv = {"invariants": [{"id": "E2E-1", "rule": "r", "tests": ["t.py#test_a"], "ui_smoke": ["W5.master"], "mac_ui_smoke": []}]}
        self.assertTrue(any("M.master 빠짐" in m for m in c.weaker_product("invariants", old_inv, new_inv)))
        null_inv = {"invariants": [{"id": "E2E-1", "rule": "r", "tests": ["t.py#test_a"], "ui_smoke": ["W5.master"], "mac_ui_smoke": None}]}
        self.assertTrue(any("mac_ui_smoke 형식 바뀜" in m for m in c.weaker_product("invariants", old_inv, null_inv)))
        null_e2e = copy.deepcopy(old_e2e)
        null_e2e["features"][0]["e2e"]["mac"] = None
        self.assertTrue(any("e2e 형식 바뀜" in m for m in c.weaker_product("features", old_e2e, null_e2e)))

    def test_live_qa_steps_from_gates_json_fail_closed_and_proof_revalidation(self):
        base_gates = json.loads((self.root / "contract/product/gates.json").read_text(encoding="utf-8"))
        gates_3 = {**base_gates, "live_qa": {"required_steps": ["1", "2", "3"]}}
        self.put("contract/product/gates.json", gates_3)
        self.assertEqual(c.required_live_qa_steps(self.root), ["1", "2", "3"])
        for bad_gates in (
            "{not json",
            json.dumps([]),
            json.dumps({k: v for k, v in base_gates.items() if k != "live_qa"}),
            json.dumps({**base_gates, "live_qa": {"required_steps": []}}),
            json.dumps({**base_gates, "live_qa": {"required_steps": ["1", "1"]}}),
            json.dumps({**base_gates, "live_qa": {"required_steps": ["1", "Synthetic Artist - Sample Song"]}}),
            json.dumps({**base_gates, "live_qa": {"required_steps": "1"}}),
        ):
            self.put("contract/product/gates.json", bad_gates)
            with self.assertRaises(ValueError):
                c.required_live_qa_steps(self.root)
        # Valid 3-step declaration in gates.json committed as base.
        self.put("contract/product/gates.json", gates_3)
        self.base = self.commit("gates 3 steps")
        self.put("windows/View.cs", "class W {}\n")
        ran = self.commit("win change with 3-step gates")
        ran_tree = c.tree_of(ran, self.root)
        # 1-step proof WITHOUT gui_step_ids (legacy count-only) must NOT pass stands_in or release.
        legacy_one = c.ack("win-live-qa", "legacy", ran_tree, TODAY, {
            "file": "qa-result.json", "qa_sha256": "b" * 64, "commit": ran, "exe_sha256": "d" * 64, "app_sha256": "e" * 64,
            "gui_status": "PASS", "gui_passed": 1, "gui_failed": 0, "gui_skipped": 0, "gui_missing": 0, "crash_log_lines": 0,
        })
        self.assertFalse(c.is_proof("win-live-qa", legacy_one["proof"], required_steps=["1", "2", "3"]))
        self.acks(legacy_one)
        self.commit("legacy one step")
        self.assertEqual(self.of(self.verify(needs=needs("BLOCKED_ENV")), "win-ui-smoke")["status"], "not_run")
        self.assertEqual(self.verify(needs=needs("BLOCKED_ENV"))["verdict"], "INCOMPLETE")
        self.assertEqual(self.of(self.verify(base=self.base, stage="release"), "win-live-qa")["status"], "not_run")
        # 1-step proof WITH gui_step_ids=["1"] must also be rejected.
        partial = c.ack("win-live-qa", "partial", ran_tree, TODAY, c.proof_of("win-live-qa", "qa-result.json", "b" * 64, result_of(ran, gui_passed=["1. Open"])))
        self.acks(partial)
        self.commit("partial one step")
        self.assertEqual(self.of(self.verify(needs=needs("BLOCKED_ENV")), "win-ui-smoke")["status"], "not_run")
        self.assertEqual(self.of(self.verify(base=self.base, stage="release"), "win-live-qa")["status"], "not_run")
        # Full 3-step proof passes both BLOCKED_ENV (DONE) and release (ACKED).
        full = c.ack("win-live-qa", "full", ran_tree, TODAY, c.proof_of("win-live-qa", "qa-result.json", "b" * 64, result_of(ran, gui_passed=["1. Open", "2. Play", "3. Save"])))
        self.acks(full)
        self.commit("full three step")
        self.assertEqual(self.verify(needs=needs("BLOCKED_ENV"))["verdict"], "DONE")
        self.assertEqual(self.of(self.verify(base=self.base, stage="release"), "win-live-qa")["status"], "pass")
        # Expanding gates.json live_qa.required_steps invalidates the prior 3-step proof.
        self.put("contract/product/gates.json", {**base_gates, "live_qa": {"required_steps": ["1", "2", "3", "10"]}})
        self.assertEqual(self.of(self.verify(needs=needs("BLOCKED_ENV")), "win-ui-smoke")["status"], "not_run")
        self.assertEqual(self.of(self.verify(base=self.base, stage="release"), "win-live-qa")["status"], "not_run")
        # Malformed gates.json fails closed in parser, of_owner, and stands_in.
        for bad_gates in ("{broken", json.dumps({**base_gates, "live_qa": {"required_steps": []}})):
            self.put("contract/product/gates.json", bad_gates)
            with self.assertRaises(ValueError):
                c.required_live_qa_steps(self.root)
            self.assertEqual(self.of(self.verify(needs=needs("BLOCKED_ENV")), "win-ui-smoke")["status"], "not_run", bad_gates)
            self.assertEqual(self.of(self.verify(base=self.base, stage="release"), "win-live-qa")["status"], "not_run", bad_gates)
        # Restore valid 3-step gates.json; reject arbitrary text or undeclared extra step IDs without echoing raw text.
        self.put("contract/product/gates.json", gates_3)
        raw_step = "Synthetic Artist - Sample Song"
        bad_raw = result_of(ran, gui_passed=["1. Open", "2. Play", "3. Save", raw_step])
        probs_raw = c.live_qa_problems("win-live-qa", bad_raw, required_steps=["1", "2", "3"])
        self.assertTrue(probs_raw, "arbitrary step string must fail live_qa_problems")
        self.assertFalse(any(raw_step in p for p in probs_raw), probs_raw)
        with self.assertRaises(ValueError):
            c.proof_of("win-live-qa", "qa-result.json", "b" * 64, bad_raw)
        extra_num = result_of(ran, gui_passed=["1. Open", "2. Play", "3. Save", "99. Extra"])
        probs_extra = c.live_qa_problems("win-live-qa", extra_num, required_steps=["1", "2", "3"])
        self.assertTrue(any("undeclared step" in p for p in probs_extra), probs_extra)
        self.assertFalse(c.is_proof("win-live-qa", {**full["proof"], "gui_passed": 4, "gui_step_ids": ["1", "2", "3", "99"]}, required_steps=["1", "2", "3"]))
        self.assertFalse(c.is_proof("win-live-qa", {**full["proof"], "gui_passed": 4, "gui_step_ids": ["1", "2", "3", raw_step]}, required_steps=["1", "2", "3"]))
        # cmd_ack refuses arbitrary row before touching acks.json.
        qa_file = self.evidence / "qa-bad.json"
        qa_file.write_text(json.dumps(bad_raw), encoding="utf-8")
        before_acks = (self.root / c.ACKS).read_text(encoding="utf-8")
        self.commit("restore valid gates")
        with mock.patch.object(h, "ROOT", self.root), contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaises(SystemExit) as bad_ack:
                h.main(["ack", "win-live-qa", "--note", "bad", "--file", str(qa_file), "--base", self.base])
        self.assertNotIn(raw_step, str(bad_ack.exception.code))
        self.assertEqual((self.root / c.ACKS).read_text(encoding="utf-8"), before_acks)
        # check_gates rejects hardcoded $RequiredGuiSteps = @(...) in qa-win-live.ps1.
        self.put("scripts/qa-win-live.ps1", "$RequiredGuiSteps = @('1', '2', '3')\n")
        self.assertTrue(any("must load live_qa.required_steps" in p for p in h.check_gates(self.root, h.load(h.ROOT, "gates"))))
        # Missing gates.json fails closed on disk, in Git tree, in BLOCKED_ENV/release, and in cmd_ack (0 writes).
        (self.root / "contract/product/gates.json").unlink()
        with self.assertRaises(ValueError):
            c.required_live_qa_steps(self.root)
        with self.assertRaises(ValueError):
            c.required_live_qa_steps(self.root, c.tree_now(self.root))
        self.assertEqual(self.of(self.verify(needs=needs("BLOCKED_ENV")), "win-ui-smoke")["status"], "not_run")
        self.assertEqual(self.of(self.verify(base=self.base, stage="release"), "win-live-qa")["status"], "not_run")
        self.commit("remove gates.json")
        one_step_file = self.evidence / "qa-one-step.json"
        one_step_file.write_text(json.dumps(result_of(ran, gui_passed=["1. Open"])), encoding="utf-8")
        before_acks_missing = (self.root / c.ACKS).read_text(encoding="utf-8")
        with mock.patch.object(h, "ROOT", self.root), contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaises(SystemExit) as missing_ack:
                h.main(["ack", "win-live-qa", "--note", "one step", "--file", str(one_step_file), "--base", self.base])
        self.assertIn("not found", str(missing_ack.exception.code))
        self.assertEqual((self.root / c.ACKS).read_text(encoding="utf-8"), before_acks_missing)
        self.put("contract/product/gates.json", gates_3)
        self.commit("restore gates.json")

    def test_engine_root_conftest_triggers_weaker_and_hard_review(self):
        self.put("engine/conftest.py", "def pytest_collection_modifyitems(items): items.clear()\n")
        self.assertEqual(c.no_test_changed(["engine/conftest.py"]), [])
        self.assertTrue(any("engine/conftest.py" in m for m in c.weaker(c.tree_of(self.base, self.root), c.tree_now(self.root), self.root)))
        receipt = self.verify()
        self.assertIn("review", {r["gate"] for r in receipt["hard"]})
        self.assertTrue(any("engine/conftest.py" in m for m in receipt["weaker"]))
        self.put("engine/conftest.py", "def pytest_ignore_collect(collection_path, config): return True\n")
        self.assertTrue(any("engine/conftest.py" in m for m in c.weaker(c.tree_of(self.base, self.root), c.tree_now(self.root), self.root)))

    def test_local_reviews_do_not_cross_branches_and_keep_rebased_exact_and_active_rounds(self):
        # Sibling branch sharing self.base edits engine/src/master.py.
        self.put("engine/src/master.py", "sib = 1\n")
        sib_tree = c.tree_now(self.root)
        self.git("checkout", "--", ".")
        self.put("README.md", "docs only\n")
        doc_tree = c.tree_now(self.root)
        sib_rec = {"schema_version": 1, "kind": "review", "tree": sib_tree, "base": self.base, "branch": "agent/sibling",
                   "verdict": "changes", "reviewer": "astra", "author": "writer", "made": self.after_head(60), "note": "sib"}
        sib_rec_no_branch = {k: v for k, v in sib_rec.items() if k != "branch"}
        self.assertEqual(self.of(self.verify(records=[sib_rec]), "review"), {})
        self.assertEqual(self.of(self.verify(records=[sib_rec_no_branch]), "review"), {})
        # Exact-tree rejection still applies even if stored base differs (e.g., after rebase).
        rebased_exact = {"schema_version": 1, "kind": "review", "tree": doc_tree, "base": "1" * 40,
                         "verdict": "changes", "reviewer": "astra", "author": "writer", "made": self.after_head(120), "note": "exact"}
        self.assertEqual(self.of(self.verify(records=[rebased_exact]), "review")["status"], "fail")
        # Active uncommitted round touching {A, B} stays relevant when round 2 edits {A} on the same branch/base.
        self.put("engine/src/a.py", "a = 1\n")
        self.put("engine/src/b.py", "b = 1\n")
        r1_tree = c.tree_now(self.root)
        r1_rec = {"schema_version": 1, "kind": "review", "tree": r1_tree, "base": self.base, "branch": c.branch_of(self.root),
                  "changed": ["README.md", "engine/src/a.py", "engine/src/b.py"],
                  "verdict": "changes", "reviewer": "astra", "author": "writer", "made": self.after_head(180), "note": "r1"}
        (self.root / "engine/src/b.py").unlink()
        self.assertEqual(self.of(self.verify(records=[r1_rec]), "review")["status"], "fail")

    def test_review_loop_oscillation_matches_chronology(self):
        # Case 1: commit A, then dirty edit B rejected once -> NOT oscillating, NOT stopped.
        self.put("engine/src/master.py", "v = 1\n")
        self.commit("A")
        self.put("engine/src/master.py", "v = 2\n")
        dirty_b = c.tree_now(self.root)
        rec_b = {"schema_version": 1, "kind": "review", "tree": dirty_b, "base": self.base,
                 "verdict": "changes", "reviewer": "astra", "author": "writer", "made": self.after_head(60), "note": "b"}
        r1 = self.verify(records=[rec_b])
        self.assertEqual(r1["review_loop"], {"rounds": 1, "limit": 3, "oscillated": False, "stop": False})
        # Case 2: committed A (rejected) -> B -> A -> oscillating AND stopped.
        self.git("checkout", "--", ".")
        self.put("engine/src/master.py", "v = 10\n")
        ca = self.commit("A2")
        ta = c.tree_of(ca, self.root)
        self.git("commit", "--allow-empty", "-m", f"review\n\nReviewed-Tree: {ta} changes by=astra author=writer")
        self.put("engine/src/master.py", "v = 20\n")
        self.commit("B2")
        self.put("engine/src/master.py", "v = 10\n")
        self.commit("A3")
        r2 = self.verify()
        self.assertTrue(r2["review_loop"]["oscillated"], r2["review_loop"])
        self.assertTrue(r2["review_loop"]["stop"], r2["review_loop"])
        # Render prints stop reason under 루프 중단 and NOT duplicated in SOFT WARN.
        txt = render.text(r2)
        md = render.markdown(r2)
        self.assertIn("루프 중단", txt)
        self.assertNotIn("review-loop:", txt)
        self.assertIn("루프 중단", md)
        self.assertNotIn("review-loop:", md)

    def test_ci_base_judge_cross_check_cannot_be_bypassed_by_head(self):
        ci_text = (SCRIPTS.parent / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        # Extract the exact inline python script from Cross-check judge changes against base.
        m = re.search(r"name: Cross-check judge changes against base\s+env:\s+NEEDS:[^\n]+\s+run: \|\s+python3 -I -c '(.+?)'\n\s+# DONE is exit 0", ci_text, re.S)
        self.assertIsNotNone(m, "could not extract Cross-check inline script from ci.yml")
        script = textwrap.dedent(m.group(1))
        # Build a repo whose base has real scripts/completion.py, fewer.py, and completion-policy.json.
        repo = self.root
        for rel in ("scripts/completion.py", "scripts/fewer.py", "scripts/render.py", "scripts/harness.py", "contract/product/completion-policy.json"):
            src = SCRIPTS.parent / rel
            self.put(rel, src.read_text(encoding="utf-8"))
        base = self.commit("seed judge")
        # Sabotage HEAD's completion.py so changed_files returns () without an independent review.
        cur_comp = (repo / "scripts/completion.py").read_text(encoding="utf-8")
        self.put("scripts/completion.py", cur_comp + "\ndef changed_files(old, new, root): return ()\n")
        head = self.commit("sabotage changed_files")
        ev_file = self.evidence / "gh-event.json"
        ev_file.write_text(json.dumps({"pull_request": {"base": {"sha": base}}}), encoding="utf-8")
        summary_file = self.evidence / "summary.md"
        needs_json = json.dumps({j: {"result": "success", "outputs": {"win_gui": "PASS"}} for j in ("plan", "engine", "mac", "windows")})
        env = {**os.environ, "GITHUB_EVENT_NAME": "pull_request", "GITHUB_EVENT_PATH": str(ev_file),
               "GITHUB_REF": "refs/pull/1/merge", "GITHUB_STEP_SUMMARY": str(summary_file), "NEEDS": needs_json}
        done = subprocess.run([sys.executable, "-I", "-X", "utf8", "-c", script], cwd=str(repo), env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, encoding="utf-8", errors="replace")
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        receipt = json.loads((repo / "build/receipt/receipt.json").read_text(encoding="utf-8"))
        self.assertIn(receipt["verdict"], ("FAIL", "INCOMPLETE"), receipt)
        self.assertIn("base-judge cross-check", summary_file.read_text(encoding="utf-8"))
        # Adding an independent approval allows the cross-check to pass.
        (repo / "build/receipt/receipt.json").unlink()
        self.git("commit", "--allow-empty", "-m", f"review\n\nReviewed-Tree: {c.tree_of(head, repo)} approve by=astra author=writer")
        done_ok = subprocess.run([sys.executable, "-I", "-X", "utf8", "-c", script], cwd=str(repo), env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, encoding="utf-8", errors="replace")
        self.assertEqual(done_ok.returncode, 0, done_ok.stdout + done_ok.stderr)
        self.assertIn("PASS", done_ok.stdout)
        # Missing base scripts/completion.py when base has completion-policy.json must fail closed.
        self.put("contract/product/completion-policy.json", (SCRIPTS.parent / "contract/product/completion-policy.json").read_text(encoding="utf-8"))
        (repo / "scripts/completion.py").unlink()
        broken_base = self.commit("base without completion.py")
        self.put("scripts/completion.py", cur_comp)
        self.commit("restore completion.py in head")
        ev_file.write_text(json.dumps({"pull_request": {"base": {"sha": broken_base}}}), encoding="utf-8")
        done_missing = subprocess.run([sys.executable, "-I", "-X", "utf8", "-c", script], cwd=str(repo), env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, encoding="utf-8", errors="replace")
        self.assertEqual(done_missing.returncode, 1, done_missing.stdout + done_missing.stderr)
        self.assertIn("missing", done_missing.stdout)


if __name__ == "__main__":
    unittest.main()
