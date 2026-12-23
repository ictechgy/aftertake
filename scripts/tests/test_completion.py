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
import shutil
import subprocess
import sys
import tempfile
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
    "schema_version": 1, "about": "made up", "limits": {"waiver_days": 14, "waiver_renewals": 1, "open_waivers": 2},
    "classes": {
        "docs": {"paths": ["*.md"], "not": ["CLAUDE.md"], "hard": [], "soft": []},
        "rules": {"paths": ["CLAUDE.md"], "hard": [], "soft": ["rules-read"]},
        "engine": {"paths": ["engine/**"], "hard": ["engine-tests.mac", "engine-tests.win"], "soft": []},
        "audio": {"paths": ["engine/src/master.py"], "hard": ["review"], "soft": ["listening"]},
        "win": {"paths": ["windows/**"], "hard": ["win-build", "win-ui-smoke"], "soft": ["eyes", "win-live-qa"]},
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
        "eyes": {"kind": "soft", "level": "OWNER_ACK", "at_release": "hard", "why_not_hard": "x"},
        "win-live-qa": {"kind": "soft", "level": "OWNER_ACK", "at_release": "hard", "record": "qa-win-live", "why_not_hard": "x"},
        **{g: {"kind": "soft", "level": "WARN", "why_not_hard": "x"} for g in ("rules-read", "no-test-changed", "flaky", "scope", "waived-again")},
    },
}
FILES = {
    "README.md": "hi\n", "CLAUDE.md": "rules\n", ".gitignore": "build/\n",
    "engine/src/lyrics.py": "a = 1\n", "engine/src/master.py": "a = 1\n",
    "engine/tests/test_a.py": "def test_one():\n    assert 1\n\ndef test_two():\n    assert 2\n",
    "windows/View.cs": "class V {}\n", "windows/Core.Tests/Program.cs": "Check(a);\nCheck(b);\n", "windows/core/lib.rs": "#[test]\nfn holds() {}\n",
    "contract/golden/a.json": "{}\n",
    c.POLICY: json.dumps(POLICY), c.ACKS: json.dumps({"schema_version": 1, "about": "x", "acks": []}),
    "contract/product/features.json": json.dumps({"features": [{"id": "x", "mac": {"status": "shipped"}, "windows": {"status": "beta"}}]}),
    "contract/product/invariants.json": json.dumps({"invariants": [{"id": "W1", "rule": "It opens.", "tests": ["a#b", "c#d"]}]}),
    "contract/product/gates.json": json.dumps({"tiers": [{"tier": 0, "steps": ["privacy", "workflows"]}], "environment": {"isolated": {"names": ["AFTERTAKE_PROJECTS"]}}}),
}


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
            config.write("[user]\n\tname = t\n\temail = t@example.com\n[core]\n\tautocrlf = false\n[commit]\n\tgpgsign = false\n[gc]\n\tauto = 0\n[maintenance]\n\tauto = false\n")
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

    def commit(self, *messages: str) -> str:
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", *(w for m in messages or ("x",) for w in ("-m", m)))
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
        return c.verify(self.change(base), **{**ci, "today": TODAY, "author": "writer", **more})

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
        # The owner's PC stands in for the runner's window, once the owner looked. Putting it off does not.
        self.acks(c.waiver("win-live-qa", "the PC is off", 3, TODAY))
        self.commit()
        self.assertEqual(self.verify(needs=needs("BLOCKED_ENV"))["verdict"], "INCOMPLETE")
        self.acks(c.ack("win-live-qa", "ran", self.tree(), TODAY))
        self.commit()
        self.assertEqual(self.verify(needs=needs("BLOCKED_ENV"))["verdict"], "DONE")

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
        second = self.commit("second")
        third = self.commit("third")
        self.git("update-ref", "refs/remotes/origin/main", second)
        self.assertEqual(start("push", main, before=self.base), (self.base, True, ()))
        for said in ({"before": zero}, {"before": ""}, {"before": None}, {}):
            self.assertEqual(start("push", main, **said), (second, True, ()), said)
        self.assertEqual(start("workflow_dispatch", main), (second, True, ()))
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
            self.assertEqual((odd.base, odd.everything), (second, True))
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
            ("engine/tests/test_a.py", skip + FILES["engine/tests/test_a.py"], "engine/tests/test_a.py: 건너뛰는 곳 1개 늘어남"),
            ("windows/core/lib.rs", "#[test]\n#[ignore]\nfn holds() {}\n", "windows/core/lib.rs: 건너뛰는 곳 1개 늘어남"),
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
        self.assertSays(self.less(), "engine/tests/test_b.py: 건너뛰는 곳 1개 늘어남")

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

    def test_the_sound_asks_for_a_review(self):
        self.assertEqual(self.look(), ("not_run", "검토 기록 없음"))
        self.review()
        self.assertEqual(self.look(), ("pass", "reviewer"))
        self.assertEqual(self.verify(needs=needs())["verdict"], "DONE")

    def test_nobody_reviews_their_own_work(self):
        for by, author in (("writer", "writer"), ("Writer", "writer"), ("writer", "somebody"), ("claude-opus-5.6", "somebody"), ("opus-5.6", "somebody")):
            self.review(by, author)
            self.assertEqual(self.look(), ("not_run", "쓴 쪽이 스스로 검토함"), (by, author))
        # A reviewer's own commit, which carries the review and nothing else, does not make a writer of them.
        self.review("astra-6.3", "claude-opus-5.6", "approve", "", "", "Co-Authored-By: Astra 6.3 <astra@example.com>")
        self.assertEqual(self.look(), ("pass", "astra-6.3"))
        self.assertTrue(c.same_name("Claude Opus 5.6", "claude-opus-5.6") and not c.same_name("devin", "claude-opus-5.6") and not c.same_name("", "x"))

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
        self.review(tree="e" * 40)                                               # a tree nobody has
        self.assertEqual(self.look()[0], "not_run")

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
        good = {"kind": "qa-win-live", "gui_status": "PASS", "gpu_bench_status": "PASS", "exit_code": 0, "crash_log_lines": 0, "git_commit": commit, "git_dirty": False}
        self.assertEqual(c.live_qa_problems("win-live-qa", good), [])
        for more in ({"gui_status": "PARTIAL"}, {"exit_code": 1}, {"crash_log_lines": 2}, {"git_dirty": True}, {"git_dirty": None}, {"git_commit": None}, {"kind": "evidence"}):
            self.assertTrue(c.live_qa_problems("win-live-qa", {**good, **more}), more)
        self.assertTrue(c.live_qa_problems("win-gpu-stems", {**good, "gpu_bench_status": "SKIPPED"}))
        file = self.evidence / "qa-result.json"

        def ack(*more: str) -> str:
            with mock.patch.object(h, "ROOT", self.root), contextlib.redirect_stdout(io.StringIO()):
                try:
                    return str(h.main(["ack", *more, "--note", "ran it", "--base", self.base]))
                except SystemExit as stopped:
                    return str(stopped.code)
        self.assertIn("qa-result.json", ack("win-live-qa"))
        file.write_text(json.dumps({**good, "gui_status": "PARTIAL"}), encoding="utf-8")
        self.assertIn("gui_status is PARTIAL", ack("win-live-qa", "--file", str(file)))
        file.write_text(json.dumps({**good, "git_commit": self.base}), encoding="utf-8")
        self.assertIn("have changed since", ack("win-live-qa", "--file", str(file)))
        file.write_text(json.dumps(good), encoding="utf-8")
        self.assertEqual(ack("win-live-qa", "--file", str(file)), "0")
        self.assertEqual(ack("eyes"), "0")                                        # acks.json itself may be ahead of the commit
        self.assertEqual((self.state("win-live-qa")[0], self.state()[0]), ("ACKED", "ACKED"))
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
        self.assertEqual(c.previous_release(self.root), "v0.1.0")
        receipt = self.verify(base="v0.1.0", stage="release")
        self.assertEqual((receipt["verdict"], receipt["exit_code"]), ("INCOMPLETE", 3))
        self.assertEqual({r["gate"]: r["status"] for r in receipt["hard"]}, {"review": "pass", "listening": "not_run"})
        self.assertSays(receipt["open"], "completion 체크가 말함")
        self.acks(c.waiver("listening", "no time", 3, TODAY))
        self.assertEqual(self.of(self.verify(base="v0.1.0", stage="release"), "listening"), {"gate": "listening", "status": "not_run", "why": "미룬 것은 출시에서 안 받음"})
        self.acks(c.ack("listening", "three made-up songs", self.tree(), TODAY))
        self.assertEqual((self.verify(base="v0.1.0", stage="release")["verdict"], self.verify(base="v0.1.0", stage="release")["exit_code"]), ("READY", 0))
        self.git("tag", "v0.2.0", head)
        self.assertEqual(c.previous_release(self.root), "v0.1.0")                 # the one being made is no last one
        self.commit()
        self.assertEqual((c.previous_release(self.root), c.previous_release(self.root, "v0.2.0")), ("v0.2.0", "v0.1.0"))

    def test_the_first_release_is_of_everything(self):
        self.assertEqual(c.previous_release(self.root), c.EMPTY_TREE)
        self.assertEqual({r["gate"] for r in self.verify(base=c.EMPTY_TREE, stage="release")["hard"]}, {"review", "listening", "eyes", "win-live-qa"})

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
        self.assertEqual(said([{**run, "event": "pull_request"}], done), "not_run")                 # that was a merge, not this commit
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
                     "scripts/completion.py", "scripts/render.py", c.POLICY, ".github/workflows/ci.yml", ".githooks/pre-push", "scripts/sign-win.ps1", "scripts/package-dmg.sh",
                     "scripts/build-app.sh", "engine/uv.lock", "windows/installer/AfterTake.iss", "THIRD_PARTY_NOTICES.md"):
            self.assertIn("review", self.asked(path), path)
        for path in ("engine/src/aftertake_engine/lyrics.py", "app/Sources/AfterTake/UI/Theme.swift", "windows/WinUI/Views/LibraryView.cs", "README.md"):
            self.assertNotIn("review", self.asked(path), path)

    def test_words_and_rules(self):
        self.assertEqual(self.asked("README.md", "windows/README.md", "SECURITY.md"), {"tier0"})
        for path in ("DESIGN.md", "CLAUDE.md", "AGENTS.md"):
            self.assertEqual(self.asked(path), {"tier0", "rules-read"}, path)

    def test_nothing_runs_less_than_before(self):
        """A path from each line of the old filters, and the jobs that ran for it."""
        engine, mac, windows = {"engine"}, {"mac"}, {"windows"}
        rules = c.Rules(self.policy)
        for path, before in {
            "engine/src/aftertake_engine/lyrics.py": engine | mac | windows, "engine/tests/test_codec.py": engine, "contract/golden/analysis.json": engine | mac | windows,
            "contract/cases/paths.json": engine | mac | windows, "contract/fixtures/marks.json": engine | mac | windows, "contract/schemas/core-commands.json": engine | mac | windows,
            ".github/workflows/engine.yml": engine | mac, ".github/workflows/windows-core.yml": mac | windows, "scripts/export-winui-icons.py": engine | windows,
            "scripts/bundle-win-engine.py": engine | windows, "scripts/build-lgpl-ffmpeg-win.sh": engine | windows, "scripts/build-lgpl-ffmpeg-mac.sh": engine,
            "app/Resources/AppIcon.icns": engine | mac | windows, "scripts/bundle-mac-engine.py": engine, "app/Sources/AfterTake/UI/Theme.swift": mac | windows,
            "app/Tests/AfterTakeTests/PlayerTests.swift": mac, "ios/Sources/AfterTakeiOS/AfterTakeiOSApp.swift": mac, "windows/core/src/lib.rs": windows,
            "windows/WinUI/MainWindow.cs": windows, "windows/i18n/extra.py": windows, "scripts/export-winui-strings.py": windows, "scripts/export-winui-theme.py": windows,
            "scripts/check-core-exports.py": windows, "scripts/build-win.ps1": windows, "scripts/sign-win.ps1": windows, "scripts/make-win-update-manifest.py": windows,
            "scripts/qa-win-live.ps1": windows, "scripts/harness.py": mac | windows, "scripts/mac-ui-smoke.py": mac, "scripts/build-app.sh": mac, "scripts/sync-strings.sh": mac,
            "app/Localizable.xcstrings": mac | windows, "app/Sources/AfterTake/Model/AppLanguage.swift": mac | windows, "app/Sources/AfterTakeCore/Audio/Analysis.swift": mac | windows,
            "global.json": windows, "LICENSE": windows, "THIRD_PARTY_NOTICES.md": windows,
        }.items():
            now = c.jobs((g for g in self.asked(path) if rules.hard(g)), rules)
            # tier 0 is in ci.yml's own job, for every push: a file only tier 0 reads needs no other
            self.assertLessEqual(before, now, path)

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
            "eyes: soft, and does not say why": lambda p: gates(p)["eyes"].pop("why_not_hard"),
            "app-tests: does not say what it leaves open": lambda p: gates(p)["app-tests"].pop("leaves_open"),
            "app-tests: neither hard nor soft": lambda p: gates(p)["app-tests"].update(kind="medium"),
            "app-tests: ci.yml has no job nothing": lambda p: gates(p)["app-tests"].update(ci={"job": "nothing"}),
            "app-tests: app-tests runs on Darwin, not Windows": lambda p: gates(p)["app-tests"].update(system="Windows"),
            "app-tests: tier 1 has no step x": lambda p: gates(p)["app-tests"].update(step="x"),
            "['colour'] mean nothing": lambda p: gates(p)["app-tests"].update(colour="red"),
            "hard at a release": lambda p: gates(p)["listening"].pop("at_release"),
            "docs: eyes is no hard gate": lambda p: classes(p)["docs"]["hard"].append("eyes"),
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


if __name__ == "__main__":
    unittest.main()
