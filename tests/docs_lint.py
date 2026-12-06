#!/usr/bin/env python3
"""Docs voice lint: no em/en dashes, no marketing filler in tracked prose.

Scope: the tracked prose docs (README.md, CONTRIBUTING.md, SECURITY.md,
MIGRATING.md, CHANGELOG.md, CODE_OF_CONDUCT.md, docs/*.md). docs/internal/
is untracked scratch and docs/audits/ is generated; neither is checked.

Rules (the docs-voice house rule, EXECUTION-GUIDE section 1):
  a. No em dashes or en dashes in prose. Fenced code blocks and inline code
     spans are exempt; a table cell consisting solely of a dash (an empty
     marker) is exempt.
  b. No marketing filler: seamless, blazing, cutting-edge, state-of-the-art,
     best-in-class.

Exit 1 lists each hit as `file:line: <rule>: <text>`.
"""

from __future__ import annotations

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
TOP_LEVEL_DOCS = (
    "README.md",
    "CONTRIBUTING.md",
    "SECURITY.md",
    "MIGRATING.md",
    "CHANGELOG.md",
    "CODE_OF_CONDUCT.md",
)

DASH = re.compile(r"[—–]")
MARKETING = re.compile(
    r"\b(seamless(?:ly)?|blazing(?:ly)?|cutting-edge|state-of-the-art|"
    r"best-in-class)\b",
    re.IGNORECASE,
)
FENCE_OPEN = re.compile(r"^\s*(`{3,}|~{3,})")
INLINE_CODE = re.compile(r"(?<!`)(`+)(?!`)(.+?)(?<!`)\1(?!`)")
# A table cell whose whole content is one dash is an empty marker, not prose.
DASH_ONLY_CELL = re.compile(r"\|\s*[—–]\s*(?=\|)")


def tracked_docs() -> list[pathlib.Path]:
    docs = [ROOT / name for name in TOP_LEVEL_DOCS]
    docs.extend(sorted((ROOT / "docs").glob("*.md")))
    return [path for path in docs if path.is_file()]


def prose_lines(path: pathlib.Path) -> list[tuple[int, str]]:
    """Return lines outside fenced code blocks, with inline code spans removed."""
    lines: list[tuple[int, str]] = []
    fence: tuple[str, int] | None = None
    for number, raw in enumerate(
        path.read_text(errors="ignore").splitlines(), start=1
    ):
        if fence is not None:
            fence_char, fence_len = fence
            stripped = raw.strip()
            if len(stripped) >= fence_len and set(stripped) == {fence_char}:
                fence = None
            continue
        match = FENCE_OPEN.match(raw)
        if match:
            marker = match.group(1)
            if not (marker[0] == "`" and "`" in raw[match.end() :]):
                fence = (marker[0], len(marker))
                continue
        lines.append((number, INLINE_CODE.sub(" ", raw)))
    return lines


def main() -> int:
    violations: list[str] = []
    docs = tracked_docs()
    for path in docs:
        rel = path.relative_to(ROOT)
        for number, line in prose_lines(path):
            if DASH.search(DASH_ONLY_CELL.sub("|", line)):
                violations.append(f"{rel}:{number}: dash: {line.strip()}")
            marketing = MARKETING.search(line)
            if marketing:
                violations.append(
                    f"{rel}:{number}: marketing ({marketing.group(1)}): "
                    f"{line.strip()}"
                )
    if violations:
        print("docs voice violations:")
        for violation in violations:
            print(f"  {violation}")
        return 1
    print(f"docs lint: OK ({len(docs)} tracked prose docs)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
