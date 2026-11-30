"""Tests for coverage_gate.py: parsing lcov, finding the sources, the verdict."""

from __future__ import annotations

import io
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path

import coverage_gate as gate

REPORT = """\
TN:
SF:{root}/lib/a.dart
DA:1,1
DA:2,0
DA:3,4
BRDA:1,0,0,1
BRDA:2,0,0,0
BRDA:3,0,1,-
LF:3
LH:2
end_of_record
SF:lib/b.dart
DA:7,2
end_of_record
DA:99,1
"""


class ParseTest(unittest.TestCase):
    def test_lines_and_branches(self) -> None:
        files = gate.parse_lcov(REPORT.format(root="/x"))
        a = files["/x/lib/a.dart"]
        self.assertEqual(a.lines, {1: 1, 2: 0, 3: 4})
        self.assertEqual(a.missed_lines(), [2])
        self.assertEqual(a.branches[(3, 0, 1)], 0, "'-' is never taken")
        self.assertEqual(a.missed_branches(), [2, 3])
        self.assertEqual(files["lib/b.dart"].lines, {7: 2})
        self.assertNotIn(99, files["lib/b.dart"].lines, "outside a record")

    def test_a_file_reported_twice_is_merged(self) -> None:
        text = "SF:f\nDA:1,0\nBRDA:1,0,0,0\nend_of_record\nSF:f\nDA:1,3\nBRDA:1,0,0,2\n"
        f = gate.parse_lcov(text)["f"]
        self.assertEqual(f.lines, {1: 3})
        self.assertEqual(f.missed_branches(), [])


class RangesTest(unittest.TestCase):
    def test_runs_are_joined(self) -> None:
        self.assertEqual(gate.ranges([1, 2, 3, 7, 9, 10]), "1-3, 7, 9-10")
        self.assertEqual(gate.ranges([5]), "5")


class SourcesTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        for rel, text in {
            "lib/a.dart": "void a() {}",
            "lib/sub/b.dart": "void b() {}",
            "lib/gen.dart": "// generated",
            "lib/glue.dart": "// coverage:ignore-file\nvoid main() {}",
            "lib/notes.txt": "not code",
            "hook/build.dart": "void main() {}",
        }.items():
            path = self.root / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text, encoding="utf-8")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_found_excluded_and_ignored(self) -> None:
        found = gate.sources(self.root, ["lib", "hook"], ".dart", ["lib/gen.dart"])
        self.assertEqual(found, ["lib/a.dart", "lib/sub/b.dart", "hook/build.dart"])

    def test_relative_names(self) -> None:
        self.assertEqual(gate.relative(f"{self.root}/lib/a.dart", self.root), "lib/a.dart")
        self.assertEqual(gate.relative("lib/a.dart", self.root), "lib/a.dart")
        # Absolute on every system (a bare "/x" has no drive on Windows).
        elsewhere = self.root.parent / "elsewhere" / "x.dart"
        self.assertEqual(gate.relative(str(elsewhere), self.root), elsewhere.as_posix())

    def report(self, text: str) -> Path:
        path = self.root / "lcov.info"
        path.write_text(text.format(root=self.root), encoding="utf-8")
        return path

    def run_main(self, *args: str) -> tuple[int, str]:
        out = io.StringIO()
        with redirect_stdout(out):
            code = gate.main(list(args))
        return code, out.getvalue()

    def test_everything_covered_passes(self) -> None:
        lcov = self.report(
            "SF:{root}/lib/a.dart\nDA:1,1\nBRDA:1,0,0,1\nend_of_record\n"
            "SF:{root}/lib/sub/b.dart\nDA:1,1\nend_of_record\n"
        )
        code, out = self.run_main(
            str(lcov), "--root", str(self.root), "--src", "lib", "--exclude", "lib/gen.dart"
        )
        self.assertEqual(code, 0, out)
        self.assertIn("lines 2/2, branches 1/1", out)
        self.assertIn("100% of lines and branches", out)

    def test_gaps_and_unloaded_files_fail(self) -> None:
        first = self.report("SF:{root}/lib/a.dart\nDA:1,0\nDA:2,1\nBRDA:2,0,0,0\nend_of_record\n")
        second = self.root / "more.info"
        second.write_text(f"SF:{self.root}/lib/a.dart\nDA:2,1\nBRDA:2,0,1,1\n", "utf-8")
        code, out = self.run_main(
            str(first),
            str(second),
            "--root",
            str(self.root),
            "--src",
            "lib",
            "--exclude",
            "lib/gen.dart",
        )
        self.assertEqual(code, 1)
        self.assertIn("lib/a.dart: lines not run: 1", out)
        self.assertIn("lib/a.dart: branches not taken on lines: 2", out)
        self.assertIn("lib/sub/b.dart: no test loads this file", out)
        self.assertIn("3 problem(s)", out)


class ScriptTest(unittest.TestCase):
    def test_runs_as_a_script(self) -> None:
        result = subprocess.run(
            [sys.executable, str(Path(gate.__file__)), "--help"],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(result.returncode, 0)
        self.assertIn("--src", result.stdout)


if __name__ == "__main__":
    unittest.main()
