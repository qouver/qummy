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

Scope: checks direct parenthesized calls (including UFCS) and withLock blocks.
Transitive call chains, paren-free command syntax, and raw acquire()/tryAcquire()
calls are out of scope.

Exit 1 lists each violation as `file:line: <rule>`.
"""

from __future__ import annotations

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent

EXPECTED_SEND_SITES = 10
EXPECTED_RESPONSE_SITES = 6
SANCTIONED_PROC = "dispatchStream"
SANCTIONED_FILE = "stream_registry.nim"

WITH_LOCK = re.compile(r"^\s*withLock\s+.*?\b(sendQueueLock|responseQueueLock)\b")
PROC_START = re.compile(r"^\s*(?:proc|func|template|method)\s+(\w+)")
STRING = re.compile(r'"(?:[^"\\]|\\.)*"')
CALL = re.compile(r"(?:\.|(?<![\w]))(\w+)\s*\(")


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
            if proc_match and indent_of(lines[back]) < base:
                proc = proc_match.group(1)
                break
        found.append(
            {"line": index + 1, "lock": match.group(1), "end": end, "proc": proc}
        )
    return found


def check_lock_order(
    root: pathlib.Path = ROOT,
    expected_send: int | None = EXPECTED_SEND_SITES,
    expected_response: int | None = EXPECTED_RESPONSE_SITES,
) -> tuple[list[str], int, int]:
    violations: list[str] = []
    per_file: dict[str, tuple[list[str], list[dict]]] = {}
    send_sites = response_sites = 0

    for path in sorted((root / "src").rglob("*.nim")):
        lines = path.read_text(errors="ignore").splitlines()
        sites = blocks(lines)
        if not sites:
            continue
        rel = path.relative_to(root).as_posix()
        per_file[rel] = (lines, sites)
        send_sites += sum(1 for s in sites if s["lock"] == "sendQueueLock")
        response_sites += sum(
            1 for s in sites if s["lock"] == "responseQueueLock"
        )

    # Procs that acquire each lock, derived from the sites themselves.
    send_procs = {
        s["proc"] for _, sites in per_file.values() for s in sites
        if s["lock"] == "sendQueueLock" and s["proc"]
    }
    response_procs = {
        s["proc"] for _, sites in per_file.values() for s in sites
        if s["lock"] == "responseQueueLock" and s["proc"]
    }

    for rel, (lines, sites) in per_file.items():
        for site in sites:
            body = [
                (site["line"] + 1 + offset, line)
                for offset, line in enumerate(lines[site["line"] : site["end"]])
            ]
            nested = [
                (number, line)
                for number, line in body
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
                    # Check calls inside the sanctioned nested block under
                    # sendQueueLock rules, not here.
                    nested_ranges = [
                        (other["line"], other["end"])
                        for other in sites
                        if other is not site
                        and other["lock"] == "sendQueueLock"
                        and site["line"] < other["line"] <= site["end"]
                    ]
                    if nested_ranges:
                        body = [
                            (number, line)
                            for number, line in body
                            if not any(lo <= number <= hi for lo, hi in nested_ranges)
                        ]
            for number, line in body:
                code = strip_code(line)
                for call in CALL.finditer(code):
                    if call.group(1) in forbidden:
                        kind = (
                            "responseQueueLock"
                            if site["lock"] == "sendQueueLock"
                            else "sendQueueLock"
                        )
                        violations.append(
                            f"{rel}:{number}: call to "
                            f"{call.group(1)}() inside a {site['lock']} "
                            f"block (it acquires {kind})"
                        )

    if (expected_send is not None and send_sites != expected_send) or (
        expected_response is not None and response_sites != expected_response
    ):
        violations.append(
            f"site count changed: sendQueueLock {send_sites} "
            f"(expected {expected_send}), responseQueueLock "
            f"{response_sites} (expected {expected_response}); "
            f"re-audit the lock-order table (see script header)"
        )

    return violations, send_sites, response_sites


def main() -> int:
    violations, send_sites, response_sites = check_lock_order()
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
