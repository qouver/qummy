# Benchmarks

Two things are deliberately kept apart here: numbers this repository measures
itself, and numbers inherited from upstream.

## Current numbers

All current numbers live in **[../bench/results.md](../bench/results.md)**, which
`bench/run.sh` writes. It is generated output: the script records the commit,
the machine, the toolchain, the wrk version and the exact wrk arguments before
it measures anything, so a table always carries the context it was produced in.

If you want to quote a number from this project, take it from that file.

## Reproduce

Requirements: `nim`, `wrk`. The script stops with an install hint if either is
missing; it never skips a row silently.

```
brew install wrk            # macOS
apt-get install wrk         # Debian/Ubuntu
./bench/run.sh
```

Optional knobs:

```
WRK_ARGS="-t10 -c100 -d30s" PORT=9090 ./bench/run.sh
```

The script builds each server, starts it on `PORT`, waits for the port, runs
wrk once, records the line, and kills the server before moving to the next. A
server that fails to build is listed under "Skipped" with the reason instead of
disappearing. `go` and `node` rows are skipped when those toolchains are absent.

## Two workloads

**`sleep10`** is upstream's benchmark: every server sleeps 10 ms per request and
returns a 26-byte body, driven with `wrk -t10 -c100 -d10s`. With 100 concurrent
connections and a 10 ms handler, the ceiling is 100 / 0.010 s = 10,000 req/s,
and every server in the table lands somewhere below it. The ordering at this
workload is dominated by how evenly the 100 in-flight requests are scheduled,
not by the server's own speed, so read these rows as "no server is throwing
away the budget", not as a ranking.

**`plain`** is the same request with no sleep. Handler time is microseconds, so
the number is the server: receive, dispatch, write. This is the row that
separates them.

The plain servers are in `bench/servers/`, one file per server, same 26-byte
body and same `GET /` route as their `tests/wrk_*` counterparts. They are
separate files rather than a flag so each one stays a copy-pasteable minimal
server for its framework. Qummy runs with `workerThreads = 100`, matching
upstream's harness rather than this machine's default of 10x cores.

## Caveats

- **One machine, one moment.** The table describes the hardware named in
  `bench/results.md` at that date. It is not a statement about your machine.
- **The `commit` field is the tree the binaries were built from.** Results are
  generated before the file is committed, so in a commit that adds the table,
  the recorded SHA is its parent. Compare it with
  `git log --oneline -- bench/`, not with `git rev-parse HEAD`.
- **Not comparable to upstream's table below.** Different hardware, different
  year, different Nim version, different dependency versions.
- **Not comparable to other published benchmarks.** Benchmark methodology
  differs far more than servers do.
- Laptops throttle. A run on battery or under thermal load is not a
  measurement. The header block exists so a suspicious table can be traced back
  to its conditions.

## Upstream's original numbers

Historical, 2019-era, measured on an Ubuntu 22.04 machine with a 4-core /
8-thread CPU by the upstream author, against upstream Mummy and these
competitors. Retained for reference only. **Not reproducible from this
repository and not comparable to the table above**; do not quote these as
Qummy's performance.

| Server | Requests/sec (historical) |
| --- | --- |
| HttpBeast | 9,862.00 |
| Prologue | 9,749.22 |
| Jester | 9,692.81 |
| Qummy (then Mummy) | 9,547.56 |
| Go | 9,171.55 |
| NodeJS | 8,544.60 |
| AsyncHttpServer | 7,979.67 |

Same `wrk -t10 -c100 -d10s` shape and the same 10 ms sleep per request as the
`sleep10` workload above. The build commands were:

```
nim c --mm:orc --threads:on  -d:release -r tests/wrk_qummy.nim
nim c --mm:orc --threads:on  -d:release -r tests/wrk_httpbeast.nim
nim c --mm:orc --threads:off -d:release -r tests/wrk_asynchttpserver.nim
nim c --mm:orc --threads:off -d:release -r tests/wrk_jester.nim
nim c --mm:orc --threads:off -d:release -r tests/wrk_prologue.nim
node tests/wrk_node.js
go run tests/wrk_go.go
```

Those numbers are not written into this repository by a script and were not
re-measured here; treat the table as a historical caption, not as data.
