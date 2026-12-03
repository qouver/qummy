# Benchmarks

Every table produced by `bench/run.sh` and `bench/run_api.sh` is saved under
`bench/results/` (`<commit>.md` and `api-<commit>-<date>.md` respectively)
alongside the commit, machine, toolchain, `wrk` command, CPU usage, socket
errors, and raw output. Quote numbers with the file they came from:

```sh
ls -t bench/results | head -1
```

## Running `bench/run.sh`

Requires `nim` and `wrk`. The `go`, `node`, `fastify` and `axum` rows are
optional: each one reports a `Skipped` row when its toolchain (`go`, `node`, a
`fastify` module resolvable from `bench/servers/`, `cargo`) is absent, and a
missing optional toolchain never fails the script:

```sh
./bench/run.sh

# Optional knobs
WRK_ARGS="-t10 -c100 -d30s --latency" WRK_RUNS=5 PORT=9090 QUMMY_WORKERS=16 ./bench/run.sh
```

Each server in `bench/servers/` is built once per workload (`plain` and
`-d:sleep10`), driven for `WRK_RUNS` passes (default 3), and reported as median
req/s (with min–max range), median `p50`/`p99` latency, and peak RSS.

For a Linux table from a machine that does not run Linux, or that lacks the
optional toolchains:

```sh
./bench/run_linux_container.sh
```

The container runner needs docker. It mounts the checkout read-only, copies it
into the container so npm/cargo artifacts stay out of the working tree, and
installs go, node with fastify, and a stable Rust toolchain inside, so every
optional row runs. `BENCH_IMAGE` overrides the base image.

## Cross-Language Rows

`go` (stdlib `net/http`), `node` (stdlib `http`), `fastify`, and `axum`
(`tokio`) serve the same 26-byte body on `GET /` under the same
`BENCH_SLEEP_MS` contract as the Nim servers, so their rows are comparable
within one result file. Zig's `http.zig` is not wired: it is pre-1.0 and its
build API changes per Zig release, so the row would rot between runs.

No fastify or axum numbers have been recorded on the 4-vCPU Linux container
setup used below yet. Run `./bench/run_linux_container.sh` there and quote the
result file it writes; do not compare rows across machines.

Per-row configuration, so the table can be read as a ranking only where the
rows match. Every row serves plain HTTP/1.1 with keep-alive on and no TLS, and
no row pins cores; `wrk` shares the machine with the server.

| Server | Runtime | Concurrency model | Keep-alive | TLS | Logging | Cores pinned |
| --- | --- | --- | :---: | :---: | --- | :---: |
| qummy | Nim 2.4.2 (all committed files) | IO reactor threads + worker pool (`QUMMY_WORKERS`) | ✓ | — | — | — |
| go | Go stdlib `net/http` (1.22.2 in the Linux table below; not recorded in result files) | goroutines, `GOMAXPROCS` = all cores (4 in the Linux table) | ✓ | — | — | — |
| node | Node stdlib `http` (version not recorded) | single-threaded event loop | ✓ | — | — | — |
| fastify | Node + Fastify (version not recorded) | single-threaded event loop | ✓ | — | off (`logger: false`) | — |
| axum | Rust + tokio (version not recorded) | multi-thread tokio runtime | ✓ | — | — | — |

## Workloads & Reading Rules

- **`plain`** serves a 26-byte body immediately; measures receive, dispatch, and
  write overhead.
- **`sleep10`** sleeps 10 ms per request (ceiling `10,000 req/s` at `-c100`).
  It is a regression net for scheduling fairness, with no observed finding to
  date. Do not read its rows as converging on the ceiling: recorded medians
  span 5,757-8,705 req/s across the nine committed result files, and Go leads
  qummy by 7.7-16.7% in every one of them (for example
  `bench/results/455499c69dc38f99a6126625e230f3467572e15c.md`,
  `bench/results/3f7247cfd3487845c95616ce5f6fa9c4eb9c5453.md`). That spread is
  structured, not scheduling noise; the "converge near 10,000 req/s" text
  older result files carry from the script's boilerplate is stale (the script
  has since been corrected).
- **Compare on equal footing:** only compare rows from the same hardware, Nim
  version, and `wrk` flags. A min–max spread wider than the gap between two
  servers means the difference is noise.
- **Alternating A/B for code changes:** there is no fixed req/s target across
  sittings. Gate hot-path changes with three alternating runs against a baseline
  commit in one sitting.
- **Watch client limits:** when `wrk` and the server share cores, check the
  `CPU, per server and per client` and `Socket errors:` blocks in the result
  file before reading high-concurrency rows (`-c4000` is also bounded by OS
  `somaxconn`, file descriptor caps, and ephemeral ports).

## API-mix suite (macOS)

`bench/run_api.sh` measures representative API traffic instead of the
26-byte hello-world alone: three endpoints (`GET /`, `GET /json`,
`POST /echo`) served byte-identically by `bench/servers/srv_api_qummy.nim`,
`srv_api_go.go` and `srv_api_node.js`, driven through the five scenarios in
`bench/api_mix.lua`. Every number below is quoted from
`bench/results/api-5655eea946477ca5d46fc861523798e045ac1692-20261203.md`
(Apple M2, Darwin arm64, Nim 2.4.2, Go 1.27.4, Node 26.14.0); the fastify
row was skipped because no `fastify` module resolves from `bench/servers/`
on that machine.

| Server | Scenario | Median req/s | Min | Max | p50 | p99 | Peak RSS |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| qummy | hello | 84,864 | 84,726 | 85,140 | 1.47 ms | 2.04 ms | 17.3 MB |
| qummy | json | 84,600 | 82,093 | 85,390 | 1.48 ms | 1.99 ms | 17.2 MB |
| qummy | echo | 83,039 | 83,020 | 83,533 | 1.47 ms | 5.56 ms | 17.2 MB |
| qummy | mix | 82,667 | 82,240 | 83,510 | 1.49 ms | 3.78 ms | 17.2 MB |
| qummy | churn | 83,576 | 83,030 | 83,688 | 731 us | 2.02 ms | 17.1 MB |
| go | hello | 110,331 | 109,434 | 110,818 | 673 us | 8.68 ms | 24.2 MB |
| go | json | 108,022 | 106,765 | 108,937 | 688 us | 7.45 ms | 22.8 MB |
| go | echo | 106,591 | 106,086 | 108,360 | 703 us | 8.59 ms | 23.1 MB |
| go | mix | 101,085 | 100,256 | 106,293 | 738 us | 10.54 ms | 22.4 MB |
| go | churn | 102,920 | 102,716 | 102,954 | 384 us | 5.10 ms | 21.7 MB |
| node | hello | 61,402 | 58,444 | 64,035 | 1.94 ms | 9.86 ms | 89.7 MB |
| node | json | 63,191 | 59,040 | 63,774 | 1.93 ms | 4.33 ms | 90.8 MB |
| node | echo | 62,527 | 59,921 | 63,601 | 1.94 ms | 4.83 ms | 90.2 MB |
| node | mix | 64,222 | 61,066 | 65,025 | 1.89 ms | 5.68 ms | 89.6 MB |
| node | churn | 57,642 | 57,600 | 60,790 | 1.01 ms | 3.08 ms | 88.2 MB |

- **`hello`** (`GET /`, 26-byte body) is the syscall floor: the same payload
  `bench/run.sh` measures, so it anchors the suite to the historical numbers.
  Qummy holds ~84.9k req/s, Go leads by ~30%, and node trails at ~61k with a
  visibly wider min-max spread.
- **`json`** (`GET /json`, a fixed 961-byte body of 10 user objects) is a
  typical API read: the body is large enough that response serialization and
  the write path matter, not just dispatch. All three servers stay within a
  few percent of their `hello` numbers, so a ~1 KiB body costs little on
  loopback.
- **`echo`** (`POST /echo` with a fixed 4 KiB JSON body) exercises request-body
  framing and the write path: the server must read the full body off the
  socket before it can answer. Qummy and Go give up only 2-4% against
  `hello`; the cost shows up in qummy's p99 (5.56 ms against ~2 ms), not in
  throughput.
- **`mix`** is realistic weighted traffic: a counter-based (not random, so
  reproducible) 70/20/10 rotation of `hello`/`json`/`echo` per connection.
  It is the scenario closest to real API load, and the one where Go's lead
  over qummy is narrowest (~22% against ~30% on `hello`), while qummy
  (82.7k req/s) and node (64.2k) hold their relative positions.
- **`churn`** (`GET /` with `Connection: close`, `-c64`) measures edge
  connection setup: every request pays for a new TCP connection, so the
  number reflects accept/close handling rather than steady-state throughput.
  Qummy and Go hold near their keep-alive rates; node drops ~6% below its
  `hello` row, the only scenario where it does not beat its own floor.

Method: each scenario starts the server fresh, discards a 2 s warmup run,
then takes the median of 3 measured runs of `wrk -t4 -c128 -d10s --latency`
(`-c64` for churn) with p50/p99 and peak RSS (200 ms `ps -o rss=` polling)
from the median run; the script curls every endpoint and asserts byte counts
before benchmarking a server. All runs were loopback on one Apple M2 under
macOS. These numbers are explicitly **not comparable** to the Linux
container table below: different kernel, different toolchain versions,
different `wrk` flags. No fastify row exists yet; install fastify where
`bench/servers/` can resolve it and re-run `./bench/run_api.sh`.

## Linux glibc, Alpine musl, and Allocator Findings

Measured in 4-vCPU arm64 Linux containers (Linux 6.8, 4 GB RAM, `wrk -t4 -c100
-d5s --latency`, single 5 s run after 1 s warmup, 26-byte body, peak RSS from
polling `ps -o rss=` every 200 ms and keeping the maximum, the method
`bench/run.sh` implements):

- **glibc:** Ubuntu 24.04 (glibc 2.39, GCC 13.3.0), Nim 2.4.2
- **Alpine/musl:** `nimlang/nim:2.2.6-alpine-regular` (musl 1.2.5, Nim 2.2.6),
  comparing Nim's default TLSF, `-d:useMalloc` (musl `mallocng`), and
  `-d:useMalloc` with `LD_PRELOAD=libmimalloc.so.2`
- **Go baseline:** Go 1.22.2 `net/http`, `GOMAXPROCS=4`

| Config | Req/s | p50 | p99 | Peak RSS |
| --- | ---: | ---: | ---: | ---: |
| Qummy glibc (`-d:useMalloc`) `io=1 w=2` | 282,720 | 298 us | 7.83 ms | 2.4 MB |
| Qummy glibc (`-d:useMalloc`) `io=4 w=8` | 242,351 | 371 us | 2.38 ms | 3.0 MB |
| Qummy glibc (`-d:useMalloc`) `io=4 w=0 inline` | 544,874 | 62 us | 6.54 ms | 2.6 MB |
| Qummy glibc (Nim TLSF) `io=4 w=0 inline` | 539,144 | 52 us | 7.15 ms | 3.4 MB |
| Qummy musl (`-d:useMalloc`) `io=1 w=2` | 244,133 | 318 us | 11.77 ms | 1.7 MB |
| Qummy musl (`-d:useMalloc`) `io=4 w=8` | 237,763 | 329 us | 14.69 ms | 2.0 MB |
| Qummy musl (`-d:useMalloc`) `io=4 w=0 inline` | 256,246 | 245 us | 35.40 ms | 1.8 MB |
| Qummy musl+`mimalloc2` (`-d:useMalloc`) `io=1 w=2` | 313,725 | 291 us | 4.00 ms | 3.5 MB |
| Qummy musl+`mimalloc2` (`-d:useMalloc`) `io=4 w=8` | 431,806 | 181 us | 1.08 ms | 7.8 MB |
| Qummy musl+`mimalloc2` (`-d:useMalloc`) `io=4 w=0 inline` | 508,161 | 94 us | 4.68 ms | 4.4 MB |
| Qummy musl (Nim TLSF) `io=4 w=0 inline` | 571,850 | 51 us | 5.71 ms | 2.3 MB |
| Go `net/http` (`GOMAXPROCS=4`, Go 1.22.2) | 264,775 | 285 us | 7.05 ms | 14.3 MB |

No result file for this table is committed under `bench/results/`; all nine
committed files are Apple M2/macOS runs and carry Min/Max columns this table
lacks. Until `./bench/run_linux_container.sh` output is committed, treat these
numbers as unverified.

**Alpine/musl production takeaway:** avoid shipping multithreaded Alpine/musl
binaries with `-d:useMalloc` on stock `mallocng` (lock contention caps scaling
around ~250k req/s and pushes p99 to 12–35 ms). Leave `-d:useMalloc` off to use
Nim's per-thread TLSF allocator, or preload `mimalloc2`
(`LD_PRELOAD=libmimalloc.so.2`). Use `inlineHandler = true` only for fast,
non-blocking handlers.

## Compression Threshold (`2,048` bytes)

`respond()` compresses responses larger than `responseCompressionThreshold`
(2,048 bytes) using `zippy` at `BestSpeed` when the client accepts `gzip` or
`deflate` (RFC 1950 zlib). Median cost across 3 rounds on prose text (Apple M2,
Nim 2.4.2 `-d:release`):

| Body | gzip | deflate (zlib) |
| ---: | ---: | ---: |
| 512 B | 2.0 us (93%) | 1.7 us (87%) |
| 1,024 B | 3.3 us (83%) | 2.9 us (80%) |
| 2,048 B | 4.9 us (59%) | 4.4 us (57%) |
| 3,072 B | 39.0 us (47%) | 38.9 us (46%) |
| 8,192 B | 49.6 us (30%) | 46.8 us (30%) |

`2,048` bytes is the last cheap point (~5 us, ~40% reduction) before compression
time jumps ~8x at 3 KiB+. If a reverse proxy on the same host already handles
response compression, disable double compression on one side to avoid wasted CPU.

## Feature A/B Summary

Alternating A/B measurements on Apple M2 arm64 (Nim 2.4.2 `-d:release`):

| Comparison | Workload | Baseline | Measured | Delta |
| --- | --- | ---: | ---: | ---: |
| Modular split (`0.8.0` vs `0.7.1`) | Plaintext (`w=8`, `-t4 -c100 -d8s`) | 100,642 req/s | 101,012 req/s | `+0.37%` |
| Modular split (`0.8.0` vs `0.7.1`) | Plaintext inline (`w=0`, `-t4 -c100 -d8s`) | 105,033 req/s | 105,705 req/s | `+0.64%` |
| Opt-in overhead (`0.9.0` vs `0.8.0`) | Plaintext (`w=8`, `-t4 -c100 -d8s`) | 98,013 req/s | 98,636 req/s | `+0.63%` |
| `respondFile` (`sendfile`) vs memory | 4 MiB body (`-t2 -c8 -d4s`) | 1,132 req/s (4.42 GB/s) | 2,662 req/s (10.40 GB/s) | `2.35x` |
| `serveUnix` (`AF_UNIX`) vs TCP `127.0.0.1` | 20k keep-alive requests, 1 conn | 7.69 us/req | 4.33 us/req | `1.78x` faster |

Note on `validUtf8` 64-bit ASCII fast path: verified differentially against a
byte-by-byte oracle (`tests/test_utf8_fastpath.nim`), with throughput within
`±2%` (memory-bandwidth bound on Apple M2).
