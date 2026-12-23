"""What a change has to show before anyone may call it done. scripts/harness.py is the command; these are its rules.

The policy (contract/product/completion-policy.json) says which files ask for which gates. A gate is hard (it holds the
change back, and nothing waives it) or soft (it is shown, and the owner answers it). Everything a run proves is bound to a
git tree, which is what was in the folder, not to a commit: a run before the commit still counts after it, and a changed
message changes nothing.

Python 3.9+, standard library only. Only completion_said asks GitHub anything, through gh. Nothing here changes the checkout.
"""
from __future__ import annotations

import collections
import datetime
import functools
import hashlib
import json
import os
import re
import shutil
import subprocess
import tempfile
from pathlib import Path
from typing import Callable, Iterable, NamedTuple, Optional

PASS, FAIL, NOT_RUN = "pass", "fail", "not_run"
EVIDENCE_VERSION = 2                                     # 2: the tree before and after the run, and what was skipped
POLICY, ACKS = "contract/product/completion-policy.json", "contract/product/acks.json"
EMPTY_TREE = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"  # where a first commit began
FIXED = re.compile(r"[0-9a-f]{40}([0-9a-f]{24})?\Z")     # the full name of a tree or a commit: it never means anything else later
# Whose changes a second pair of eyes always reads (the owner's decision). Not in the policy file, which could drop it.
REVIEWED_CLASSES = ("contract", "audio", "judge", "signing", "packaging")
# Gates the rules below ask for by name.
BUILT_IN = ("tier0", "review", "no-test-changed", "flaky", "scope", "waived-again")


# -- git ----------------------------------------------------------------------------------------------------------------

def git(*args: str, root: Path, index: Optional[Path] = None, stdin: Optional[bytes] = None) -> bytes:
    """What git says, or LookupError. A hook's own GIT_DIR and GIT_INDEX_FILE would answer for another folder."""
    env = {k: v for k, v in os.environ.items() if not re.match(r"GIT_(DIR|WORK_TREE|INDEX_FILE|OBJECT_DIRECTORY|COMMON_DIR|PREFIX|NAMESPACE)$", k)}
    if index:
        env["GIT_INDEX_FILE"] = str(index)
    done = subprocess.run(["git", "-c", "core.quotepath=off", *args], cwd=str(root), env=env, input=stdin, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          stdin=subprocess.DEVNULL if stdin is None else None)
    if done.returncode != 0:
        raise LookupError(f"git {' '.join(args)}: {done.stderr.decode('utf-8', 'replace').strip() or f'exit {done.returncode}'}")
    return done.stdout


def say(*args: str, root: Path) -> str:
    return git(*args, root=root).decode("utf-8", "replace").strip()


@functools.lru_cache(maxsize=None)
def said_once(*args: str, root: Path) -> str:
    """What git says about things that cannot change: ask it only with full hashes. (A git that fails is asked again.)"""
    return say(*args, root=root)


def named(ref: str, kind: str, root: Path) -> str:
    ask = said_once if FIXED.match(ref) else say
    return ref if ref == EMPTY_TREE else ask("rev-parse", "--verify", "--quiet", "--end-of-options", f"{ref}^{{{kind}}}", root=root)


def commit_of(ref: str, root: Path) -> str:
    return named(ref, "commit", root)


def tree_of(ref: str, root: Path) -> str:
    return named(ref, "tree", root)


def tree_now(root: Path) -> str:
    """What is in the folder now, as git would commit it. Nothing is staged and no commit is made: the index is a copy."""
    with tempfile.TemporaryDirectory(prefix="aftertake-tree-") as temp:
        index = Path(temp) / "index"
        real = root / said_once("rev-parse", "--git-path", "index", root=root)
        if real.is_file():
            shutil.copy2(real, index)                    # with the times git goes by, so it reads only what changed
        git("add", "-A", root=root, index=index)
        return git("write-tree", root=root, index=index).decode("ascii").strip()


@functools.lru_cache(maxsize=None)
def changed_files(old: str, new: str, root: Path) -> tuple[str, ...]:
    if not (FIXED.match(old) and FIXED.match(new)):
        raise LookupError(f"not a full hash: {old} {new}")
    said = git("diff", "--name-only", "--no-renames", "-z", old, new, "--", root=root)
    return tuple(f for f in said.decode("utf-8", "replace").split("\0") if f)


def texts(tree: str, paths: Iterable[str], root: Path) -> dict[str, Optional[str]]:
    """The files as they are in `tree` (None: not there), in one call to git."""
    return dict((texts_once if FIXED.match(tree) else texts_of)(tree, tuple(paths), root))


def texts_of(tree: str, paths: tuple[str, ...], root: Path) -> dict[str, Optional[str]]:
    found: dict[str, Optional[str]] = dict.fromkeys(paths)
    asked = [p for p in found if "\n" not in p]
    said, at = git("cat-file", "--batch", root=root, stdin="".join(f"{tree}:{p}\n" for p in asked).encode("utf-8")) if asked else b"", 0
    for path in asked:
        end = said.index(b"\n", at)
        words, at = said[at:end].split(b" "), end + 1
        if words[-1] in (b"missing", b"ambiguous"):
            continue
        size = int(words[-1])
        if words[-2] == b"blob":
            found[path] = said[at:at + size].decode("utf-8", "replace")
        at += size + 1
    return found


texts_once = functools.lru_cache(maxsize=None)(texts_of)


def text_at(tree: str, path: str, root: Path) -> Optional[str]:
    return texts(tree, [path], root)[path]


def spec(text: Optional[str]) -> dict:
    """A JSON object, or {} for one that is not there or cannot be read (tier0 says so)."""
    try:
        found = json.loads(text or "{}")
    except ValueError:
        return {}
    return found if isinstance(found, dict) else {}


# -- what a change asks for ----------------------------------------------------------------------------------------------

@functools.lru_cache(maxsize=None)
def glob(pattern: str) -> "re.Pattern[str]":
    """`*` stays in one folder, `**` does not (fnmatch's `*` crosses folders)."""
    words = {"**/": "(?:.*/)?", "**": ".*", "*": "[^/]*"}
    return re.compile("".join(words.get(p, re.escape(p)) for p in re.split(r"(\*\*/|\*\*|\*)", pattern)) + r"\Z")


def classes_of(path: str, policy: dict) -> list[str]:
    return [name for name, c in policy["classes"].items()
            if any(glob(p).match(path) for p in c["paths"]) and not any(glob(p).match(path) for p in c.get("not", []))]


def plan(changed: Iterable[str], policy: dict) -> dict[str, list[str]]:
    """gate: the files that ask for it. A file in no class asks for every hard gate."""
    gates = policy["gates"]
    needs: dict[str, dict] = {g: {} for g, about in gates.items() if about.get("always")}
    for path in changed:
        mine = classes_of(path, policy)
        asked = [g for c in mine for g in policy["classes"][c]["hard"] + policy["classes"][c]["soft"]]
        for gate in asked if mine else [g for g, about in gates.items() if about["kind"] == "hard"]:
            needs.setdefault(gate, {})[path] = True
    return {gate: list(files) for gate, files in needs.items()}


class Rules:
    """The policy of this change and the one it started from, read as one. What either asks for is asked for, as the
    stricter one says it: a change cannot pass by first asking less of itself."""

    def __init__(self, *policies: dict):
        self.policies: list[dict] = []
        for policy in policies:
            if policy and policy not in self.policies:
                self.policies.append(policy)
        if not self.policies:
            raise LookupError(f"{POLICY} is not there")

    def plan(self, changed: Iterable[str]) -> dict[str, list[str]]:
        needs: dict[str, dict] = {}
        for policy in self.policies:
            for gate, files in plan(changed, policy).items():
                needs.setdefault(gate, {}).update(dict.fromkeys(files))
        return {gate: list(files) for gate, files in needs.items()}

    def gates(self) -> list[str]:
        return list(dict.fromkeys(g for p in self.policies for g in p["gates"]))

    def hard(self, gate: str) -> bool:
        return any(p["gates"].get(gate, {}).get("kind") == "hard" for p in self.policies)

    def forms(self, gate: str) -> list[dict]:
        """Every way the gate is written down. A gate that is hard in one of them is judged only by the hard ones."""
        found: list[dict] = []
        for policy in self.policies:
            about = policy["gates"].get(gate)
            if about and about not in found:
                found.append(about)
        return [f for f in found if f["kind"] == "hard"] or found

    def said(self, gate: str, key: str) -> object:
        return next((f[key] for f in self.forms(gate) if f.get(key)), None)

    def limits(self) -> dict[str, int]:
        return {k: min(p["limits"][k] for p in self.policies if k in p["limits"]) for k in self.policies[0]["limits"]}

    def classes(self, changed: Iterable[str]) -> list[str]:
        return sorted({c for f in changed for c in classes_of(f, self.policies[0]) or ["(분류 없음)"]})


# -- where a change began ----------------------------------------------------------------------------------------------

class Start(NamedTuple):
    base: str                                            # a commit, or the empty tree
    everything: bool = False                             # on main: also what this push did not ask for, so a hole in the globs shows
    odd: tuple = ()                                      # what a reviewer has to know about it


def start_of(base: str, root: Path, env: Optional[dict] = None) -> Start:
    """`auto` is what GitHub says about the event, for every event ci.yml runs on, and origin/main on a computer."""
    if base != "auto":
        return Start(commit_of(base, root))
    env = dict(os.environ if env is None else env)
    event = spec(Path(env["GITHUB_EVENT_PATH"]).read_text(encoding="utf-8")) if env.get("GITHUB_EVENT_PATH") else {}
    name = env.get("GITHUB_EVENT_NAME", "")
    if name.startswith("pull_request"):
        return Start(commit_of(event["pull_request"]["base"]["sha"], root))
    if env.get("GITHUB_REF") != "refs/heads/main":
        return Start(commit_of("origin/main", root))
    before, odd = str(event.get("before") or "") if name == "push" else "", ()
    if before.strip("0"):                                # all zeros: the branch is new
        try:
            git("merge-base", "--is-ancestor", commit_of(before, root), "HEAD", root=root)
            return Start(commit_of(before, root), True)
        except LookupError:
            odd = (f"main이 고쳐 써짐: 앞에 있던 {before[:7]}이 이제 main에 없음",)
    try:
        return Start(commit_of("HEAD~1", root), True, odd)
    except LookupError:
        return Start(EMPTY_TREE, True, odd)


def began(base: str, head: str, root: Path) -> str:
    """The last commit both sides have. What main did since is not this change's."""
    return base if base == EMPTY_TREE else said_once("merge-base", base, head, root=root)


def previous_release(root: Path, tag: str = "") -> str:
    """The newest v* tag before the commit checked out (not `tag`, the one being made), or the empty tree for a first release."""
    here = commit_of("HEAD", root)
    for name in say("tag", "--merged", "HEAD", "--list", "v*", "--sort=-v:refname", root=root).splitlines():
        if name != tag and commit_of(f"refs/tags/{name}", root) != here:
            return name
    return EMPTY_TREE


# -- what a change takes away -------------------------------------------------------------------------------------------

TEST_FILE = re.compile(r"(^|/)(tests|[\w.]*Tests)/|_tests\.rs$|/UiSmoke\.cs$")
SOURCE = re.compile(r"^(engine/src|app/Sources|ios/Sources|windows/core/src|windows/WinUI)/.*\.(py|swift|rs|cs|cpp|c|h)$")
TESTS = {
    ".py": re.compile(r"^[ \t]*(?:async )?def (test_\w+)", re.M),
    ".swift": re.compile(r"\bfunc (test\w+)|@Test\b[^{]*?\bfunc (\w+)"),
    ".rs": re.compile(r"#\[(?:tokio::)?test\][^{]*?\bfn (\w+)"),
}
SKIPS = re.compile(r"XCTSkip|XCTExpectFailure|pytest\.skip|mark\.skip|mark\.xfail|importorskip|unittest\.skip|skipTest\(|#\[ignore|cfg_attr\([^\]]*\bignore\b")
CHECKS = re.compile(r"\bCheck\(")                        # windows/WinUI/Core.Tests has no test names, only these
RANK = {"n/a": 0, "off": 0, "gap": 0, "beta": 1, "shipped": 2}
PRODUCT = "contract/product/"


def is_test(path: str) -> bool:
    return bool(TEST_FILE.search(path)) or path.endswith(".rs")          # Rust keeps its tests beside the code


def test_names(path: str, text: Optional[str]) -> list[str]:
    pattern = TESTS.get(Path(path).suffix) if is_test(path) else None
    return [m.group(m.lastindex or 0) for m in pattern.finditer(text or "")] if pattern else []


def fewer_tests(old: dict, new: dict) -> list[str]:
    """Tests that are nowhere in the changed files any more (one that moved is not gone), and more that are skipped."""
    names = {side: collections.Counter(n for path, text in files.items() for n in test_names(path, text)) for side, files in (("old", old), ("new", new))}
    gone, found = names["old"] - names["new"], []
    for path, text in old.items():
        for name in test_names(path, text):
            if gone[name] > 0 and name not in test_names(path, new[path]):
                gone[name] -= 1
                found.append(f"{path}: 시험 {name} 없어짐")

    def skips(files: dict) -> dict:
        # a new file's own skips take nothing away, unless its tests came from somewhere else
        return {p: len(SKIPS.findall(t or "")) for p, t in files.items()
                if is_test(p) and (old[p] is not None or any(names["old"][n] for n in test_names(p, new[p])))}
    before, after = skips(old), skips(new)
    if sum(after.values()) > sum(before.values()):
        found += [f"{p}: 건너뛰는 곳 {after[p] - before[p]}개 늘어남" for p in after if after[p] > before[p]]
    for path, text in old.items():
        if path.endswith(".cs") and is_test(path) and text:
            less = len(CHECKS.findall(text)) - len(CHECKS.findall(new[path] or ""))
            if less > 0:
                found.append(f"{path}: 점검 {less}개 줄어듦")
    return found


def looser(old: dict, new: dict) -> list[str]:
    """What a policy asks for less than the one before it."""
    found = []
    for gate, about in old.get("gates", {}).items():
        now = new.get("gates", {}).get(gate)
        if now is None:
            found.append(f"게이트 {gate} 없어짐")
            continue
        for key in sorted(({*about, *now}) - {"leaves_open", "why_not_hard"}):
            was, value = about.get(key), now.get(key)
            stricter = (key == "kind" and value == "hard") or (key == "level" and value == "OWNER_ACK") or (was is None and key != "or_record")
            if was != value and not stricter and not (now.get("kind") == "hard" and key in ("level", "at_release", "record")):
                found.append(f"{gate}: {key} {show(was)} → {show(value)}")
    for name, c in old.get("classes", {}).items():
        now = new.get("classes", {}).get(name)
        if now is None:
            found.append(f"분류 {name} 없어짐")
            continue
        for part in ("paths", "hard", "soft"):
            found += [f"{name}: {part}에서 {x} 빠짐" for x in c[part] if x not in now.get(part, []) and not (part == "soft" and x in now.get("hard", []))]
        found += [f"{name}: {x}은 이제 예외" for x in now.get("not", []) if x not in c.get("not", [])]
    found += [f"한도 {k}: {v} → {new.get('limits', {}).get(k)}" for k, v in old.get("limits", {}).items() if new.get("limits", {}).get(k, v + 1) > v]
    return found


def show(value: object) -> str:
    return "없음" if value is None else value if isinstance(value, str) else json.dumps(value, ensure_ascii=False)


def weaker_product(name: str, old: dict, new: dict) -> list[str]:
    found = []
    if name == "features":
        now = {f["id"]: f for f in new.get("features", [])}
        for feature in old.get("features", []):
            for side in ("mac", "windows"):
                was, is_now = feature[side]["status"], now.get(feature["id"], {}).get(side, {}).get("status")
                if is_now is None or RANK.get(is_now, 0) < RANK[was]:
                    found.append(f"{feature['id']} ({side}) {was} → {is_now or '없음'}")
    elif name == "invariants":
        now = {i["id"]: i for i in new.get("invariants", [])}
        for rule in old.get("invariants", []):
            mine = now.get(rule["id"])
            if mine is None:
                found.append(f"{rule['id']} 없어짐")
                continue
            for part in ("tests", "ui_smoke", "lint"):
                found += [f"{rule['id']}에서 {x} 빠짐" for x in rule.get(part, []) if x not in mine.get(part, [])]
            if mine.get("rule") != rule.get("rule"):
                found.append(f"{rule['id']}의 글이 바뀜")
    elif name == "gates":
        now = {t["tier"]: t["steps"] for t in new.get("tiers", [])}
        found += [f"tier {t['tier']}에서 {s} 빠짐" for t in old.get("tiers", []) for s in t["steps"] if s not in now.get(t["tier"], [])]
        apart = new.get("environment", {}).get("isolated", {}).get("names", [])
        found += [f"{n}을 이제 떼어 놓지 않음" for n in old.get("environment", {}).get("isolated", {}).get("names", []) if n not in apart]
    elif name == "completion-policy":
        found = looser(old, new)
    elif name == "acks":
        kept = new.get("acks", [])
        found += [f"{a.get('gate')}의 {a.get('made')} 기록이 없어지거나 바뀜" for a in old.get("acks", []) if a not in kept]
    return [f"{name}.json: {x}" for x in found]


def weaker(old_tree: str, new_tree: str, root: Path) -> list[str]:
    """What a change takes away: tests, expected results, promises, rules. Adding is never on this list, so ordinary work
    does not see it. A test whose name stays and whose body asks less is not found here: that is a reviewer's to see."""
    changed = changed_files(old_tree, new_tree, root)
    specs = {f"{PRODUCT}{n}.json": n for n in ("completion-policy", "gates", "invariants", "features", "acks")}
    looked = [f for f in changed if f in specs or is_test(f) or f.startswith(("contract/golden/", "contract/cases/"))]
    old, new = texts(old_tree, looked, root), texts(new_tree, looked, root)
    found = []
    for path, name in specs.items():
        if old.get(path) is not None:
            found += [f"{name}.json 없어짐"] if new[path] is None else weaker_product(name, spec(old[path]), spec(new[path]))
    found += fewer_tests({p: old[p] for p in looked if p not in specs}, {p: new[p] for p in looked if p not in specs})
    found += [f"{p}: 정답 파일이 {'없어짐' if new[p] is None else '바뀜'}" for p in looked
              if p.startswith(("contract/golden/", "contract/cases/")) and old[p] is not None]
    return found


def no_test_changed(changed: Iterable[str]) -> list[str]:
    source = [f for f in changed if SOURCE.search(f) and not TEST_FILE.search(f)]
    return [] if any(TEST_FILE.search(f) for f in changed) else source


# -- one change ----------------------------------------------------------------------------------------------------------

class Change:
    """From where it began to what is in the folder now, under the strictest of the policies on the way."""

    def __init__(self, root: Path, start: Start):
        self.root, self.start = root, start
        self.tree, self.head = tree_now(root), commit_of("HEAD", root)
        self.began = began(start.base, self.head, root)
        policies = [spec(text_at(ref, POLICY, root)) for ref in (self.tree, self.began, start.base)]
        self.had_policy = bool(policies[1])
        self.rules = Rules(*policies)
        self.changed = changed_files(tree_of(self.began, root), self.tree, root)
        self.less = [*start.odd, *weaker(tree_of(self.began, root), self.tree, root)]
        self.acks = spec(text_at(self.tree, ACKS, root)).get("acks", [])

    def counts(self, tree: object, gate: str) -> bool:
        """A record is stale for a gate once a file that asks for the gate has changed since: the same globs say both."""
        if tree == self.tree:
            return True
        try:
            return gate not in self.rules.plan(changed_files(str(tree), self.tree, self.root))
        except LookupError:                              # a tree this clone does not have
            return False

    def needs(self, everything: bool = False) -> dict[str, list[str]]:
        found = self.rules.plan(self.changed)
        if everything or self.start.everything:
            for gate in self.rules.gates():
                if self.rules.hard(gate) and self.rules.said(gate, "ci"):
                    found.setdefault(gate, [])
        if self.less:
            found.setdefault("review", []).extend(self.less)
        if no_test_changed(self.changed):
            found.setdefault("no-test-changed", no_test_changed(self.changed))
        return {g: found[g] for g in [*self.rules.gates(), *found] if g in found}


def jobs(needs: Iterable[str], rules: Rules) -> set[str]:
    """The jobs of ci.yml those gates are proven by."""
    return {f["ci"]["job"] for gate in needs for f in rules.forms(gate) if f.get("ci")}


# -- what was run --------------------------------------------------------------------------------------------------------

class Look(NamedTuple):
    status: str                                          # pass, fail or not_run
    why: str
    record: dict = {}


def refused(evidence: dict) -> Optional[str]:
    """Why a run counts for nothing, whatever it says."""
    before, after = str(evidence.get("tree_before")), str(evidence.get("tree_after"))
    if evidence.get("schema_version") != EVIDENCE_VERSION:
        return "옛 형식의 증거"
    if not (FIXED.match(before) and FIXED.match(after)):
        return "어느 파일로 돌렸는지 없음"
    return "도는 동안 파일이 바뀜" if before != after else None


def hollow(step: dict) -> bool:
    """It says pass over a result that is not one."""
    result = step.get("result") or {}
    return step.get("status") == PASS and (result.get("status", PASS) != PASS or any(result.get(k, 0) != 0 for k in ("exit_code", "unhandled_exceptions", "crash_log_lines")))


def read_records(folder: Optional[Path]) -> list[dict]:
    """The runs and reviews left in a folder, oldest first."""
    found = []
    for file in sorted(folder.rglob("*.json")) if folder and folder.is_dir() else []:
        try:
            data = file.read_bytes()
            record = json.loads(data.decode("utf-8"))
        except (OSError, ValueError):
            continue
        if isinstance(record, dict) and record.get("kind") in ("evidence", "review"):
            found.append({**record, "file": file.name, "sha256": hashlib.sha256(data).hexdigest()})
    return sorted(found, key=lambda r: str(r.get("made")))


def of_steps(gate: str, about: dict, records: list[dict], change: Change) -> Look:
    """A gate that is a step of tier 1: the newest run that still counts."""
    seen, why = [], "안 돌림"
    for r in records:
        if r["kind"] != "evidence" or about.get("system") not in (None, r.get("system")):
            continue
        for step in [s for s in r.get("steps") or [] if s.get("id") == about["step"]]:
            status, result = step.get("status"), step.get("result") or {}
            if status == "blocked_env":
                why = f"이 컴퓨터에서 못 돌림: {first(step.get('detail'))}"
            elif status not in (PASS, FAIL):
                continue
            elif refused(r):
                why = str(refused(r))
            elif not change.counts(r["tree_after"], gate):
                why = "마지막 변경보다 오래된 증거"
            elif status == PASS and result.get("app_source") == "given":
                why = "어디서 만든 앱인지 모름"
            elif status == PASS and about["step"] == "win-ui-smoke" and not change.counts(result.get("git_tree"), gate):
                why = "다른 소스로 만든 AfterTake.exe"
            else:
                seen.append((FAIL if hollow(step) else status, step, r))
    if not seen:
        return Look(NOT_RUN, why)
    status, step, record = seen[-1]
    row = {"file": record["file"], "sha256": record["sha256"], "tests": step.get("tests")}
    if status == PASS and any(s == FAIL and r["tree_after"] == record["tree_after"] for s, _, r in seen):
        row["flaky"] = True
    return Look(status, first(step.get("detail")), row)


def first(text: object) -> str:
    return (str(text or "").splitlines() or [""])[0]


# -- the second pair of eyes ---------------------------------------------------------------------------------------------

REVIEWED = re.compile(r"Reviewed-Tree: ([0-9a-f]{40}) (approve|changes) by=(\S+) author=(\S+)\s*\Z")


def same_name(one: str, other: str) -> bool:
    """`claude-opus-5.6` and `Claude Opus 5.6` are one writer, and so is `opus-5.6`."""
    a, b = (re.sub(r"[\W_]", "", name.casefold()) for name in (one, other))
    return bool(a and b) and (a == b or (min(len(a), len(b)) >= 4 and (a in b or b in a)))


def said_in_commits(base: str, head: str, root: Path) -> tuple[list[dict], set[str]]:
    """The reviews in the messages since `base`, oldest first, and who wrote the changes (a commit that only carries a review writes none)."""
    reviews, writers, trees = [], set(), {}
    span = head if base == EMPTY_TREE else f"{base}..{head}"
    for entry in git("log", "--reverse", "--topo-order", "--format=%x1e%H%x1f%T%x1f%P%x1f%ct%x1f%B", span, root=root).decode("utf-8", "replace").split("\x1e")[1:]:
        commit, tree, parents, when, body = entry.split("\x1f", 4)
        trees[commit] = tree
        for line in body.splitlines():
            found = REVIEWED.match(line)
            if found:
                made = datetime.datetime.fromtimestamp(int(when), datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
                reviews.append({"kind": "review", "tree": found[1], "verdict": found[2], "reviewer": found[3], "author": found[4], "made": made, "file": f"commit {commit[:7]}"})
            elif line.startswith("Reviewed-Tree:"):
                reviews.append({"kind": "review", "verdict": "unreadable", "file": f"commit {commit[:7]}"})
        mother = parents.split(" ")[0]
        if tree != (trees.get(mother) or (tree_of(mother, root) if mother else EMPTY_TREE)):
            writers |= set(re.findall(r"(?mi)^co-authored-by: *([^<\n]+?) *<", body))
    return reviews, writers


def of_review(reviews: list[dict], writers: set[str], change: Change) -> Look:
    """An approval by somebody else, of a tree nothing under review has changed since. A reviewer's newest word is the one
    that counts, and one who asked for changes has to say so again."""
    last: dict[str, dict] = {}
    why = "검토 기록 없음"
    for r in reviews:
        if r.get("verdict") not in ("approve", "changes"):
            why = f"못 읽는 검토 줄 ({r['file']})"
        elif not r.get("reviewer") or any(same_name(str(r["reviewer"]), w) for w in {str(r.get("author") or ""), *writers}):
            why = "쓴 쪽이 스스로 검토함"
        else:
            last[re.sub(r"[\W_]", "", r["reviewer"].casefold())] = r
    for r in last.values():
        if r["verdict"] == "changes":
            return Look(FAIL, f"{r['reviewer']}: 고치라고 함", r)
    for r in reversed(list(last.values())):
        if not change.counts(r.get("tree"), "review"):
            why = "마지막 변경 전에 검토함"
        elif r["tree"] != change.tree and weaker(r["tree"], change.tree, change.root):
            why = "검토한 뒤에 또 약해짐"
        else:
            return Look(PASS, str(r["reviewer"]), r)
    return Look(NOT_RUN, why)


# -- the owner's word --------------------------------------------------------------------------------------------------

def today_utc() -> datetime.date:
    return datetime.datetime.now(datetime.timezone.utc).date()


def day(text: object) -> datetime.date:
    return datetime.date.fromisoformat(str(text))


def waived_since_look(gate: str, acks: list[dict]) -> int:
    count = 0
    for a in acks:
        if a["gate"] == gate:
            count = count + 1 if a["what"] == "waiver" else 0
    return count


def check_acks(acks: list, rules: Rules) -> list[str]:
    """What is wrong with the owner's records, by the file alone. The day it is read on plays no part: a waiver that ran out
    turns no unrelated work red."""
    found: list[str] = []
    limits, good = rules.limits(), []
    for n, a in enumerate(acks, 1):
        where = f"acks.json {n}"
        try:
            gate, what, made = a["gate"], a["what"], day(a["made"])
            until = day(a["until"]) if what == "waiver" else made
            fine = isinstance(a["note"], str) and a["note"].strip() and what in ("ack", "waiver")
        except (KeyError, TypeError, ValueError) as e:
            found.append(f"{where}: not a record ({type(e).__name__}: {e})")
            continue
        forms = rules.forms(gate)
        if not fine:
            found.append(f"{where}: an ack or a waiver says what it is and why")
        elif not forms:
            found.append(f"{where}: no such gate: {gate}")
        elif rules.hard(gate):
            found.append(f"{where}: {gate} is hard: nothing waives it and nobody answers for it")
        elif rules.said(gate, "level") != "OWNER_ACK":
            found.append(f"{where}: {gate} is a warning: there is nothing to answer")
        elif good and made < day(good[-1]["made"]):
            found.append(f"{where}: made before the one above it. Records are added at the end")
        elif what == "ack" and not FIXED.match(str(a.get("tree"))):
            found.append(f"{where}: an ack is of a tree")
        elif what == "waiver" and not 1 <= (until - made).days <= limits["waiver_days"]:
            found.append(f"{where}: a waiver lasts 1 to {limits['waiver_days']} days")
        elif what == "waiver" and waived_since_look(gate, good) > limits["waiver_renewals"]:
            found.append(f"{where}: {gate} was put off {limits['waiver_renewals'] + 1} times already. Look at it, or take the gate out")
        elif what == "waiver" and len(open_waivers([g for g in good if g["gate"] != gate], made)) >= limits["open_waivers"]:
            found.append(f"{where}: {limits['open_waivers']} waivers were open already")
        else:
            good.append(a)
    return found


def open_waivers(acks: list[dict], today: datetime.date) -> list[dict]:
    newest = {a["gate"]: a for a in acks}
    return [a for a in newest.values() if a["what"] == "waiver" and day(a["until"]) >= today]


def of_owner(gate: str, change: Change, today: datetime.date, release: bool = False) -> tuple[str, str]:
    """ACKED, WAIVED or NEEDS_OWNER_ACK. An ack lasts until a file that asks for the gate changes, a waiver until its day,
    and a release takes no waiver."""
    if check_acks(change.acks, change.rules):
        return "NEEDS_OWNER_ACK", "acks.json이 규칙에 안 맞음"
    why = "아직 확인 전"
    for a in reversed([a for a in change.acks if a["gate"] == gate]):
        if a["what"] == "ack":
            if change.counts(a["tree"], gate):
                return "ACKED", a["note"]
            why = "확인한 뒤에 바뀜"
            break
        if release:
            why = "미룬 것은 출시에서 안 받음"
        elif day(a["until"]) >= today:
            return "WAIVED", f"{a['until']}까지: {a['note']}"
        elif why == "아직 확인 전":
            why = f"{a['until']}에 미룬 기한이 끝남"
    return "NEEDS_OWNER_ACK", why


def with_record(acks: list[dict], record: dict, rules: Rules) -> list[dict]:
    """The records with one more, or SystemExit with why not."""
    problems = check_acks([*acks, record], rules)
    if problems:
        raise SystemExit("\n".join(p.split(": ", 1)[1] if p.startswith(f"acks.json {len(acks) + 1}: ") else p for p in problems))
    return [*acks, record]


def waiver(gate: str, note: str, days: int, today: datetime.date) -> dict:
    return {"gate": gate, "what": "waiver", "made": today.isoformat(), "until": (today + datetime.timedelta(days=days)).isoformat(), "note": note.strip()}


def ack(gate: str, note: str, tree: str, today: datetime.date, proof: Optional[dict] = None) -> dict:
    return {"gate": gate, "what": "ack", "made": today.isoformat(), "tree": tree, "note": note.strip(), **({"proof": proof} if proof else {})}


# What a run of scripts/qa-win-live.ps1 has to say for each gate it answers.
LIVE_QA = {"win-live-qa": ("gui_status",), "win-gpu-stems": ("gpu_bench_status",)}


def live_qa_problems(gate: str, result: dict) -> list[str]:
    found = [f"{key} is {result.get(key)}" for key in LIVE_QA.get(gate, ()) if result.get(key) != "PASS"]
    found += [f"{key} is {result.get(key)}" for key in ("exit_code", "crash_log_lines") if result.get(key) != 0]
    if result.get("git_dirty") is not False:
        found.append("the bundle was made with changes that are in no commit, or does not say")
    if result.get("kind") != "qa-win-live":
        found.append("it is no result of scripts/qa-win-live.ps1")
    if not FIXED.match(str(result.get("git_commit"))):
        found.append("it does not say which commit the bundle was made from")
    return found


# -- the verdict ---------------------------------------------------------------------------------------------------------

def of_job(about: dict, needs: dict) -> Look:
    job, wanted = about["ci"]["job"], about["ci"].get("output")
    said = needs.get(job) or {}
    result = said.get("result")
    if result == "success" and wanted:
        got = (said.get("outputs") or {}).get(wanted)
        if got != about["ci"]["value"]:
            return Look(NOT_RUN, f"job {job}: {wanted}={got or '없음'}")
    return Look({"success": PASS, "failure": FAIL}.get(str(result), NOT_RUN), f"job {job}: {result or '없음'}")


def verify(change: Change, *, records: Iterable[dict] = (), author: str = "", tier0: Optional[Look] = None, needs: Optional[dict] = None, trusted: bool = False,
           system: str = "Darwin", everything: bool = False, stage: str = "done", expect: Iterable[str] = (), opened: Iterable[str] = (),
           today: Optional[datetime.date] = None) -> dict:
    """The receipt. `needs`: what ci.yml's jobs came to; without it, the records on this computer count, and what this
    computer cannot run is left to CI by name. Only a `trusted` run (GitHub's own) may say DONE."""
    today, release, rules, root = today or today_utc(), stage == "release", change.rules, change.root
    needed, expect = change.needs(everything), list(expect)
    reviews, writers = said_in_commits(change.began, change.head, root)
    if needs is None:
        reviews = sorted([*reviews, *(r for r in records if r["kind"] == "review")], key=lambda r: str(r.get("made")))
    hard, left, soft = [], [], []

    def look(gate: str, about: dict) -> Look:
        if gate == "review":
            # Over a whole release, one's writer is another's reviewer: each was judged when it was made.
            return of_review(reviews, set() if release else {author, *writers} - {""}, change)
        if needs is not None:
            found = of_job(about, needs) if about.get("ci") else Look(NOT_RUN, "CI가 이 게이트를 모름")
        elif gate == "tier0":
            found = tier0 or Look(NOT_RUN, "안 돌림")
        elif about.get("step"):
            found = of_steps(gate, about, list(records), change)
        else:
            found = Look(NOT_RUN, "CI만 돌림")
        if found.status == NOT_RUN and about.get("or_record") and of_owner(about["or_record"], change, today, release=True)[0] == "ACKED":
            return Look(PASS, f"주인 PC의 {about['or_record']}")
        return found

    def here(gate: str, about: dict) -> bool:
        return gate in ("tier0", "review") or bool(about.get("step") and about.get("system") in (None, system))

    for gate, files in needed.items():
        forms = rules.forms(gate)
        if rules.hard(gate):
            if release and gate != "review":
                continue                                 # the machine's part is in the commit's `completion` check
            looks = [(look(gate, about), about) for about in forms]
            found, about = min(looks, key=lambda pair: (FAIL, NOT_RUN, PASS).index(pair[0].status))
            if found.status == NOT_RUN and needs is None and not here(gate, about):
                left.append({"gate": gate, "job": about["ci"]["job"], "why": found.why})
                continue
            row = {"gate": gate, "status": found.status, "why": found.why}
            row.update({k: found.record[k] for k in ("tests", "file", "sha256") if found.record.get(k)})
            hard.append(row)
            if found.record.get("flaky"):
                soft.append({"gate": "flaky", "status": "WARN", "why": f"{gate}: 같은 파일에서 앞서 실패함"})
        elif rules.said(gate, "level") == "OWNER_ACK":
            state, why = of_owner(gate, change, today, release)
            if release and rules.said(gate, "at_release") == "hard":
                hard.append({"gate": gate, "status": PASS if state == "ACKED" else NOT_RUN, "why": why})
                continue
            soft.append({"gate": gate, "status": state, "why": why})
            if state == "WAIVED" and waived_since_look(gate, change.acks) > 1:
                soft.append({"gate": "waived-again", "status": "WARN", "why": f"{gate}: 보지 않고 {waived_since_look(gate, change.acks)}번째 미룸"})
        else:
            soft.append({"gate": gate, "status": "WARN", "why": some(files)})
    outside = [f for f in change.changed if expect and not any(glob(p).match(f) for p in expect)]
    if outside:
        soft.append({"gate": "scope", "status": "WARN", "why": f"말한 범위 밖: {some(outside)}"})
    for job, said in (needs or {}).items():              # a job nobody asked about that did not go well is still not fine
        if said.get("result") not in ("success", "skipped") and job not in jobs(needed, rules):
            hard.append({"gate": f"job {job}", "status": FAIL, "why": str(said.get("result"))})
    head_tree = tree_of(change.head, root)
    if needs is not None and change.tree != head_tree:
        hard.append({"gate": "tree", "status": FAIL, "why": "커밋에 없는 파일이 있음"})

    states = {h["status"] for h in hard}
    verdict = "FAIL" if FAIL in states else "INCOMPLETE" if NOT_RUN in states or not (hard or release) else "DONE" if trusted and needs is not None else "READY"
    limits = [f"{h['gate']}: {rules.said(h['gate'], 'leaves_open')}" for h in hard if h["status"] == PASS and rules.said(h["gate"], "leaves_open")]
    if release:
        limits += ["completion: 기계 시험은 이 커밋의 completion 체크가 말함"]
        limits += [f"{g}: {rules.said(g, 'proven_by')}이 만들면서 확인함" for g in rules.gates() if rules.said(g, "proven_by")]
    if not change.had_policy:
        limits.append(f"정책: 시작한 곳({change.began[:7]})에는 정책이 없어 이 변경의 정책으로만 봄")
    policy = change.rules.policies[0]
    return {
        "schema_version": 1, "kind": "receipt", "verdict": verdict, "stage": stage, "issuer": "ci" if trusted and needs is not None else "local",
        "git_head": change.head, "tree": change.tree, "committed": change.tree == head_tree, "base": change.began,
        "policy_sha256": hashlib.sha256(json.dumps(policy, sort_keys=True).encode("utf-8")).hexdigest(), "policies": len(change.rules.policies),
        "changed_files": len(change.changed), "classes": rules.classes(change.changed),
        "hard": hard, "left_to_ci": left, "soft": soft, "weaker": change.less,
        "open": [*(f"직접 적음: {o.strip()}" for o in opened if o.strip()), *limits],
        "exit_code": {"FAIL": 1, "INCOMPLETE": 3}.get(verdict, 0),
    }


def some(items: list[str]) -> str:
    return items[0] + (f" 외 {len(items) - 1}개" if len(items) > 1 else "") if items else ""


def crashed(problem: str, stage: str) -> dict:
    """The receipt of a check that broke: a check that breaks has not passed."""
    return {"schema_version": 1, "kind": "receipt", "verdict": "FAIL", "stage": stage, "issuer": "local", "git_head": "", "tree": "", "committed": True, "base": "",
            "changed_files": 0, "classes": [], "hard": [{"gate": "verify-done", "status": FAIL, "why": problem}], "left_to_ci": [], "soft": [], "weaker": [], "open": [], "exit_code": 1}


# -- the policy itself ----------------------------------------------------------------------------------------------------

CLASS_KEYS, GATE_KEYS = {"paths", "not", "hard", "soft"}, {"kind", "always", "step", "system", "ci", "record", "or_record", "level", "at_release", "proven_by", "why_not_hard", "leaves_open"}
JUDGES = ("scripts/harness.py", "scripts/completion.py", "scripts/render.py", POLICY, ".github/workflows/ci.yml", ".github/workflows/windows-release.yml", ".githooks/pre-push")


def check_policy(policy: dict, files: list[str], tier1: dict, tier2: list[str], ci_jobs: Iterable[str]) -> list[str]:
    """What is wrong with the policy. `tier1`: each step and the system it needs; `files`: all of git's."""
    found: list[str] = []

    def need(ok: object, what: str) -> None:
        if not ok:
            found.append(what)
    gates, classes = policy["gates"], policy["classes"]
    ci_jobs = set(ci_jobs)
    asked = {g for c in classes.values() for g in [*c["hard"], *c["soft"]]}
    for gate, about in gates.items():
        hard = about.get("kind") == "hard"
        need(not set(about) - GATE_KEYS, f"{gate}: {sorted(set(about) - GATE_KEYS)} mean nothing")
        need(about.get("kind") in ("hard", "soft"), f"{gate}: neither hard nor soft")
        need(gate in asked or about.get("always") or gate in BUILT_IN or about.get("proven_by"), f"{gate}: no class asks for it")
        if hard:
            need(about.get("leaves_open"), f"{gate}: does not say what it leaves open")
            need(gate == "review" or about.get("ci"), f"{gate}: hard, and no job of ci.yml proves it")
        else:
            need(about.get("why_not_hard"), f"{gate}: soft, and does not say why it is not hard")
            need(about.get("level") in ("OWNER_ACK", "WARN"), f"{gate}: a soft gate is OWNER_ACK or WARN")
            need("ci" not in about and "step" not in about, f"{gate}: a machine proves it, so it is hard")
        if about.get("ci"):
            need(about["ci"].get("job") in ci_jobs, f"{gate}: ci.yml has no job {about['ci'].get('job')}")
            need(("output" in about["ci"]) == ("value" in about["ci"]), f"{gate}: an output goes with the value it has to have")
        if about.get("step"):
            step = about["step"]
            need(step in tier1, f"{gate}: tier 1 has no step {step}")
            need(tier1.get(step) in (None, about.get("system")), f"{gate}: {step} runs on {tier1.get(step)}, not {about.get('system')}")
        if about.get("or_record"):
            need(gates.get(about["or_record"], {}).get("level") == "OWNER_ACK", f"{gate}: {about['or_record']} is no answer of the owner's")
    for gate in BUILT_IN:
        need(gate in gates, f"the gate {gate} is not there")
    need(gates.get("tier0", {}).get("always") is True and gates.get("tier0", {}).get("kind") == "hard", "tier0 is hard and always asked for")
    need(gates.get("review", {}).get("kind") == "hard", "review is hard")
    for step in tier1:
        need(any(a.get("step") == step for a in gates.values()), f"no gate asks for tier 1's {step}")
    release = {g for g, a in gates.items() if a.get("at_release") == "hard"}
    need(release == set(tier2), f"hard at a release: {sorted(release)}; tier 2 in gates.json: {sorted(tier2)}")
    for name, c in classes.items():
        need(not set(c) - CLASS_KEYS, f"{name}: {sorted(set(c) - CLASS_KEYS)} mean nothing")
        for kind in ("hard", "soft"):
            for gate in c[kind]:
                need(gates.get(gate, {}).get("kind") == kind, f"{name}: {gate} is no {kind} gate")
        for pattern in [*c["paths"], *c.get("not", [])]:
            need(any(glob(pattern).match(f) for f in files), f"{name}: {pattern} is no file's name any more")
    for name in REVIEWED_CLASSES:
        need("review" in classes.get(name, {}).get("hard", []), f"{name}: always asks for a review")
    for path in JUDGES:
        need("review" in plan([path], policy) and classes_of(path, policy), f"{path} judges changes, and nothing asks for a review of it")
    for path in files:
        need(classes_of(path, policy), f"{path}: in no class of completion-policy.json. Say there what a change to it has to show")
    limits = policy["limits"]
    need(set(limits) == {"waiver_days", "waiver_renewals", "open_waivers"} and all(type(v) is int and v >= 0 for v in limits.values()), f"limits: {limits}")
    return found


# -- a release --------------------------------------------------------------------------------------------------------------

def ask_github(path: str) -> dict:
    done = subprocess.run(["gh", "api", path], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60)
    if done.returncode != 0:
        raise LookupError(f"gh api {path}: {done.stderr.decode('utf-8', 'replace').strip()}")
    return json.loads(done.stdout.decode("utf-8"))


def completion_said(commit: str, repository: str, branch: str = "", ask: Callable[[str], dict] = ask_github) -> Look:
    """What the `completion` job of ci.yml came to for a commit. The newest run counts. A pull request's run is of a merge
    that is not this commit, and `branch` leaves out the runs of any other branch."""
    runs = [r for r in ask(f"repos/{repository}/actions/workflows/ci.yml/runs?head_sha={commit}&per_page=100")["workflow_runs"]
            if r.get("head_sha") == commit and r.get("event") in ("push", "workflow_dispatch") and branch in ("", r.get("head_branch"))]
    if not runs:
        return Look(NOT_RUN, f"ci.yml never ran for {commit[:12]}" + (f" on {branch}" if branch else ""))
    run = max(runs, key=lambda r: r["id"])
    said = [j.get("conclusion") or j.get("status") for j in ask(f"repos/{repository}/actions/runs/{run['id']}/jobs?per_page=100")["jobs"] if j.get("name") == "completion"]
    where = f"completion of run {run['id']} ({run.get('head_branch')}, {commit[:12]})"
    if said == ["success"]:
        return Look(PASS, f"{where}: success")
    return Look(FAIL if "failure" in said else NOT_RUN, f"{where}: {', '.join(map(str, said)) or 'not there yet'}")
