#!/usr/bin/env python3
"""One-direction requirements lint: test-header IDs must resolve.

Every requirement ID cited in a test file's header comment must exist in
docs/REQUIREMENTS.md, either as the canonical ID or as a listed alias.
Slash-compact citations (`SEC-1/4/5`, `AUD-SEC-03/04`) expand to one ID per
number. Exit 1 lists each orphan as `file:line: ID`.

One direction only, on purpose: the lint never requires an ID on a test.
Tests for planned work carry an ID; opportunistic regression tests carry
none (see docs/REQUIREMENTS.md, TRC-04), so a reverse check would flag
intentional ID-less files.
"""

from __future__ import annotations

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
REGISTRY = ROOT / "docs" / "REQUIREMENTS.md"
TEST_GLOBS = ("*.nim", "*.py", "*.sh")

ID = re.compile(
    r"\b((?:AUD-)?(?:SEC|DX|PERF|QW|QUM|REL|ARCH|BK|OPS|STB|SLOW|FAST|QG|X|SR|SEC4|DRY|KISS|ENT|C01))"
    r"-(\d+)((?:/\d+)*)"
)
ALIAS_SPLIT = re.compile(r"\s*,\s*")


def load_registry(path: pathlib.Path) -> dict[str, str]:
    """Map canonical ID and every alias to the canonical ID."""
    lookup: dict[str, str] = {}
    for line in path.read_text().splitlines():
        if not line.startswith("|"):
            continue
        cells = [cell.strip() for cell in line.strip("|").split("|")]
        if len(cells) < 2 or cells[0] in ("ID", "---") or cells[0].startswith("-"):
            continue
        canonical = cells[0].strip("`")
        if not ID.fullmatch(canonical):
            continue
        lookup[canonical] = canonical
        if cells[1] and cells[1] != "—":
            for alias in ALIAS_SPLIT.split(cells[1]):
                alias = alias.strip("`")
                if alias:
                    lookup[alias] = canonical
    return lookup


def header_lines(path: pathlib.Path) -> list[tuple[int, str]]:
    """The leading comment block: `#` lines, plus a Python module docstring."""
    lines = path.read_text(errors="ignore").splitlines()
    header: list[tuple[int, str]] = []
    in_docstring = False
    for number, line in enumerate(lines, start=1):
        stripped = line.strip()
        if path.suffix == ".py" and stripped.startswith('"""'):
            in_docstring = not in_docstring or stripped.count('"""') > 1
            header.append((number, line))
            if stripped.count('"""') >= 2:
                in_docstring = False
            continue
        if in_docstring:
            header.append((number, line))
            continue
        if stripped.startswith("#"):
            header.append((number, line))
            continue
        if stripped == "" and not header:
            continue
        break
    return header


def cited_ids(path: pathlib.Path) -> list[tuple[int, str]]:
    found: list[tuple[int, str]] = []
    for number, line in header_lines(path):
        for match in ID.finditer(line):
            family, base, extra = match.group(1), match.group(2), match.group(3)
            found.append((number, f"{family}-{base}"))
            for suffix in re.findall(r"\d+", extra):
                found.append((number, f"{family}-{suffix}"))
    return found


def main() -> int:
    lookup = load_registry(REGISTRY)
    if not lookup:
        print(f"no registry rows parsed from {REGISTRY}", file=sys.stderr)
        return 1

    orphans: list[str] = []
    checked = 0
    for pattern in TEST_GLOBS:
        for path in sorted((ROOT / "tests").glob(pattern)):
            ids = cited_ids(path)
            if ids:
                checked += 1
            for number, requirement in ids:
                if requirement not in lookup:
                    orphans.append(f"tests/{path.name}:{number}: {requirement}")

    if orphans:
        print("orphan requirement IDs (no row in docs/REQUIREMENTS.md):")
        for orphan in orphans:
            print(f"  {orphan}")
        return 1
    print(
        f"requirements lint: OK ({len(lookup)} resolvable IDs, "
        f"{checked} ID-bearing test files)"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
