#!/usr/bin/env python3
"""One command for each tier of checks, and one result for each run.

    scripts/harness.py privacy-check                     nothing private is in git, or about to be
    scripts/harness.py tier0 [--evidence-out FILE]       everything that needs no build (seconds; both CIs run it)
    scripts/harness.py tier1 [--exe AfterTake.exe] [--only STEP] [--evidence-out FILE]
                                                         the test suites and the real window, in a folder of their own
    scripts/harness.py ui-smoke --exe AfterTake.exe [--out ui-smoke.json] [--require-pass]
                                                         Windows: the app's own --ui-smoke, run apart and read strictly
                                                         (--require-pass, a release: a window nobody could test is no pass)
    scripts/harness.py parity-table                      contract/product/features.json as a table
    scripts/harness.py report --evidence FILE [FILE ...] what those runs say about this commit, on one screen (no verdict)

    scripts/harness.py plan [--base origin/main] [--paths GLOB ...] [--all] [--github-output]
                                                         what a change has to show, and where that is run
    scripts/harness.py verify-done [--base origin/main] [--run] [--open TEXT] [--expect GLOB ...]
                                                         the receipt: whether it may be called done (scripts/completion.py)
    scripts/harness.py verify-done --stage release [--platform mac|windows|all] --base SHA
                                                         the owner's answers since the last release: the shared ones, and
                                                         those of the platform that is being released. SHA is what
                                                         previous-release says: without --base it is refused (2)
    scripts/harness.py review --verdict approve|changes --by ID --author ID
                                                         somebody else's word on the tree here, as a line for a commit message
    scripts/harness.py ack GATE --note TEXT [--file qa-result.json]
    scripts/harness.py waive GATE --reason TEXT --days N the owner's word on a soft gate: looked at, or put off until a day
    scripts/harness.py completion-status --commit SHA --repository OWNER/NAME [--branch main]
    scripts/harness.py previous-release --repository OWNER/NAME [--platform mac|windows|all] [--tag TAG]
                                                         for a release: what CI said of a commit, and which commit the last
                                                         release is of

What is checked is written down in contract/product/*.json: features, AutomationIds, invariants, gates, and what a change
has to show (completion-policy.json). This script holds those files to the source, so they cannot drift from it.

A step ends in one of four ways: pass, fail, blocked_env (this machine cannot run it) and skip (not run here). Only
pass is a pass. Exit code: 0 all passed, 1 something failed, 3 nothing failed but something was not tested.

Python 3.9+, standard library only. Nothing here changes the checkout (ack and waive add to acks.json), and only
completion-status and previous-release go online, through gh.
"""
from __future__ import annotations

import argparse
import ast
import codecs
import contextlib
import datetime
import hashlib
import io
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Callable, Iterable, NamedTuple, Optional

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
import completion  # noqa: E402  (what a change has to show)
import render  # noqa: E402  (the receipt on one screen)

PRODUCT = "contract/product"
PASS, FAIL, BLOCKED, SKIP = "pass", "fail", "blocked_env", "skip"
OK, FAILED, NOT_TESTED, LOOP_STOP = 0, 1, 3, 4
EVIDENCE_VERSION = completion.EVIDENCE_VERSION


class Outcome(NamedTuple):
    status: str
    detail: str
    data: Optional[dict] = None


class Problems(list):
    """What a check found. Nothing found is a pass."""

    def need(self, ok: object, what: str) -> bool:
        if not ok:
            self.append(what)
        return bool(ok)

    def outcome(self, fine: str) -> Outcome:
        return Outcome(FAIL, "\n".join(self)) if self else Outcome(PASS, fine)


# -- small things --------------------------------------------------------------------------------------------------

def run(command: list, cwd: Path = ROOT, env: Optional[dict] = None, timeout: float = 300, stdin: Optional[bytes] = None) -> tuple[int, str]:
    """Exit code and everything it said. A command that is not there or hangs is a failure with those words."""
    try:
        done = subprocess.run([str(c) for c in command], cwd=str(cwd), env=env, input=stdin, timeout=timeout,
                              stdin=subprocess.DEVNULL if stdin is None else None, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        return done.returncode, done.stdout.decode("utf-8", "replace").strip()
    except FileNotFoundError:
        return 127, f"{command[0]} was not found"
    except subprocess.TimeoutExpired as e:
        return 124, f"{(e.stdout or b'').decode('utf-8', 'replace').strip()}\nno answer after {timeout:.0f} s"


def git(*args: str, root: Path = ROOT) -> str:
    code, text = run(["git", "-c", "core.quotepath=off", *args], cwd=root, timeout=60)
    if code != 0:
        raise SystemExit(f"git {' '.join(args)}: {text}")
    return text


def git_files(*args: str, root: Path = ROOT) -> list[str]:
    return [f for f in git(*args, "-z", root=root).split("\0") if f]


def read(root: Path, path: str) -> str:
    return (root / path).read_text(encoding="utf-8-sig")


def load(root: Path, name: str) -> dict:
    return json.loads(read(root, f"{PRODUCT}/{name}.json"))


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def write_json(path: Path, data: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temp = path.with_name(path.name + ".tmp")
    temp.write_bytes((json.dumps(data, ensure_ascii=False, indent=2) + "\n").encode("utf-8"))
    os.replace(temp, path)


def without_home(text: str) -> str:
    """Evidence is uploaded and passed around: no user's folder names in it."""
    for folder, word in ((tempfile.gettempdir(), "<temp>"), (str(Path.home()), "~")):
        forms = {folder, os.path.realpath(folder), folder.replace("\\", "/"), folder.replace("\\", "\\\\")}
        for form in sorted(forms, key=len, reverse=True):          # /private/var/… before /var/…
            if len(form) > 3:
                text = text.replace(form, word)
    return text


def has_word(text: str, word: str) -> bool:
    return re.search(rf"(?<![\w-]){re.escape(word)}(?![\w-])", text) is not None


def tail(text: str, lines: int = 25) -> str:
    rows = [r for r in text.splitlines() if r.strip()]
    return "\n".join(rows[-lines:])


# -- a folder of its own -------------------------------------------------------------------------------------------

def sandbox_env(folder: Path, base: Optional[dict] = None) -> dict:
    """The environment of a test run: everything the app and the engine keep goes in `folder`. HOME stays, because uv,
    cargo and swift keep their own things there; the app and the engine read the names below first."""
    env = dict(os.environ if base is None else base)
    for name in [n for n in env if n.startswith("AFTERTAKE_")]:
        del env[name]                                    # a developer's own settings are not part of a test
    env.update({
        "AFTERTAKE_PROJECTS": str(folder / "projects"),
        "AFTERTAKE_PREFERENCES": str(folder / "preferences.json"),
        "AFTERTAKE_CRASH_LOG": str(folder / "crash.log"),
        "AFTERTAKE_MODEL_CACHE": str(folder / "models"),
        "AFTERTAKE_MCP_STATE": str(folder / "mcp_seen.json"),
        "AFTERTAKE_STEM_RUNNERS": str(folder / "stem_runners.json"),
        "AFTERTAKE_RUNNER_ROOT": str(folder / "runners"),
        "AFTERTAKE_NATIVE_CACHE": str(folder / "native"),
        "AFTERTAKE_SOUNDFONTS": str(folder / "soundfonts"),                    # the Mac app, a debug or test-hook build
        "AFTERTAKE_TEST": "1",
        "AFTERTAKE_DISABLE_UPDATES": "1",
    })
    return env


MARKER = ".aftertake-harness"


@contextlib.contextmanager
def run_folder(name: str, keep: bool = False):
    """A new folder under the temporary folder, removed again only while it holds the marker put there at the start."""
    where = os.environ.get("RUNNER_TEMP") or None
    folder = Path(tempfile.mkdtemp(prefix=f"aftertake-{name}-", dir=where)).resolve()
    (folder / MARKER).write_text(folder.name, encoding="utf-8")
    try:
        yield folder
    finally:
        mark = folder / MARKER
        if keep:
            print(f"kept: {folder}")
        elif not folder.is_symlink() and mark.is_file() and mark.read_text(encoding="utf-8") == folder.name:
            shutil.rmtree(folder, ignore_errors=True)


# -- privacy -------------------------------------------------------------------------------------------------------

FORBIDDEN = [
    (re.compile(r"(^|/)RESEARCH[^/]*\.md$", re.I), "research notes stay on this computer"),
    (re.compile(r"^projects/"), "a user's songs"),
    (re.compile(r"^exports/"), "finished songs"),
    (re.compile(r"(^|/)\.om[cx](/|$)"), "an AI tool's working files"),
    (re.compile(r"(^|/)CLAUDE\.local\.md$"), "one computer's own rules"),
    (re.compile(r"(^|/)(\.secrets|\.env)(/|$)|(^|/)\.env\.(?!example$)[^/]+$|(^|/)credentials\.json$"), "secrets"),
    (re.compile(r"\.(pfx|p12|p8|pem|key|keychain|keychain-db|mobileprovision)$", re.I), "a signing key or certificate"),
]
SECRETS = [
    (re.compile(r"-----BEGIN (?:[A-Z]+ )*PRIVATE KEY-----"), "a private key"),
    (re.compile(r"\bgh[pousr]_[A-Za-z0-9]{30,}|\bgithub_pat_[A-Za-z0-9_]{40,}"), "a GitHub token"),
    (re.compile(r"\bAKIA[0-9A-Z]{16}\b"), "an AWS key"),
    (re.compile(r"\bxox[abprs]-[A-Za-z0-9-]{20,}"), "a Slack token"),
    (re.compile(r"\bsk-(?:ant-|proj-)?[A-Za-z0-9_-]{32,}"), "an API key"),
]
MADE_UP_USERS = {"example", "garam", "가람"}               # contract/cases/paths.json has one with a Korean name
USER_FOLDER = re.compile(r"(?:/Users/|/home/|[A-Za-z]:(?:\\\\|\\|/)Users(?:\\\\|\\|/))([^/\\\"'\s<>:]+)")
EMAIL = re.compile(r"[\w.+-]+@[\w-]+(?:\.[\w-]+)+")
# JSON that is a made-up example or the record of a run: nothing in it may name a real person or computer.
RECORDS = re.compile(r"^contract/.*\.json$|(^|/)(qa-result|ui-smoke|mac-ui-smoke|[^/]*evidence[^/]*)\.json$")
TEXT = re.compile(r"\.(py|swift|cs|rs|c|cpp|h|sh|ps1|yml|yaml|json|toml|md|txt|plist|csproj|xaml|resw|xcstrings|iss|manifest|props|cfg|ini)$|(^|/)[^./]+$")


PRIVACY_MAX_BYTES = 8 << 20
PRIVACY_BATCH_BYTES = 4 << 20


class PrivacyCounts(NamedTuple):
    worktree_files: int = 0
    git_blobs: int = 0
    skipped_oversized: int = 0


class PrivacyBaseError(LookupError):
    """An explicit --base ref could not be resolved."""


def private_path(path: str) -> Optional[str]:
    return next((why for pattern, why in FORBIDDEN if pattern.search(path)), None)


def private_text(path: str, text: str) -> list[str]:
    found = [what for pattern, what in SECRETS if pattern.search(text)]
    if RECORDS.search(path):
        found += sorted({f"the folder of a user called {u}" for u in USER_FOLDER.findall(text) if u not in MADE_UP_USERS})
        found += ["an e-mail address"] * bool(EMAIL.search(text))
    home = Path.home()
    if len(home.parts) > 2 and home.name not in {"runner", "runneradmin", "root"} | MADE_UP_USERS:
        if any(form in text for form in {str(home) + os.sep, str(home).replace("\\", "\\\\") + "\\\\", home.as_posix() + "/"}):
            found.append("this computer's home folder")
    return found


def _plan_git_blobs(root: Path, shas: Iterable[str], max_bytes: int = PRIVACY_MAX_BYTES) -> tuple[list[tuple[str, int]], int, list[str]]:
    """Inspect object types and sizes via cat-file --batch-check before reading blob contents."""
    unique = list(dict.fromkeys(s for s in shas if completion.FIXED.match(s)))
    if not unique:
        return [], 0, []
    req = ("\n".join(unique) + "\n").encode("ascii")
    try:
        checked = completion.git("cat-file", "--batch-check=%(objectname) %(objecttype) %(objectsize)", root=root, stdin=req)
    except LookupError as e:
        return [], 0, [f"git cat-file --batch-check failed (privacy check incomplete): {e}"]
    lines = checked.decode("ascii", "replace").splitlines()
    wanted: list[tuple[str, int]] = []
    oversized = 0
    missing = 0
    for line in lines:
        parts = line.split()
        if len(parts) == 3 and parts[1] == "blob" and parts[2].isdigit():
            size = int(parts[2])
            if size <= max_bytes:
                wanted.append((parts[0], size))
            else:
                oversized += 1
        elif len(parts) >= 2 and parts[1] == "missing":
            missing += 1
    errors: list[str] = []
    if len(lines) != len(unique):
        errors.append(f"git cat-file --batch-check returned {len(lines)} lines for {len(unique)} objects (privacy check incomplete)")
    if missing:
        errors.append(f"git cat-file could not find {missing} staged/history object(s) (privacy check incomplete)")
    return wanted, oversized, errors


def _iter_git_blobs(root: Path, wanted: list[tuple[str, int]], batch_bytes: int = PRIVACY_BATCH_BYTES):
    """Yield (sha, memoryview) across bounded-byte cat-file --batch requests."""
    batches: list[list[str]] = []
    cur: list[str] = []
    cur_bytes = 0
    for sha, size in wanted:
        if cur and cur_bytes + size > batch_bytes:
            batches.append(cur)
            cur = []
            cur_bytes = 0
        cur.append(sha)
        cur_bytes += size
    if cur:
        batches.append(cur)
    for batch in batches:
        raw = completion.git("cat-file", "--batch", root=root, stdin=("\n".join(batch) + "\n").encode("ascii"))
        raw_len = len(raw)
        pos = 0
        with memoryview(raw) as mv:
            for sha in batch:
                nl = raw.find(b"\n", pos)
                if nl < 0:
                    raise LookupError(f"truncated git cat-file --batch stream before {sha[:12]}")
                hdr = raw[pos:nl].split()
                pos = nl + 1
                if len(hdr) >= 3 and hdr[0] == sha.encode("ascii") and hdr[1] == b"blob" and hdr[2].isdigit():
                    size = int(hdr[2])
                    if pos + size > raw_len:
                        raise LookupError(f"truncated git cat-file --batch payload for {sha[:12]}")
                    with mv[pos:pos + size] as chunk:
                        yield sha, chunk
                    pos += size
                    if pos < raw_len and raw[pos:pos + 1] == b"\n":
                        pos += 1
                elif len(hdr) >= 2 and hdr[1] == b"missing":
                    raise LookupError(f"git cat-file --batch reported missing object {sha[:12]}")
                else:
                    raise LookupError(f"unexpected git cat-file --batch header for {sha[:12]}")
        del raw


def _staged_text_blobs(root: Path) -> list[tuple[str, str]]:
    """Staged regular text entries (sha, path) from the git index."""
    raw = completion.git("ls-files", "-s", "-z", root=root)
    entries: list[tuple[str, str]] = []
    for item in raw.split(b"\0"):
        if not item:
            continue
        meta_b, sep, path_b = item.partition(b"\t")
        if not sep:
            continue
        fields = meta_b.decode("ascii", "replace").split()
        if len(fields) < 3:
            continue
        mode, sha = fields[0], fields[1]
        path = path_b.decode("utf-8", "replace")
        if mode.startswith("100") and private_path(path) is None and TEXT.search(path):
            entries.append((sha, path))
    return entries


def _history_entries(root: Path, base: Optional[str] = None) -> tuple[list[tuple[str, str, str]], list[tuple[str, str, str]]]:
    """Scan commit range for forbidden paths and text blobs (root, normal, and merge commits)."""
    start = ""
    if base is not None:
        try:
            start = completion.start_of(base, root).base
        except LookupError as e:
            raise PrivacyBaseError(str(e)) from e
    try:
        head = completion.commit_of("HEAD", root)
    except LookupError:
        try:
            completion.git("symbolic-ref", "-q", "HEAD", root=root)
            return [], []  # unborn branch (no commits yet)
        except LookupError:
            raise
    if base is not None:
        try:
            began = completion.began(start, head, root)
        except LookupError as e:
            raise PrivacyBaseError(str(e)) from e
    elif os.environ.get("GITHUB_ACTIONS") == "true":
        try:
            began = completion.began(completion.start_of("auto", root).base, head, root)
        except LookupError:
            began = completion.EMPTY_TREE
    else:
        try:
            began = completion.began(completion.commit_of("origin/main", root), head, root)
        except LookupError:
            began = completion.EMPTY_TREE
    if began == head:
        return [], []
    span = head if began == completion.EMPTY_TREE else f"{began}..{head}"
    raw = completion.git("log", "-m", "--raw", "--root", "--no-renames", "--no-abbrev", "-z", "--format=%x1e%H", span, "--", root=root)
    forbidden_hits: list[tuple[str, str, str]] = []
    seen_forbidden: set[tuple[str, str]] = set()
    text_blobs: list[tuple[str, str, str]] = []
    seen_blobs: set[tuple[str, str]] = set()
    for block in raw.split(b"\x1e"):
        if not block.strip():
            continue
        tokens = block.split(b"\0")
        commit = tokens[0].decode("ascii", "replace").strip()
        if not completion.FIXED.match(commit):
            continue
        short = commit[:7]
        i = 1
        while i + 1 < len(tokens):
            meta = tokens[i].decode("utf-8", "replace").lstrip("\n")
            path = tokens[i + 1].decode("utf-8", "replace")
            i += 2
            if not meta.startswith(":"):
                continue
            fields = meta[1:].split()
            if len(fields) < 5:
                continue
            mode_new, sha_new, status = fields[1], fields[3], fields[4]
            if status.startswith("D") or sha_new == "0" * 40:
                continue
            why = private_path(path)
            if why is not None:
                if (path, why) not in seen_forbidden:
                    seen_forbidden.add((path, why))
                    forbidden_hits.append((short, path, why))
            elif mode_new.startswith("100") and TEXT.search(path) and (sha_new, path) not in seen_blobs:
                seen_blobs.add((sha_new, path))
                text_blobs.append((sha_new, path, short))
    return forbidden_hits, text_blobs


def privacy(root: Path = ROOT, base: Optional[str] = None) -> tuple[Problems, list[str], PrivacyCounts]:
    """Problems (in working tree, staged index, or commit history), warnings (not in git), and scan counts."""
    problems, warnings = Problems(), []
    reported_paths: set[tuple[str, str]] = set()
    reported_text: set[tuple[str, str]] = set()
    tracked = sorted(set(git_files("ls-files", root=root)))                    # what is staged is in here too
    loose = git_files("ls-files", "--others", "--exclude-standard", root=root)
    for path in tracked:
        why = private_path(path)
        if why is not None:
            reported_paths.add((path, why))
            problems.append(f"{path}: must not be in git ({why})")
    for path in loose:
        why = private_path(path)
        if why:
            warnings.append(f"{path}: not in git and not ignored ({why})")
    worktree_files = 0
    git_blobs = 0
    skipped_oversized = 0
    for path in tracked + loose:
        file = root / path
        if private_path(path) or not TEXT.search(path) or file.is_symlink() or not file.is_file():
            continue
        if file.stat().st_size > PRIVACY_MAX_BYTES:
            skipped_oversized += 1
            continue
        worktree_files += 1
        for what in private_text(path, file.read_bytes().decode("utf-8", "replace")):
            reported_text.add((path, what))
            problems.append(f"{path}: holds {what}")
    try:
        staged_entries = _staged_text_blobs(root)
    except LookupError as e:
        staged_entries = []
        problems.append(f"git index scan failed (privacy check incomplete): {e}")
    try:
        forbidden_history, history_blobs = _history_entries(root, base=base)
    except PrivacyBaseError:
        raise
    except LookupError as e:
        forbidden_history, history_blobs = [], []
        problems.append(f"git history scan failed (privacy check incomplete): {e}")
    for short, path, why in forbidden_history:
        if (path, why) not in reported_paths:
            reported_paths.add((path, why))
            problems.append(f"{path} (commit {short}): must not be in git ({why})")
    targets: dict[str, list[tuple[str, str]]] = {}
    seen_targets: set[tuple[str, str, str]] = set()
    for sha, path in staged_entries:
        if (sha, path, "staged") not in seen_targets:
            seen_targets.add((sha, path, "staged"))
            targets.setdefault(sha, []).append((path, "staged"))
    for sha, path, short in history_blobs:
        where = f"commit {short}"
        if (sha, path, where) not in seen_targets:
            seen_targets.add((sha, path, where))
            targets.setdefault(sha, []).append((path, where))
    wanted, oversized_blobs, plan_errors = _plan_git_blobs(root, targets.keys(), max_bytes=PRIVACY_MAX_BYTES)
    skipped_oversized += oversized_blobs
    problems.extend(plan_errors)
    try:
        for sha, chunk in _iter_git_blobs(root, wanted, batch_bytes=PRIVACY_BATCH_BYTES):
            git_blobs += 1
            text = codecs.decode(chunk, "utf-8", "replace")
            for path, where in targets[sha]:
                for what in private_text(path, text):
                    if (path, what) not in reported_text:
                        reported_text.add((path, what))
                        problems.append(f"{path} ({where}): holds {what}")
            del text
    except LookupError as e:
        problems.append(f"git cat-file --batch failed (privacy check incomplete): {e}")
    # An AI tool started in a source folder leaves its files there. git ignores them; a script that packs the folder may not.
    for top in ("app", "engine", "windows", "ios", "scripts", "contract"):
        stray = []
        for here, folders, _ in os.walk(root / top):
            stray += [(Path(here) / f).relative_to(root).as_posix() for f in folders if f in (".omc", ".omx")]
            folders[:] = [f for f in folders if not f.startswith(".") and f not in ("build", "target", "bin", "obj", "node_modules", "__pycache__")]
        if stray:
            warnings.append(f"{stray[0]}/" + (f" and {len(stray) - 1} more under {top}/" if len(stray) > 1 else "") + ": an AI tool's files inside the source (not in git)")
    return problems, warnings, PrivacyCounts(worktree_files, git_blobs, skipped_oversized)


def _privacy_counts_text(counts: PrivacyCounts) -> str:
    return (f"{counts.worktree_files} worktree files, {counts.git_blobs} git blobs read"
            + (f", {counts.skipped_oversized} oversized skipped" if counts.skipped_oversized else ""))


def privacy_step(root: Path = ROOT) -> Outcome:
    problems, warnings, counts = privacy(root)
    for w in warnings:
        print(f"    warning: {w}")
    return problems.outcome(_privacy_counts_text(counts) + (f", {len(warnings)} warnings" if warnings else ""))


# -- the product contract against the source ----------------------------------------------------------------------

STATUSES = {"shipped", "beta", "gap", "off", "n/a"}


def enum_members(text: str, declaration: str) -> list[str]:
    """The members of `enum X` (Swift or C#) or the parameters of a C# `record struct X(...)`. A declaration that is
    not found is an error: a check that reads nothing must not pass."""
    at = re.search(rf"\b{re.escape(declaration)}\b", text)
    if at is None:
        raise LookupError(f"{declaration} is not there any more")
    rest = text[at.end():]
    if declaration.startswith("record"):
        inside = rest[rest.index("(") + 1:rest.index(")")]
        return [part.split()[-1] for part in inside.split(",") if part.strip()]
    start = rest.index("{") + 1
    depth, end = 1, start
    while depth and end < len(rest):
        depth += {"{": 1, "}": -1}.get(rest[end], 0)
        end += 1
    body = re.sub(r"//[^\n]*", "", rest[start:end - 1])
    if re.search(r"^\s*(?:indirect\s+)?case\s", body, re.M) or ": " in rest[:start]:   # Swift: `case a, b`, never `case .a` or `case let`
        flat, level = [], 0
        for c in body:
            level -= c == "}"
            if level == 0:
                flat.append(c)
            level += c == "{"
        members = []
        for line in re.findall(r"^\s*case\s+(?![.\"\d]|let\b|var\b)([^\n]+)", "".join(flat), re.M):
            members += [re.split(r"[=(]", part)[0].strip() for part in line.split(",")]
    else:
        members = [re.split(r"[=\s]", part.strip())[0] for part in body.split(",")]
    members = [m for m in members if m]
    if not members:
        raise LookupError(f"{declaration} has no members that can be read")
    return members


def check_anchor(root: Path, anchor: str) -> Optional[str]:
    path, _, symbol = anchor.partition("#")
    if not symbol:
        return f"{anchor}: write it as path#name"
    if not (root / path).is_file():
        return f"{path} is not there"
    return None if has_word(read(root, path), symbol) else f"{symbol} is not in {path}"


def check_features(root: Path, spec: dict) -> Problems:
    found, members, claimed, seen = Problems(), {}, {}, set()
    for name, enum in spec["enums"].items():
        try:
            for member in enum_members(read(root, enum["source"]), enum["declaration"]):
                if member not in enum.get("not_features", []):
                    members[f"{name}.{member}"] = name
        except (LookupError, ValueError, OSError) as e:
            found.append(f"{name}: {enum['source']}: {e}")
    for feature in spec["features"]:
        fid = feature.get("id", "?")
        found.need(fid not in seen, f"{fid}: there twice")
        seen.add(fid)
        found.need(feature.get("title"), f"{fid}: no title")
        for side in ("mac", "windows"):
            here = feature.get(side) or {}
            status, anchors = here.get("status"), here.get("anchors", [])
            if not found.need(status in STATUSES, f"{fid}: {side}: status {status!r}"):
                continue
            if status in ("gap", "n/a"):
                found.need(here.get("note"), f"{fid}: {side}: a {status} says what a user gets instead (note)")
                found.need(not anchors, f"{fid}: {side}: a {status} has no anchors")
            else:
                found.need(anchors, f"{fid}: {side}: no anchor")
            for anchor in anchors:
                problem = check_anchor(root, anchor)
                found.need(problem is None, f"{fid}: {side}: {problem}")
        for claim in feature.get("claims", []):
            found.need(claim in members or not any(claim.startswith(n + ".") for n in set(members.values())), f"{fid}: {claim} is not in the source")
            found.need(any(claim.startswith(n + ".") for n in spec["enums"]), f"{fid}: {claim} is of no enum listed")
            found.need(claim not in claimed, f"{claim}: claimed by {claimed.get(claim)} and {fid}")
            claimed[claim] = fid
            side = "mac" if claim.startswith("mac.") else "windows"
            status = (feature.get(side) or {}).get("status")
            found.need(status not in ("gap", "n/a"), f"{fid}: {side} is {status}, but its source has {claim}")
    for member, name in members.items():
        found.need(member in claimed, f"{member} ({spec['enums'][name]['source']}) belongs to no feature in features.json")
    return found


SET_ID = re.compile(r"SetAutomationId\(\s*[\w!.]+\s*,\s*([^;]*?)\)\s*;")
NAMED_ID = re.compile(r"\b(?:Named|MenuItem)\((?=[^;]*?,\s*\"([A-Z][\w.]*)\"(\s*\+\s*\w+)?\s*\)\s*[,;)])")
LITERAL = re.compile(r"\"((?:[^\"\\]|\\.)*)\"(\s*\+)?")
SMOKE_ID = re.compile(r"\b(?:Find|Found)<\w+>\(\s*\"([^\"]+)\"(\s*\+)?")
UI_SMOKE = "windows/WinUI/UiSmoke.cs"
MAC_UI_SMOKE = "scripts/mac-ui-smoke.py"


def ids_in(text: str) -> set[str]:
    """The AutomationIds a C# file gives. One made from a prefix and a variable is the prefix, with its dot."""
    ids = set()
    for value in SET_ID.findall(text):
        # `condition == "x" ? "A" : "B"`: a string compared with is no id
        ids |= {name for name, _ in LITERAL.findall(re.sub(r"[=!]=\s*\"[^\"]*\"", "", value))}
    for line in text.splitlines():
        for name, more in NAMED_ID.findall(line):
            if "Named(" in line or "MenuItem(" in line:
                ids.add(name)
    for name in re.findall(r"\}\s*,\s*\([^)]*\?\s*\"[A-Z]\w*\.\"\s*:\s*\"[A-Z]\w*\.\"\)\s*\+", text):
        ids |= {n for n, _ in LITERAL.findall(name)}
    return {i for i in ids if i}


def check_ui_ids(root: Path, spec: dict) -> Problems:
    found, known, families = Problems(), set(), {}
    for path, ids in spec["windows"].items():
        if not found.need((root / path).is_file(), f"{path} is not there"):
            continue
        text = read(root, path)
        for name, about in ids.items():
            found.need(f'"{name}"' in text, f"{path}: \"{name}\" is not in the source")
            if name.endswith("."):
                families.setdefault(name, set()).update(about if isinstance(about, list) else ["*"])
                for member in about if isinstance(about, list) else []:
                    found.need(re.search(rf"(?<![\w.]){re.escape(member)}(?![\w-])", text) or family_elsewhere(root, member),
                               f"{path}: {name}{member} is not in the source")
            else:
                known.add(name)
    base = root / "windows" / "WinUI"
    for file in sorted(base.rglob("*.cs")):
        inside = file.relative_to(root).as_posix()
        if {"bin", "obj", "Core.Tests"} & set(file.parts) or inside == UI_SMOKE:
            continue
        for name in ids_in(file.read_text(encoding="utf-8-sig")):
            listed = spec["windows"].get(inside, {})
            found.need(name in listed, f"{inside} gives \"{name}\", which ui-ids.json does not list there")
    if (root / UI_SMOKE).is_file():
        for name, more in SMOKE_ID.findall(read(root, UI_SMOKE)):
            family = next((f for f in families if name.startswith(f)), None)
            fine = name in families if more else name in known or (family and (families[family] == {"*"} or name[len(family):] in families[family]))
            found.need(fine, f"{UI_SMOKE} looks for \"{name}\", which ui-ids.json does not have")
    return found


def family_elsewhere(root: Path, member: str) -> bool:
    """The language codes are the core's list."""
    return f'"{member}"' in read(root, "windows/WinUI/Core/UiLogic.cs")


def smoke_checks(root: Path) -> list[str]:
    text = read(root, UI_SMOKE)
    made = re.search(r"new\(\s*\[((?:\s*\"[\w.]+\",?)+)\s*\]\)", text)
    return re.findall(r"\"([\w.]+)\"", made.group(1)) if made else []


def mac_smoke_checks(root: Path) -> list[str]:
    path = root / MAC_UI_SMOKE
    if not path.is_file():
        return []
    tree = ast.parse(path.read_text(encoding="utf-8-sig"))
    for node in tree.body:
        target = None
        value = None
        if isinstance(node, ast.Assign) and len(node.targets) == 1 and isinstance(node.targets[0], ast.Name):
            target, value = node.targets[0].id, node.value
        elif isinstance(node, ast.AnnAssign) and isinstance(node.target, ast.Name):
            target, value = node.target.id, node.value
        if target == "CHECKS" and isinstance(value, (ast.Tuple, ast.List)):
            if all(isinstance(el, ast.Constant) and isinstance(el.value, str) for el in value.elts):
                return [el.value for el in value.elts]
    return []


def check_e2e_coverage(root: Path, features_spec: dict, invariants_spec: dict) -> Problems:
    """Ensure every feature declares real Mac/Win smoke check IDs (or an explicit reason) and no smoke check is orphaned."""
    found = Problems()
    mac_present = (root / MAC_UI_SMOKE).is_file()
    win_present = (root / UI_SMOKE).is_file()
    found.need(mac_present, f"{MAC_UI_SMOKE} is not there")
    found.need(win_present, f"{UI_SMOKE} is not there")
    mac_checks = mac_smoke_checks(root) if mac_present else []
    win_checks = smoke_checks(root) if win_present else []
    if mac_present:
        found.need(bool(mac_checks) and all(isinstance(c, str) and bool(c.strip()) for c in mac_checks),
                   f"{MAC_UI_SMOKE}: CHECKS tuple cannot be read")
        found.need(len(set(mac_checks)) == len(mac_checks), f"{MAC_UI_SMOKE}: CHECKS has duplicate check IDs")
    if win_present:
        found.need(bool(win_checks) and all(isinstance(c, str) and bool(c.strip()) for c in win_checks),
                   f"{UI_SMOKE}: its list of checks cannot be read")
        found.need(len(set(win_checks)) == len(win_checks), f"{UI_SMOKE}: duplicate check IDs")
    mac_set, win_set = set(mac_checks), set(win_checks)
    claimed_mac: set[str] = set()
    claimed_inv_mac: dict[str, str] = {}

    for inv in invariants_spec.get("invariants") or []:
        iid = inv.get("id", "?")
        if "mac_ui_smoke" not in inv:
            continue
        inv_mac = inv.get("mac_ui_smoke")
        if not found.need(isinstance(inv_mac, list) and all(isinstance(c, str) and bool(c.strip()) for c in inv_mac),
                          f"e2e: {iid}.mac_ui_smoke must be a list of non-empty check IDs"):
            continue
        for check in inv_mac:
            found.need(check not in claimed_inv_mac, f"e2e: {check} is in both {claimed_inv_mac.get(check)} and {iid}")
            claimed_inv_mac[check] = iid
            claimed_mac.add(check)
            if mac_set:
                found.need(check in mac_set, f"e2e: {iid} names {check} which {MAC_UI_SMOKE} does not run")

    for feature in features_spec.get("features") or []:
        fid = feature.get("id", "?")
        e2e = feature.get("e2e")
        if not found.need(isinstance(e2e, dict), f"e2e: {fid} has no e2e mapping in features.json"):
            continue
        for side, known in (("mac", mac_set), ("windows", win_set)):
            status = (feature.get(side) or {}).get("status")
            checks = e2e.get(side)
            if not found.need(isinstance(checks, list) and all(isinstance(c, str) and bool(c.strip()) for c in checks),
                              f"e2e: {fid}.e2e.{side} must be a list of check IDs"):
                continue
            found.need(len(set(checks)) == len(checks), f"e2e: {fid}.e2e.{side} has duplicate check IDs")
            if status in ("gap", "n/a", "off"):
                found.need(not checks, f"e2e: {fid} ({side}) is {status}, so e2e.{side} must be empty")
                continue
            for check in checks:
                if known:
                    found.need(check in known, f"e2e: {fid}.e2e.{side} names unknown check {check!r}")
                if side == "mac":
                    claimed_mac.add(check)
            if not checks:
                reason = e2e.get(f"{side}_reason") or e2e.get("reason")
                found.need(isinstance(reason, str) and bool(reason.strip()),
                           f"e2e: {fid} ({side}) is {status} with no E2E check; add e2e.{side}_reason or e2e.reason")

    if mac_set:
        for orphan in sorted(mac_set - claimed_mac):
            found.append(f"e2e: {orphan} ({MAC_UI_SMOKE}) is claimed by no feature or invariant")
    return found


def e2e_hints(paths: list[str], features_spec: dict) -> list[str]:
    """Advisory reminder listing mapped E2E checks (or reasons) for features touched by `paths`."""
    if not paths:
        return []
    mac_smoke_touched = MAC_UI_SMOKE in paths
    win_smoke_touched = UI_SMOKE in paths
    hints: list[str] = []
    for feature in features_spec.get("features") or []:
        fid = str(feature.get("id") or "?")
        e2e = feature.get("e2e")
        if not isinstance(e2e, dict):
            continue
        files = feature.get("files") or {}
        anchor_files = {a.split("#", 1)[0] for side in ("mac", "windows") for a in ((feature.get(side) or {}).get("anchors") or [])}
        touched_mac = (
            any(completion.glob(p).match(f) for p in (files.get("mac") or []) for f in paths)
            or any(f in anchor_files and f.startswith("app/") for f in paths)
        )
        touched_win = (
            any(completion.glob(p).match(f) for p in (files.get("windows") or []) for f in paths)
            or any(f in anchor_files and f.startswith("windows/") for f in paths)
        )
        if not (touched_mac or touched_win):
            continue
        parts: list[str] = []
        if touched_mac:
            mac_ids = e2e.get("mac") or []
            if mac_ids:
                parts.append(f"Mac={','.join(mac_ids)}")
            elif r := (e2e.get("mac_reason") or e2e.get("reason")):
                parts.append(f"Mac=exempt ({r})")
            if not mac_smoke_touched:
                parts.append(f"update {MAC_UI_SMOKE} if behavior changed")
        if touched_win:
            win_ids = e2e.get("windows") or []
            if win_ids:
                parts.append(f"Win={','.join(win_ids)}")
            elif r := (e2e.get("windows_reason") or e2e.get("reason")):
                parts.append(f"Win=exempt ({r})")
            if not win_smoke_touched:
                parts.append(f"update {UI_SMOKE} if behavior changed")
        if parts:
            hints.append(f"E2E ({fid}): " + "; ".join(parts))
    return hints


def check_invariants(root: Path, spec: dict) -> Problems:
    found, checks, rules, seen = Problems(), {}, {}, set()
    for item in spec["invariants"]:
        iid = item["id"]
        found.need(iid not in seen, f"{iid}: there twice")
        seen.add(iid)
        found.need(item.get("rule"), f"{iid}: no rule")
        found.need(item.get("tests"), f"{iid}: nothing proves it")
        for anchor in item.get("tests", []):
            problem = check_anchor(root, anchor)
            found.need(problem is None, f"{iid}: {problem}")
        for check in item.get("ui_smoke", []):
            found.need(check not in checks, f"{check}: in {checks.get(check)} and {iid}")
            checks[check] = iid
        for rule in item.get("lint", []):
            rules[rule] = iid
    raw_checks = smoke_checks(root)
    found.need(len(set(raw_checks)) == len(raw_checks), f"{UI_SMOKE}: duplicate check IDs")
    made = set(raw_checks)
    found.need(made, f"{UI_SMOKE}: its list of checks cannot be read")
    for check in sorted(made ^ set(checks)):
        found.append(f"{check}: " + (f"{UI_SMOKE} runs it and no invariant has it" if check in made else f"{checks[check]} names it and {UI_SMOKE} does not run it"))
    lint = set(re.findall(r"^  (W\d\d)  ", read(root, "scripts/lint-winui-xaml-safety.py"), re.M))
    found.need(lint == set(rules), f"scripts/lint-winui-xaml-safety.py has {sorted(lint)}, the invariants {sorted(rules)}")
    return found


def check_gates(root: Path, spec: dict) -> Problems:
    found = Problems()
    steps = {t["tier"]: t["steps"] for t in spec["tiers"]}
    found.need(steps.get(0) == list(TIER0), f"gates.json tier 0 is {steps.get(0)}, this script runs {list(TIER0)}")
    found.need(steps.get(1) == list(TIER1), f"gates.json tier 1 is {steps.get(1)}, this script runs {list(TIER1)}")
    found.need(set(spec["verdicts"]) == {PASS, FAIL, BLOCKED, SKIP}, "gates.json has other verdicts than this script")
    live_qa = spec.get("live_qa")
    qa_steps = live_qa.get("required_steps") if isinstance(live_qa, dict) else None
    found.need(
        isinstance(qa_steps, list) and bool(qa_steps)
        and all(isinstance(s, str) and s == s.strip() and bool(completion._STEP_ID.fullmatch(s)) for s in qa_steps)
        and len(set(qa_steps)) == len(qa_steps),
        "gates.json live_qa.required_steps must be a non-empty list of unique valid step ids",
    )
    qa_ps1 = root / "scripts" / "qa-win-live.ps1"
    if qa_ps1.is_file():
        qa_text = read(root, "scripts/qa-win-live.ps1")
        found.need(r"contract\product\gates.json" in qa_text
                   and "$RequiredGuiSteps = @($GatesSpec.live_qa.required_steps | ForEach-Object { [string]$_ })" in qa_text,
                   "scripts/qa-win-live.ps1 must load live_qa.required_steps from contract/product/gates.json")
        found.need(not re.search(r"(?im)^\s*\$RequiredGuiSteps\s*=\s*@\s*\(\s*['\"]", qa_text),
                   "scripts/qa-win-live.ps1 must not hardcode $RequiredGuiSteps literals")
    return found


def check_theme(root: Path) -> Problems:
    """The colours UiSmoke.cs expects on screen are the ones Theme.swift has."""
    found = Problems()
    theme, smoke = read(root, "app/Sources/AfterTake/UI/Theme.swift"), read(root, UI_SMOKE)
    for column, name in enumerate(("canvas", "well")):
        swift = re.search(rf"\b{name}\s*=\s*dyn\(0x([0-9A-Fa-f]{{6}}),\s*0x([0-9A-Fa-f]{{6}})\)", theme)
        if not found.need(swift, f"Theme.swift: {name} = dyn(light, dark) is not there"):
            continue
        for mode, value in zip(("light", "dark"), swift.groups()):
            pair = re.search(rf"\[\"{mode}\"\]\s*=\s*\(\"#([0-9A-F]{{6}})\",\s*\"#([0-9A-F]{{6}})\"\)", smoke)
            if found.need(pair, f"{UI_SMOKE}: no colours for {mode}"):
                found.need(pair.group(column + 1) == value.upper(), f"{mode} {name}: Theme.swift #{value.upper()}, {UI_SMOKE} #{pair.group(column + 1)}")
    return found


RELEASE_NOTES_SWIFT = completion.RELEASE_NOTES_MAC


def check_release_notes(root: Path) -> Problems:
    """Validate ReleaseNotesSheet.swift has strictly ordered semver entries and localized items."""
    found = Problems()
    path = root / RELEASE_NOTES_SWIFT
    if not found.need(path.is_file(), f"{RELEASE_NOTES_SWIFT} is not there"):
        return found
    problems, _ = completion.parse_release_notes_catalog(path.read_text(encoding="utf-8-sig"))
    found.extend(problems)
    return found


def _extract_brace_block(text: str, pattern: str, nested_block_comments: bool = True) -> str:
    """Return the content inside the first { ... } after regex pattern (comments/strings ignored for braces)."""
    match = re.search(pattern, text, re.S)
    if match is None:
        raise LookupError(f"pattern not found: {pattern}")
    brace = text.find("{", match.end())
    if brace < 0:
        raise LookupError(f"opening brace not found after: {pattern}")
    depth, i, n = 0, brace, len(text)
    while i < n:
        ch = text[i]
        nxt = text[i + 1] if i + 1 < n else ""
        if ch == "/" and nxt == "/":
            nl = text.find("\n", i + 2)
            i = n if nl < 0 else nl + 1
            continue
        if ch == "/" and nxt == "*":
            if nested_block_comments:
                depth_c, i = 1, i + 2
                while i < n and depth_c > 0:
                    if text[i] == "/" and i + 1 < n and text[i + 1] == "*":
                        depth_c += 1
                        i += 2
                    elif text[i] == "*" and i + 1 < n and text[i + 1] == "/":
                        depth_c -= 1
                        i += 2
                    else:
                        i += 1
            else:
                end = text.find("*/", i + 2)
                i = n if end < 0 else end + 2
            continue
        if ch == "@" and nxt == '"':
            i += 2
            while i < n:
                if text[i] == '"':
                    if i + 1 < n and text[i + 1] == '"':
                        i += 2
                        continue
                    i += 1
                    break
                i += 1
            continue
        if ch == "'":
            char_match = re.match(r"'(?:\\(?:x[0-9a-fA-F]{2}|u\{[0-9a-fA-F]+\}|.)|[^'\\\n])'", text[i:])
            i += char_match.end() if char_match is not None else 1
            continue
        if ch == '"':
            i += 1
            while i < n:
                if text[i] == "\\" and i + 1 < n:
                    i += 2
                    continue
                if text[i] == '"':
                    i += 1
                    break
                i += 1
            continue
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return text[brace + 1:i]
        i += 1
    raise LookupError(f"unclosed brace block after: {pattern}")


_NUMERIC_LITERAL = re.compile(r"^-?\d+(?:_\d+)*(?:\.\d+(?:_\d+)*)?$")


def _mask_layout_code(block: str, lang: str) -> str:
    """Replace comments and string literals with spaces while preserving newlines."""
    out: list[str] = []
    i, n = 0, len(block)

    def blank(start: int, stop: int) -> None:
        out.append("".join("\n" if c == "\n" else " " for c in block[start:stop]))

    while i < n:
        ch = block[i]
        nxt = block[i + 1] if i + 1 < n else ""
        if ch == "/" and nxt == "/":
            nl = block.find("\n", i + 2)
            stop = n if nl < 0 else nl
            blank(i, stop)
            i = stop
            continue
        if ch == "/" and nxt == "*":
            start = i
            if lang in ("swift", "rust"):
                depth_c, i = 1, i + 2
                while i < n and depth_c > 0:
                    if block.startswith("/*", i):
                        depth_c += 1
                        i += 2
                    elif block.startswith("*/", i):
                        depth_c -= 1
                        i += 2
                    else:
                        i += 1
            else:
                end = block.find("*/", i + 2)
                i = n if end < 0 else end + 2
            blank(start, i)
            continue
        if lang == "swift" and ch == "#":
            j = i
            while j < n and block[j] == "#":
                j += 1
            if j < n and block[j] == '"':
                start = i
                hashes = j - i
                is_multi = block.startswith('"""', j)
                close = ('"""' if is_multi else '"') + ("#" * hashes)
                i = j + (3 if is_multi else 1)
                end = block.find(close, i)
                i = n if end < 0 else end + len(close)
                blank(start, i)
                continue
        if lang == "rust" and block[i:i + 1] in ("r", "b"):
            k = i + (2 if block.startswith("br", i) else 1 if ch == "r" else 0)
            if k > i:
                j = k
                while j < n and block[j] == "#":
                    j += 1
                if j < n and block[j] == '"':
                    start = i
                    close = '"' + ("#" * (j - k))
                    end = block.find(close, j + 1)
                    i = n if end < 0 else end + len(close)
                    blank(start, i)
                    continue
        if lang in ("swift", "csharp") and block.startswith('"""', i):
            start = i
            j = i
            while j < n and block[j] == '"':
                j += 1
            delim = block[i:j] if lang == "csharp" else '"""'
            end = block.find(delim, j)
            i = n if end < 0 else end + len(delim)
            blank(start, i)
            continue
        if lang == "csharp" and ((ch == "@" and nxt == '"') or (ch == "$" and nxt == "@" and i + 2 < n and block[i + 2] == '"') or (ch == "@" and nxt == "$" and i + 2 < n and block[i + 2] == '"')):
            start = i
            i += 3 if block[i:i + 2] in ("$@", "@$") else 2
            while i < n:
                if block[i] == '"':
                    if i + 1 < n and block[i + 1] == '"':
                        i += 2
                        continue
                    i += 1
                    break
                i += 1
            blank(start, i)
            continue
        if ch == "'" and lang in ("rust", "csharp"):
            char_match = re.match(r"'(?:\\(?:x[0-9a-fA-F]{2}|u\{[0-9a-fA-F]+\}|.)|[^'\\\n])'", block[i:])
            if char_match is not None:
                blank(i, i + char_match.end())
                i += char_match.end()
                continue
            out.append(ch)
            i += 1
            continue
        if ch == '"':
            start = i
            i += 1
            while i < n:
                if block[i] == "\\" and i + 1 < n:
                    i += 2
                    continue
                if block[i] == '"':
                    i += 1
                    break
                i += 1
            blank(start, i)
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def _record_layout_const(name: str, rhs: str, values: dict[str, float], non_numeric: dict[str, str]) -> None:
    cleaned = rhs.strip()
    if _NUMERIC_LITERAL.fullmatch(cleaned):
        values[name] = float(cleaned.replace("_", ""))
        non_numeric.pop(name, None)
    else:
        non_numeric[name] = cleaned
        values.pop(name, None)


_SWIFT_DECL_START = re.compile(
    r"^(?:@|#|static\b|let\b|var\b|private\b|internal\b|public\b|fileprivate\b|open\b|func\b|enum\b|struct\b|class\b|typealias\b|init\b|deinit\b|subscript\b|case\b|nonisolated\b|mutating\b|override\b|final\b|lazy\b|weak\b|unowned\b|indirect\b|actor\b|protocol\b|extension\b|\})"
)
_SWIFT_CONT_END = re.compile(r"(?:[=+\-*/%&|^<>?:.,(\[]|->)\Z")


def _parse_swift_layout_consts(block: str) -> tuple[dict[str, float], dict[str, str]]:
    values: dict[str, float] = {}
    non_numeric: dict[str, str] = {}
    masked = _mask_layout_code(block, "swift")
    stmts: list[str] = []
    for chunk in masked.split(";"):
        for raw_line in chunk.split("\n"):
            line = raw_line.strip()
            if not line:
                continue
            if stmts and (not _SWIFT_DECL_START.match(line) or _SWIFT_CONT_END.search(stmts[-1])):
                stmts[-1] = f"{stmts[-1]} {line}"
            else:
                stmts.append(line)
    for stmt in stmts:
        m = re.fullmatch(r"(?:(?:private|internal|public|fileprivate)\s+)?static\s+let\s+(\w+)\s*(?::\s*CGFloat)?\s*=\s*(.+?)", stmt)
        if m:
            _record_layout_const(m.group(1), m.group(2), values, non_numeric)
    return values, non_numeric


def _parse_rust_layout_consts(block: str) -> tuple[dict[str, float], dict[str, str]]:
    values: dict[str, float] = {}
    non_numeric: dict[str, str] = {}
    masked = _mask_layout_code(block, "rust")
    for name, rhs in re.findall(r"\bpub\s+const\s+(\w+)\s*:\s*f64\s*=\s*([^;]+);", masked):
        _record_layout_const(name, rhs, values, non_numeric)
    return values, non_numeric


def _parse_csharp_layout_consts(block: str) -> tuple[dict[str, float], dict[str, str]]:
    values: dict[str, float] = {}
    non_numeric: dict[str, str] = {}
    masked = _mask_layout_code(block, "csharp")
    for stmt in re.findall(r"\bpublic\s+const\s+double\s+([^;]+);", masked):
        for part in stmt.split(","):
            m = re.fullmatch(r"\s*(\w+)\s*=\s*(.+?)\s*", part)
            if m:
                _record_layout_const(m.group(1), m.group(2), values, non_numeric)
    for name, rhs in re.findall(r"\bpublic\s+double\s+(\w+)\s*\{\s*get;\s*init;\s*\}\s*=\s*([^;]+);", masked):
        _record_layout_const(name, rhs, values, non_numeric)
    return values, non_numeric


def check_feature_files(root: Path, spec: dict, tracked_files: list[str]) -> Problems:
    """Validate optional files.{mac,windows} globs in features.json and parity.shell_surfaces match tracked files."""
    found = Problems()
    entries: list[tuple[str, dict]] = [(str(f.get("id") or "?"), f["files"]) for f in spec.get("features") or [] if isinstance(f.get("files"), dict)]
    for sid, entry in ((spec.get("parity") or {}).get("shell_surfaces") or {}).items():
        if isinstance(entry, dict):
            entries.append((str(sid), entry))
    for label, entry in entries:
        for side in ("mac", "windows"):
            globs = entry.get(side)
            if not isinstance(globs, list) or not globs:
                found.append(f"features.json: {label}.files.{side} must be a non-empty list")
                continue
            for pattern in globs:
                if not isinstance(pattern, str) or not pattern.strip():
                    found.append(f"features.json: {label}.files.{side} has an empty pattern")
                else:
                    found.need(any(completion.glob(pattern).match(f) for f in tracked_files), f"features.json: {label}.files.{side}: {pattern} matches no tracked file")
    return found


def check_timeline_layout_constants(root: Path, parity_cfg: dict) -> Problems:
    """Compare named TimelineLayout numeric constants across Swift, Rust, and C# (no 4th JSON value copy)."""
    found = Problems()
    cfg = parity_cfg.get("timeline_layout")
    if not isinstance(cfg, dict):
        return found
    required_langs = ("swift", "rust", "csharp")
    files = cfg.get("files")
    if not isinstance(files, dict):
        found.append("timeline-layout: files must be an object with swift, rust, and csharp paths")
        return found
    missing_langs = [lang for lang in required_langs if not isinstance(files.get(lang), str) or not files[lang].strip()]
    for lang in missing_langs:
        found.append(f"timeline-layout: missing files.{lang}")
    for extra in sorted(set(files) - set(required_langs)):
        found.append(f"timeline-layout: unexpected files.{extra}")
    constants = cfg.get("constants")
    if not isinstance(constants, list) or not constants:
        found.append("timeline-layout: constants must be a non-empty list")
        return found
    if missing_langs:
        return found
    patterns = {
        "swift": r"\bstruct\s+TimelineLayout\b",
        "rust": r"\bimpl\s+TimelineLayout\b",
        "csharp": r"\bpublic\s+sealed\s+record\s+TimelineLayout\b",
    }
    blocks: dict[str, str] = {}
    for lang in required_langs:
        rel = files[lang]
        if not found.need((root / rel).is_file(), f"timeline-layout: missing {rel}"):
            continue
        try:
            blocks[lang] = _extract_brace_block(read(root, rel), patterns[lang], nested_block_comments=(lang in ("swift", "rust")))
        except LookupError as exc:
            found.append(f"timeline-layout: {rel}: {exc}")
    if len(blocks) != 3:
        return found
    parsed_pairs = {
        "swift": _parse_swift_layout_consts(blocks["swift"]),
        "rust": _parse_rust_layout_consts(blocks["rust"]),
        "csharp": _parse_csharp_layout_consts(blocks["csharp"]),
    }
    parsed = {lang: vals for lang, (vals, _) in parsed_pairs.items()}
    non_numeric = {lang: bad for lang, (_, bad) in parsed_pairs.items()}
    for entry in constants:
        cname = entry["name"]
        got: dict[str, float] = {}
        for lang in required_langs:
            sym = entry[lang]
            if sym in non_numeric[lang]:
                found.append(f"timeline-layout: {cname}: {lang} constant '{sym}' is not a numeric literal ({non_numeric[lang][sym]})")
            elif sym not in parsed[lang]:
                found.append(f"timeline-layout: {cname}: {lang} constant '{sym}' not found in {files[lang]}")
            else:
                got[lang] = parsed[lang][sym]
        if len(got) == 3 and len(set(got.values())) != 1:
            detail = ", ".join(f"{lang}={got[lang]:g}" for lang in required_langs)
            found.append(f"timeline-layout: {cname}: mismatch ({detail})")
    return found


def check_sheets_and_dialogs(root: Path, parity_cfg: dict) -> Problems:
    """Validate bidirectional Mac Sheet <-> Windows Dialog coverage against pairs and allowed_differences."""
    found = Problems()
    cfg = parity_cfg.get("sheets_and_dialogs")
    if not isinstance(cfg, dict):
        return found
    roots: dict[str, Path] = {}
    ok = True
    for key in ("mac_sheets_dir", "mac_ui_root", "win_dialogs_dir"):
        rel = cfg.get(key)
        if not isinstance(rel, str) or not rel.strip() or rel.startswith("/") or ".." in Path(rel).parts:
            found.append(f"sheets-dialogs: invalid {key}: {rel!r}")
            ok = False
            continue
        target = root / rel
        if not found.need(target.is_dir(), f"sheets-dialogs: missing {key} {rel}"):
            ok = False
            continue
        roots[key] = target
    if not ok:
        return found
    mac_sheets_dir, mac_ui_root, win_dialogs_dir = roots["mac_sheets_dir"], roots["mac_ui_root"], roots["win_dialogs_dir"]
    discovered_mac = {p.relative_to(root).as_posix() for p in mac_sheets_dir.glob("*.swift")}
    discovered_mac |= {p.relative_to(root).as_posix() for p in mac_ui_root.rglob("*Sheet*.swift")}
    discovered_win = {p.relative_to(root).as_posix() for p in win_dialogs_dir.glob("*.cs")}
    reg_mac: set[str] = set()
    reg_win: set[str] = set()
    for pair in cfg.get("pairs") or []:
        mac_rel, win_rel = pair["mac"], pair["windows"]
        found.need(mac_rel not in reg_mac, f"sheets-dialogs: duplicate Mac entry {mac_rel}")
        found.need(win_rel not in reg_win, f"sheets-dialogs: duplicate Windows entry {win_rel}")
        reg_mac.add(mac_rel)
        reg_win.add(win_rel)
        found.need((root / mac_rel).is_file(), f"sheets-dialogs: mapped Mac sheet missing: {mac_rel}")
        found.need((root / win_rel).is_file(), f"sheets-dialogs: mapped Windows dialog missing: {win_rel}")
    for entry in cfg.get("allowed_differences") or []:
        side, rel, reason = entry.get("side"), entry.get("path", ""), str(entry.get("reason") or "").strip()
        found.need(bool(reason), f"sheets-dialogs: allowed difference {rel} must include a reason")
        if side == "mac":
            found.need(rel not in reg_mac, f"sheets-dialogs: duplicate Mac entry {rel}")
            reg_mac.add(rel)
        elif side == "windows":
            found.need(rel not in reg_win, f"sheets-dialogs: duplicate Windows entry {rel}")
            reg_win.add(rel)
        else:
            found.append(f"sheets-dialogs: invalid side {side!r} for {rel}")
            continue
        found.need((root / rel).is_file(), f"sheets-dialogs: allowed difference file missing: {rel}")
        if entry.get("counterpart"):
            err = check_anchor(root, entry["counterpart"])
            found.need(err is None, f"sheets-dialogs: {rel}: counterpart {err}")
    for extra in sorted(discovered_mac - reg_mac):
        found.append(f"sheets-dialogs: unregistered Mac sheet: {extra}")
    for extra in sorted(discovered_win - reg_win):
        found.append(f"sheets-dialogs: unregistered Windows dialog: {extra}")
    return found


def live_qa_required_steps(root: Path) -> list[str]:
    """Read live_qa.required_steps from contract/product/gates.json via completion.required_live_qa_steps."""
    return completion.required_live_qa_steps(root)


def unreferenced_winui_core_methods(root: Path) -> list[str]:
    """Advisory list of public AfterTakeCoreClient methods with no callers outside Core/ and Core.Tests/."""
    core_dir = root / "windows" / "WinUI" / "Core"
    winui_dir = root / "windows" / "WinUI"
    if not core_dir.is_dir():
        return []
    methods: set[str] = set()
    for path in sorted(core_dir.glob("AfterTakeCoreClient*.cs")):
        text = path.read_text(encoding="utf-8-sig")
        methods.update(re.findall(r"\bpublic\s+(?:async\s+)?[\w<>?\[\],.\s]+\s+([A-Z]\w*)\s*\(", text))
    # Skip trivial property-like/class/ctor names.
    methods -= {"AfterTakeCoreClient", "Dispose", "Close"}
    caller_parts: list[str] = []
    for path in sorted(winui_dir.rglob("*.cs")):
        if {"Core", "Core.Tests", "bin", "obj"} & set(path.parts):
            continue
        caller_parts.append(path.read_text(encoding="utf-8-sig"))
    corpus = "\n".join(caller_parts)
    return sorted(m for m in methods if re.search(rf"\b{re.escape(m)}\b", corpus) is None)


def product_step(root: Path = ROOT) -> Outcome:
    found = Problems()
    specs = {}
    for name in ("features", "ui-ids", "invariants", "gates"):
        try:
            specs[name] = load(root, name)
            found.need(specs[name].get("schema_version") == 1, f"{name}.json: schema_version is not 1")
            found.need(specs[name].get("about"), f"{name}.json: does not say what it is")
        except (OSError, ValueError) as e:
            found.append(f"{name}.json: {e}")
    if found:
        return found.outcome("")
    for name, check in (("features", check_features), ("ui-ids", check_ui_ids), ("invariants", check_invariants), ("gates", check_gates)):
        try:
            found += check(root, specs[name])
        except (KeyError, TypeError, AttributeError) as e:
            found.append(f"{name}.json: not in the expected shape ({type(e).__name__}: {e})")
    tracked_files = [f for f in git_files("ls-files", "--cached", "--others", "--exclude-standard", root=root) if (root / f).is_file()]
    found += check_feature_files(root, specs["features"], tracked_files)
    parity_cfg = specs["features"].get("parity") or {}
    found += check_timeline_layout_constants(root, parity_cfg)
    found += check_sheets_and_dialogs(root, parity_cfg)
    found += check_e2e_coverage(root, specs["features"], specs["invariants"])
    found += check_theme(root)
    found += check_release_notes(root)
    ids = sum(len(v) for v in specs["ui-ids"]["windows"].values())
    n_consts = len((parity_cfg.get("timeline_layout") or {}).get("constants") or [])
    n_pairs = len((parity_cfg.get("sheets_and_dialogs") or {}).get("pairs") or [])
    n_mac_e2e = len(mac_smoke_checks(root))
    n_win_e2e = len(smoke_checks(root)) if (root / UI_SMOKE).is_file() else 0
    return found.outcome(f"{len(specs['features']['features'])} features, {ids} AutomationIds, {len(specs['invariants']['invariants'])} invariants, {n_consts} layout consts, {n_pairs} sheet/dialog pairs, E2E {n_mac_e2e} Mac / {n_win_e2e} Win")


# -- the other tier 0 checks --------------------------------------------------------------------------------------

CODE = re.compile(r"\.(swift|cs|rs|py|sh|ps1|yml|csproj|plist|iss|toml)$")


def check_environment(root: Path, spec: dict) -> tuple[Problems, int]:
    found, group = Problems(), {}
    for name, part in spec["environment"].items():
        for variable in part["names"]:
            found.need(variable not in group, f"{variable}: in {group.get(variable)} and {name}")
            group[variable] = name
    used = {}
    for path in git_files("ls-files", "--cached", "--others", "--exclude-standard", root=root):
        if CODE.search(path) and not path.startswith("scripts/tests/") and (root / path).is_file():
            for variable in re.findall(r"AFTERTAKE_[A-Z0-9_]+", (root / path).read_bytes().decode("utf-8", "replace")):
                used.setdefault(variable, path)
    for variable, path in sorted(used.items()):
        found.need(variable in group, f"{variable} ({path}): not in gates.json. Say there what it is, and isolate it if it is a place")
    for variable in sorted(set(group) - set(used)):
        found.append(f"{variable}: in gates.json, and nowhere in the source")
    # A place that a test run does not move is a user's own.
    apart = set(spec["environment"]["isolated"]["names"])
    found.need(apart <= set(sandbox_env(root, {})), f"scripts/harness.py does not isolate {sorted(apart - set(sandbox_env(root, {})))}")
    for path in ("scripts/qa-win-live.ps1", UI_SMOKE):
        text = read(root, path) + (read(root, "windows/WinUI/Core/SmokeReport.cs") if path == UI_SMOKE else "")
        for variable in sorted(apart | {"APPDATA", "LOCALAPPDATA", "TEMP", "TMP"}):
            # as a name that is given a place; %TEMP% in a comment is none
            found.need(re.search(rf"(?m)^\s*{variable}\s*=\s*\S|\"{variable}\"", text), f"{path} does not isolate {variable}")
    return found, len(used)


def environment_step(root: Path = ROOT) -> Outcome:
    found, count = check_environment(root, load(root, "gates"))
    return found.outcome(f"{count} AFTERTAKE_ names, each in one group")


RELEASE = "windows-release.yml"


def check_uploads(name: str, text: str) -> Problems:
    """A result that is not there is a failure, and not an upload of nothing."""
    found = Problems()
    uploads, strict = text.count("actions/upload-artifact@"), len(re.findall(r"if-no-files-found:\s*error\b", text))
    found.need(uploads == strict, f"{name}: {uploads} uploads, {strict} with if-no-files-found: error")
    return found


def check_release(name: str, text: str) -> Problems:
    """What is released has shown its window: each start of the app has its smoke, and only a pass goes on. PowerShell goes on
    after a program that failed, so the exit code and the result are each looked at right after the run."""
    found = Problems()
    text = re.sub(r"[`\\]\r?\n\s*", " ", text)                                # a command over several lines is one
    calls = list(re.finditer(r"[^\n]*harness\.py ui-smoke[^\n]*", text))
    starts = len(re.findall(r"-ArgumentList\s+[\x27\"]--self-check", text))
    found.need(calls and len(calls) >= starts, f"{name}: starts the app {starts} times and shows its window {len(calls)} times")
    for number, call in enumerate(calls, 1):
        line, where = call.group(0), f"{name}: ui-smoke {number}"
        after = text[call.end():calls[number].start() if number < len(calls) else len(text)]
        found.need("--require-pass" in line.split(), f"{where} has no --require-pass: a window nobody tested would be released")
        found.need(re.match(r"\s*if \(\$LASTEXITCODE -ne 0\) \{ (throw|exit 1)", after), f"{where}: its exit code is not looked at on the next line")
        out = re.search(r"--out\s+(\S+)", line)
        said = out and re.search(rf"{re.escape(out.group(1))} \| ConvertFrom-Json\)\.status -ne [\x27\"]pass[\x27\"]\) \{{ throw", after)
        found.need(said, f"{where}: nothing checks that its result says pass")
    found += check_uploads(name, text)
    found.need("continue-on-error" not in text, f"{name}: continue-on-error, so a release could go on after a failure")
    return found


def workflow_jobs(text: str) -> dict[str, str]:
    """Each job with its lines. Enough YAML for files written like these: two spaces before a job, four before what it says."""
    after = re.split(r"(?m)^jobs:[ \t]*$", text, maxsplit=1)
    pieces = re.split(r"(?m)^  ([\w-]+):[ \t]*$", re.split(r"(?m)^(?=[^\s#])", after[1])[0]) if len(after) == 2 else [""]
    return dict(zip(pieces[1::2], pieces[2::2]))


def job_key(job: str, key: str) -> str:
    """What a job says for a key: its line, with a list or a folded text on the lines after it joined to it."""
    said = re.search(rf"(?m)^    {key}:[ \t]*([^\n]*)((?:\n(?:      [^\n]*|[ \t]*))*)", job)
    return " ".join(f"{said[1]} {said[2]}".split()) if said else ""


def words_of(text: str) -> set[str]:
    return set(re.findall(r"[\w-]+", text))


CI = "ci.yml"
# What has to be in a job's workflow for its gate to mean something.
PROOFS = {
    "engine-tests.mac": "pytest", "engine-tests.win": "pytest", "core-tests": "cargo test", "app-tests": "swift test", "ios-tests": "xcodebuild test",
    "mac-ui-smoke": "scripts/mac-ui-smoke.py", "strings-synced": "scripts/sync-strings.sh", "win-build": "scripts/build-win.ps1", "win-ui-smoke": "harness.py ui-smoke",
}


def check_ci(texts: dict[str, str], gates: dict) -> Problems:
    """`completion` is the one check a change needs, so nothing may pass around it. GitHub counts a skipped job as passed: it
    runs always, waits for every job, and no job behind it may be skipped or fail without a word."""
    found = Problems()
    text = texts.get(CI, "")
    jobs = workflow_jobs(text)
    if not found.need("plan" in jobs and "completion" in jobs, f"{CI}: has no jobs plan and completion: nothing says that a change is done"):
        return found
    plan, last, children = jobs["plan"], jobs["completion"], {name: job for name, job in jobs.items() if name not in ("plan", "completion")}
    found.need("paths:" not in text and "paths-ignore:" not in text, f"{CI}: a path filter. The policy says what a change needs, and a push it leaves out would have no completion")
    for event in ("push", "pull_request", "workflow_dispatch"):
        found.need(re.search(rf"(?m)^  {event}:", text), f"{CI}: does not run on {event}")
    pushed = re.search(r"(?m)^  push:[ \t]*\n    branches:[ \t]*\[([^\]\n]*)\][ \t]*$", text)
    branches = [b.strip(" \"'") for b in pushed[1].split(",")] if pushed else []
    for branch in ("main", "agent/**"):
        found.need(branch in branches, f"{CI}: a push to {branch} does not start it, so nothing would say whether that work is done")
    found.need(not any(b.startswith("!") for b in branches) and "branches-ignore:" not in text, f"{CI}: leaves out a branch: {branches}")
    found.need(job_key(last, "if") in ("always()", "${{ always() }}"), f"{CI}: completion runs only if: {job_key(last, 'if') or 'all before it passed'}. Skipped, it would count as passed")
    found.need(words_of(job_key(last, "needs")) == {"plan", *children}, f"{CI}: completion waits for {sorted(words_of(job_key(last, 'needs')))}, not for {sorted({'plan', *children})}")
    found.need(job_key(last, "name") in ("", "completion"), f"{CI}: the check is called completion")
    for word in ("harness.py verify-done", "--needs", "--receipt-out", "toJSON(needs)", "actions/upload-artifact@", "fetch-depth: 0"):
        found.need(word in last, f"{CI}: completion has no {word}")
    for word in ("harness.py tier0", "harness.py plan", "--github-output", "fetch-depth: 0"):
        found.need(word in plan, f"{CI}: plan has no {word}")
    called = {}
    for name, job in children.items():
        file = re.fullmatch(r"\./\.github/workflows/([\w-]+\.yml)", job_key(job, "uses"))
        if not found.need(file and file[1] in texts, f"{CI}: {name} calls no workflow of this repository"):
            continue
        called[name] = texts[file[1]]
        found.need(words_of(job_key(job, "needs")) == {"plan"} and job_key(job, "if") == f"needs.plan.outputs.{name} == 'true'", f"{CI}: {name} runs when plan's {name} is 'true', and for no other reason")
        found.need(re.search(rf"(?m)^      {name}: \$\{{\{{ steps\.\w+\.outputs\.{name} \}}\}}", plan), f"{CI}: plan does not hand on {name}")
        head = called[name].split("\njobs:", 1)[0]
        found.need(re.search(r"(?m)^  workflow_call:", head), f"{file[1]}: {CI} cannot call it (workflow_call)")
        found.need(not re.search(r"(?m)^  (push|pull_request|schedule):", head), f"{file[1]}: also starts by itself. {CI} starts it when a change needs it")
        for inner, lines in workflow_jobs(called[name]).items():
            found.need(not job_key(lines, "if"), f"{file[1]}: {inner} may be skipped (if:), and that counts as passed")
    for name, one in texts.items():
        found.need(name == CI or "completion" not in workflow_jobs(one), f"{name}: another job called completion")
        found.need(name not in (CI, *(re.sub(r".*/", "", job_key(j, "uses")) for j in children.values())) or "continue-on-error" not in one, f"{name}: continue-on-error, so a failure would not be one")
    for gate, about in gates.items():
        ci = about.get("ci") or {}
        if ci.get("job") in called:
            one = called[ci["job"]]
            found.need(gate in PROOFS and PROOFS[gate] in one, f"{gate}: {PROOFS.get(gate, 'what proves it')} is not in the workflow of {ci['job']}")
            out = ci.get("output")
            found.need(not out or re.search(rf"value: \$\{{\{{ jobs\.[\w-]+\.outputs\.{out} \}}\}}", one) and re.search(rf"{out}: \$\{{\{{ steps\.", one), f"{gate}: the workflow of {ci.get('job')} does not hand on {out}")
    return found


def check_preflight(name: str, text: str) -> Problems:
    """Nothing is built to be released, signed or published before the commit is done and the owner's checks are there."""
    found = Problems()
    jobs = workflow_jobs(text)
    if not found.need("preflight" in jobs, f"{name}: no job preflight: a commit nobody finished could be released"):
        return found
    first = jobs["preflight"]
    for word in ("harness.py completion-status", "harness.py verify-done", "--stage release", "--platform windows", "harness.py previous-release", "fetch-depth: 0"):
        found.need(word in first, f"{name}: preflight has no {word}")
    found.need("BRANCH: ${{ inputs.upload_to_release && 'main' || '' }}" in first and '--branch "$BRANCH"' in first,
               f"{name}: preflight does not ask for the completion on main before an upload (BRANCH): a branch's own would do")
    found.need(re.search(r'--stage release\b[^\n]* --base "\$previous"', first), f"{name}: preflight does not say since when (--base \"$previous\"): a release of no change asks for nothing")
    needs = {job: words_of(job_key(lines, "needs")) for job, lines in jobs.items()}

    def waits(job: str, seen: tuple = ()) -> bool:
        return "preflight" in needs.get(job, ()) or any(waits(n, (*seen, job)) for n in needs.get(job, ()) if n not in seen)
    for job, lines in jobs.items():
        found.need(job == "preflight" or waits(job), f"{name}: {job} does not wait for preflight")
        if job != "preflight" and re.search(r"\b(always|failure|cancelled)\(\)", job_key(lines, "if")):
            # always() also runs after a job that failed: it has to look for itself
            found.need("preflight" in needs[job] and "needs.preflight.result == 'success'" in job_key(lines, "if"), f"{name}: {job} runs always() and does not look at preflight's result")
    publish = [job for job, lines in jobs.items() if "gh release upload" in lines or "gh release create" in lines]
    found.need(publish, f"{name}: no job publishes")
    for job in publish:
        found.need(job_key(jobs[job], "environment").replace("name: ", "") == "release", f"{name}: {job} has no `environment: release`, where the owner approves it")
        found.need("GH_REPO: ${{ github.repository }}" in jobs[job], f"{name}: {job} does not say which repository gh is to write to (GH_REPO): it has no checkout to ask")
        before = re.split(r"gh release (?:upload|create)", jobs[job])[0]
        found.need("commits/tags/$tag" in before and '"$GITHUB_SHA"' in before, f"{name}: {job} does not look whether the tag is of the commit that was checked ($GITHUB_SHA)")
    return found


def check_workflows(root: Path) -> Problems:
    found = Problems()
    files = sorted((root / ".github" / "workflows").glob("*.yml"))
    found.need(files, "there are no workflows")
    texts = {file.name: re.sub(r"(^|\s)#[^\n]*", r"\1", file.read_text(encoding="utf-8")) for file in files}
    for file in files:
        text = texts[file.name]
        found.need("self-hosted" not in text, f"{file.name}: a self-hosted runner. This repository is public: a pull request could run code on that machine")
        found.need("pull_request_target" not in text, f"{file.name}: pull_request_target runs a stranger's code with this repository's rights")
        if file.name in ("mac-app.yml", "windows-core.yml"):
            found.need("harness.py tier0" in text, f"{file.name}: does not run tier0")
        checks, smokes = text.count("--self-check"), text.count("harness.py ui-smoke")
        found.need(not checks or smokes, f"{file.name}: starts AfterTake.exe --self-check and never shows its window (harness.py ui-smoke)")
        if file.name != RELEASE:
            found += check_uploads(file.name, text)
        if file.name == RELEASE:
            found += check_release(file.name, text)
            found += check_preflight(file.name, text)
    found.need(any(file.name == RELEASE for file in files), f"{RELEASE} is not there: nothing says a release showed its window")
    policy = root / completion.POLICY
    found += check_ci(texts, json.loads(policy.read_text(encoding="utf-8"))["gates"] if policy.is_file() else {})
    return found


def workflows_step(root: Path = ROOT) -> Outcome:
    return check_workflows(root).outcome("no self-hosted runner; completion waits for every job, and a release for completion, its window and the owner")


def completion_step(root: Path = ROOT) -> Outcome:
    """completion-policy.json and acks.json against everything they name."""
    found = Problems()
    try:
        policy, acks, gates = (load(root, name) for name in ("completion-policy", "acks", "gates"))
        for name, one in (("completion-policy", policy), ("acks", acks)):
            found.need(one.get("schema_version") == 1 and one.get("about"), f"{name}.json: schema_version is not 1, or it does not say what it is")
        files = [f for f in git_files("ls-files", "--cached", "--others", "--exclude-standard", root=root) if (root / f).is_file()]
        jobs = workflow_jobs(read(root, f".github/workflows/{CI}"))
        tier2 = next((t["steps"] for t in gates["tiers"] if t["tier"] == 2), [])
        found += completion.check_policy(policy, files, {step: needs for step, (needs, _) in TIER1.items()}, tier2, jobs)
        found += completion.check_acks(acks["acks"], completion.Rules(policy), completion.today_utc())
        completion.required_live_qa_steps(root)
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as e:
        found.append(f"not in the expected shape ({type(e).__name__}: {e})")
        return found.outcome("")
    return found.outcome(f"{len(files)} files in {len(policy['classes'])} classes, {len(policy['gates'])} gates, {len(acks['acks'])} answers of the owner's")


def find_bash() -> Optional[str]:
    if os.name != "nt":
        return shutil.which("bash")
    # C:\Windows\System32\bash.exe starts WSL, which is another computer. Git's is next to git.
    at = shutil.which("git")
    for up in list(Path(at).resolve().parents)[:4] if at else []:
        for name in ("bin/bash.exe", "usr/bin/bash.exe"):
            if (up / name).is_file():
                return str(up / name)
    return None


def shell_step(root: Path = ROOT) -> Outcome:
    bash, found = find_bash(), Problems()
    if bash is None:
        return Outcome(FAIL, "bash was not found")
    scripts = [p for p in git_files("ls-files", "--cached", "--others", "--exclude-standard", root=root) if p.endswith(".sh") or p.startswith(".githooks/")]
    scripts = [p for p in scripts if (root / p).is_file()]
    for path in scripts:
        code, said = run([bash, "-n"], stdin=(root / path).read_bytes().replace(b"\r\n", b"\n") if os.name == "nt" else (root / path).read_bytes(), timeout=60)
        found.need(code == 0, f"{path}: {said}")
    found.need(scripts, "there are no shell scripts")
    return found.outcome(f"{len(scripts)} scripts")


def powershell_step(root: Path = ROOT) -> Outcome:
    """Windows PowerShell 5.1 reads a script without a byte order mark in the computer's own code page: ASCII is the same in all."""
    found = Problems()
    scripts = [p for p in git_files("ls-files", "--cached", "--others", "--exclude-standard", root=root) if p.endswith((".ps1", ".psm1")) and (root / p).is_file()]
    for path in scripts:
        for number, line in enumerate((root / path).read_bytes().split(b"\n"), 1):
            if not found.need(all(b < 128 for b in line), f"{path}:{number}: not ASCII"):
                break
    found.need(scripts, "there are no PowerShell scripts")
    return found.outcome(f"{len(scripts)} scripts")


# A child's words come through a pipe: without this a Windows Python writes them in the code page, and fails on Korean.
# A hook's GIT_DIR and GIT_INDEX_FILE would have the tests' made-up repositories write into this one.
def speaking_utf8() -> dict:
    return {**{k: v for k, v in os.environ.items() if not k.startswith("GIT_")}, "PYTHONIOENCODING": "utf-8"}


# Text read or written without saying in which encoding works on a Mac and breaks on Windows: this makes it break here.
def python(*args) -> list:
    strict = ["-X", "warn_default_encoding", "-W", "error::EncodingWarning"] if sys.version_info >= (3, 10) else []
    return [sys.executable, *strict, *args]


def script_step(name: str, *more: str) -> Callable[[], Outcome]:
    def step() -> Outcome:
        code, said = run(python(ROOT / "scripts" / name, *(more or ("--check",))), env=speaking_utf8())
        return Outcome(PASS if code == 0 else FAIL, tail(said, 1) if code == 0 else said)
    return step


def script_tests() -> Outcome:
    code, said = run(python("-m", "unittest", "discover", "-s", "scripts/tests"), env=speaking_utf8(), timeout=600)
    ran = re.search(r"Ran (\d+) tests?", said)
    if code == 0 and not (ran and int(ran.group(1))):
        return Outcome(FAIL, f"no tests ran\n{said}")
    return Outcome(PASS if code == 0 else FAIL, f"{ran.group(1)} tests" if code == 0 and ran else said)


TIER0: dict[str, Callable[[], Outcome]] = {
    "translations": script_step("apply-translations.py"),
    "winui-theme": script_step("export-winui-theme.py"),
    "winui-strings": script_step("export-winui-strings.py"),
    "onboarding-lottie": script_step("generate-onboarding-lottie.py"),
    "spotlight-lottie": script_step("generate-spotlight-lottie.py"),
    "winui-safety": script_step("lint-winui-xaml-safety.py"),
    "script-tests": script_tests,
    "product-spec": product_step,
    "completion-policy": completion_step,
    "environment": environment_step,
    "workflows": workflows_step,
    "privacy": privacy_step,
    "shell-syntax": shell_step,
    "powershell-ascii": powershell_step,
}


# -- the Windows app's window -------------------------------------------------------------------------------------

def judge_smoke(code: Optional[int], result: Optional[dict], expected: Iterable[str] = ()) -> Outcome:
    """What a --ui-smoke run was. The exit code and the file have to say the same, and a pass has to be one in every part."""
    if result is None:
        return Outcome(FAIL, f"AfterTake.exe ended with {code} and left no result")
    found = Problems()
    status, checks = result.get("status"), result.get("checks") or []
    by_id = {c.get("id"): c.get("status") for c in checks}
    found.need(code is not None, "AfterTake.exe did not end")
    found.need(result.get("exit_code") == code, f"it ended with {code}, its result says {result.get('exit_code')}")
    found.need(status in (PASS, FAIL, BLOCKED), f"its result is {status!r}")
    if status == BLOCKED:
        # Only the empty window, before anything of the app was started, may say this.
        found.need(code == 2, f"blocked_env goes with exit 2, not {code}")
        probe = result.get("probe") or {}
        found.need(probe.get("window_shown") is False and probe.get("interactive_desktop") is False, "blocked_env, though a window or a desktop was there")
        found.need(not any(s in (PASS, FAIL) for s in by_id.values()), "blocked_env, though checks had run")
        found.need(result.get("unhandled_exceptions") == 0, "blocked_env, though something was thrown")
        return Outcome(FAIL, "\n".join(found), result) if found else Outcome(BLOCKED, str(result.get("blocked_reason")), result)
    # What went wrong first: the checks after it never ran, and say nothing.
    found.need(not result.get("problem"), str(result.get("problem")))
    never = [str(c.get("id")) for c in checks if c.get("status") == "not_run"]
    for check in checks:
        found.need(check.get("status") in (PASS, "not_run"), f"{check.get('id')}: {check.get('status')} {check.get('detail') or ''}".rstrip())
    found.need(not never, f"not run: {', '.join(never)}")
    for name in expected:
        found.need(name in by_id, f"{name}: not in the result")
    found.need(checks, "no check ran")
    found.need(result.get("unhandled_exceptions") == 0, f"{result.get('unhandled_exceptions')} exceptions nobody caught: {result.get('unhandled')}")
    found.need(result.get("crash_log_lines") == 0, f"{result.get('crash_log_lines')} lines in the crash log")
    found.need(status == PASS and code == 0, f"it says {status} (exit {code})")
    return Outcome(FAIL, "\n".join(found), result) if found else Outcome(PASS, f"{len(checks)} checks in {result.get('elapsed_ms')} ms", result)


def start_and_wait(command: list, said: Path, cwd: Path, env: dict, timeout: float) -> tuple[Optional[int], str]:
    """Exit code (None: it did not end in time and was stopped) and what it said. A window program's words go to a file: a
    pipe would stay open as long as anything it started is still there."""
    with open(said, "wb") as out:
        process = subprocess.Popen([str(c) for c in command], cwd=str(cwd), env=env, stdin=subprocess.DEVNULL, stdout=out, stderr=subprocess.STDOUT)
        try:
            code: Optional[int] = process.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            code = None
            if os.name == "nt":
                run(["taskkill", "/PID", process.pid, "/T", "/F"], timeout=60)
            process.kill()
            process.wait()
    return code, said.read_text(encoding="utf-8", errors="replace").strip()


def other_bundle(exe: Path, result: dict, commit: Optional[str]) -> Problems:
    """Whether the result is of the files that are here (AfterTake.exe is only the start of the app: the app is AfterTake.dll,
    the core aftertake_core.dll), and whether those were made from `commit` and nothing else: then both have to be here."""
    found = Problems()
    found.need(result.get("exe_sha256") == sha256(exe), "the result is of another AfterTake.exe")
    for name, key in (("AfterTake.dll", "app_sha256"), ("aftertake_core.dll", "core_sha256")):
        file = exe.parent / name
        if file.is_file():
            found.need(result.get(key) == sha256(file), f"the result is of another {name}")
        elif commit:
            found.append(f"{name} is not beside AfterTake.exe: nothing says what the window was made of")
    if commit:
        try:
            manifest = json.loads((exe.parent / "bundle-manifest.json").read_text(encoding="utf-8"))
        except (OSError, ValueError) as e:
            manifest = {}
            found.append(f"bundle-manifest.json cannot be read ({type(e).__name__}): nothing says what the bundle was made from")
        for where, made in (("result", result.get("git_commit")), ("manifest", manifest.get("git_commit"))):
            found.need(made == commit, f"the bundle was made from {made}, not {commit} ({where})")
        found.need(manifest.get("git_dirty") is False, f"the bundle was made with changes that are in no commit (git_dirty: {manifest.get('git_dirty')})")
    return found


def run_ui_smoke(exe: Path, out: Path, folder: Path, commit: Optional[str] = None, audio: str = "headless_clocked", timeout: float = 420) -> Outcome:
    env = sandbox_env(folder)
    env.update({"AFTERTAKE_TEST_UI_SMOKE": "1", "AFTERTAKE_STRICT_XAML": "1", "AFTERTAKE_AUDIO_OUTPUT": audio})
    (folder / "projects").mkdir(exist_ok=True)
    result_file = folder / "ui-smoke.json"
    code, said = start_and_wait([exe, "--ui-smoke", "--ui-smoke-out", result_file], folder / "said.txt", folder, env, timeout)
    if said:
        print("\n".join("    " + line for line in tail(without_home(said), 40).splitlines()))
    try:
        result = json.loads(result_file.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        result = None
    log = folder / "crash.log"
    if log.is_file() and log.stat().st_size:
        print("    crash log:\n" + "\n".join("      " + line for line in tail(without_home(log.read_text(encoding="utf-8", errors="replace")), 40).splitlines()))
    outcome = judge_smoke(code, result, smoke_checks(ROOT))
    problems = Problems()
    if result is not None:
        problems += other_bundle(exe, result, commit)
    if problems:
        outcome = Outcome(FAIL, "\n".join([*problems, outcome.detail]), result)
    final = dict(result or {"schema_version": 1, "kind": "ui-smoke", "exit_code": code, "checks": []})
    final.update({"status": outcome.status, "verdict": outcome.detail})
    out.parent.mkdir(parents=True, exist_ok=True)
    write_json(out, json.loads(without_home(json.dumps(final, ensure_ascii=False))))
    return outcome


def announce(name: str, outcome: Outcome, require_pass: bool = False) -> None:
    """The one line a person looks for, in the log and on the run's page. Blocked never reads as a pass."""
    word = {PASS: "PASS", BLOCKED: "BLOCKED_ENV"}.get(outcome.status, "FAIL")
    print(f"{name}={word}: {outcome.detail}")
    if os.environ.get("GITHUB_ACTIONS") == "true":
        first = outcome.detail.splitlines()[0] if outcome.detail else ""
        if word == "BLOCKED_ENV":
            print(f"::{'error' if require_pass else 'warning'} title={name}=BLOCKED_ENV::The window was NOT tested on this runner: {first}")
        elif word == "FAIL":
            print(f"::error title={name}=FAIL::{first}")
    for variable, text in (("GITHUB_STEP_SUMMARY", f"- `{name}={word}` {outcome.detail.splitlines()[0] if outcome.detail else ''}\n"),
                           ("GITHUB_OUTPUT", f"verdict={word}\n")):
        if os.environ.get(variable):
            with open(os.environ[variable], "a", encoding="utf-8", newline="\n") as f:
                f.write(text)


# -- tier 1 -------------------------------------------------------------------------------------------------------

class Tier1(NamedTuple):
    folder: Path
    exe: Optional[Path]
    app: Optional[Path]
    out: Path                 # where a step puts files that are kept


def pytest_count(said: str) -> tuple[int, int]:
    return sum(map(int, re.findall(r"(\d+) passed", said))), sum(map(int, re.findall(r"(\d+) (?:skipped|xfailed|deselected)", said)))


def cargo_count(said: str) -> tuple[int, int]:
    rows = re.findall(r"test result: \w+\. (\d+) passed; \d+ failed; (\d+) ignored", said)
    return sum(int(p) for p, _ in rows), sum(int(i) for _, i in rows)


def xctest_count(said: str) -> tuple[int, int]:
    """XCTest says it again for every suite above, and counts a skipped test as executed."""
    ran = max([0, *map(int, re.findall(r"Executed (\d+) tests?", said))])
    skipped = max([0, *map(int, re.findall(r"with (\d+) tests? skipped", said))])
    return ran - skipped, skipped


def suite(command: list, count: Callable[[str], tuple[int, int]], timeout: float = 3600, more: Optional[dict] = None) -> Callable[[Tier1], Outcome]:
    """`count`: how many passed and how many were skipped, from the tool's own words. A suite in which none passed is not a pass,
    and what it skipped is said beside what it passed. `more`: what the suite needs in its environment."""
    def step(t: Tier1) -> Outcome:
        code, said = run(command, env={**sandbox_env(t.folder), **(more or {})}, timeout=timeout)
        passed, skipped = count(said)
        if code == 0 and passed <= 0:
            return Outcome(FAIL, f"no tests ran ({skipped} skipped)\n{tail(said)}")
        words = f"{passed} passed, {skipped} skipped"
        return Outcome(PASS, words, {"tests": {"passed": passed, "skipped": skipped}}) if code == 0 else Outcome(FAIL, f"exit {code}: {words}\n{tail(said, 60)}")
    return step


def win_smoke_step(t: Tier1) -> Outcome:
    if t.exe is None:
        return Outcome(SKIP, "no app to start: --exe <AfterTake.exe of a bundle>")
    outcome = run_ui_smoke(t.exe, t.out / "ui-smoke.json", t.folder / "win", git("rev-parse", "HEAD"))
    # The bundle is of a commit, which is not always what is in the folder now: whether it still counts is said by its tree.
    return outcome._replace(data={**outcome.data, "git_tree": git("rev-parse", "HEAD^{tree}")}) if outcome.data else outcome


def mac_smoke_step(t: Tier1) -> Outcome:
    out = t.out / "mac-ui-smoke.json"
    code, said = run([sys.executable, ROOT / "scripts" / "mac-ui-smoke.py", "--out", out, *(["--app", t.app] if t.app else [])], timeout=1800)
    try:
        result = json.loads(out.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        result = None
    if code != 0 or result is None or result.get("status") != PASS or result.get("unhandled_exceptions") != 0:
        return Outcome(FAIL, f"exit {code}\n{tail(said, 40)}", result)
    return Outcome(PASS, f"{len(result['checks'])} checks", result)


# step: (the system it needs, what it does)
TIER1: dict[str, tuple[Optional[str], Callable[[Tier1], Outcome]]] = {
    "engine-tests": (None, suite(["uv", "run", "--project", "engine", "pytest", "-q", "engine/tests"], pytest_count)),
    # AFTERTAKE_REQUIRE_ENGINE: tests/real_engine.rs fails, and does not skip, when it finds no engine to start.
    "core-tests": (None, suite(["cargo", "test", "--config", "windows/.cargo/config.toml", "--manifest-path", "windows/Cargo.toml", "--locked"], cargo_count,
                               more={"AFTERTAKE_REQUIRE_ENGINE": "1"})),
    "app-tests": ("Darwin", suite(["swift", "test", "--package-path", "app"], xctest_count)),
    "mac-ui-smoke": ("Darwin", mac_smoke_step),
    "win-ui-smoke": ("Windows", win_smoke_step),
}


# -- evidence -----------------------------------------------------------------------------------------------------

def perform(steps: dict[str, Callable[[], Outcome]], quiet: bool = False) -> list[dict]:
    """`quiet`: only what did not pass is printed, and nothing a step says on the way."""
    done = []
    for name, step in steps.items():
        began = time.monotonic()
        try:
            with contextlib.redirect_stdout(io.StringIO()) if quiet else contextlib.nullcontext():
                outcome = step()
        except (Exception, SystemExit) as e:                       # a check that breaks has not passed
            outcome = Outcome(FAIL, f"{type(e).__name__}: {e}")
        ms = int((time.monotonic() - began) * 1000)
        row = {"id": name, "status": outcome.status, "detail": without_home(outcome.detail), "elapsed_ms": ms}
        if outcome.data:
            keep = ("status", "exit_code", "unhandled_exceptions", "crash_log_lines", "git_commit", "git_tree", "exe_sha256", "app_sha256", "core_sha256", "app_source")
            result = {k: outcome.data[k] for k in keep if k in outcome.data}
            row.update({k: v for k, v in (("result", result), ("tests", outcome.data.get("tests"))) if v})
        done.append(row)
        if quiet and outcome.status == PASS:
            continue
        lines = row["detail"].splitlines() or [""]
        print(f"{outcome.status.upper():<11} {name:<18} {ms / 1000:6.1f} s  {lines[0]}")
        for line in lines[1:]:
            print("    " + line)
        sys.stdout.flush()
    return done


def make_evidence(tier: int, steps: list[dict], tree_before: str, artifacts: Iterable[Path] = ()) -> dict:
    """What a run was of: the files before it and after it, as git trees. A file that changed while it ran makes it of nothing."""
    changed = [line for line in git("status", "--porcelain").splitlines() if line.strip()]
    return {
        "schema_version": EVIDENCE_VERSION,
        "kind": "evidence",
        "tier": tier,
        "tree_before": tree_before,
        "tree_after": completion.tree_now(ROOT),
        "git_head": git("rev-parse", "HEAD"),
        "git_changed_files": len(changed),                         # tested with changes that are in no commit
        "made": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "system": platform.system(),
        "machine": platform.machine(),
        "ci_run": os.environ.get("GITHUB_RUN_ID"),
        "artifacts": [{"name": a.name, "sha256": sha256(a), "bytes": a.stat().st_size} for a in artifacts],
        "steps": steps,
        "unhandled": sum(int((s.get("result") or {}).get("unhandled_exceptions") or 0) for s in steps),
    }


def code_of(steps: list[dict], here: Optional[Callable[[str], bool]] = None) -> int:
    if not steps or any(s["status"] == FAIL for s in steps):
        return FAILED
    left = [s for s in steps if s["status"] != PASS and (here is None or here(s["id"]))]
    return NOT_TESTED if left else OK


def judge_evidence(evidences: list[dict], head: str, gates: dict) -> tuple[str, list[str]]:
    """PASS, FAIL or INCOMPLETE for `head`, and why. Several runs (a Mac's and a Windows PC's) are read together."""
    bad, missing, status = [], [], {}
    tiers = {t["tier"]: t["steps"] for t in gates["tiers"]}
    for n, e in enumerate(evidences, 1):
        where = f"evidence {n} ({e.get('system', '?')})"
        if e.get("kind") != "evidence" or e.get("schema_version") != EVIDENCE_VERSION or not isinstance(e.get("steps"), list) or not e["steps"]:
            bad.append(f"{where}: not a result of this script (version {EVIDENCE_VERSION})")
            continue
        if completion.refused(e):
            bad.append(f"{where}: a file changed while it ran, or it does not say which files it was of")
        if e.get("git_head") != head:
            bad.append(f"{where}: of commit {str(e.get('git_head'))[:12]}, not {head[:12]}")
        if e.get("git_changed_files") != 0:
            bad.append(f"{where}: {e.get('git_changed_files')} changed files were in no commit")
        if e.get("unhandled") != 0:
            bad.append(f"{where}: {e.get('unhandled')} exceptions nobody caught")
        for step in e["steps"]:
            name, state, result = step.get("id"), step.get("status"), step.get("result") or {}
            if state not in (PASS, FAIL, BLOCKED, SKIP) or name not in tiers.get(e.get("tier"), []):
                bad.append(f"{where}: {name}: {state!r}")
                continue
            if completion.hollow(step):
                bad.append(f"{where}: {name}: says pass over a result that is not one")
            if state == PASS and result.get("app_source") == "given":
                state, step = SKIP, {"detail": f"an app given with --app: nothing says it was made from {head[:12]}"}
            if state == FAIL:
                bad.append(f"{name}: {(step.get('detail') or 'failed').splitlines()[0]}")
            # a pass on one computer counts for another that could not run it, never over a failure
            rank = {SKIP: 0, BLOCKED: 1, PASS: 2, FAIL: 3}
            key = (e.get("tier"), name)
            if key not in status or rank[state] > rank[status[key][0]]:
                status[key] = (state, (step.get("detail") or "").splitlines()[0] if step.get("detail") else "")
    for tier in sorted({e.get("tier") for e in evidences if e.get("tier") in tiers}):
        for name in tiers[tier]:
            state, why = status.get((tier, name), (SKIP, "not in the evidence"))
            if state in (SKIP, BLOCKED):
                missing.append(f"{name}: {state.upper()}, not tested ({why})")
    if not evidences:
        bad.append("no evidence")
    return ("FAIL", bad) if bad else ("INCOMPLETE", missing) if missing else ("PASS", [])


# -- commands -----------------------------------------------------------------------------------------------------

NOT_THE_VERDICT = "(완료 판정은 verify-done)"


def finish(tier: int, steps: list[dict], args: argparse.Namespace, before: str, artifacts: Iterable[Path] = (), here: Optional[Callable[[str], bool]] = None) -> int:
    if args.evidence_out:
        write_json(args.evidence_out, make_evidence(tier, steps, before, artifacts))
        print(f"evidence: {args.evidence_out}")
    code = code_of(steps, here)
    print(summary(tier, steps, code, here))
    return code


def summary(tier: int, steps: list[dict], code: int, here: Optional[Callable[[str], bool]] = None) -> str:
    """One line. What did not run is there by name: a pass on a Mac says nothing about Windows."""
    names = {s: [x["id"] for x in steps if x["status"] == s] for s in (PASS, FAIL, BLOCKED, SKIP)}
    other = [n for n in names[SKIP] if here and not here(n)]
    parts = ((names[BLOCKED], "this computer cannot run"), (other, f"not run on {platform.system()}"), ([n for n in names[SKIP] if n not in other], "left out"))
    return (f"tier{tier}: {({OK: 'PASS', FAILED: 'FAIL', NOT_TESTED: 'INCOMPLETE'})[code]} {NOT_THE_VERDICT} - {len(names[PASS])} passed, {len(names[FAIL])} failed"
            + "".join(f"; {words}: {', '.join(some)}" for some, words in parts if some))


def tree_before(args: argparse.Namespace) -> str:
    return completion.tree_now(ROOT) if args.evidence_out else ""


def cmd_privacy(args: argparse.Namespace) -> int:
    try:
        problems, warnings, counts = privacy(ROOT, base=getattr(args, "base", None))
    except LookupError as e:
        reason = " ".join(str(e).splitlines()).strip()
        print(f"privacy: cannot resolve --base {args.base!r}: {reason}", file=sys.stderr)
        return FAILED
    for w in warnings:
        print(f"warning: {w}")
    for p in problems:
        print(f"PRIVATE: {p}")
    print(f"privacy: {_privacy_counts_text(counts)}, {len(problems)} problems, {len(warnings)} warnings")
    return FAILED if problems else OK


def cmd_tier0(args: argparse.Namespace) -> int:
    before = tree_before(args)
    return finish(0, perform(TIER0), args, before)


def cmd_tier1(args: argparse.Namespace) -> int:
    unknown = set(args.only or []) - set(TIER1)
    if unknown:
        raise SystemExit(f"no such step: {', '.join(sorted(unknown))} (there are {', '.join(TIER1)})")
    system = platform.system()
    if args.exe and not args.exe.is_file():
        raise SystemExit(f"{args.exe} is not there")

    def chosen(name: str) -> bool:
        return TIER1[name][0] in (None, system)

    with run_folder("tier1", args.keep) as folder:
        keep = (args.evidence_out.parent if args.evidence_out else folder).resolve()
        (folder / "win").mkdir()
        t = Tier1(folder, args.exe.resolve() if args.exe else None, args.app.resolve() if args.app else None, keep)

        def bind(name: str) -> Callable[[], Outcome]:
            needs, step = TIER1[name]
            if needs not in (None, system):
                return lambda: Outcome(SKIP, f"runs on {'macOS' if needs == 'Darwin' else needs}")
            if args.only and name not in args.only:
                return lambda: Outcome(SKIP, "left out (--only)")
            return lambda: step(t)
        before = tree_before(args)
        steps = perform({name: bind(name) for name in TIER1})
        return finish(1, steps, args, before, [t.exe] if t.exe else [], chosen)


def smoke_exit(status: str, require_pass: bool) -> int:
    """A machine without a desktop does not fail a build (the line and the file say it was not tested). It does stop a
    release (--require-pass), where only a pass is one."""
    if status in (PASS, FAIL):
        return OK if status == PASS else FAILED
    return NOT_TESTED if require_pass else OK


def cmd_ui_smoke(args: argparse.Namespace) -> int:
    exe = args.exe.resolve()
    if not exe.is_file():
        raise SystemExit(f"{exe} is not there")
    with run_folder("ui-smoke", args.keep) as folder:
        outcome = run_ui_smoke(exe, args.out.resolve(), folder, args.commit, args.audio)
    announce("win.gui", outcome, args.require_pass)
    return smoke_exit(outcome.status, args.require_pass)


def parity_table(spec: dict) -> str:
    words = {"shipped": "yes", "beta": "beta", "gap": "**no**", "off": "off", "n/a": "–"}
    rows = ["| Feature | Mac | Windows | E2E | |", "|---|---|---|---|---|"]
    for f in spec["features"]:
        notes = [f"{side}: {f[key]['note']}" for key, side in (("mac", "Mac"), ("windows", "Windows")) if f[key].get("note")]
        e2e = f.get("e2e") or {}
        e2e_parts = []
        if e2e.get("mac"):
            e2e_parts.append("Mac: " + ", ".join(e2e["mac"]))
        if e2e.get("windows"):
            e2e_parts.append("Win: " + ", ".join(e2e["windows"]))
        e2e_cell = " · ".join(e2e_parts) if e2e_parts else "—"
        rows.append(f"| {f['title']} | {words[f['mac']['status']]} | {words[f['windows']['status']]} | {e2e_cell} | {' '.join(notes)} |".replace("|  |", "| |"))
    gaps = {side: sum(1 for f in spec["features"] if f[side]["status"] == "gap") for side in ("mac", "windows")}
    return "\n".join(rows) + f"\n\n{len(spec['features'])} features. Missing on the Mac: {gaps['mac']}. Missing on Windows: {gaps['windows']}."


def cmd_parity(args: argparse.Namespace) -> int:
    print(parity_table(load(ROOT, "features")))
    unused = unreferenced_winui_core_methods(ROOT)
    if unused:
        print(f"\nAdvisory — AfterTakeCoreClient public methods with no WinUI caller outside Core/ ({len(unused)}): {', '.join(unused)}")
    return OK


def cmd_report(args: argparse.Namespace) -> int:
    evidences = []
    for path in args.evidence:
        try:
            evidences.append(json.loads(path.read_text(encoding="utf-8")))
        except (OSError, ValueError) as e:
            print(f"{path.name}: cannot be read ({type(e).__name__})")
            evidences.append({})
    head = args.head or git("rev-parse", "HEAD")
    verdict, why = judge_evidence(evidences, head, load(ROOT, "gates"))
    tiers = sorted({str(e.get("tier", "?")) for e in evidences})
    print(f"tier {', '.join(tiers)}: {verdict} {NOT_THE_VERDICT}  {head[:12]}")
    for e in evidences:
        steps = [s for s in e.get("steps") or [] if isinstance(s, dict)]
        passed = sum(s.get("status") == PASS for s in steps)
        print(f"  tier {e.get('tier', '?')} on {e.get('system', '?')} ({e.get('made', '?')}): {passed} of {len(steps)} passed")
        for a in e.get("artifacts") or []:
            print(f"    {a.get('name')} sha256 {str(a.get('sha256'))[:16]}")
    for line in why[:20]:
        print(f"  - {line}")
    if len(why) > 20:
        print(f"  - and {len(why) - 20} more")
    return {"PASS": OK, "FAIL": FAILED}.get(verdict, NOT_TESTED)


# -- whether a change is done ---------------------------------------------------------------------------------------

EVIDENCE_FOLDER = ROOT / "build" / "evidence"


def evidence_dir_of(args: argparse.Namespace) -> Path:
    return getattr(args, "evidence_dir", None) or (ROOT / "build" / "evidence")


def how(gate: str, about: dict) -> str:
    """Where a gate is run."""
    here = about.get("system") in (None, platform.system())
    if gate == "tier0":
        return "verify-done이 직접 돌림"
    if gate == "review":
        return "쓴 쪽이 아닌 검토자: harness.py review"
    if about.get("level"):
        return {"OWNER_ACK": "주인: harness.py ack / waive"}.get(about["level"], "알림")
    return f"여기: harness.py tier1 --only {about['step']}" if about.get("step") and here else f"CI: {about['ci']['job']}"


def cmd_plan(args: argparse.Namespace) -> int:
    change = completion.Change(ROOT, completion.start_of(args.base, ROOT))
    if args.paths:                                       # before the work: these files, or files with these names
        tracked = git_files("ls-files", root=ROOT)
        paths = [f for p in args.paths for f in ([t for t in tracked if completion.glob(p).match(t)] or [p])]
        needs, count = change.rules.plan(paths), len(paths)
    else:
        needs, count = change.needs(args.all), len(change.changed)
        paths = list(change.changed)
    jobs = completion.jobs((g for g in needs if change.rules.hard(g)), change.rules)
    print(f"plan  {change.began[:7]}부터 {count}개 파일: {', '.join(change.rules.classes(paths))}")
    for gate, files in needs.items():
        about = change.rules.forms(gate)[0]
        print(f"  {'HARD' if change.rules.hard(gate) else 'SOFT'}  {gate:<18} {how(gate, about):<44} {completion.some(files)}")
    print(f"  CI 작업: {', '.join(sorted(jobs))}")
    for sid, _mac_hit, win_globs in change.parity_drift(paths)["mac_only_surfaces"]:
        print(f"  Windows 대응 ({sid}): {', '.join(win_globs)}")
    for hint in e2e_hints(paths, change.features_spec):
        print(f"  {hint}")
    if args.github_output and os.environ.get("GITHUB_OUTPUT"):
        every = completion.jobs(change.rules.gates(), change.rules) - {"plan"}
        with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8", newline="\n") as f:
            f.write("".join(f"{job}={'true' if job in jobs else 'false'}\n" for job in sorted(every)))
    return OK


def tier0_now(tree: str) -> completion.Look:
    steps = perform(TIER0, quiet=True)
    bad = [s["id"] for s in steps if s["status"] != PASS]
    if completion.tree_now(ROOT) != tree:
        return completion.Look(FAIL, "도는 동안 파일이 바뀜")
    return completion.Look(FAIL, ", ".join(bad)) if bad else completion.Look(PASS, f"방금 돌림, {len(steps)}개")


def run_missing(change: completion.Change, args: argparse.Namespace) -> None:
    """The steps of tier 1 this change needs, this computer can run and nothing here has passed yet."""
    ev_dir = evidence_dir_of(args)
    records, todo = completion.read_records(ev_dir), []
    for gate in change.needs(args.all):
        for about in change.rules.forms(gate):
            if about.get("step") and about.get("system") in (None, platform.system()) and completion.of_steps(gate, about, records, change).status != PASS:
                todo.append(about["step"])
    todo = [step for step in dict.fromkeys(todo) if step != "win-ui-smoke" or args.exe]
    if todo:
        stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        out = ev_dir / f"tier1-{platform.system()}-{stamp}.json"
        cmd_tier1(argparse.Namespace(only=todo, exe=args.exe, app=None, keep=False, evidence_out=out))


def receipt_of(args: argparse.Namespace) -> dict:
    if args.platform != "all" and args.stage != "release":
        raise SystemExit("--platform goes with --stage release: a change is done on both or not at all")
    ev_dir = evidence_dir_of(args)
    change = completion.Change(ROOT, completion.start_of(args.base, ROOT), args.platform)
    needs = tier0 = None
    if args.needs:
        needs = json.loads(args.needs if args.needs.lstrip().startswith("{") else Path(args.needs).read_text(encoding="utf-8"))
    elif args.stage == "done":
        tier0 = tier0_now(change.tree)
        if args.run_first:
            run_missing(change, args)
            if completion.tree_now(ROOT) != change.tree:
                raise RuntimeError("도는 동안 파일이 바뀜: 다시 돌릴 것")
    return completion.verify(change, records=completion.read_records(ev_dir), author=args.author, tier0=tier0, needs=needs,
                             trusted=os.environ.get("GITHUB_ACTIONS") == "true", system=platform.system(), everything=args.all, stage=args.stage,
                             expect=args.expect or (), opened=args.open or ())


def cmd_verify(args: argparse.Namespace) -> int:
    try:
        receipt = receipt_of(args)
    except (Exception, SystemExit) as e:                               # a check that breaks has not passed, and leaves its receipt too
        receipt = completion.crashed(f"{type(e).__name__}: {e}", args.stage)
    receipt["judge_sha256"] = {name: sha256(Path(__file__).with_name(name)) for name in ("harness.py", "completion.py", "fewer.py", "render.py")}
    receipt["ci_run"] = os.environ.get("GITHUB_RUN_ID")
    receipt = json.loads(without_home(json.dumps(receipt, ensure_ascii=False)))
    write_json(args.receipt_out or ROOT / "build" / "receipt" / f"{receipt['tree'][:12] or 'broken'}.json", receipt)
    print(render.text(receipt))
    if args.markdown:
        with open(args.markdown, "a", encoding="utf-8", newline="\n") as f:
            f.write(render.markdown(receipt) + "\n")
    return receipt["exit_code"]


def cmd_review(args: argparse.Namespace) -> int:
    for who in (args.by, args.author):
        if not re.fullmatch(r"[^\s=]+", who):
            raise SystemExit(f"{who!r}: an ID is one word")
    if completion.same_name(args.by, args.author):
        raise SystemExit(f"{args.by} wrote it: somebody else reviews it")
    counts = None
    if any(v is not None for v in (args.p0, args.p1, args.p2)):
        p0, p1, p2 = (0 if v is None else v for v in (args.p0, args.p1, args.p2))
        if min(p0, p1, p2) < 0:
            raise SystemExit("finding counts (--p0/--p1/--p2) cannot be negative")
        if args.verdict == "changes" and p0 == 0 and p1 == 0:
            raise SystemExit("P0=0, P1=0 findings cannot request changes (P2 is non-blocking). Record --verdict approve and log P2s as follow-ups.")
        if args.verdict == "approve" and (p0 > 0 or p1 > 0):
            raise SystemExit("Cannot approve with blocking P0/P1 findings (--p0/--p1 > 0). Record --verdict changes instead.")
        counts = {"p0": p0, "p1": p1, "p2": p2}
    tree = completion.tree_now(ROOT)
    made = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    ev_dir = evidence_dir_of(args)
    change = None
    branch = completion.branch_of(ROOT)
    try:
        change = completion.Change(ROOT, completion.start_of(args.base or "origin/main", ROOT))
    except LookupError:
        pass
    record = {
        "schema_version": 1, "kind": "review", "tree": tree, "verdict": args.verdict,
        "reviewer": args.by, "author": args.author, "made": made, "note": without_home(args.note),
        **({"base": change.began} if change is not None else {}),
        **({"branch": branch} if branch else {}),
        **({"changed": list(change.changed)} if change is not None else {}),
        **({"counts": counts} if counts is not None else {}),
    }
    file = ev_dir / f"review-{tree[:12]}-{re.sub(r'[^0-9A-Za-z.-]', '_', args.by)}.json"
    write_json(file, record)
    if args.verdict == "changes" and change is not None:
        said = completion.said_in_commits(change.began, change.head, ROOT)
        timeline = completion.with_records(said, completion.read_records(ev_dir), change)
        review_look = completion.of_review(timeline, args.author, change)
        loop = completion.review_loop(timeline, change, change.rules.limits(), review_look)
        if loop["stop"]:
            print(f"LOOP_STOP: {'; '.join(loop['reasons'])} — stop autonomous fixes and escalate to the owner (defer non-P0 / authorize one targeted round / split scope).")
    print(f"review: {file.name}. CI reads only the message of a commit in the change (git commit --allow-empty will do), with this line:")
    print(f"Reviewed-Tree: {tree} {args.verdict} by={args.by} author={args.author}")
    return OK


def cmd_loop_status(args: argparse.Namespace) -> int:
    ev_dir = evidence_dir_of(args)
    change = completion.Change(ROOT, completion.start_of(args.base, ROOT))
    said = completion.said_in_commits(change.began, change.head, ROOT)
    timeline = completion.with_records(said, completion.read_records(ev_dir), change)
    review_look = completion.of_review(timeline, args.author, change)
    loop = completion.review_loop(timeline, change, change.rules.limits(), review_look)
    scope = "prior_blockers_and_fix_delta_only" if loop["rounds"] >= 1 else "full_diff"
    verdict = "STOP" if loop["stop"] else "OK"
    print(f"review-loop: {verdict}  rounds={loop['rounds']}/{loop['limit']}  oscillated={str(loop['oscillated']).lower()}  next_review_scope={scope}")
    if loop["stop"]:
        for reason in loop["reasons"]:
            print(f"  reason: {reason}")
        print("  owner_decision_options: defer_non_p0_and_approve, authorize_one_targeted_round, split_or_revert_scope")
    return LOOP_STOP if loop["stop"] else OK


def add_answer(change: completion.Change, record: dict, required_steps: Optional[list[str]] = None) -> int:
    file = load(ROOT, "acks")
    file["acks"] = completion.with_record(file["acks"], record, change.rules, required_steps=required_steps)
    write_json(ROOT / completion.ACKS, file)
    print(f"{completion.ACKS}: {json.dumps(record, ensure_ascii=False)}")
    print("This is the owner's word. Commit it as its own commit.")
    times = completion.waived_since_look(record["gate"], file["acks"])
    if times > 1:
        print(f"warning: {record['gate']} has now been put off {times} times without a look at it")
    return OK


def cmd_ack(args: argparse.Namespace) -> int:
    change = completion.Change(ROOT, completion.start_of(args.base, ROOT))
    tree, proof, req_steps = completion.tree_of("HEAD", ROOT), None, None
    loose = [f for f in completion.changed_files(tree, change.tree, ROOT) if f != completion.ACKS]
    if loose:
        raise SystemExit(f"commit first: {completion.some(loose)} is in no commit, and an ack is of one")
    if change.rules.said(args.gate, "record") == "qa-win-live":
        if not args.file:
            raise SystemExit(f"{args.gate} is answered with the qa-result.json of scripts/qa-win-live.ps1 (--file)")
        try:
            req_steps = live_qa_required_steps(ROOT)
        except ValueError as e:
            raise SystemExit(str(e))
        result = json.loads(args.file.read_text(encoding="utf-8-sig"))
        problems = completion.live_qa_problems(args.gate, result, required_steps=req_steps or ())
        if not problems and not completion.is_commit(result["git_commit"], ROOT):
            problems = [f"it is of {result['git_commit'][:12]}, and that is no commit of this repository"]
        if not problems:
            tree = completion.tree_of(result["git_commit"], ROOT)
            if not change.counts(tree, args.gate):
                problems = [f"it is of {result['git_commit'][:12]}, and files that ask for {args.gate} have changed since"]
        if problems:
            raise SystemExit(f"{args.file.name} is no pass: " + "; ".join(problems))
        proof = completion.proof_of(args.gate, args.file.name, sha256(args.file), result)
    return add_answer(change, completion.ack(args.gate, args.note, tree, completion.today_utc(), proof), required_steps=req_steps)


def cmd_waive(args: argparse.Namespace) -> int:
    change = completion.Change(ROOT, completion.start_of(args.base, ROOT))
    return add_answer(change, completion.waiver(args.gate, args.reason, args.days, completion.today_utc()))


def cmd_completion_status(args: argparse.Namespace) -> int:
    said = completion.completion_said(completion.commit_of(args.commit, ROOT), args.repository, args.branch)
    print(f"completion={({PASS: 'PASS', FAIL: 'FAIL'}).get(said.status, 'NOT_THERE')}: {said.why}")
    return {PASS: OK, FAIL: FAILED}.get(said.status, NOT_TESTED)


def cmd_previous_release(args: argparse.Namespace) -> int:
    print(completion.previous_release(ROOT, args.repository, args.platform, args.tag))
    return OK


def main(argv: Optional[list[str]] = None) -> int:
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            stream.reconfigure(encoding="utf-8", errors="replace")            # a Windows console's own code page has no Korean
    ap = argparse.ArgumentParser(description="AfterTake's checks, by tier.")
    sub = ap.add_subparsers(dest="command", required=True)
    p = sub.add_parser("privacy-check", help="nothing private is in git, or about to be")
    p.add_argument("--base", default=None, help="scan commits since this ref instead of origin/main")
    p.set_defaults(run=cmd_privacy)
    p = sub.add_parser("tier0", help="everything that needs no build")
    p.add_argument("--evidence-out", type=Path)
    p.set_defaults(run=cmd_tier0)
    p = sub.add_parser("tier1", help="the test suites and the real window")
    p.add_argument("--evidence-out", type=Path)
    p.add_argument("--exe", type=Path, help="Windows: the AfterTake.exe of a bundle, for win-ui-smoke")
    p.add_argument("--app", type=Path, help="macOS: an AfterTake.app built with --test-hooks (without it, one is built)")
    p.add_argument("--only", action="append", metavar="STEP", help=f"one of {', '.join(TIER1)} (may be given again)")
    p.add_argument("--keep", action="store_true", help="leave the run's folder")
    p.set_defaults(run=cmd_tier1)
    p = sub.add_parser("ui-smoke", help="Windows: AfterTake.exe --ui-smoke in a folder of its own")
    p.add_argument("--exe", type=Path, required=True)
    p.add_argument("--out", type=Path, default=Path("ui-smoke.json"))
    p.add_argument("--commit", help="the commit the bundle has to be made from")
    p.add_argument("--audio", choices=["headless_clocked", "device"], default="headless_clocked")
    p.add_argument("--require-pass", action="store_true", help="exit 3 when the window could not be tested (a release)")
    p.add_argument("--keep", action="store_true")
    p.set_defaults(run=cmd_ui_smoke)
    sub.add_parser("parity-table", help="features.json as a table").set_defaults(run=cmd_parity)
    p = sub.add_parser("report", help="what evidence files say about this commit")
    p.add_argument("--evidence", type=Path, nargs="+", required=True)
    p.add_argument("--head", help="the commit it has to be of (default: the one checked out)")
    p.set_defaults(run=cmd_report)

    base = "where the change began: a branch or a commit, or auto (what GitHub says of the event)"
    p = sub.add_parser("plan", help="what a change has to show, and where that is run")
    p.add_argument("--base", default="origin/main", help=base)
    p.add_argument("--paths", nargs="+", metavar="GLOB", help="ask about these files instead, before changing them")
    p.add_argument("--all", action="store_true", help="every gate CI can run")
    p.add_argument("--github-output", action="store_true", help="say which jobs run, in $GITHUB_OUTPUT")
    p.set_defaults(run=cmd_plan)
    p = verify = sub.add_parser("verify-done", help="the receipt: whether this change may be called done")
    p.add_argument("--base", help=f"{base} (default: origin/main; --stage release has none, and has to be told)")
    p.add_argument("--evidence-dir", type=Path, default=None)
    p.add_argument("--run", dest="run_first", action="store_true", help="first run what is missing and this computer can run")
    p.add_argument("--exe", type=Path, help="Windows, with --run: the AfterTake.exe of a bundle made from HEAD")
    p.add_argument("--stage", choices=["done", "release"], default="done", help="release: the owner's answers since the last release, none of them put off")
    p.add_argument("--platform", choices=[*completion.PLATFORMS, "all"], default="all", help="with --stage release: what is being released. Its own checks and the shared ones")
    p.add_argument("--all", action="store_true", help="every gate CI can run, not only what the change asks for")
    p.add_argument("--needs", metavar="JSON", help="CI: toJSON(needs), or a file with it, instead of the runs on this computer")
    p.add_argument("--author", default="", help="who wrote the change: that one's own review does not count")
    p.add_argument("--expect", nargs="+", metavar="GLOB", help="the files the work was said to touch: others are shown")
    p.add_argument("--open", action="append", metavar="TEXT", help="something not proven, for the receipt (may be given again)")
    p.add_argument("--receipt-out", type=Path)
    p.add_argument("--markdown", type=Path, help="add the receipt to this file, as Markdown")
    p.set_defaults(run=cmd_verify)
    p = sub.add_parser("review", help="somebody else's word on what is in the folder now")
    p.add_argument("--verdict", choices=["approve", "changes"], required=True)
    p.add_argument("--by", required=True, metavar="ID")
    p.add_argument("--author", required=True, metavar="ID")
    p.add_argument("--note", default="")
    p.add_argument("--p0", type=int, default=None, help="number of P0 findings")
    p.add_argument("--p1", type=int, default=None, help="number of P1 findings")
    p.add_argument("--p2", type=int, default=None, help="number of P2 findings")
    p.add_argument("--base", default=None, help="where the change began (for scoping and loop check)")
    p.add_argument("--evidence-dir", type=Path, default=None)
    p.set_defaults(run=cmd_review)
    p = sub.add_parser("loop-status", help="check review-fix round limit and oscillation (exit 4 on STOP)")
    p.add_argument("--base", default="origin/main", help=base)
    p.add_argument("--evidence-dir", type=Path, default=None)
    p.add_argument("--author", default="", help="who wrote the change")
    p.set_defaults(run=cmd_loop_status)
    p = sub.add_parser("ack", help="the owner looked at it or listened to it, and it is fine")
    p.add_argument("gate")
    p.add_argument("--note", required=True)
    p.add_argument("--file", type=Path, help="the qa-result.json, for a gate scripts/qa-win-live.ps1 answers")
    p.add_argument("--base", default="origin/main", help=base)
    p.set_defaults(run=cmd_ack)
    p = sub.add_parser("waive", help="the owner puts a soft gate off until a day (a hard one cannot be)")
    p.add_argument("gate")
    p.add_argument("--reason", required=True)
    p.add_argument("--days", type=int, required=True)
    p.add_argument("--base", default="origin/main", help=base)
    p.set_defaults(run=cmd_waive)
    p = sub.add_parser("completion-status", help="what ci.yml's completion said of a commit (through gh)")
    p.add_argument("--commit", required=True)
    p.add_argument("--repository", required=True, metavar="OWNER/NAME")
    p.add_argument("--branch", default="", help="only the runs of this branch")
    p.set_defaults(run=cmd_completion_status)
    p = sub.add_parser("previous-release", help="the commit of the last release on GitHub that is a part of this one, or the empty tree")
    p.add_argument("--tag", default="", help="the tag being made, which is not the one before it")
    p.add_argument("--platform", choices=[*completion.PLATFORMS, "all"], default="all", help="only the releases that had this platform's app (all: since the last one of each, so the older of the two)")
    p.add_argument("--repository", required=True, metavar="OWNER/NAME")
    p.set_defaults(run=cmd_previous_release)
    args = ap.parse_args(argv)
    if args.run is cmd_verify:
        if args.stage == "release" and (args.base or "").strip() in ("", "auto"):
            # origin/main is often the very commit that is released: nothing would have changed, and nothing would be asked
            verify.error("--stage release needs --base, the commit of the last release of that platform: "
                         "scripts/harness.py previous-release --repository OWNER/NAME --platform mac|windows")
        args.base = "origin/main" if args.base is None else args.base
    return args.run(args)


if __name__ == "__main__":
    sys.exit(main())
