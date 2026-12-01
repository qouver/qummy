#!/usr/bin/env python3
"""Deterministic quality gate for Qummy `src/` modules.

Enforces SonarQube "Clean as You Code" rules using Python 3 stdlib only:
  - QG-FILE-LENGTH  : Post-A4 baseline line ceilings and strict <= 600 limit on new modules.
  - QG-DUPLICATION  : < 3.0% duplicated normalized lines across >= 10-line sliding windows.
  - QG-TODO         : Zero TODO / FIXME / XXX markers in src/.
  - QG-BARE-DISCARD : Zero bare `discard` without inline `#` justification in new modules.

Failure lines follow:
  rule_id | file:line | actual vs limit | new vs baseline
"""

from __future__ import annotations

import argparse
from collections import defaultdict
from dataclasses import dataclass
from pathlib import Path
import re
import sys


# Measured baseline ceilings. Locked after A4 (2a86008) and raised once, in
# 0.9.0, for the two files that grew with features that belong in them:
# reactor.nim for sendfile teardown and the file-transfer deadline,
# response_io.nim for the file body send path, qummy.nim for `serveUnix`
# the trusted-proxy/per-peer config and `metrics()`, reactor.nim for the
# per-peer cap.
# Every other ceiling is unchanged.
# Shrinking ratchet: refactored core files stay bounded at their locked ceilings,
# while all brand-new modules (listener.nim, 0.9.0 modules, and any future module)
# are capped at NEW_MODULE_MAX_LINES.
BASELINE_FILE_LIMITS: dict[str, int] = {
    "src/qummy.nim": 640,
    "src/qummy/reactor.nim": 1240,
    "src/qummy/common.nim": 900,
    "src/qummy/compression.nim": 900,
    "src/qummy/fileloggers.nim": 900,
    "src/qummy/http_conn.nim": 900,
    "src/qummy/http_parse.nim": 900,
    "src/qummy/internal.nim": 900,
    "src/qummy/multipart.nim": 900,
    "src/qummy/response_io.nim": 925,
    "src/qummy/routers.nim": 900,
    "src/qummy/server_types.nim": 900,
    "src/qummy/workers.nim": 900,
    "src/qummy/ws_conn.nim": 900,
    "src/qummy/ws_frames.nim": 900,
}

NEW_MODULE_MAX_LINES = 600

# Explicit registry of 0.8/0.9 new modules; any newly added `src/qummy/*.nim`
# not listed in BASELINE_FILE_LIMITS also inherits the "new" policy.
KNOWN_NEW_MODULES: frozenset[str] = frozenset({
    "src/qummy/listener.nim",
    "src/qummy/middlewares.nim",
    "src/qummy/cookies.nim",
    "src/qummy/helpers.nim",
    "src/qummy/static_files.nim",
    "src/qummy/trusted_proxy.nim",
    "src/qummy/ip_limits.nim",
    "src/qummy/ratelimit.nim",
    "src/qummy/metrics.nim",
})

DUPLICATION_WINDOW_LINES = 10
DUPLICATION_MAX_PCT = 3.0

TODO_PATTERN = re.compile(r"\b(TODO|FIXME|XXX)\b")
DISCARD_STMT_PATTERN = re.compile(r"(?:^|[:;])\s*discard(?:\s|$)")
IDENT_CHAR_RE = re.compile(r"[A-Za-z0-9_]")


@dataclass(frozen=True)
class Violation:
    rule_id: str
    location: str
    actual_vs_limit: str
    scope: str

    def format(self) -> str:
        return f"{self.rule_id} | {self.location} | {self.actual_vs_limit} | {self.scope}"


@dataclass(frozen=True)
class ParsedLine:
    lineno: int
    raw: str
    code: str
    masked_code: str
    inline_comment: str
    started_in_multiline_str: bool


@dataclass(frozen=True)
class GateReport:
    files_checked: int
    total_code_lines: int
    duplicated_lines: int
    duplication_pct: float
    violations: list[Violation]

    @property
    def passed(self) -> bool:
        return len(self.violations) == 0


def classify_file(rel_path: str) -> tuple[str, int]:
    """Return (scope, max_lines) where scope is 'baseline' or 'new'."""
    if rel_path in BASELINE_FILE_LIMITS:
        return ("baseline", BASELINE_FILE_LIMITS[rel_path])
    return ("new", NEW_MODULE_MAX_LINES)


def discover_source_files(root: Path) -> list[tuple[str, Path]]:
    """Return sorted (posix_rel_path, abs_path) pairs for src/qummy.nim and src/qummy/*.nim."""
    files: list[tuple[str, Path]] = []
    entry = root / "src" / "qummy.nim"
    if entry.is_file():
        files.append(("src/qummy.nim", entry))
    pkg_dir = root / "src" / "qummy"
    if pkg_dir.is_dir():
        for path in sorted(pkg_dir.glob("*.nim")):
            if path.is_file():
                files.append((path.relative_to(root).as_posix(), path))
    return files


def _try_consume_char_literal(line: str, idx: int) -> int | None:
    """If line[idx] starts a Nim char literal, return index past closing quote."""
    if idx > 0 and IDENT_CHAR_RE.match(line[idx - 1]):
        # Type suffix such as 10'i64 or 0'u8, not a char literal.
        return None
    n = len(line)
    if idx + 2 >= n:
        return None
    if line[idx + 1] == "\\":
        j = idx + 2
        if j >= n:
            return None
        j += 1  # consume escaped char
        while j < n and line[j] != "'":
            if line[j] in ("\r", "\n"):
                return None
            j += 1
        if j < n and line[j] == "'":
            return j + 1
        return None
    if line[idx + 1] != "'" and line[idx + 2] == "'":
        return idx + 3
    return None


def parse_nim_lines(text: str) -> list[ParsedLine]:
    """Split Nim source lines into code, string-masked code, and inline comments.

    Handles single-line `#` comments, nested `#[ ... ]#` / `##[ ... ]##` block
    comments, regular `"..."`, raw `r"..."`, triple-quoted `\"\"\"...\"\"\"`
    strings, and char literals without confusing numeric type suffixes (`10'i64`).
    """
    parsed: list[ParsedLine] = []
    block_comment_depth = 0
    in_triple_str = False

    for lineno, raw in enumerate(text.splitlines(), 1):
        started_in_multiline_str = in_triple_str
        code_chars: list[str] = []
        masked_chars: list[str] = []
        comment_chunks: list[str] = []

        i = 0
        n = len(raw)
        while i < n:
            if in_triple_str:
                if raw.startswith('"""', i):
                    # Nim allows trailing quotes before closing triple-quote.
                    j = i
                    while j < n and raw[j] == '"':
                        j += 1
                    seg = raw[i:j]
                    code_chars.append(seg)
                    masked_chars.append('""')
                    in_triple_str = False
                    i = j
                else:
                    code_chars.append(raw[i])
                    i += 1
                continue

            if block_comment_depth > 0:
                if raw.startswith("##[", i):
                    block_comment_depth += 1
                    i += 3
                elif raw.startswith("#[", i):
                    block_comment_depth += 1
                    i += 2
                elif raw.startswith("]##", i):
                    block_comment_depth -= 1
                    i += 3
                elif raw.startswith("]#", i):
                    block_comment_depth -= 1
                    i += 2
                else:
                    comment_chunks.append(raw[i])
                    i += 1
                continue

            ch = raw[i]

            if raw.startswith('"""', i):
                in_triple_str = True
                code_chars.append('"""')
                masked_chars.append('""')
                i += 3
                continue

            # Raw string literal: r"..." or R"..." (not preceded by identifier char)
            if (
                ch in ("r", "R")
                and i + 1 < n
                and raw[i + 1] == '"'
                and (i == 0 or not IDENT_CHAR_RE.match(raw[i - 1]))
            ):
                j = i + 2
                while j < n:
                    if raw[j] == '"':
                        if j + 1 < n and raw[j + 1] == '"':
                            j += 2
                            continue
                        j += 1
                        break
                    j += 1
                code_chars.append(raw[i:j])
                masked_chars.append('""')
                i = j
                continue

            if ch == '"':
                j = i + 1
                while j < n:
                    if raw[j] == "\\" and j + 1 < n:
                        j += 2
                        continue
                    if raw[j] == '"':
                        j += 1
                        break
                    j += 1
                code_chars.append(raw[i:j])
                masked_chars.append('""')
                i = j
                continue

            if ch == "'":
                end_idx = _try_consume_char_literal(raw, i)
                if end_idx is not None:
                    code_chars.append(raw[i:end_idx])
                    masked_chars.append("''")
                    i = end_idx
                    continue

            if raw.startswith("##[", i):
                block_comment_depth += 1
                i += 3
                continue

            if raw.startswith("#[", i):
                block_comment_depth += 1
                i += 2
                continue

            if ch == "#":
                rest = raw[i + 1 :].lstrip("#")
                comment_chunks.append(rest)
                break

            code_chars.append(ch)
            masked_chars.append(ch)
            i += 1

        parsed.append(
            ParsedLine(
                lineno=lineno,
                raw=raw,
                code="".join(code_chars),
                masked_code="".join(masked_chars),
                inline_comment=" ".join(c.strip() for c in comment_chunks if c.strip()),
                started_in_multiline_str=started_in_multiline_str,
            )
        )

    return parsed


def _check_file_length(rel_path: str, line_count: int) -> list[Violation]:
    scope, limit = classify_file(rel_path)
    if line_count > limit:
        return [
            Violation(
                rule_id="QG-FILE-LENGTH",
                location=f"{rel_path}:{line_count}",
                actual_vs_limit=f"{line_count} lines vs <= {limit}",
                scope=scope,
            )
        ]
    return []


def _check_todo_markers(rel_path: str, parsed_lines: list[ParsedLine]) -> list[Violation]:
    scope, _ = classify_file(rel_path)
    violations: list[Violation] = []
    for pl in parsed_lines:
        match = TODO_PATTERN.search(pl.raw)
        if match:
            violations.append(
                Violation(
                    rule_id="QG-TODO",
                    location=f"{rel_path}:{pl.lineno}",
                    actual_vs_limit=f"found {match.group(1)} vs 0 allowed",
                    scope=scope,
                )
            )
    return violations


def _check_bare_discard(rel_path: str, parsed_lines: list[ParsedLine]) -> list[Violation]:
    scope, _ = classify_file(rel_path)
    if scope != "new":
        return []
    violations: list[Violation] = []
    for pl in parsed_lines:
        if pl.started_in_multiline_str:
            continue
        code = pl.masked_code.strip()
        if not code:
            continue
        if DISCARD_STMT_PATTERN.search(code) and not pl.inline_comment.strip():
            violations.append(
                Violation(
                    rule_id="QG-BARE-DISCARD",
                    location=f"{rel_path}:{pl.lineno}",
                    actual_vs_limit="bare discard without # justification vs 0 allowed",
                    scope=scope,
                )
            )
    return violations


def _check_duplication(
    parsed_by_file: dict[str, list[ParsedLine]],
) -> tuple[int, int, float, list[Violation]]:
    norm_by_file: dict[str, list[tuple[int, str]]] = {}
    window_occurrences: dict[tuple[str, ...], list[tuple[str, int]]] = defaultdict(list)

    total_code_lines = 0
    for rel_path, lines in parsed_by_file.items():
        norm_lines: list[tuple[int, str]] = []
        for pl in lines:
            normalized = re.sub(r"\s+", " ", pl.code.strip())
            if normalized:
                norm_lines.append((pl.lineno, normalized))
        norm_by_file[rel_path] = norm_lines
        total_code_lines += len(norm_lines)

        if len(norm_lines) >= DUPLICATION_WINDOW_LINES:
            for start_idx in range(len(norm_lines) - DUPLICATION_WINDOW_LINES + 1):
                window = tuple(
                    norm_lines[k][1]
                    for k in range(start_idx, start_idx + DUPLICATION_WINDOW_LINES)
                )
                window_occurrences[window].append((rel_path, start_idx))

    dup_indices_by_file: dict[str, set[int]] = defaultdict(set)
    for locs in window_occurrences.values():
        if len(locs) >= 2:
            for rel_path, start_idx in locs:
                for idx in range(start_idx, start_idx + DUPLICATION_WINDOW_LINES):
                    dup_indices_by_file[rel_path].add(idx)

    duplicated_lines = sum(len(idxs) for idxs in dup_indices_by_file.values())
    ratio_pct = (duplicated_lines / total_code_lines * 100.0) if total_code_lines else 0.0

    violations: list[Violation] = []
    if ratio_pct >= DUPLICATION_MAX_PCT:
        for rel_path in sorted(dup_indices_by_file):
            idxs = sorted(dup_indices_by_file[rel_path])
            if not idxs:
                continue
            scope, _ = classify_file(rel_path)
            norm_lines = norm_by_file[rel_path]
            # Merge contiguous duplicated normalized-line indices into spans.
            spans: list[tuple[int, int]] = []
            span_start = idxs[0]
            prev = idxs[0]
            for idx in idxs[1:]:
                if idx == prev + 1:
                    prev = idx
                else:
                    spans.append((span_start, prev))
                    span_start = idx
                    prev = idx
            spans.append((span_start, prev))

            for start_idx, end_idx in spans:
                start_lineno = norm_lines[start_idx][0]
                end_lineno = norm_lines[end_idx][0]
                span_len = end_idx - start_idx + 1
                violations.append(
                    Violation(
                        rule_id="QG-DUPLICATION",
                        location=f"{rel_path}:{start_lineno}",
                        actual_vs_limit=(
                            f"{ratio_pct:.2f}% ({duplicated_lines}/{total_code_lines} lines; "
                            f"{span_len}-line block L{start_lineno}-L{end_lineno}) "
                            f"vs < {DUPLICATION_MAX_PCT:.1f}%"
                        ),
                        scope=scope,
                    )
                )

    return total_code_lines, duplicated_lines, ratio_pct, violations


def run_gate(root: Path) -> GateReport:
    """Run all deterministic quality-gate checks against `root`."""
    sources = discover_source_files(root)
    if not sources:
        return GateReport(
            files_checked=0,
            total_code_lines=0,
            duplicated_lines=0,
            duplication_pct=0.0,
            violations=[
                Violation(
                    rule_id="QG-CONFIG",
                    location="src:1",
                    actual_vs_limit="0 source files found vs >= 1",
                    scope="baseline",
                )
            ],
        )

    violations: list[Violation] = []
    parsed_by_file: dict[str, list[ParsedLine]] = {}

    for rel_path, abs_path in sources:
        text = abs_path.read_text(encoding="utf-8")
        parsed_lines = parse_nim_lines(text)
        parsed_by_file[rel_path] = parsed_lines

        violations.extend(_check_file_length(rel_path, len(parsed_lines)))
        violations.extend(_check_todo_markers(rel_path, parsed_lines))
        violations.extend(_check_bare_discard(rel_path, parsed_lines))

    total_code_lines, duplicated_lines, ratio_pct, dup_violations = _check_duplication(
        parsed_by_file
    )
    violations.extend(dup_violations)

    return GateReport(
        files_checked=len(sources),
        total_code_lines=total_code_lines,
        duplicated_lines=duplicated_lines,
        duplication_pct=ratio_pct,
        violations=violations,
    )


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Qummy deterministic quality gate.")
    parser.add_argument(
        "--root",
        type=Path,
        default=Path(__file__).resolve().parent.parent,
        help="Repository root directory containing src/qummy.nim and src/qummy/*.nim",
    )
    args = parser.parse_args(argv)

    report = run_gate(args.root)
    if report.passed:
        print(
            f"quality_gate PASS: {report.files_checked} files checked, "
            f"{report.total_code_lines} code lines, "
            f"{report.duplication_pct:.2f}% duplication "
            f"({report.duplicated_lines}/{report.total_code_lines}), 0 violations"
        )
        return 0

    print("rule_id | file:line | actual vs limit | new vs baseline", file=sys.stderr)
    for violation in report.violations:
        print(violation.format(), file=sys.stderr)
    print(
        f"quality_gate FAIL: {len(report.violations)} violation(s) across "
        f"{report.files_checked} files (duplication {report.duplication_pct:.2f}%)",
        file=sys.stderr,
    )
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
