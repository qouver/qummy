# Benchmarks

Every number here is produced by a script and stored next to the commit that
produced it. Nothing is typed by hand.

## Where the numbers live

`bench/run.sh` writes `bench/results/<commit>.md`, where `<commit>` is the
`HEAD` its binaries were built from. Each file records the date, the commit and
its subject, the machine, the toolchain, the wrk version, the exact command and
the raw wrk output before it prints a table, so a table always carries the
conditions it was measured under.

Read the newest file, or the one matching the commit you care about:

```sh
ls -t bench/results | head -1
```

To quote a number from this project, quote it with the file it came from.

## Run it

Requirements: `nim`, `wrk`. The script stops with an install hint if either is
missing; it never skips a row silently.

```sh
brew install wrk            # macOS
apt-get install wrk         # Debian/Ubuntu
./bench/run.sh
```

Knobs:

```sh
WRK_ARGS="-t10 -c100 -d30s" WRK_RUNS=5 PORT=9090 ./bench/run.sh
```

The script builds each server, starts it on `PORT`, waits for the port to
listen, drives wrk `WRK_RUNS` times (default 3), records the median with its
min and max, and kills the server before moving to the next one. A server that
fails to build is listed under "Skipped" with the reason instead of
disappearing. `go` and `node` rows are skipped when those toolchains are absent.

## Workloads

Both workloads serve the same 26-byte body on `GET /`.

**`plain`** answers immediately. Handler time is microseconds, so the number is
the server: receive, dispatch, write. This is the row that separates them.

**`sleep10`** sleeps 10 ms per request, a shape inherited from the project this
one forked. With 100 connections in flight the ceiling is
100 / 0.010 s = 10,000 req/s, and every server lands somewhere below it. The
ordering here is dominated by how evenly the 100 requests are scheduled, not by
the server's speed, so read these rows as "nobody throws away the budget", not
as a ranking.

The plain servers are in `bench/servers/`, one file per server, each a
copy-pasteable minimal server for its framework rather than a flag in a shared
harness. Qummy runs with `workerThreads = 100` to match the sleep10 harness
instead of this machine's default of 10x cores.

## Reading a table

- **One machine, one moment.** A table describes the hardware named inside it at
  that date, not your machine.
- **The commit is the tree the binaries came from**, which is why the file is
  named after it. Compare two tables only when their machine, Nim version and
  wrk arguments match.
- **Spread matters.** `WRK_RUNS` above 1 exists so a single noisy sample cannot
  look like a result; a min-max range wider than the difference between two
  servers means the difference is not measurable here.
- Laptops throttle. A run on battery or under thermal load is not a
  measurement.

Numbers measured before the fork on different hardware are not carried over
here: they were not reproducible from this repository and would be read as this
project's performance.
