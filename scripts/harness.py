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
    scripts/harness.py report --evidence FILE [FILE ...] what those runs say about this commit, on one screen

What is checked is written down in contract/product/*.json: features, AutomationIds, invariants, gates. This script holds
those files to the source, so they cannot drift from it.

A step ends in one of four ways: pass, fail, blocked_env (this machine cannot run it) and skip (not run here). Only
pass is a pass. Exit code: 0 all passed, 1 something failed, 3 nothing failed but something was not tested.

Python 3.9+, standard library only. Nothing here goes online or changes the checkout.
"""
from __future__ import annotations

import argparse
import contextlib
import datetime
import hashlib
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
PRODUCT = "contract/product"
PASS, FAIL, BLOCKED, SKIP = "pass", "fail", "blocked_env", "skip"
OK, FAILED, NOT_TESTED = 0, 1, 3
EVIDENCE_VERSION = 1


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


def privacy(root: Path = ROOT) -> tuple[Problems, list[str], int]:
    """Problems (in git or staged), warnings (not in git, but in the way), and how many files were read."""
    problems, warnings = Problems(), []
    tracked = sorted(set(git_files("ls-files", root=root)))                    # what is staged is in here too
    loose = git_files("ls-files", "--others", "--exclude-standard", root=root)
    for path in tracked:
        why = private_path(path)
        problems.need(why is None, f"{path}: must not be in git ({why})")
    for path in loose:
        why = private_path(path)
        if why:
            warnings.append(f"{path}: not in git and not ignored ({why})")
    texts = 0
    for path in tracked + loose:
        file = root / path
        if private_path(path) or not TEXT.search(path) or file.is_symlink() or not file.is_file() or file.stat().st_size > 8 << 20:
            continue
        texts += 1
        for what in private_text(path, file.read_bytes().decode("utf-8", "replace")):
            problems.append(f"{path}: holds {what}")
    # An AI tool started in a source folder leaves its files there. git ignores them; a script that packs the folder may not.
    for top in ("app", "engine", "windows", "ios", "scripts", "contract"):
        stray = []
        for here, folders, _ in os.walk(root / top):
            stray += [(Path(here) / f).relative_to(root).as_posix() for f in folders if f in (".omc", ".omx")]
            folders[:] = [f for f in folders if not f.startswith(".") and f not in ("build", "target", "bin", "obj", "node_modules", "__pycache__")]
        if stray:
            warnings.append(f"{stray[0]}/" + (f" and {len(stray) - 1} more under {top}/" if len(stray) > 1 else "") + ": an AI tool's files inside the source (not in git)")
    return problems, warnings, texts


def privacy_step(root: Path = ROOT) -> Outcome:
    problems, warnings, texts = privacy(root)
    for w in warnings:
        print(f"    warning: {w}")
    return problems.outcome(f"{texts} text files read" + (f", {len(warnings)} warnings" if warnings else ""))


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
    made = set(smoke_checks(root))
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
    found += check_theme(root)
    ids = sum(len(v) for v in specs["ui-ids"]["windows"].values())
    return found.outcome(f"{len(specs['features']['features'])} features, {ids} AutomationIds, {len(specs['invariants']['invariants'])} invariants")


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
    uploads, strict = text.count("actions/upload-artifact@"), len(re.findall(r"if-no-files-found:\s*error\b", text))
    found.need(uploads == strict, f"{name}: {uploads} uploads, {strict} with if-no-files-found: error")
    found.need("continue-on-error" not in text, f"{name}: continue-on-error, so a release could go on after a failure")
    return found


def check_workflows(root: Path) -> Problems:
    found = Problems()
    files = sorted((root / ".github" / "workflows").glob("*.yml"))
    found.need(files, "there are no workflows")
    for file in files:
        text = re.sub(r"(^|\s)#[^\n]*", "", file.read_text(encoding="utf-8"))
        found.need("self-hosted" not in text, f"{file.name}: a self-hosted runner. This repository is public: a pull request could run code on that machine")
        found.need("pull_request_target" not in text, f"{file.name}: pull_request_target runs a stranger's code with this repository's rights")
        if file.name in ("mac-app.yml", "windows-core.yml"):
            found.need("harness.py tier0" in text, f"{file.name}: does not run tier0")
        checks, smokes = text.count("--self-check"), text.count("harness.py ui-smoke")
        found.need(not checks or smokes, f"{file.name}: starts AfterTake.exe --self-check and never shows its window (harness.py ui-smoke)")
        if file.name == RELEASE:
            found += check_release(file.name, text)
    found.need(any(file.name == RELEASE for file in files), f"{RELEASE} is not there: nothing says a release showed its window")
    return found


def workflows_step(root: Path = ROOT) -> Outcome:
    return check_workflows(root).outcome("no self-hosted runner; tier0 and the window smoke are wired in, and a release needs its pass")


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
    scripts = [p for p in git_files("ls-files", "--cached", "--others", "--exclude-standard", root=root) if p.endswith(".sh") and (root / p).is_file()]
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
def speaking_utf8() -> dict:
    return {**os.environ, "PYTHONIOENCODING": "utf-8"}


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
        problems.need(result.get("exe_sha256") == sha256(exe), "the result is of another AfterTake.exe")
        if commit:
            problems.need(result.get("git_commit") == commit, f"the bundle was made from {result.get('git_commit')}, not {commit}")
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


def suite(command: list, passed: str, timeout: float = 3600, total: Callable[[list], int] = sum) -> Callable[[Tier1], Outcome]:
    """`passed`: what the tool says when tests ran; `total`: how its numbers add up (XCTest repeats them for every suite above). A suite that ran none is not a pass."""
    def step(t: Tier1) -> Outcome:
        code, said = run(command, env=sandbox_env(t.folder), timeout=timeout)
        count = total([0, *(int(n) for n in re.findall(passed, said))])
        if code == 0 and not count:
            return Outcome(FAIL, f"no tests ran\n{tail(said)}")
        return Outcome(PASS, f"{count} tests") if code == 0 else Outcome(FAIL, f"exit {code}\n{tail(said, 60)}")
    return step


def win_smoke_step(t: Tier1) -> Outcome:
    if t.exe is None:
        return Outcome(SKIP, "no app to start: --exe <AfterTake.exe of a bundle>")
    return run_ui_smoke(t.exe, t.out / "ui-smoke.json", t.folder / "win", None)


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
    "engine-tests": (None, suite(["uv", "run", "--project", "engine", "pytest", "-q", "engine/tests"], r"(\d+) passed")),
    "core-tests": (None, suite(["cargo", "test", "--config", "windows/.cargo/config.toml", "--manifest-path", "windows/Cargo.toml", "--locked"], r"(\d+) passed")),
    "app-tests": ("Darwin", suite(["swift", "test", "--package-path", "app"], r"Executed (\d+) tests?", total=max)),
    "mac-ui-smoke": ("Darwin", mac_smoke_step),
    "win-ui-smoke": ("Windows", win_smoke_step),
}


# -- evidence -----------------------------------------------------------------------------------------------------

def perform(steps: dict[str, Callable[[], Outcome]]) -> list[dict]:
    done = []
    for name, step in steps.items():
        began = time.monotonic()
        try:
            outcome = step()
        except (Exception, SystemExit) as e:                       # a check that breaks has not passed
            outcome = Outcome(FAIL, f"{type(e).__name__}: {e}")
        ms = int((time.monotonic() - began) * 1000)
        row = {"id": name, "status": outcome.status, "detail": without_home(outcome.detail), "elapsed_ms": ms}
        if outcome.data:
            keep = ("status", "exit_code", "unhandled_exceptions", "crash_log_lines", "git_commit", "exe_sha256", "app_sha256", "core_sha256", "app_source")
            row["result"] = {k: outcome.data[k] for k in keep if k in outcome.data}
        done.append(row)
        lines = row["detail"].splitlines() or [""]
        print(f"{outcome.status.upper():<11} {name:<18} {ms / 1000:6.1f} s  {lines[0]}")
        for line in lines[1:]:
            print("    " + line)
        sys.stdout.flush()
    return done


def make_evidence(tier: int, steps: list[dict], artifacts: Iterable[Path] = ()) -> dict:
    changed = [line for line in git("status", "--porcelain").splitlines() if line.strip()]
    return {
        "schema_version": EVIDENCE_VERSION,
        "kind": "evidence",
        "tier": tier,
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
            bad.append(f"{where}: not a result of this script")
            continue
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
            if state == PASS and (result.get("status", PASS) != PASS or result.get("exit_code", 0) != 0 or result.get("unhandled_exceptions", 0) != 0 or result.get("crash_log_lines", 0) != 0):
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

def finish(tier: int, steps: list[dict], args: argparse.Namespace, artifacts: Iterable[Path] = (), here: Optional[Callable[[str], bool]] = None) -> int:
    if args.evidence_out:
        write_json(args.evidence_out, make_evidence(tier, steps, artifacts))
        print(f"evidence: {args.evidence_out}")
    count = {s: sum(1 for x in steps if x["status"] == s) for s in (PASS, FAIL, BLOCKED, SKIP)}
    code = code_of(steps, here)
    print(f"tier{tier}: {({OK: 'PASS', FAILED: 'FAIL', NOT_TESTED: 'INCOMPLETE'})[code]} - {count[PASS]} passed, {count[FAIL]} failed"
          + "".join(f", {count[s]} {word}" for s, word in ((BLOCKED, "blocked"), (SKIP, "not run here")) if count[s]))
    return code


def cmd_privacy(args: argparse.Namespace) -> int:
    problems, warnings, texts = privacy(ROOT)
    for w in warnings:
        print(f"warning: {w}")
    for p in problems:
        print(f"PRIVATE: {p}")
    print(f"privacy: {texts} text files read, {len(problems)} problems, {len(warnings)} warnings")
    return FAILED if problems else OK


def cmd_tier0(args: argparse.Namespace) -> int:
    return finish(0, perform(TIER0), args)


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
        steps = perform({name: bind(name) for name in TIER1})
        return finish(1, steps, args, [t.exe] if t.exe else [], chosen)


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
    rows = ["| Feature | Mac | Windows | |", "|---|---|---|---|"]
    for f in spec["features"]:
        notes = [f"{side}: {f[key]['note']}" for key, side in (("mac", "Mac"), ("windows", "Windows")) if f[key].get("note")]
        rows.append(f"| {f['title']} | {words[f['mac']['status']]} | {words[f['windows']['status']]} | {' '.join(notes)} |".replace("|  |", "| |"))
    gaps = {side: sum(1 for f in spec["features"] if f[side]["status"] == "gap") for side in ("mac", "windows")}
    return "\n".join(rows) + f"\n\n{len(spec['features'])} features. Missing on the Mac: {gaps['mac']}. Missing on Windows: {gaps['windows']}."


def cmd_parity(args: argparse.Namespace) -> int:
    print(parity_table(load(ROOT, "features")))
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
    print(f"{verdict}  {head[:12]}")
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


def main(argv: Optional[list[str]] = None) -> int:
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            stream.reconfigure(encoding="utf-8", errors="replace")            # a Windows console's own code page has no Korean
    ap = argparse.ArgumentParser(description="AfterTake's checks, by tier.")
    sub = ap.add_subparsers(dest="command", required=True)
    sub.add_parser("privacy-check", help="nothing private is in git, or about to be").set_defaults(run=cmd_privacy)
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
    args = ap.parse_args(argv)
    return args.run(args)


if __name__ == "__main__":
    sys.exit(main())
