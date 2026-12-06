#!/usr/bin/env python3
"""Lock order lint: responseQueueLock -> sendQueueLock, never the reverse.

The one sanctioned nesting site is stream_registry.nim's dispatchStream,
which takes sendQueueLock INSIDE a responseQueueLock block. Everywhere else
the two locks are taken separately, and a sendQueueLock block must never
reach responseQueueLock (directly or by calling a proc that takes it).

Recorded site counts (Stage 0 StreamRegistry consolidation):
  withLock ...sendQueueLock:        10
  withLock ...responseQueueLock:     6
Changing a count means a new acquisition site: re-audit the lock-order
table in docs/internal/2026-12-04-design-audit/lens-e-concurrency.md and
update the constants below in the same commit.

Exit 1 lists each violation as `file:line: <rule>`.
"""

from __future__ import annotations

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
SRC = ROOT / "src"

EXPECTED_SEND_SITES = 10
EXPECTED_RESPONSE_SITES = 6
SANCTIONED_PROC = "dispatchStream"
SANCTIONED_FILE = "stream_registry.nim"

WITH_LOCK = re.compile(r"^\s*withLock\s+.*?\b(sendQueueLock|responseQueueLock)\b")
PROC_START = re.compile(r"^proc\s+(\w+)")
STRING = re.compile(r'"(?:[^"\\]|\\.)*"')
CALL = re.compile(r"(?<![.\w])(\w+)\s*\(")


def indent_of(line: str) -> int:
    return len(line) - len(line.lstrip())


def strip_code(line: str) -> str:
    """Remove string literals and the comment tail, for call scanning."""
    return STRING.sub('""', line).split("#", 1)[0]


def blocks(lines: list[str]) -> list[dict]:
    """Every withLock site on these two locks, with its block line range."""
    found = []
    for index, line in enumerate(lines):
        match = WITH_LOCK.match(line)
        if not match:
            continue
        base = indent_of(line)
        end = index + 1
        while end < len(lines) and (
            not lines[end].strip() or indent_of(lines[end]) > base
        ):
            end += 1
        proc = ""
        for back in range(index, -1, -1):
            proc_match = PROC_START.match(lines[back])
            if proc_match:
                proc = proc_match.group(1)
                break
        found.append(
            {"line": index + 1, "lock": match.group(1), "end": end, "proc": proc}
        )
    return found


def main() -> int:
    violations: list[str] = []
    per_file: dict[str, list[dict]] = {}
    send_sites = response_sites = 0

    for path in sorted(SRC.rglob("*.nim")):
        lines = path.read_text(errors="ignore").splitlines()
        sites = blocks(lines)
        if not sites:
            continue
        rel = path.relative_to(ROOT).as_posix()
        per_file[rel] = sites
        send_sites += sum(1 for s in sites if s["lock"] == "sendQueueLock")
        response_sites += sum(
            1 for s in sites if s["lock"] == "responseQueueLock"
        )

    # Procs that acquire each lock, derived from the sites themselves.
    send_procs = {
        s["proc"] for sites in per_file.values() for s in sites
        if s["lock"] == "sendQueueLock"
    }
    response_procs = {
        s["proc"] for sites in per_file.values() for s in sites
        if s["lock"] == "responseQueueLock"
    }

    for rel, sites in per_file.items():
        lines = (ROOT / rel).read_text(errors="ignore").splitlines()
        for site in sites:
            body = lines[site["line"] : site["end"]]
            nested = [
                (site["line"] + 1 + offset, line)
                for offset, line in enumerate(body)
                if WITH_LOCK.match(line)
            ]
            if site["lock"] == "sendQueueLock":
                for number, line in nested:
                    if "responseQueueLock" in line:
                        violations.append(
                            f"{rel}:{number}: responseQueueLock nested inside "
                            f"sendQueueLock (inverts the lock order)"
                        )
                forbidden = response_procs - {site["proc"]}
            else:
                for number, line in nested:
                    sanctioned = (
                        site["proc"] == SANCTIONED_PROC
                        and rel.endswith(SANCTIONED_FILE)
                        and "sendQueueLock" in line
                    )
                    if not sanctioned:
                        violations.append(
                            f"{rel}:{number}: {line.strip()} nested inside "
                            f"responseQueueLock (only {SANCTIONED_PROC} may "
                            f"nest sendQueueLock)"
                        )
                forbidden = send_procs - {site["proc"]}
                if site["proc"] == SANCTIONED_PROC and rel.endswith(
                    SANCTIONED_FILE
                ):
                    # Calls inside the sanctioned nested block are checked
                    # under the sendQueueLock rules, not here.
                    nested_indent = min(
                        (indent_of(line) for _, line in nested), default=None
                    )
                    if nested_indent is not None:
                        body = [
                            line
                            for line in body
                            if line.strip()
                            and indent_of(line) < nested_indent
                        ]
            for offset, line in enumerate(body):
                code = strip_code(line)
                for call in CALL.finditer(code):
                    if call.group(1) in forbidden:
                        kind = (
                            "responseQueueLock"
                            if site["lock"] == "sendQueueLock"
                            else "sendQueueLock"
                        )
                        violations.append(
                            f"{rel}:{site['line'] + 1 + offset}: call to "
                            f"{call.group(1)}() inside a {site['lock']} "
                            f"block (it acquires {kind})"
                        )

    if send_sites != EXPECTED_SEND_SITES or response_sites != EXPECTED_RESPONSE_SITES:
        violations.append(
            f"site count changed: sendQueueLock {send_sites} "
            f"(expected {EXPECTED_SEND_SITES}), responseQueueLock "
            f"{response_sites} (expected {EXPECTED_RESPONSE_SITES}); "
            f"re-audit the lock-order table (see script header)"
        )

    if violations:
        print("lock order violations:")
        for violation in violations:
            print(f"  {violation}")
        return 1
    print(
        f"lock order lint: OK ({send_sites} sendQueueLock sites, "
        f"{response_sites} responseQueueLock sites, 1 sanctioned nesting)"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
