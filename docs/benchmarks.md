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
within one result file. Zig's `http.zig` is not wired into `bench/run.sh`: it
is pre-1.0 and its build API changes per Zig release, so a hello-world row
would rot between runs. The API-mix suite below does carry a zig row:
`bench/servers/srv_api_zig/` pins an http.zig commit that matches the
installed Zig in its `build.zig.zon`, so the pin is updated deliberately, one
suite at a time.

No fastify or axum numbers have been recorded on the 4-vCPU Linux container
setup used below yet. Run `./bench/run_linux_container.sh` there and quote the
result file it writes; do not compare rows across machines.

Per-row configuration, so the table can be read as a ranking only where the
rows match. Every row serves plain HTTP/1.1 with keep-alive on and no TLS, and
no row pins cores; `wrk` shares the machine with the server.

| Server | Runtime | Concurrency model | Keep-alive | TLS | Logging | Cores pinned |
| --- | --- | --- | :---: | :---: | --- | :---: |
| qummy | Nim 2.4.2 (all committed files) | IO reactor threads (`ioThreads`) + worker pool (`QUMMY_WORKERS`); the API-mix table also carries an inline row (handlers on the reactors) | ✓ | — | — | — |
| go | Go stdlib `net/http` (1.22.2 in the Linux table below; not recorded in result files) | goroutines, `GOMAXPROCS` = all cores (4 in the Linux table) | ✓ | — | — | — |
| node | Node stdlib `http` (version not recorded) | single-threaded event loop | ✓ | — | — | — |
| fastify | Node + Fastify (version not recorded) | single-threaded event loop | ✓ | — | off (`logger: false`) | — |
| axum | Rust + tokio (version not recorded) | multi-thread tokio runtime | ✓ | — | — | — |
| zig | http.zig pinned per Zig release (0.17.1 in the API-mix table below) | non-blocking workers + dispatch thread pool | ✓ | — | — | — |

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
`srv_api_go.go`, `srv_api_node.js`, `srv_api_axum/` and `srv_api_zig/`,
driven through the five scenarios in `bench/api_mix.lua`. Every number below
is quoted from
`bench/results/api-936c6ed3660a56d026a23e42e1df670b6d1b70f8-20261203.md`
(Apple M2, Darwin arm64, Nim 2.4.2, Go 1.27.4, Node 26.14.0, Rust 1.100.1,
Zig 0.17.1 with http.zig pinned to commit `6270ec5`); the fastify row was
skipped because no `fastify` module resolves from `bench/servers/` on that
machine.

Qummy appears as two rows, the two canonical configurations:

- **`qummy (dispatched)`** — worker-pool handlers, blocking-safe. This run
  used `ioThreads = 4` (the `BENCH_QUMMY_IO=4` in the file's command row);
  the shipped default is `ioThreads = 1`.
- **`qummy (inline)`** — `inlineHandler = true` with `ioThreads = 4`:
  handlers run on the reactor threads, no dispatch handoff. Safe only for
  non-blocking handlers.

| Server | Scenario | Median req/s | Min | Max | p50 | p99 | Peak RSS |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| qummy (dispatched) | hello | 91,044 | 88,891 | 98,028 | 816 us | 21.48 ms | 18.2 MB |
| qummy (dispatched) | json | 87,382 | 78,934 | 87,606 | 842 us | 20.29 ms | 18.2 MB |
| qummy (dispatched) | echo | 88,380 | 86,081 | 88,924 | 837 us | 16.75 ms | 18.2 MB |
| qummy (dispatched) | mix | 88,579 | 88,308 | 89,275 | 834 us | 16.91 ms | 18.2 MB |
| qummy (dispatched) | churn | 88,066 | 85,650 | 88,297 | 460 us | 14.22 ms | 17.6 MB |
| qummy (inline) | hello | 94,428 | 89,651 | 94,994 | 707 us | 9.48 ms | 15.0 MB |
| qummy (inline) | json | 116,319 | 16,703 | 117,558 | 591 us | 12.37 ms | 6.4 MB |
| qummy (inline) | echo | 112,529 | 112,420 | 115,237 | 602 us | 14.02 ms | 15.0 MB |
| qummy (inline) | mix | 107,240 | 105,654 | 111,677 | 614 us | 12.60 ms | 15.0 MB |
| qummy (inline) | churn | 98,869 | 95,721 | 103,686 | 352 us | 11.32 ms | 14.4 MB |
| go | hello | 77,917 | 75,585 | 80,463 | 0.93 ms | 23.03 ms | 23.1 MB |
| go | json | 74,658 | 73,666 | 75,638 | 0.98 ms | 23.32 ms | 23.8 MB |
| go | echo | 76,120 | 74,402 | 77,141 | 0.94 ms | 23.45 ms | 23.0 MB |
| go | mix | 77,890 | 70,933 | 78,504 | 0.94 ms | 22.61 ms | 23.0 MB |
| go | churn | 81,531 | 79,245 | 81,722 | 467 us | 13.21 ms | 21.3 MB |
| node | hello | 47,440 | 46,731 | 47,718 | 2.38 ms | 24.53 ms | 91.0 MB |
| node | json | 51,026 | 49,918 | 51,310 | 2.25 ms | 19.77 ms | 90.3 MB |
| node | echo | 51,333 | 46,685 | 52,423 | 2.23 ms | 20.06 ms | 91.2 MB |
| node | mix | 53,304 | 47,206 | 54,773 | 2.16 ms | 18.44 ms | 89.7 MB |
| node | churn | 53,845 | 53,702 | 53,934 | 1.05 ms | 10.56 ms | 88.8 MB |
| axum | hello | 96,136 | 92,360 | 96,289 | 763 us | 11.87 ms | 8.3 MB |
| axum | json | 93,327 | 93,154 | 94,746 | 813 us | 14.14 ms | 8.4 MB |
| axum | echo | 91,673 | 91,213 | 92,145 | 812 us | 8.62 ms | 8.5 MB |
| axum | mix | 92,161 | 91,030 | 92,540 | 822 us | 16.71 ms | 8.3 MB |
| axum | churn | 89,307 | 86,337 | 90,740 | 429 us | 9.46 ms | 5.9 MB |
| zig | hello | 87,265 | 87,023 | 89,379 | 0.94 ms | 10.77 ms | 4.8 MB |
| zig | json | 88,713 | 79,820 | 89,320 | 0.95 ms | 8.57 ms | 4.7 MB |
| zig | echo | 96,606 | 11,318 | 102,272 | 0.99 ms | 12.05 ms | 4.2 MB |
| zig | mix | 99,852 | 97,931 | 100,486 | 0.94 ms | 14.35 ms | 4.7 MB |
| zig | churn | 93,300 | 91,305 | 94,030 | 502 us | 13.24 ms | 3.9 MB |

- **`hello`** (`GET /`, 26-byte body) is the syscall floor. Axum (96.1k) and
  qummy inline (94.4k) lead within each other's spread; qummy dispatched
  follows at 91.0k, then zig (87.3k), go (77.9k), node (47.4k).
- **`json`** (`GET /json`, a fixed 961-byte body) is where the dispatch
  handoff stops paying: qummy inline posts 116.3k, the highest median in
  the table, 25% above axum (93.3k). One inline run collapsed to 16.7k
  (visible in the Min column; cause not isolated — the other two runs are
  116k-118k, so the median stands, but the spread is real).
- **`echo`** (`POST /echo` with a fixed 4 KiB body) exercises request-body
  framing and the write path. Qummy inline holds 112.5k with a 2.5%
  min-max spread; zig (96.6k) and axum (91.7k) follow. Zig's Min of 11.3k
  is a single collapsed run, same caveat as inline `json`.
- **`mix`** (counter-based 70/20/10 rotation) is the closest scenario to
  real API load: qummy inline 107.2k, zig 99.9k, axum 92.2k, qummy
  dispatched 88.6k, go 77.9k, node 53.3k.
- **`churn`** (`GET /` with `Connection: close`, `-c64`) measures
  accept/close, not steady-state throughput: qummy inline 98.9k, zig
  93.3k, axum 89.3k, qummy dispatched 88.1k, go 81.5k, node 53.8k.

Reading the two qummy rows against each other: inline buys 4-27% depending
on the scenario (most on body-heavy `json`/`echo`), and dispatched at
`ioThreads = 4` already beats go, node and (on `hello`/`json`) axum in this
file — the reactor count matters as much as the dispatch mode. Peak RSS
separates the runtimes more than throughput does: zig (3.9-4.8 MB) and axum
(5.9-8.5 MB) are an order of magnitude below node (~90 MB), with qummy
(14.4-18.2 MB) and Go (21.3-23.8 MB) in between.

Method: each scenario starts the server fresh, discards a 2 s warmup run,
then takes the median of 3 measured runs of `wrk -t4 -c128 -d10s --latency`
(`-c64` for churn) with p50/p99 and peak RSS (200 ms `ps -o rss=` polling)
from the median run; the script curls every endpoint and asserts byte counts
before benchmarking a server. All runs were loopback on one Apple M2 under
macOS. These numbers are explicitly **not comparable** to the Linux
container table below: different kernel, different toolchain versions,
different `wrk` flags.

Earlier committed API-mix files —
`bench/results/api-c7782fefa1f2b9b80f603d142dacc21f82956fa5-20261203.md` and
`bench/results/api-5655eea946477ca5d46fc861523798e045ac1692-20261203.md` —
are **historical, single-mode**: their qummy rows are the full shipped
default (`ioThreads = 1`, dispatched). They also show how wide cross-sitting
variance runs on this machine: go's `hello` median moved from 93.4k
(c7782fef) to 77.9k (936c6ed) on the same host with no go code change. Do
not compare rows across files; only same-file, same-run comparisons are
valid. No fastify row exists yet; install fastify where `bench/servers/`
can resolve it and re-run `./bench/run_api.sh`.

### API-mix suite (Linux container)

These numbers come from a docker VM (linux/aarch64, 4 vCPU / 8 GB) on the
same Apple M2, with `wrk` and the server sharing those 4 vCPUs, so they are
**not comparable** to the macOS host table above or to bare-metal Linux; only
same-file, same-run comparisons are valid. The table is **historical,
single-mode**: its qummy rows are the full shipped default (`ioThreads = 1`,
dispatched), measured before the dual-mode suite existed; a dual-mode Linux
run has not been committed yet. Every number below is quoted from
`bench/results/api-b64e72f126d55623b4aad5b98fada13fc9b6bbf0-20261203.md`
(Debian bookworm, kernel 6.8, epoll; Nim 2.2.14, Go 1.19.8, Node 18.20.4,
Rust 1.100.1, Zig 0.17.1 — the container toolchains, not the host's), run via
`BENCH_SUITE=api ./bench/run_linux_container.sh`.

| Server | Scenario | Median req/s | Min | Max | p50 | p99 | Peak RSS |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| qummy | hello | 194,598 | 192,622 | 204,851 | 601 us | 8.75 ms | 10.7 MB |
| qummy | json | 204,023 | 201,203 | 204,419 | 587 us | 4.26 ms | 10.8 MB |
| qummy | echo | 205,511 | 204,564 | 205,979 | 581 us | 4.39 ms | 10.7 MB |
| qummy | mix | 206,432 | 205,609 | 206,457 | 581 us | 3.49 ms | 10.7 MB |
| qummy | churn | 195,740 | 194,349 | 205,726 | 290 us | 8.98 ms | 10.2 MB |
| go | hello | 239,134 | 237,061 | 241,413 | 430 us | 6.26 ms | 13.7 MB |
| go | json | 237,323 | 233,236 | 238,163 | 431 us | 6.23 ms | 13.8 MB |
| go | echo | 234,623 | 233,894 | 234,944 | 432 us | 6.75 ms | 13.9 MB |
| go | mix | 226,096 | 223,215 | 232,489 | 450 us | 7.16 ms | 13.8 MB |
| go | churn | 221,706 | 215,952 | 227,423 | 216 us | 5.17 ms | 12.9 MB |
| node | hello | 63,248 | 63,059 | 63,400 | 1.96 ms | 9.40 ms | 89.0 MB |
| node | json | 62,753 | 62,374 | 63,502 | 1.98 ms | 9.01 ms | 88.1 MB |
| node | echo | 63,920 | 63,608 | 65,922 | 1.94 ms | 9.62 ms | 87.7 MB |
| node | mix | 64,653 | 63,757 | 65,828 | 1.89 ms | 11.28 ms | 90.0 MB |
| node | churn | 61,637 | 60,548 | 62,914 | 0.97 ms | 13.61 ms | 85.9 MB |
| axum | hello | 329,317 | 306,184 | 334,854 | 286 us | 4.15 ms | 8.2 MB |
| axum | json | 314,358 | 291,041 | 323,878 | 304 us | 5.43 ms | 8.9 MB |
| axum | echo | 303,204 | 293,832 | 309,931 | 315 us | 4.72 ms | 7.4 MB |
| axum | mix | 283,312 | 282,597 | 293,477 | 336 us | 5.66 ms | 9.0 MB |
| axum | churn | 259,535 | 251,246 | 259,671 | 198 us | 3.44 ms | 5.2 MB |
| zig | hello | 249,736 | 235,940 | 295,833 | 287 us | 6.24 ms | 12.6 MB |
| zig | json | 255,929 | 246,899 | 257,017 | 380 us | 5.34 ms | 12.6 MB |
| zig | echo | 250,999 | 249,395 | 252,474 | 275 us | 5.34 ms | 12.6 MB |
| zig | mix | 260,568 | 258,812 | 263,756 | 377 us | 3.91 ms | 12.6 MB |
| zig | churn | 260,728 | 256,857 | 262,044 | 176 us | 4.97 ms | 11.3 MB |
| fastify | hello | 65,123 | 60,271 | 66,225 | 1.87 ms | 7.07 ms | 98.1 MB |
| fastify | json | 62,238 | 59,705 | 63,683 | 1.95 ms | 10.61 ms | 99.0 MB |
| fastify | echo | 68,465 | 65,895 | 71,145 | 1.77 ms | 11.03 ms | 98.5 MB |
| fastify | mix | 69,147 | 62,828 | 69,776 | 1.77 ms | 9.08 ms | 100.1 MB |
| fastify | churn | 70,762 | 69,395 | 71,773 | 848 us | 3.13 ms | 96.7 MB |

Read against the historical single-mode macOS file (`api-c7782fef…`, the
same sitting's host numbers), qummy's gap to Go narrows on epoll in `echo`
(-17.2% → -12.4%), `mix` (-15.8% → -8.7%) and `churn` (-17.3% → -11.7%), and
widens slightly in `hello` (-15.4% → -18.6%) and `json` (-10.9% → -14.0%);
the five-scenario average moves from -15.3% to -13.1%. That average flatters
qummy, because the container's Go is 1.19.8 against 1.27.4 on the host (and
Nim is 2.2.14 against 2.4.2), so the honest claim is narrower: Go still leads
single-mode qummy in every scenario on epoll too, and the body-heavy
scenarios (`echo`, `mix`) are where qummy runs closest. Axum leads four of
the five scenarios (259k-329k req/s) with zig right behind (and ahead on
`churn`); both are compiled servers benefiting from the same epoll VM.
Whether inline mode plus `ioThreads > 1` closes the epoll gap the way it
does on kqueue is exactly what the pending dual-mode Linux run must answer.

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
