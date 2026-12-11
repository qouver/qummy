#!/usr/bin/env python3
"""Docs voice lint: no em/en dashes, no marketing filler in tracked prose.

Scope: tracked prose docs (README.md, CONTRIBUTING.md, SECURITY.md,
MIGRATING.md, CHANGELOG.md, CODE_OF_CONDUCT.md, AGENTS.md, docs/*.md,
.github/pull_request_template.md) and full-line `#` comments in tracked
*.nim, *.py and *.sh files under src/, tests/, examples/ and bench/. Trailing
comments and string literals are not scanned.

Rules:
  a. No em dashes or en dashes in prose. Fenced code blocks, inline code
     spans, and table cells containing only a dash (empty markers) are exempt.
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
    "AGENTS.md",
    ".github/pull_request_template.md",
)
CODE_DIRS = ("src", "tests", "examples", "bench")
CODE_SUFFIXES = {".nim", ".py", ".sh"}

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


def code_files() -> list[pathlib.Path]:
    files: list[pathlib.Path] = []
    for name in CODE_DIRS:
        for path in sorted((ROOT / name).rglob("*")):
            if path.suffix in CODE_SUFFIXES and path.is_file():
                files.append(path)
    return files


def comment_lines(path: pathlib.Path) -> list[tuple[int, str]]:
    """Return full-line `#` comments, minus a shebang line."""
    lines: list[tuple[int, str]] = []
    for number, raw in enumerate(
        path.read_text(errors="ignore").splitlines(), start=1
    ):
        stripped = raw.lstrip()
        if stripped.startswith("#") and not stripped.startswith("#!"):
            lines.append((number, stripped))
    return lines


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
    sources = code_files()
    scanned = [(path, prose_lines(path)) for path in docs]
    scanned += [(path, comment_lines(path)) for path in sources]
    for path, lines in scanned:
        rel = path.relative_to(ROOT)
        for number, line in lines:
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
    print(f"docs lint: OK ({len(docs)} prose docs, {len(sources)} source files)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
