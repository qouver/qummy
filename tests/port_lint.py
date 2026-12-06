#!/usr/bin/env python3
"""Port registry lint: fixed test ports must be unique and in range.

Every fixed port literal in tests/*.nim (`Port(8xxx)`, `Port( 8xxx )`, or a
`port = 8xxx`-style const) must be unique across test files and inside the
registry range 8000-8999. Same-file reuse is fine; the same number in two
different files is a cross-worktree collision waiting to hang a suite.
New tests take 83xx (see docs/internal/EXECUTION-GUIDE.md, trap 6).

Exit 1 lists each collision as `port: file, file` and each out-of-range
literal as `file:line: port`.
"""

from __future__ import annotations

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
TESTS = ROOT / "tests"
RANGE_LO, RANGE_HI = 8000, 8999

PORT = re.compile(r"Port\(\s*(\d{4,5})\s*\)|\bport\s*=\s*(\d{4,5})\b")
STRING = re.compile(r'"(?:[^"\\]|\\.)*"')


def strip_code(line: str) -> str:
    """Remove string literals and trailing `#` comments."""
    return STRING.sub('""', line).split("#", 1)[0]


def scan_ports(
    tests_dir: pathlib.Path = TESTS,
) -> tuple[dict[int, set[str]], list[str]]:
    owners: dict[int, set[str]] = {}
    out_of_range: list[str] = []
    for path in sorted(tests_dir.glob("*.nim")):
        for number, line in enumerate(
            path.read_text(errors="ignore").splitlines(), start=1
        ):
            for match in PORT.finditer(strip_code(line)):
                port = int(match.group(1) or match.group(2))
                if not (RANGE_LO <= port <= RANGE_HI):
                    out_of_range.append(f"tests/{path.name}:{number}: {port}")
                    continue
                owners.setdefault(port, set()).add(path.name)
    return owners, out_of_range


def main() -> int:
    owners, out_of_range = scan_ports()

    collisions = {
        port: files for port, files in owners.items() if len(files) > 1
    }
    if collisions or out_of_range:
        if collisions:
            print("port collisions (one port, several test files):")
            for port in sorted(collisions):
                files = ", ".join(sorted(collisions[port]))
                print(f"  {port}: {files}")
        if out_of_range:
            print(f"ports outside the registry range {RANGE_LO}-{RANGE_HI}:")
            for entry in out_of_range:
                print(f"  {entry}")
        return 1
    print(f"port lint: OK ({len(owners)} registered ports, no collisions)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
