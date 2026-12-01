# Benchmarks

Every table produced by `bench/run.sh` is stored next to the commit that
produced it, and nothing in it is typed by hand. Two targeted measurements live
in this document instead of `bench/run.sh`: the Linux container allocator
comparison below and the gzip micro-benchmark in "Gzip threshold"; each records
its exact environment and command conditions.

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

## Linux glibc, Alpine musl, and allocator findings

Multi-reactor scaling (`ioThreads > 1`, using `SO_REUSEPORT` on Linux) and
allocator choice were measured inside 4-vCPU arm64 Linux containers running on a
Colima VM (`Ubuntu 24.04.4 LTS aarch64`, Linux 6.8, 4 vCPU / 4 GB RAM):

- **glibc container**: `ubuntu:24.04` (glibc 2.39, GCC 13.3.0) + Nim 2.4.2
- **Alpine/musl container**: `nimlang/nim:2.2.6-alpine-regular` (musl 1.2.5,
  GCC 13.2.1, Nim 2.2.6; tested with default Nim TLSF, `-d:useMalloc`, and
  `-d:useMalloc` with `LD_PRELOAD=libmimalloc.so.2`)
- **Go baseline**: Go 1.22.2 `net/http`, `GOMAXPROCS=4`
- **Workload**: `wrk -t4 -c100 -d5s --latency` against `GET /` returning the
  same 26-byte body; **single 5 s run after a 1 s warmup** per row (not a
  3-run median sweep like `bench/run.sh`, and on different hardware than the
  macOS files in `bench/results/`). Peak RSS is Linux `VmHWM`.

| Config | Req/s | p50 | p99 | Peak RSS (`VmHWM`) |
| --- | --- | --- | --- | --- |
| Qummy glibc (`-d:useMalloc`) `io=1 w=2` | 282,720 | 298 us | 7.83 ms | 2.4 MB |
| Qummy glibc (`-d:useMalloc`) `io=4 w=8` | 242,351 | 371 us | 2.38 ms | 3.0 MB |
| Qummy glibc (`-d:useMalloc`) `io=4 w=0 inline=true` | 544,874 | 62 us | 6.54 ms | 2.6 MB |
| Qummy glibc (Nim TLSF) `io=4 w=0 inline=true` | 539,144 | 52 us | 7.15 ms | 3.4 MB |
| Qummy musl (`-d:useMalloc`) `io=1 w=2` | 244,133 | 318 us | 11.77 ms | 1.7 MB |
| Qummy musl (`-d:useMalloc`) `io=4 w=8` | 237,763 | 329 us | 14.69 ms | 2.0 MB |
| Qummy musl (`-d:useMalloc`) `io=4 w=0 inline=true` | 256,246 | 245 us | 35.40 ms | 1.8 MB |
| Qummy musl+`mimalloc2` (`-d:useMalloc`) `io=1 w=2` | 313,725 (+28%) | 291 us | 4.00 ms | 3.5 MB |
| Qummy musl+`mimalloc2` (`-d:useMalloc`) `io=4 w=8` | 431,806 (+82%) | 181 us | 1.08 ms | 7.8 MB |
| Qummy musl+`mimalloc2` (`-d:useMalloc`) `io=4 w=0 inline=true` | 508,161 (+98%) | 94 us | 4.68 ms | 4.4 MB |
| Qummy musl (Nim TLSF) `io=4 w=0 inline=true` | 571,850 (+123%) | 51 us | 5.71 ms | 2.3 MB |
| Go `net/http` (`GOMAXPROCS=4`, Go 1.22.2) | 264,775 | 285 us | 7.05 ms | 14.3 MB |

**Alpine/musl production takeaway:** do not ship multithreaded Alpine/musl
binaries built with `-d:useMalloc` on musl's stock `mallocng`. Contention inside
`mallocng` stalls multi-reactor scaling around 238k–256k req/s and pushes p99
latency to 11.8–35.4 ms. Either leave `-d:useMalloc` off so Nim uses its
default per-thread TLSF allocator (571,850 req/s, 51 us p50, 2.3 MB RSS inline)
or preload `mimalloc2` via `LD_PRELOAD=libmimalloc.so.2` (431,806 req/s and
1.08 ms p99 with worker threads `io=4 w=8`; 508,161 req/s inline) — both clear
Go `net/http` (264,775 req/s, 14.3 MB RSS) on the same 4-vCPU container. Use
`inlineHandler=true` only for fast, non-blocking handlers; blocking workloads
should keep worker threads (`w > 0`).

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

## Modular Split Verification (`0.8.0` vs `0.7.1`)

Splitting the 4,523-line `src/qummy.nim` monolith into seven internal modules
was gated with the alternating A/B protocol above (`wrk -t4 -c100 -d8s`, release
build on macOS arm64, 3 alternating runs each against `0.7.1` `d89bbc3`):

| Workload | `0.7.1` median (range) | `0.8.0` median (range) | Delta |
| --- | ---: | ---: | ---: |
| Plaintext worker (`workerThreads = 8`) | 100,642 req/s (99.6k–101.9k) | 101,012 req/s (100.4k–102.5k) | `+0.37%` |
| Plaintext inline (`inlineHandler = true, workerThreads = 0`) | 105,033 req/s (102.4k–106.3k) | 105,705 req/s (104.7k–106.4k) | `+0.64%` |

Both paths stay inside run-to-run noise with zero throughput regression across
module boundaries or `deliverInline`.

## 0.9.0 Feature Verification

Four measurements, each comparing one 0.9.0 feature against the code path it
replaces. Same machine, same alternating protocol as above unless a row says
otherwise; the raw numbers are in this section because each one needs setup the
full `bench/run.sh` harness does not do.

### Plaintext throughput: `0.8.0` vs `0.9.0`

The release must not cost throughput on the path every request takes. Built
`bench/servers/srv_qummy.nim` from tag `0.8.0` and from this tree, three
alternating runs each, `wrk -t4 -c100 -d8s --latency`, `workerThreads = 8`:

| Build | Median req/s | Runs |
| --- | ---: | --- |
| `0.8.0` | 98,013 | 98,013 / 97,168 / 98,071 |
| `0.9.0` | 98,636 | 98,636 / 96,856 / 98,876 |

`+0.63%` median, inside the run-to-run spread. Every 0.9.0 hot-path change is
opt-in (`staticDirHandler`, `serveUnix`, `clientIp`, the rate limiter): a server
that does not call them runs the 0.8.0 code path.

### `sendfile` vs an in-memory body, 4 MiB

One server, two routes over the same 4 MiB payload: `/mem` builds the body in
memory per request, `/file` serves it with `respondFile`. `wrk -t2 -c8 -d4s`,
the concurrency a file server sees when a few clients pull large objects
(fewer, larger transfers than the plaintext table's `-c100`):

| Route | Median req/s | Median transfer | Runs (req/s) |
| --- | ---: | ---: | --- |
| `/mem` (in-memory body) | 1,132 | 4.42 GB/s | 1,131 / 1,132 / 1,147 |
| `/file` (`sendfile`) | 2,662 | 10.40 GB/s | 2,642 / 2,662 / 2,712 |

`2.35x` the requests and `2.35x` the bytes, because the file body never enters
the process: `sendfile` copies from the page cache into the socket. The gap
widens with file size and closes at a few kilobytes, where the in-memory path
is already one `write`.

### `AF_UNIX` vs TCP loopback

The same handler served over `127.0.0.1` and over an `AF_UNIX` stream socket,
20,000 keep-alive requests on one connection, best of three Python client runs
per sample (the client is the bottleneck in both cases, which is why the number
is microseconds per request and not requests per second):

| Transport | Best of 3, median of 3 samples |
| --- | ---: |
| TCP `127.0.0.1` | 7.69 us/request |
| `AF_UNIX` | 4.33 us/request |

`1.78x` fewer microseconds per request: no TCP handshake, no checksum, no
routing. This is the case for `serveUnix` behind a reverse proxy on the same
host.

### `validUtf8` ASCII fast path

The 64-bit ASCII fast path (`PERF-8`) is a differential correctness change
first: `tests/test_utf8_fastpath.nim` compares it against a byte-by-byte oracle
over every alignment, every length from 0 to 64, every byte value, and the
surrogate/overlong/U+110000 cases. The performance claim is narrower than it
looks and it is reported honestly: on this machine a microbenchmark over
1 KiB, 16 KiB, and 1 MiB ASCII payloads shows **no measurable difference**
between the two implementations (medians within `±2%` of each other across
alternating runs). The byte-at-a-time loop already runs at memory bandwidth for
a payload that size; the 8-byte loop only removes instructions that were not the
bottleneck.

The fast path stays because it is correct (verified differentially) and costs
nothing, not because it is faster on this hardware. A workload that validates
many small text frames may see a gain on a core where the per-byte branch is
mispredicted more often; that was not reproducible here.

