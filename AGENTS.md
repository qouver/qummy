# Qummy: agent instructions

Nim HTTP/WebSocket server library. The repo enforces its own rules; run the
checks, do not re-derive them from prose.

Verify before claiming done: `nimble test`, `nim r tests/quality_gate.nim`,
`nim r tests/api_surface_gate.nim "$(git describe --tags --match '0.*' --abbrev=0)" HEAD`, and the lints
`nim r tests/{requirements,port,docs,lock_order}_lint.nim`. Concurrency changes
also run `bash tests/tsan_suite.sh` and `nim r --hints:off tests/soak.nim --duration 30`.
CI tests Nim 2.4.2, the floor (README#requirements).

Rules no check can enforce:

- Do not push, tag, or open PRs unless the owner says so in the session.
- The line ceilings in tests/quality_gate.nim are deliberate: trade a line
  in the same file, do not raise a ceiling to fit a change.
- Do not add parameters to exported procs (the api gate fails them); add
  fields with defaults instead.
- Defect fixes ship with a test that failed before the fix.
- Commits: conventional, subject <= 72 chars, `git commit -s`.
- Benchmarks: only bench/paired_ab.sh pair-deltas on a quiet machine
  (loadavg < 4); every published number cites a committed bench/results/ file.
- Owner decisions, never start unprompted: api-gate waivers for moving
  symbols, WS dispatch redesign, DCO enforcement beyond the sign-off trailer that `commit_lint` already checks,
  macOS as required check,
  enterprise scope (new metrics/tracing/PROXY/reload), ServerObj decomposition.
