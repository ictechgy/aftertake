"""scripts/fewer.py: what a change takes away from the tests is found, and what it adds is not.

    python3 -m unittest discover -s scripts/tests
"""
from __future__ import annotations

import subprocess
import sys
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
import fewer as f  # noqa: E402

PY, SWIFT, RS, PS1, CS = "engine/tests/test_a.py", "app/Tests/ATests.swift", "windows/core/src/a.rs", "windows/WinUI/Core.Tests/LiveQa.ps1", "windows/WinUI/Core.Tests/Program.cs"
# written in two pieces: this file is read for skips like any other
SKIP, SKIPIF = "@pytest.mark." + "skip(reason='x')", "@pytest.mark." + "skipif(sys.platform != 'darwin', reason='x')"


def py(*tests: str, head: str = "import pytest\n") -> str:
    """Each test is `name`, or its marks and its name."""
    return head + "".join("\n".join([*t.split("\n")[:-1], f"def {t.split(chr(10))[-1]}():", "    assert 1", "", ""]) for t in tests)


class Fewer(unittest.TestCase):
    def found(self, old: dict, new: dict, around: dict = None) -> list:
        return f.fewer_tests({**dict.fromkeys(new), **old}, {**dict.fromkeys(old), **new}, around)

    def test_a_new_test_takes_nothing_away_however_it_is_marked(self):
        old = {PY: py("test_one", "test_two")}
        self.assertEqual(self.found(old, {PY: py("test_one", "test_two", f"{SKIPIF}\ntest_on_a_mac")}), [])
        self.assertEqual(self.found({}, {PY: py(f"{SKIPIF}\ntest_on_a_mac", head="import pytest\npytestmark = pytest.mark." + "skipif(True, reason='x')\n")}), [])
        # nor a mark that has a name and is used by nobody but the new one
        named = "import pytest\non_a_mac = pytest.mark." + "skipif(sys.platform != 'darwin', reason='x')\n"
        self.assertEqual(self.found(old, {PY: py("test_one", "test_two", "@on_a_mac\ntest_new", head=named)}), [])
        self.assertEqual(self.found(old, {PY: py("test_one", "@on_a_mac\ntest_two", head=named)}), [f"{PY}: test_two: 건너뛰는 곳 1개 늘어남"])

    def test_one_of_two_tests_with_one_name(self):
        two = "class TestA:\n    def test_it(self):\n        assert 1\n\n\nclass TestB:\n    def test_it(self):\n        assert 2\n"
        self.assertEqual(self.found({PY: two}, {PY: two.split("\n\n\n")[0] + "\n"}), [f"{PY}: 시험 TestB.test_it 없어짐"])
        # in another file that did not change there is one of the same name: the one that is gone is gone
        self.assertEqual(self.found({PY: two}, {PY: two.split("\n\n\n")[0] + "\n"}, {"engine/tests/test_b.py": "def test_it():\n    assert 3\n"}), [f"{PY}: 시험 TestB.test_it 없어짐"])
        # two of one name in one place (Python runs the second only)
        self.assertEqual(self.found({PY: py("test_it", "test_it")}, {PY: py("test_it")}), [f"{PY}: 시험 test_it 없어짐"])
        rust = "mod a {\n    #[test]\n    fn holds() {}\n}\nmod b {\n    #[test]\n    fn holds() {}\n}\n"
        self.assertEqual(self.found({RS: rust}, {RS: rust.split("mod b")[0]}), [f"{RS}: 시험 b.holds 없어짐"])

    def test_a_skip_that_moves_from_one_test_to_another(self):
        self.assertEqual(self.found({PY: py(f"{SKIP}\ntest_one", "test_two")}, {PY: py("test_one", f"{SKIP}\ntest_two")}), [f"{PY}: test_two: 건너뛰는 곳 1개 늘어남"])
        # one file has a skip less and the other one more
        other = "engine/tests/test_b.py"
        self.assertEqual(self.found({PY: py(f"{SKIP}\ntest_one"), other: py("test_two")}, {PY: py("test_one"), other: py(f"{SKIP}\ntest_two")}), [f"{other}: test_two: 건너뛰는 곳 1개 늘어남"])
        self.assertEqual(self.found({PY: py(f"{SKIP}\ntest_one")}, {PY: py("test_one")}), [])

    def test_a_skip_from_somewhere_else(self):
        """Its class, its module, what runs before it, a helper it calls (in its own file or in the one beside it)."""
        three = "class TestA:\n    def test_one(self):\n        assert 1\n\n    def test_two(self):\n        assert 1\n"
        for new, rows in (
            (f"{SKIP}\n{three}", 2), ("pytestmark = pytest.mark." + f"skip(reason='x')\n{three}", 2),
            (three.replace("class TestA:\n", "class TestA:\n    def setup_method(self):\n        pytest." + "skip('x')\n\n"), 2),
            ("@pytest.fixture(autouse=True)\ndef quiet():\n    pytest." + f"skip('x')\n\n\n{three}", 2),
            (three.replace("        assert 1\n\n", "        needs_uv()\n        assert 1\n\n") + "\n\ndef needs_uv():\n    pytest." + "skip('x')\n", 1),
        ):
            found = self.found({PY: three}, {PY: new})
            self.assertEqual(len(found), rows, (new, found))
            self.assertIn("건너뛰는 곳 1개 늘어남", found[0])
        # a helper in the folder that changed what it does: who calls it did not change
        helper, uses = "engine/tests/oshelp.py", {PY: "def test_one():\n    needs_uv()\n    assert 1\n"}
        self.assertEqual(self.found({helper: "def needs_uv():\n    pass\n"}, {helper: "def needs_uv():\n    pytest." + "skip('x')\n"}, uses), [f"{PY}: test_one: 건너뛰는 곳 1개 늘어남"])
        many = {PY: "".join(f"def test_{n}():\n    needs_uv()\n\n\n" for n in range(9))}
        self.assertEqual(self.found({helper: "def needs_uv():\n    pass\n"}, {helper: "def needs_uv():\n    pytest." + "skip('x')\n"}, many), [f"{PY}: 시험 9개가 더 건너뜀 (test_0, test_1 외)"])
        self.assertIn(helper, f.beside([PY], [PY, helper, SWIFT]))
        conftest = "engine/tests/conftest.py"
        self.assertEqual(self.found({conftest: ""}, {conftest: "collect_ignore = ['test_a.py']\n"}), [f"{conftest}: 옆의 시험을 모두 건너뛸 수 있는 곳이 늘어남"])

    def test_the_other_languages(self):
        swift = "final class ATests: XCTestCase {\n    func testOne() throws {\n        XCTAssertTrue(true)\n    }\n    @MainActor func testTwo() async throws {\n    }\n}\n"
        self.assertEqual(self.found({SWIFT: swift}, {SWIFT: swift.replace("testOne", "notOne")}), [f"{SWIFT}: 시험 ATests.testOne 없어짐"])
        self.assertEqual(self.found({SWIFT: swift}, {SWIFT: swift.replace("        XCTAssertTrue(true)", "        throw XCT" + "Skip()")}), [f"{SWIFT}: ATests.testOne: 건너뛰는 곳 1개 늘어남"])
        self.assertEqual(len(self.found({SWIFT: swift}, {SWIFT: swift.replace("XCTestCase {\n", "XCTestCase {\n    override func setUpWithError() throws {\n        throw XCT" + "Skip()\n    }\n")})), 2)
        rust = "fn work() {}\n\n#[cfg(test)]\nmod tests {\n    use super::*;\n\n    #[test]\n    fn one() {\n        work();\n    }\n\n    #[test]\n    fn two() {}\n}\n"
        self.assertEqual(self.found({RS: rust}, {RS: rust.replace("    #[test]\n    fn two", "    #[test]\n    #[ig" + "nore]\n    fn two")}), [f"{RS}: tests.two: 건너뛰는 곳 1개 늘어남"])
        self.assertEqual(self.found({RS: rust}, {RS: rust.replace("    #[test]\n    fn two", "    #[cfg(windows)]\n    #[test]\n    fn two")}), [f"{RS}: tests.two: 건너뛰는 곳 1개 늘어남"])
        self.assertEqual(self.found({RS: rust}, {RS: rust.replace("fn work() {}", "#[cfg(windows)]\nfn work() {}\n#[cfg(not(windows))]\nfn work() {}")}), [])       # the code's own, and no test's
        self.assertEqual(self.found({RS: rust}, {RS: rust.replace("fn two() {}\n", "fn two() {}\n\n    #[cfg(windows)]\n    #[test]\n    fn three() {}\n")}), [])

    def test_checks_that_have_no_name_are_counted(self):
        live = "function Assert-Same($a, $b) { if ($a -ne $b) { throw 'x' } }\nAssert ($a -eq 1) 'one'\nAssert-Same $a 1\n    Assert ($b) 'two'\n"
        for gone in ("Assert ($a -eq 1) 'one'\n", "Assert-Same $a 1\n", "    Assert ($b) 'two'\n"):
            self.assertEqual(self.found({PS1: live}, {PS1: live.replace(gone, "")}), [f"{PS1}: 점검 1개 줄어듦"], gone)
        self.assertEqual(self.found({PS1: live}, {PS1: live + "Assert ($c) 'three'\n"}), [])
        self.assertEqual(self.found({CS: "Check(a);\nCheck(b);\n"}, {CS: "Check(a);\n"}), [f"{CS}: 점검 1개 줄어듦"])
        self.assertEqual(self.found({CS: "Check(a);\n"}, {}), [f"{CS}: 점검 1개 줄어듦"])

    def test_a_test_that_moved_is_held_to_what_it_was(self):
        other = "engine/tests/test_b.py"
        self.assertEqual(self.found({PY: py("test_one", "test_two")}, {PY: py("test_one"), other: py("test_two")}), [])
        self.assertEqual(self.found({PY: py("test_one", "test_two")}, {PY: py("test_one"), other: py(f"{SKIP}\ntest_two")}), [f"{other}: test_two: 건너뛰는 곳 1개 늘어남"])
        self.assertEqual(self.found({PY: "def test_one():\n    assert 1\n"}, {PY: "class TestA:\n    def test_one(self):\n        assert 1\n"}), [])

    def test_a_test_where_its_runner_does_not_look_is_gone(self):
        two, rest = "def test_two():\n    assert 2\n", py("test_one")
        gone = [f"{PY}: 시험 test_two 없어짐"]
        for path in ("engine/tests/helper.py", "engine/tests/a_test_of.py", "scripts/tests/test_b.py", "app/Tests/test_b.py", "engine/src/test_b.py"):
            self.assertEqual(self.found({PY: rest + two}, {PY: rest, path: two}), gone, path)       # a file nobody runs, or whose runner wants a class
        for path in ("engine/tests/test_b.py", "engine/tests/b_test.py", "engine/tests/more/test_b.py"):
            self.assertEqual(self.found({PY: rest + two}, {PY: rest, path: two}), [], path)
        self.assertEqual(self.found({PY: rest + two}, {"engine/tests/a.py": rest + two}), [f"{PY}: 시험 test_one 없어짐", *gone])       # the whole file, under another name
        self.assertEqual(self.found({"engine/tests/helper.py": two}, {}), [])                        # and it was none there before
        # a class that is no test's
        def held(name: str) -> str:
            return f"class {name}:\n    def test_two(self):\n        assert 2\n"
        self.assertEqual(self.found({PY: held("TestA")}, {PY: held("Helper")}), [f"{PY}: 시험 TestA.test_two 없어짐"])
        self.assertEqual(self.found({PY: held("TestA")}, {PY: held("Helper(unittest.TestCase)")}), [])
        unit = "scripts/tests/test_b.py"
        self.assertEqual(self.found({unit: held("A(unittest.TestCase)")}, {unit: held("TestA")}), [f"{unit}: 시험 A.test_two 없어짐"])
        swift = "final class ATests: XCTestCase {\n    func testOne() {\n    }\n}\n"
        for now in (swift.replace(": XCTestCase", ""), "func testOne() {\n}\n", swift.replace("func", "private func"), swift.replace("testOne()", "testOne(_ n: Int)")):
            self.assertEqual(self.found({SWIFT: swift}, {SWIFT: now}), [f"{SWIFT}: 시험 ATests.testOne 없어짐"], now)
        self.assertEqual(self.found({SWIFT: swift}, {SWIFT: "final class ATests: XCTestCase {\n}\n", "app/Tests/ATests+One.swift": swift.replace("final class ATests: XCTestCase", "extension ATests")}), [])
        self.assertEqual(self.found({RS: "#[test]\nfn one() {}\n"}, {"windows/core/examples/a.rs": "#[test]\nfn one() {}\n"}), [f"{RS}: 시험 one 없어짐"])

    def test_a_class_that_comes_from_no_test_case(self):
        unit, folder = "scripts/tests/test_b.py", "import unittest\n\n\nclass Folder(unittest.TestCase):\n    pass\n\n\nclass Plain:\n    pass\n\n\nclass More(Folder):\n    pass\n\n\n"

        def held(base: str, head: str = folder) -> dict:
            return {unit: f"{head}class OfOneCommit{base}:\n    def test_two(self):\n        assert 2\n"}
        gone, maybe = [f"{unit}: 시험 OfOneCommit.test_two 없어짐"], [f"{unit}: OfOneCommit.test_two: 건너뛰는 곳 1개 늘어남"]
        for base in ("(object)", "", "()", "(dict)", "(Plain)", "(Plain, object)", "(metaclass=Folder)", "(\n    Plain,\n)"):
            self.assertEqual(self.found(held("(Folder)"), held(base)), gone, base)
            self.assertEqual(self.found(held(base), held("(Folder)")), [], base)
        for base in ("(More)", "(Plain, More)", "(unittest.TestCase)", "(\n    Plain,\n    More,  # both\n)", "(Folder, metaclass=Meta)", "(Folder[int])", "(unittest.IsolatedAsyncioTestCase)"):
            self.assertEqual(self.found(held("(Folder)"), held(base)), [], base)
        for base in ("(Nobody)", "(make(Folder))", "(make(1, Folder, 2))", "(other.Folder)", "(OfOneCommit)", "(Folder if there else object)"):      # nobody here can tell: a reviewer has to
            self.assertEqual(self.found(held("(Folder)"), held(base)), maybe, base)
        self.assertEqual(self.found(held("(Nobody)"), {unit: folder}), gone)       # and one that nobody can tell of is not forgotten
        self.assertEqual(self.found(held("(Folder)"), held("(Folder)", folder.replace("(unittest.TestCase)", "(object)"))), gone)      # further up
        self.assertEqual(self.found(held("(Folder)"), {unit: folder + "class A(Folder):\n    class OfOneCommit(Folder):\n        def test_two(self):\n            assert 2\n"}), gone)     # no class in a class
        for take, base in (("from unittest import TestCase", "TestCase"), ("from unittest import TestCase as T, mock", "T"), ("import unittest as u", "u.TestCase")):
            self.assertEqual(self.found(held("(Folder)"), held(f"({base})", take + "\n\n\n")), [], take)
        # one that is in the file beside it, and changes there
        beside, other = "scripts/tests/helper.py", {"scripts/tests/folder.py": folder}
        for take, base in (("from folder import Folder", "Folder"), ("import folder", "folder.More")):
            old = held(f"({base})", take + "\n\n\n")
            self.assertEqual(self.found(held("(Folder)"), old, other), [], take)
            self.assertEqual(self.found(other, {"scripts/tests/folder.py": folder.replace("(unittest.TestCase)", "")}, old), gone, take)
        self.assertEqual(self.found(held("(Folder)"), held("(other.Folder)"), {beside: folder}), maybe)
        # pytest takes a class by its name too, and in Swift every class has the same word before it
        self.assertEqual(self.found({PY: held("(Folder)")[unit]}, {PY: held("(object)")[unit]}), [f"{PY}: 시험 OfOneCommit.test_two 없어짐"])
        self.assertEqual(self.found({PY: held("(Folder)")[unit]}, {PY: held("(object)")[unit].replace("OfOneCommit", "TestIt")}), [])
        swift, base = "final class ATests: ProjectTestCase, Sendable {\n    func testOne() {\n    }\n}\n", {"app/Tests/ProjectTestCase.swift": "class ProjectTestCase: XCTestCase {\n}\n"}
        self.assertEqual(self.found({SWIFT: swift}, {SWIFT: swift.replace("ProjectTestCase", "XCTestCase")}, base), [])
        self.assertEqual(self.found({SWIFT: swift}, {SWIFT: swift.replace("ProjectTestCase", "NSObject")}, base), [f"{SWIFT}: ATests.testOne: 건너뛰는 곳 1개 늘어남"])
        self.assertEqual(self.found(base, {"app/Tests/ProjectTestCase.swift": "class ProjectTestCase {\n}\n"}, {SWIFT: swift.replace(", Sendable", "")}), [f"{SWIFT}: 시험 ATests.testOne 없어짐"])

    def test_a_class_of_this_checkout_that_comes_from_no_test_case(self):
        path = "scripts/tests/test_harness.py"
        text = (SCRIPTS.parent / path).read_text(encoding="utf-8")
        now = text.replace("class OfOneCommit(Folder):", "class OfOneCommit(object):")
        self.assertNotEqual(text, now)
        found = self.found({path: text}, {path: now})
        self.assertGreater(len(found), 2)
        for row in found:
            self.assertRegex(row, r"시험 OfOneCommit\.test_\w+ 없어짐")

    def test_what_is_in_a_comment_is_not_there(self):
        live = "Assert ($a -eq 1) 'one'\nAssert ($b -eq '#') \"two # `\" three\"   # why\nAssert ($c) 'it''s'\n"
        for now in (live.replace("Assert ($c)", "# Assert ($c)"), live.replace("Assert ($c)", "#Assert ($c)"), live.replace("Assert ($c) 'it''s'\n", "<#\nAssert ($c) 'it''s'\n#>\n"),
                    live.replace("Assert ($c)", "Write-Host 1 # Assert ($c)"), live.replace("Assert ($c) 'it''s'\n", "$x = 'Assert ($c)'\n"), live.replace("Assert ($c) 'it''s'\n", "$x = @'\nAssert ($c) 1\n'@\n")):
            self.assertEqual(self.found({PS1: live}, {PS1: now}), [f"{PS1}: 점검 1개 줄어듦"], now)
        self.assertEqual(self.found({PS1: live}, {PS1: "# Assert ($z) 'new'\n" + live.replace("# why", "# why not")}), [])
        checks = "Check(a);\nCheck(b, \"// no\"); // Check(c)\nCheck(c, @\"C:\\\");\n"
        for now in (checks.replace("Check(a)", "// Check(a)"), checks.replace("Check(a);", "/* Check(a);\n*/"), checks.replace("Check(a)", "Say(\"Check(a)\")")):
            self.assertEqual(self.found({CS: checks}, {CS: now}), [f"{CS}: 점검 1개 줄어듦"], now)
        self.assertEqual(self.found({PY: py("test_one", "test_two")}, {PY: py("test_one", "test_two").replace("def test_two", "# def test_two")}), [f"{PY}: 시험 test_two 없어짐"])
        self.assertEqual(self.found({PY: py("test_one", "test_two")}, {PY: py("test_one") + "OLD = '''\n" + py("test_two") + "'''\n"}), [f"{PY}: 시험 test_two 없어짐"])
        swift = "final class ATests: XCTestCase {\n    func testOne() {\n    }\n\n    func testTwo() {\n        run(\"/* \")\n    }\n}\n"
        self.assertEqual(self.found({SWIFT: swift}, {SWIFT: swift.replace("    func testOne() {\n    }\n", "    /*\n    func testOne() {\n    }\n    */\n")}), [f"{SWIFT}: 시험 ATests.testOne 없어짐"])
        rust = "#[test]\nfn one() { let q = '\"'; }\n\n#[test]\nfn two() {}\n"
        self.assertEqual(self.found({RS: rust}, {RS: rust.replace("#[test]\nfn two() {}\n", "/*\n#[test]\nfn two() {}\n*/\n")}), [f"{RS}: 시험 two 없어짐"])
        # a skip that was only a comment, and is one now
        self.assertEqual(self.found({PY: py(f"# {SKIP}\ntest_one")}, {PY: py(f"{SKIP}\ntest_one")}), [f"{PY}: test_one: 건너뛰는 곳 1개 늘어남"])
        self.assertEqual(self.found({PY: py("test_one")}, {PY: py(f"# {SKIP}\ntest_one")}), [])

    def test_a_skip_under_another_name(self):
        old = {PY: py("test_one", "test_two")}
        skip = "sk" + "ip"
        for take, mark in ((f"from unittest import {skip}", f"@{skip}('x')"), (f"from unittest import mock, {skip}If", f"@{skip}If(True, 'x')"), (f"from unittest import {skip}Unless as only", "@only(False, 'x')"),
                           (f"from unittest import (\n    TestCase,  # both\n    {skip} as no,\n)", "@no('x')"), (f"from unittest import mock, \\\n    {skip}", f"@{skip}('x')"),
                           ("import unittest as u", f"@u.{skip}('x')"), ("from pytest import mark", f"@mark.{skip}(reason='x')"), ("from pytest import mark as m", f"@m.{skip}if(True, reason='x')"),
                           ("import json, pytest as pt", f"@pt.mark.{skip}"), ("from unittest import *", f"@{skip}('x')"), ("from unittest import expected" + "Failure as later", "@later")):
            self.assertEqual(self.found(old, {PY: py("test_one", f"{mark}\ntest_two", head=f"import pytest\n{take}\n")}), [f"{PY}: test_two: 건너뛰는 곳 1개 늘어남"], take)
            self.assertEqual(self.found(old, {PY: py("test_one", "test_two", head=f"import pytest\n{take}\n")}), [], take)              # taken, and used by nobody
        inside = py("test_one") + "def test_two():\n    no()\n    assert 1\n"
        self.assertEqual(self.found(old, {PY: f"from pytest import {skip} as no\n{inside}"}), [f"{PY}: test_two: 건너뛰는 곳 1개 늘어남"])
        self.assertEqual(self.found(old, {PY: f"from unittest import {skip}\n" + py("test_one", "test_two").replace("    assert 1", f"    run({skip}=1, a.{skip}, '{skip}')")}), [])
        self.assertEqual(self.found(old, {PY: py("test_one", "test_two") + "__test" + "__ = False\n"}), [f"{PY}: test_one: 건너뛰는 곳 1개 늘어남", f"{PY}: test_two: 건너뛰는 곳 1개 늘어남"])

    def test_words_in_a_text_are_no_tests(self):
        text = 'def test_one():\n    assert run("""\ndef test_not():\n    pass\nclass Nothing:\n    pass\n""")\n    assert 2\n'
        self.assertEqual(list(f.tests_in({PY: text})), [(PY, "test_one")])

    def test_every_test_here_is_seen(self):
        """What this finds in the repository is what the tools' own patterns find, so nothing is out of its sight."""
        import re
        files = subprocess.run(["git", "ls-files", "-z"], cwd=SCRIPTS.parent, stdout=subprocess.PIPE, check=True).stdout.decode("utf-8").split("\0")
        texts = {p: (SCRIPTS.parent / p).read_text(encoding="utf-8") for p in files if f.is_test(p) and p.endswith((".py", ".swift", ".rs")) and (SCRIPTS.parent / p).is_file()}
        found = f.tests_in(texts)
        for suffix, pattern in ((".py", r"(?m)^(?:    )?(?:async )?def test_\w+"), (".swift", r"(?m)^[ \t]*(?:@\w+ )*(?:\w+ )*func test\w+\(\)"), (".rs", r"(?m)^[ \t]*#\[(?:\w+::)*test\]")):
            seen, there = sum(len(v) for (p, _), v in found.items() if p.endswith(suffix)), sum(len(re.findall(pattern, t)) for p, t in texts.items() if p.endswith(suffix))
            self.assertGreater(seen, 100, suffix)
            self.assertEqual(seen, there, suffix)
        parts = {p: f.parts_of(p, t) for p, t in texts.items()}                    # and of none of them it is unsure who runs it
        classes = {p: f.classes_in(p, mine) for p, mine in parts.items()}
        self.assertEqual([(p, part.name) for p, mine in parts.items() for part in mine if part.kind == "test" and f.doubt(p, part, classes)], [])

    def test_the_runner_itself_finds_the_same_tests(self):
        """What unittest collects here, name by name, and not what the text looks like."""
        folder = SCRIPTS / "tests"

        def names(suite) -> list:
            return [name for one in suite for name in names(one)] if isinstance(suite, unittest.TestSuite) else [suite.id()]
        files = {f"scripts/tests/{p.name}": p.read_text(encoding="utf-8") for p in folder.glob("*.py")}
        mine = [f"{Path(path).stem}.{name}" for (path, name), found in f.tests_in(files).items() for _ in found]
        self.assertEqual(sorted(mine), sorted(names(unittest.TestLoader().discover(str(folder)))))


if __name__ == "__main__":
    unittest.main()
