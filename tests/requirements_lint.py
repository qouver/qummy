#!/usr/bin/env python3
"""One-direction requirements lint: test-header IDs must resolve.

Every requirement ID cited in a test file's header comment must exist in
docs/REQUIREMENTS.md, either as the canonical ID or as a listed alias.
Slash-compact citations (`SEC-1/4/5`, `AUD-SEC-03/04`) expand to one ID per
number. Exit 1 lists each orphan as `file:line: ID`.

One direction only, on purpose: the lint never requires an ID on a test.
Tests for planned work carry an ID; opportunistic regression tests carry
none (see the policy section of docs/REQUIREMENTS.md), so a reverse check would flag
intentional ID-less files.
"""

from __future__ import annotations

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
REGISTRY = ROOT / "docs" / "REQUIREMENTS.md"
TEST_GLOBS = ("*.nim", "*.py", "*.sh")

REGISTRY_ID = re.compile(r"([A-Z][A-Z0-9-]*)-(\d+)")
ALIAS_SPLIT = re.compile(r"\s*,\s*")


def load_registry(path: pathlib.Path) -> dict[str, str]:
    """Map each canonical ID and alias to the canonical ID."""
    lookup: dict[str, str] = {}
    for line in path.read_text().splitlines():
        if not line.startswith("|"):
            continue
        cells = [cell.strip() for cell in line.strip("|").split("|")]
        if len(cells) < 2 or cells[0] in ("ID", "---") or cells[0].startswith("-"):
            continue
        canonical = cells[0].strip("`")
        if not REGISTRY_ID.fullmatch(canonical):
            continue
        lookup[canonical] = canonical
        if cells[1] and cells[1] != "—":
            for alias in ALIAS_SPLIT.split(cells[1]):
                alias = alias.strip("`")
                if alias:
                    lookup[alias] = canonical
    return lookup


def build_id_pattern(lookup: dict[str, str]) -> re.Pattern[str]:
    """Build a citation regex from the ID families present in `lookup`."""
    families = {
        m.group(1)
        for key in lookup
        if (m := REGISTRY_ID.fullmatch(key)) is not None
    }
    ordered = sorted(families, key=lambda fam: (-len(fam), fam))
    joined = "|".join(re.escape(fam) for fam in ordered)
    return re.compile(rf"(?<![A-Za-z0-9_-])({joined})-(\d+)((?:/\d+)*)")


def header_lines(path: pathlib.Path) -> list[tuple[int, str]]:
    """Return the leading `#` comment block and Python module docstring."""
    lines = path.read_text(errors="ignore").splitlines()
    header: list[tuple[int, str]] = []
    doc_quote: str | None = None
    for number, line in enumerate(lines, start=1):
        stripped = line.strip()
        if doc_quote is not None:
            header.append((number, line))
            if doc_quote in stripped:
                doc_quote = None
            continue
        if path.suffix == ".py":
            body = stripped[1:] if stripped[:1] in "rRuU" else stripped
            if body[:3] in ('"""', "'''"):
                quote = body[:3]
                header.append((number, line))
                if quote not in body[3:]:
                    doc_quote = quote
                continue
        if stripped.startswith("#"):
            header.append((number, line))
            continue
        if stripped == "" and not header:
            continue
        break
    return header


def cited_ids(
    path: pathlib.Path, pattern: re.Pattern[str]
) -> list[tuple[int, str]]:
    found: list[tuple[int, str]] = []
    for number, line in header_lines(path):
        for match in pattern.finditer(line):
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
    pattern = build_id_pattern(lookup)

    orphans: list[str] = []
    checked = 0
    for pattern_glob in TEST_GLOBS:
        for path in sorted((ROOT / "tests").glob(pattern_glob)):
            ids = cited_ids(path, pattern)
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
