# Benchmarks

Every table produced by `bench/run.sh` is stored next to the commit that
produced it, and nothing in it is typed by hand. The one measurement whose
script is inline rather than in `bench/run.sh` is the gzip micro-benchmark in
"Gzip threshold"; it names the tree it ran on.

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
WRK_ARGS="-t10 -c100 -d30s --latency" WRK_RUNS=5 PORT=9090 QUMMY_WORKERS=16 ./bench/run.sh
```

The script builds each server, starts it on `PORT`, waits for the port to
listen, drives wrk `WRK_RUNS` times (default 3), records the median req/s with
its min and max, median `p50`/`p99` latency (shown as `-` when `WRK_ARGS` omits
`--latency`), and peak server RSS (`Peak RSS`, sampled via `ps -o rss=`), and
kills the server before moving to the next one. A server that fails to build is
listed under "Skipped" with the reason instead of disappearing. `go` and `node`
rows are skipped when those toolchains are absent.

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

The servers are in `bench/servers/`, one file per server, each a
copy-pasteable minimal server for its framework rather than a flag in a shared
harness. A single source serves both workloads: `bench/run.sh` builds the same
file twice, once with `-d:sleep10` for the Nim servers (the Go and Node builds
read `BENCH_SLEEP_MS`), so the 10 ms sleep cannot drift between two copies.
Qummy runs with `workerThreads = 100` in both by default (overridable via
`QUMMY_WORKERS` for worker-count sweeps), instead of this machine's default of
10x cores.

## Reading a table

- **One machine, one moment.** A table describes the hardware named inside it at
  that date, not your machine.
- **The commit is the tree the binaries came from**, which is why the file is
  named after it. Compare two tables only when their machine, Nim version and
  wrk arguments match.
- **Spread matters.** `WRK_RUNS` above 1 exists so a single noisy sample cannot
  look like a result; a min-max range wider than the difference between two
  servers means the difference is not measurable here.
- **There is no absolute target.** The same hot path measured 76,365 req/s at
  `8a11c47` and 84,868 at `3f7247c` on this machine, two runs 34 minutes apart
  with only a comment changed in `src/` between them, so a fixed req/s band
  rejects a good tree for being unlucky. A change is accepted by alternating
  A/B against a named baseline commit in one sitting, three runs each, and
  comparing medians under the spread rule above. Both absolute numbers are
  reported with the file they came from.
- Laptops throttle. A run on battery or under thermal load is not a
  measurement.

Numbers measured before the fork on different hardware are not carried over
here: they were not reproducible from this repository and would be read as this
project's performance.

## What limits a row: the client and the accept queue

`wrk` and the server share the same cores, so above roughly 90,000 req/s the
load generator, not the server, is the limit. Two things follow, and both are
written into `bench/results/<commit>.md`:

- **Both sides' CPU is recorded.** A row where the client used more than one
  core is measuring the client too. The `## CPU, per server and per client`
  block carries it, so a headline number can be read with its own overhead.
- **`wrk`'s `Socket errors:` line is recorded** per run. On earlier trees (with
  a listen backlog of 128 and one `accept()` per select pass), `-c4000`
  reported 90,000 to 180,000 read errors per 10-second run: `QUMMY_CLOSE_REASONS=1`
  showed every close was the peer's EOF or reset from waiting in the accept
  queue rather than a server close path. Read errors scaled with concurrency on
  that build: 46 at `-c2000`, about 52,000 at `-c3000`, and 125,000 to 146,000
  at `-c4000`, while draining up to 64 accepts per pass cut errors sharply on a
  scratch test.

  Qummy now drains up to 64 `accept()` calls per select pass with a listen
  backlog of 4096, and supports multi-reactor scaling via `ioThreads`
  (`SO_REUSEPORT` on Linux, round-robin acceptor elsewhere). Even with that
  change, OS listen limits (`somaxconn`), descriptor caps, and client-side
  ephemeral ports still bound very high concurrency, so always read `Socket
  errors:` and the CPU table alongside any `-c4000` row and measure fresh on
  your target commit rather than assuming prior numbers carry over.

Probe it yourself before trusting a fast row:

```sh
# server must already be listening on $PORT
wrk -t10 -c4000 -d10s http://127.0.0.1:$PORT/
```

The table is still the 14 rows it always was; the CPU and socket-error blocks
are additive, so a reader can tell a server number from a client-limited one.

## Gzip threshold

`respond` compresses a body with `zippy` at `BestSpeed` when the client accepts
`gzip` or `deflate` and the body is larger than `responseCompressionThreshold`
(2,048 bytes, so a body of exactly 2,048 is sent whole). The number comes from
the measurement below, run on the tree of `ddb9d36`, whose full benchmark run is
`bench/results/ddb9d36db9a43b3a624a5f880da138aadd7a811f.md`, on the same
machine as the tables in `bench/results/` (Apple M2, 8 cores, Darwin 27.2.0
arm64, Nim 2.4.2, `-d:release`), three rounds per size, at most 20,000,000
bytes compressed per point:

```sh
cat > /tmp/gzip_cost.nim <<'NIM'
import zippy
import std/[monotimes, strutils, times]

var source: string
for line in readFile("/Users/sachiel/Projects/qummy/README.md").splitLines():
  source.add line & "\n"

proc makeBody(size: int): string =
  result = newStringOfCap(size + source.len)
  while result.len < size:
    result.add source
  result.setLen size

proc bench(body: string, format: CompressedDataFormat, iters: int):
    tuple[us: float, size: int] =
  discard compress(body.cstring, body.len, BestSpeed, format)
  let start = getMonoTime()
  var total = 0
  for i in 0 ..< iters:
    total += compress(body.cstring, body.len, BestSpeed, format).len
  result.us = (getMonoTime() - start).inMicroseconds.float64 / iters.float64
  result.size = total div iters

for size in [512, 860, 1024, 1536, 2048, 3072, 4096, 8192]:
  let body = makeBody(size)
  let iters = max(1000, 20_000_000 div size)
  let (gt, gl) = bench(body, dfGzip, iters)
  let (dt, dl) = bench(body, dfDeflate, iters)
  echo size, " gzip ", formatFloat(gt, ffDecimal, 3), " us ", gl,
    " B (", formatFloat(gl.float64 / size.float64 * 100, ffDecimal, 1),
    "%) deflate ", formatFloat(dt, ffDecimal, 3), " us ", dl,
    " B (", formatFloat(dl.float64 / size.float64 * 100, ffDecimal, 1), "%)"
NIM
nim c -r --hints:off -d:release \
  --path:$HOME/.nimble/pkgs2/zippy-0.10.20-fae5430d597432ea2916a6d45dee53542784d51e \
  /tmp/gzip_cost.nim
```

Medians of the three rounds, body is README text (real prose, not a repeated
fragment), size after compression in brackets:

| Body | gzip | deflate |
| --- | --- | --- |
| 512 B | 2.0 µs (93%) | 1.7 µs (87%) |
| 860 B | 2.9 µs (86%) | 2.6 µs (83%) |
| 1,024 B | 3.3 µs (83%) | 2.9 µs (80%) |
| 1,536 B | 4.2 µs (68%) | 3.8 µs (66%) |
| 2,048 B | 4.9 µs (59%) | 4.4 µs (57%) |
| 3,072 B | 39.0 µs (47%) | 38.9 µs (46%) |
| 4,096 B | 45.7 µs (48%) | 44.6 µs (47%) |
| 8,192 B | 49.6 µs (30%) | 46.8 µs (30%) |

Below 2 KB the cost is nearly flat while the saving is small: paying 2.9 µs to
send a 860-byte body as 743 bytes is worse for throughput than sending it
whole. At 2 KB the body halves for about the same 5 µs (59% gzip, 57% deflate).
Past 3 KB the cost jumps by roughly an order of magnitude (39-50 µs) for a
ratio that improves slowly, so everything above the threshold compresses at
roughly one price. 2,048 is the last cheap point before that jump.

This body is prose; JSON with repeated keys and HTML with repeated markup
compress better at every size, so 2,048 is the conservative end of the same
measurement, not a per-content guarantee.

The edge matters as much as the number: Caddy in front of this server sets
`encode zstd gzip` (`ops/caddy/Caddyfile.qouver.com:17`), so a body above the
proxy's own compression threshold is compressed by Qummy and again by Caddy.
Between a Qummy instance and its own proxy on the same host the second
compression buys nothing on the wire and costs both sides CPU.

The `plain` row in `bench/results/*.md` serves 26 bytes, so it never enters this
block: the threshold cannot move that table, and a run that does is a
regression, not a threshold effect.
