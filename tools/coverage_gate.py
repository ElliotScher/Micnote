"""Fails unless an lcov report covers every line and branch of the sources.

The Dart side's 100% gate (docs/testing.md): `flutter test --branch-coverage`
and `dart test --coverage-path=... --branch-coverage` write lcov, and this
checks it the way gcovr.cfg checks the C++:

  python tools/coverage_gate.py --root app --src lib coverage/lcov.info

Every source file under each --src folder must be in the report: a file no
test loads is a failure, not a silent omission (the Dart tools only report
files a test imported). A file whose source says `coverage:ignore-file`, or
that matches --exclude (generated code), is skipped. Lines the Dart tools
were told to skip (`coverage:ignore-line`, `coverage:ignore-start`/`-end`)
are already left out of the report.

Standard library only, like the rest of the repo's tooling.
"""

from __future__ import annotations

import argparse
import fnmatch
import sys
from dataclasses import dataclass, field
from pathlib import Path

IGNORE_FILE = "coverage:ignore-file"


@dataclass
class FileCoverage:
    """What the report says about one source file."""

    lines: dict[int, int] = field(default_factory=dict)
    # (line, block, branch) -> times taken.
    branches: dict[tuple[int, int, int], int] = field(default_factory=dict)

    def missed_lines(self) -> list[int]:
        return sorted(n for n, hits in self.lines.items() if hits == 0)

    def missed_branches(self) -> list[int]:
        return sorted({key[0] for key, taken in self.branches.items() if taken == 0})


def parse_lcov(text: str) -> dict[str, FileCoverage]:
    """Parses lcov's SF/DA/BRDA records; merges a file reported twice."""
    files: dict[str, FileCoverage] = {}
    current: FileCoverage | None = None
    for raw in text.splitlines():
        line = raw.strip()
        if line.startswith("SF:"):
            current = files.setdefault(line[3:], FileCoverage())
        elif line == "end_of_record":
            current = None
        elif current is None:
            continue
        elif line.startswith("DA:"):
            number, hits = line[3:].split(",")[:2]
            key = int(number)
            current.lines[key] = current.lines.get(key, 0) + int(hits)
        elif line.startswith("BRDA:"):
            number, block, branch, taken = line[5:].split(",")
            key = (int(number), int(block), int(branch))
            count = 0 if taken == "-" else int(taken)
            current.branches[key] = current.branches.get(key, 0) + count
    return files


def ranges(numbers: list[int]) -> str:
    """[1, 2, 3, 7] -> "1-3, 7"."""
    parts: list[str] = []
    start = prev = numbers[0]
    for n in [*numbers[1:], None]:
        if n is not None and n == prev + 1:
            prev = n
            continue
        parts.append(str(start) if start == prev else f"{start}-{prev}")
        if n is not None:
            start = prev = n
    return ", ".join(parts)


def sources(root: Path, src_dirs: list[str], ext: str, exclude: list[str]) -> list[str]:
    """Every source file to account for, relative to root, with / separators."""
    found: list[str] = []
    for src in src_dirs:
        for path in sorted((root / src).rglob(f"*{ext}")):
            rel = path.relative_to(root).as_posix()
            if any(fnmatch.fnmatch(rel, pattern) for pattern in exclude):
                continue
            if IGNORE_FILE in path.read_text(encoding="utf-8"):
                continue
            found.append(rel)
    return found


def relative(name: str, root: Path) -> str:
    """A report's file name relative to root (reports use absolute paths)."""
    path = Path(name)
    if path.is_absolute():
        try:
            return path.resolve().relative_to(root.resolve()).as_posix()
        except ValueError:
            return path.as_posix()
    return path.as_posix()


def check(report: dict[str, FileCoverage], root: Path, wanted: list[str]) -> list[str]:
    """The problems to print; empty when everything is covered."""
    by_path = {relative(name, root): cov for name, cov in report.items()}
    problems: list[str] = []
    for rel in wanted:
        cov = by_path.get(rel)
        if cov is None:
            problems.append(f"{rel}: no test loads this file")
            continue
        missed = cov.missed_lines()
        if missed:
            problems.append(f"{rel}: lines not run: {ranges(missed)}")
        missed = cov.missed_branches()
        if missed:
            problems.append(f"{rel}: branches not taken on lines: {ranges(missed)}")
    return problems


def summary(report: dict[str, FileCoverage], root: Path, wanted: list[str]) -> str:
    by_path = {relative(name, root): cov for name, cov in report.items()}
    covs = [by_path[rel] for rel in wanted if rel in by_path]
    lines = sum(len(c.lines) for c in covs)
    lines_hit = sum(1 for c in covs for hits in c.lines.values() if hits)
    branches = sum(len(c.branches) for c in covs)
    branches_hit = sum(1 for c in covs for taken in c.branches.values() if taken)
    return (
        f"{len(wanted)} files, {len(covs)} loaded; "
        f"lines {lines_hit}/{lines}, branches {branches_hit}/{branches}"
    )


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("lcov", nargs="+", type=Path, help="lcov report(s), merged")
    parser.add_argument("--root", type=Path, default=Path(), help="the package's folder")
    parser.add_argument(
        "--src", action="append", required=True, help="source folder under root (repeatable)"
    )
    parser.add_argument("--ext", default=".dart", help="source file extension")
    parser.add_argument(
        "--exclude", action="append", default=[], help="glob under root to skip (repeatable)"
    )
    args = parser.parse_args(argv)

    report: dict[str, FileCoverage] = {}
    for path in args.lcov:
        for name, cov in parse_lcov(path.read_text(encoding="utf-8")).items():
            merged = report.setdefault(name, FileCoverage())
            for n, hits in cov.lines.items():
                merged.lines[n] = merged.lines.get(n, 0) + hits
            for key, taken in cov.branches.items():
                merged.branches[key] = merged.branches.get(key, 0) + taken

    wanted = sources(args.root, args.src, args.ext, args.exclude)
    problems = check(report, args.root, wanted)
    for problem in problems:
        print(problem)
    print(summary(report, args.root, wanted))
    if problems:
        print(f"coverage gate: {len(problems)} problem(s); every line and branch must run")
        return 1
    print("coverage gate: 100% of lines and branches")
    return 0


if __name__ == "__main__":
    sys.exit(main())
