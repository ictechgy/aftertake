"""What a change takes away from the tests: each test is held to itself, by its file, its class and its name.

A test that is gone and is in no other place either is gone, whatever else has its name; and one that went where its runner does
not look (a helper's file, a class that comes from no test case, a comment) is gone too. A test that is skipped where it was not
before is skipped more, whoever says so: its own mark, its class, its module, what runs before it, or a helper it calls. A class
that now comes from one nobody here knows counts as such a skip: maybe nobody runs it. A new test takes nothing away, however it
is marked. Two of the languages have no named tests here (C# in Core.Tests, and PowerShell): there the checks are counted.

Not found here, and a reviewer's to see: a test whose name stays and whose body asks less, a check swapped for a weaker one, and
one that is still there and is never reached (`if ($false)`).

Python 3.9+, standard library only. Words in, words out: nothing here reads a file or asks git.
"""
from __future__ import annotations

import builtins
import collections
import re
from pathlib import PurePosixPath
from typing import Iterable, NamedTuple, Optional

TEST_FILE = re.compile(r"(^|/)(tests|[\w.]*Tests)/|_tests\.rs$|/UiSmoke\.cs$")
SKIPS = re.compile(r"XCTSkip|XCTExpectFailure|pytest\.skip|pytest\.xfail|mark\.skip|mark\.xfail|importorskip|collect_ignore|pytest_collection_modifyitems|pytest_ignore_collect|unittest\.skip|expectedFailure|SkipTest\b|skipTest\(|__test__\s*=\s*False"
                   r"|\.disabled\(|\.enabled\(|#\[ignore|cfg_attr\([^\]]*\bignore\b|#!?\[cfg\((?!test\)\])")
CHECKS = {".cs": re.compile(r"\b(?:Check|Must)\("), ".ps1": re.compile(r"(?<![-\w])Assert(?:-\w+)?[ \t]+[(\[${'\"]")}
# What begins a part of a file, and what is written above it and belongs to it.
DECLARES = {
    ".py": re.compile(r"(?:async\s+)?(def|class)\s+(\w+)"),
    ".swift": re.compile(r"(?:(?:@\w+(?:\([^()]*\))?|final|public|private|internal|fileprivate|open|static|override|nonisolated|indirect|class(?=\s+func))\s+)*"
                         r"(func|class|struct|enum|actor|extension)\s+(\w+)"),
    ".rs": re.compile(r"(?:pub(?:\([^)]*\))?\s+|async\s+|unsafe\s+|const\s+)*(fn|mod|impl)\s+(\w+)"),
}
ABOVE = {".py": "@", ".swift": "@", ".rs": "#["}
FUNCTIONS = ("def", "func", "fn")
XCTEST = re.compile(r"(?!.*\b(?:private|fileprivate|static|class)\s.*\bfunc\b).*\bfunc\s+test\w*\s*\(\s*\)")       # XCTest calls no other
BEFORE_EACH = re.compile(r"setUp(WithError|Class|Module)?$|setup_(method|function|class|module)$|asyncSetUp$")      # what these skip, all of theirs skip
GOES_ON = (")", "]", "}", "#")                            # at the margin, and still inside what is open
NAMED = re.compile(r"[ \t]*(?:(?:private|static|let|var)\s+)*(\w+)[ \t]*(?::[^=\n]+)?=(?!=)")


def is_test(path: str) -> bool:
    return bool(TEST_FILE.search(path)) or path.endswith(".rs") or PurePosixPath(path).name == "conftest.py"          # Rust keeps its tests beside the code; parent conftest.py affects collection


class Part(NamedTuple):
    name: str                                            # Class.test_one; "" is the file itself
    kind: str                                            # test, before (it runs before each of them), helper, or scope
    inside: tuple                                        # the names of what it is in
    lines: list
    head: int = 0                                        # how many of them stand above it, with its own


# What is no code: comments (c), and what stands in quotes. The first to begin counts, as in the languages themselves.
QUOTED, LINES = r'"(?:\\.|[^"\\\n])*"', r"/\*.*?(?:\*/|\Z)"
NO_CODE = {suffix: re.compile(pattern, re.S) for suffix, pattern in {
    ".py": rf"(?P<c>#[^\n]*)|\"\"\"(?:\\.|[^\\])*?\"\"\"|'''(?:\\.|[^\\])*?'''|{QUOTED}|'(?:\\.|[^'\\\n])*'",
    ".swift": rf"(?P<c>//[^\n]*|{LINES})|\"\"\"[ \t\r]*\n(?:\\.|[^\\])*?\"\"\"|(#+)(?:\"\"\"[ \t\r]*\n.*?\"\"\"|\"[^\n]*?\")\2|{QUOTED}",
    ".rs": rf"(?P<c>//[^\n]*|{LINES})|\bb?r(#*)\".*?\"\2|\"(?:\\.|[^\"\\])*\"|'(?:\\.|[^'\\\n])'",
    ".cs": rf"(?P<c>//[^\n]*|{LINES})|(\"\"\"+).*?\2|(?:@\$?|\$@)\"(?:\"\"|[^\"])*\"|{QUOTED}|'(?:\\.|[^'\\\n])+'",
    ".ps1": r"(?P<c><#.*?(?:#>|\Z)|(?<![^\s;(){}|,&])#[^\n]*)|@\"[ \t\r]*\n.*?\n\"@|@'[ \t\r]*\n.*?\n'@|\"(?:`.|\"\"|[^\"`])*\"|'(?:''|[^'])*'",
}.items()}
# What a Python file takes from the two that skip and that tests come from, maybe under another name.
TAKES = re.compile(r"(?m)^([ \t]*)(?:from[ \t]+(unittest|pytest)[ \t]+import[ \t]*(\([^)]*\)|[^\n;]+)|import[ \t]+([^\n;]+))")
LENDS = {"unittest": ("skip", "skipIf", "skipUnless", "expectedFailure", "SkipTest", "TestCase", "IsolatedAsyncioTestCase"), "pytest": ("skip", "xfail", "importorskip", "mark")}


def code_of(path: str, text: Optional[str]) -> str:
    """The file as the one who runs it reads it: no comments, nothing in the quotes, and in Python what skips by its whole name
    (`from unittest import skip as no` makes `@no` a `@unittest.skip`)."""
    suffix = PurePosixPath(path).suffix
    if suffix not in NO_CODE or not text:
        return ""
    text = NO_CODE[suffix].sub(lambda m: " " if m["c"] else '""', text)
    if suffix != ".py":
        return text
    whole: dict[str, str] = {}

    def take(m: "re.Match[str]") -> str:
        for name, other in re.findall(r"([\w.]+|\*)(?:\s+as\s+(\w+))?", m[3] or m[4]):
            if not m[2]:
                whole.update({other: name} if other and name in LENDS else {})
            elif name == "*":
                whole.update({n: f"{m[2]}.{n}" for n in LENDS[m[2]]})
            elif name in LENDS[m[2]]:
                whole[other or name] = f"{m[2]}.{name}"
        return f"{m[1]}pass"                             # taking it skips nobody yet
    text = TAKES.sub(take, text.replace("\\\n", " "))
    return re.sub(rf"(?<![\w.])(?:{'|'.join(whole)})\b(?![ \t]*=[^=])", lambda m: whole[m[0]], text) if whole else text


# What the runners read, each by its own rule: the files, whether a test may be in no class there (or in a class in a class), and
# what a class may be called that comes from no test case. A test that is anywhere else nobody runs.
RUN = [(re.compile(files), alone, called) for files, alone, called in (
    (r"engine/tests/(?:.*/)?(?:test_[^/]*|[^/]*_test)\.py\Z", True, "Test"),                                        # pytest
    (r"scripts/tests/test[^/]*\.py\Z", False, None),                                                               # unittest discover
    (r"(?:app|ios)/Tests/.*\.swift\Z", False, None),                                                               # XCTest
    (r"windows/core/(?!examples/|benches/).*\.rs\Z", True, ""),                                                     # cargo test: any module
)]
CASES = ("unittest.TestCase", "unittest.IsolatedAsyncioTestCase", "XCTestCase")
MADE_OF = {".py": re.compile(r"\s*class\s+\w+\s*(?:\[[^\]]*\]\s*)?\((.*?)\)\s*:", re.S), ".swift": re.compile(r"[^{]*?\bclass\s+\w+\s*(?:<[^{]*?>\s*)?:([^{]*)")}


def classes_in(path: str, parts: list) -> dict[str, list[str]]:
    """Each class of a file, and the names of what it comes from. Not a Swift extension: its class is somewhere else."""
    found = {}
    for part in parts:
        text = "\n".join(part.lines[max(part.head - 1, 0):])
        if part.kind == "scope" and part.name and not re.match(r"[^{]*\bextension\s", text):
            said = MADE_OF[PurePosixPath(path).suffix].match(text) if path.endswith((".py", ".swift")) else None
            names = said[1] if said else ""
            for _ in range(3):                           # Base[T], make(a, b)
                names = re.sub(r"\([^()]*\)|\[[^\[\]]*\]|<[^<>]*>", "", names)
            found[part.name] = [n for n in (re.sub(r"@\w+\s+", "", n).strip() for n in names.split(",")) if n and "=" not in n]
    return found


def is_case(path: str, name: str, classes: dict, seen: tuple = ()) -> Optional[bool]:
    """Whether a class comes from a test case, through the classes of its file and of the files beside it. None: something it
    comes from is nowhere here, so nobody can tell."""
    if name in CASES:
        return True
    own, (module, _, last) = PurePosixPath(path), name.rpartition(".")
    if name in classes[path]:
        where = path
    else:
        others = [p for p in map(PurePosixPath, classes) if p != own and (p.parent, p.suffix) == (own.parent, own.suffix) and module.rsplit(".", 1)[-1] in ("", p.stem)]
        where, name = next((str(p) for p in others if last in classes[str(p)]), ""), last
    if not where or (where, name) in seen:
        return False if not module and hasattr(builtins, name) else None
    said = [is_case(where, base, classes, (*seen, (where, name))) for base in classes[where][name]]
    return True if True in said else None if None in said else False


def doubt(path: str, part: "Part", classes: dict) -> Optional[int]:
    """None: no runner finds this test, by its file or by a class it is in. 1: nobody can tell. 0: it is run."""
    for files, alone, called in RUN:
        if files.match(path):
            if "@Test" in "\n".join(part.lines[:part.head]):
                return 0
            inside = part.inside[1:] if path.endswith(".py") else [name for name in part.inside[-1:] if name]    # Python's come to a class through the one it is in
            if not alone and len(inside) != 1:
                return None
            said = [True if called is not None and name.rsplit(".", 1)[-1].startswith(called) else is_case(path, name, classes) for name in inside]
            return None if False in said else int(None in said)
    return None


def parts_of(path: str, text: Optional[str]) -> list[Part]:
    """The classes and functions of a file, each with its own lines and what stands above it. By the margin, which every file
    here keeps: a whole parser for three languages would not be the standard library's."""
    suffix = PurePosixPath(path).suffix
    text = code_of(path, text) if suffix in DECLARES else ""
    if not text:
        return []
    found = [Part("", "scope", (), [])]
    open_: list[tuple[int, Part]] = [(-1, found[0])]
    above: Optional[tuple[int, list]] = None             # the marks read so far, until what they are of

    def close(margin: int) -> None:
        while open_[-1][0] >= margin:
            open_.pop()
    for line in text.split("\n"):
        word, margin = line.strip(), len(line) - len(line.lstrip())
        begins = DECLARES[suffix].match(word) or (suffix == ".swift" and word.startswith("@") and re.search(r"\b(func)\s+(\w+)", word))
        if begins:
            close(margin)
            mine = [*(above[1] if above else []), line]
            above, outer = None, open_[-1][1]
            if outer.kind != "scope":                    # a function in a function is a part of it
                outer.lines.extend(mine)
                continue
            bare, marks = begins[2], "\n".join(mine)
            if begins[1] not in FUNCTIONS:
                kind = "scope"
            elif (suffix == ".rs" and re.search(r"#\[(?:\w+::)*test\b", marks)) or (suffix == ".swift" and (XCTEST.match(word) or "@Test" in marks)) \
                    or (suffix == ".py" and bare.startswith("test_")):
                kind = "test"
            else:
                kind = "before" if BEFORE_EACH.match(bare) or re.search(r"autouse\s*=\s*True", marks) else "helper"
            part = Part(f"{outer.name}.{bare}" if outer.name else bare, kind, (*outer.inside, outer.name), mine, len(mine))
            found.append(part)
            open_.append((margin, part))
            continue
        if above and word and margin <= above[0] and not word.startswith((ABOVE[suffix], *GOES_ON)):
            open_[-1][1].lines.extend(above[1])          # they were of something else than a class or a function
            above = None
        if above:
            above[1].append(line)
        elif word.startswith(ABOVE[suffix]):
            close(margin)
            above = (margin, [line])
        else:
            if word and not word.startswith(GOES_ON):
                close(margin)
            open_[-1][1].lines.append(line)
    if above:
        open_[-1][1].lines.extend(above[1])
    return found


def tests_in(files: dict) -> dict[tuple, list[int]]:
    """(path, name of a test): how many things skip it (one for each test of that name)."""
    parts = {path: parts_of(path, text) for path, text in files.items()}
    shy: dict[tuple, set] = collections.defaultdict(set)             # by folder and language: names that skip who uses them

    def of(path: str) -> tuple:
        return str(PurePosixPath(path).parent), PurePosixPath(path).suffix

    def names(line: str) -> Optional[str]:
        """`needs_uv = pytest.mark.skipif(...)` skips nobody yet."""
        said = NAMED.match(line)
        return said[1] if said and said[1] not in ("pytestmark", "collect_ignore", "__test__") and SKIPS.search(line) else None

    def count(path: str, part: Part) -> int:
        lines = [line for line in part.lines if part.kind != "scope" or not names(line)]
        if path.endswith(".rs"):                         # nothing skips there while it runs: only what is written above a test or a module
            lines = lines if part.kind == "test" else [*part.lines[:part.head], *(line for line in lines if line.lstrip().startswith("#!["))]
        text = "\n".join(lines)
        return len(SKIPS.findall(text)) + (len(shy[of(path)] & set(re.findall(r"\w+", text)) - {part.name.rsplit(".", 1)[-1]}) if shy[of(path)] else 0)
    for path, mine in parts.items():
        shy[of(path)].update(name for part in mine if part.kind == "scope" for name in map(names, part.lines) if name)
    helpers = [(path, part) for path, mine in parts.items() for part in mine if part.kind == "helper"]
    while True:                                          # a helper that calls a helper that skips
        more = [(path, part) for path, part in helpers if not path.endswith(".rs") and count(path, part)]
        for path, part in more:
            shy[of(path)].add(part.name.rsplit(".", 1)[-1])
        helpers = [h for h in helpers if h not in more]
        if not more:
            break
    found: dict[tuple, list[int]] = collections.defaultdict(list)
    classes = {path: classes_in(path, mine) for path, mine in parts.items()}
    for path, mine in parts.items():
        around: dict[str, int] = collections.Counter()
        for part in mine:
            if part.kind == "scope":
                around[part.name] += count(path, part)
            elif part.kind == "before":
                around[part.inside[-1]] += count(path, part)
        for part in mine:
            maybe = doubt(path, part, classes) if part.kind == "test" else None
            if maybe is not None:
                found[path, part.name].append(count(path, part) + sum(around[scope] for scope in part.inside) + maybe)
    return found


def fewer_tests(old: dict, new: dict, around: Optional[dict] = None) -> list[str]:
    """`old` and `new`: the changed test files (None: not there), `around`: those beside them that did not change, where a
    helper may be, or a test that uses one."""
    was, now = tests_in({**(around or {}), **old}), tests_in({**(around or {}), **new})
    pairs, gone, came = [], [], collections.defaultdict(list)
    for key in dict.fromkeys([*was, *now]):
        before, after = was.get(key, []), now.get(key, [])
        pairs += [(key, b, a) for b, a in zip(before, after)]
        gone += [(key, b) for b in before[len(after):]]
        came[key[1].rsplit(".", 1)[-1]] += [(key, a) for a in after[len(before):]]
    found = []
    for (path, name), before in gone:
        moved = came[name.rsplit(".", 1)[-1]]
        if moved:                                        # it is somewhere else now, and is held to what it was
            where, after = moved.pop(0)
            pairs.append((where, before, after))
        else:
            found.append(f"{path}: 시험 {name} 없어짐")
    more: dict[str, list] = collections.defaultdict(list)
    for (path, name), before, after in pairs:
        if after > before:
            more[path].append((name, after - before))
    for path, skipped in more.items():
        found += [f"{path}: {name}: 건너뛰는 곳 {n}개 늘어남" for name, n in skipped] if len(skipped) <= 3 else [
            f"{path}: 시험 {len(skipped)}개가 더 건너뜀 ({', '.join(name for name, _ in skipped[:2])} 외)"]
    for path, text in new.items():
        if PurePosixPath(path).name == "conftest.py" and len(SKIPS.findall(code_of(path, text))) > len(SKIPS.findall(code_of(path, old.get(path)))):
            found.append(f"{path}: 옆의 시험을 모두 건너뛸 수 있는 곳이 늘어남")
    for path, text in old.items():
        checks = CHECKS.get(PurePosixPath(path).suffix)
        if checks and is_test(path) and text:
            less = len(checks.findall(code_of(path, text))) - len(checks.findall(code_of(path, new.get(path))))
            if less > 0:
                found.append(f"{path}: 점검 {less}개 줄어듦")
    return found


def beside(changed: Iterable[str], files: Iterable[str]) -> list[str]:
    """The files that may hold a helper of a changed one, or a test that uses its helpers."""
    changed = set(changed)
    folders = {(PurePosixPath(p).parent, PurePosixPath(p).suffix) for p in changed if PurePosixPath(p).suffix in (".py", ".swift")}
    return [f for f in files if f not in changed and (PurePosixPath(f).parent, PurePosixPath(f).suffix) in folders]
