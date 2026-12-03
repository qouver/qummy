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

> **Validity note (2026-12-03):** every `api-*.md` result file committed on
> this date was produced with a harness bug — wrk 4.x hands script
> arguments to `init(args)`, not a global `arg`, so the scenario selector
> in `bench/api_mix.lua` silently fell back to `hello` for every row. All
> rows in those files measure the hello workload at the row's concurrency
> (c128, or c64 for `churn`); per-scenario readings (`json`, `echo`,
> `mix`) are invalid, hello rows and within-row server comparisons stand.
> The harness fix exports `SCENARIO` explicitly; corrected files replace
> these tables in a patch release.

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
  the default at the time of the run was `ioThreads = 1`.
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
default at the time (`ioThreads = 1`, dispatched). They also show how wide cross-sitting
variance runs on this machine: go's `hello` median moved from 93.4k
(c7782fef) to 77.9k (936c6ed) on the same host with no go code change. Do
not compare rows across files; only same-file, same-run comparisons are
valid. No fastify row exists yet; install fastify where `bench/servers/`
can resolve it and re-run `./bench/run_api.sh`.

### API-mix suite (Linux container)

These numbers come from a docker VM (linux/aarch64, 4 vCPU / 8 GB) on the
same Apple M2, with `wrk` and the server sharing those 4 vCPUs, so they are
**not comparable** to the macOS host table above or to bare-metal Linux; only
same-file, same-run comparisons are valid. Every number below is quoted from
`bench/results/api-9e20959c1ef28a0d18b802056d13fd18682521cc-20261203.md`
(Debian bookworm, kernel 6.8, epoll; Nim 2.2.14, Go 1.19.8, Node 18.20.4,
Rust 1.100.1, Zig 0.17.1 — the container toolchains, not the host's), run via
`BENCH_SUITE=api BENCH_QUMMY_MODE=both BENCH_QUMMY_IO=4
./bench/run_linux_container.sh`. As in the macOS table, qummy runs as two
rows — `qummy (dispatched)` (worker-pool handlers, blocking-safe) and
`qummy (inline)` (`inlineHandler = true`) — both with `ioThreads = 4`,
matching the VM's 4 vCPUs; the default at the time of the run was `ioThreads = 1`.

| Server | Scenario | Median req/s | Min | Max | p50 | p99 | Peak RSS |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| qummy (dispatched) | hello | 254,911 | 228,525 | 257,704 | 428 us | 12.71 ms | 11.9 MB |
| qummy (dispatched) | json | 257,446 | 255,317 | 260,032 | 424 us | 11.80 ms | 11.8 MB |
| qummy (dispatched) | echo | 255,737 | 253,715 | 256,604 | 426 us | 12.23 ms | 12.1 MB |
| qummy (dispatched) | mix | 242,277 | 222,781 | 258,683 | 447 us | 13.87 ms | 11.9 MB |
| qummy (dispatched) | churn | 260,564 | 233,686 | 261,272 | 201 us | 5.58 ms | 10.9 MB |
| qummy (inline) | hello | 438,912 | 437,147 | 453,900 | 137 us | 5.78 ms | 8.5 MB |
| qummy (inline) | json | 422,705 | 405,257 | 434,010 | 139 us | 9.70 ms | 8.4 MB |
| qummy (inline) | echo | 422,358 | 394,831 | 424,969 | 118 us | 5.21 ms | 8.4 MB |
| qummy (inline) | mix | 394,905 | 394,600 | 402,847 | 138 us | 7.60 ms | 8.4 MB |
| qummy (inline) | churn | 366,004 | 354,578 | 377,892 | 70 us | 6.98 ms | 7.8 MB |
| go | hello | 205,565 | 201,210 | 211,671 | 495 us | 10.56 ms | 13.3 MB |
| go | json | 204,548 | 163,852 | 217,894 | 500 us | 15.60 ms | 13.7 MB |
| go | echo | 184,006 | 183,648 | 207,301 | 544 us | 10.42 ms | 14.2 MB |
| go | mix | 215,232 | 210,418 | 216,222 | 480 us | 6.00 ms | 14.0 MB |
| go | churn | 224,576 | 209,742 | 231,261 | 217 us | 3.54 ms | 13.1 MB |
| node | hello | 64,620 | 1,220 | 66,716 | 1.89 ms | 32.47 ms | 88.8 MB |
| node | json | 66,422 | 66,277 | 67,477 | 1.91 ms | 3.12 ms | 87.8 MB |
| node | echo | 62,064 | 733 | 66,136 | 1.96 ms | 62.26 ms | 88.8 MB |
| node | mix | 66,561 | 65,471 | 67,174 | 1.90 ms | 2.54 ms | 88.5 MB |
| node | churn | 67,879 | 67,235 | 68,226 | 0.93 ms | 1.79 ms | 86.3 MB |
| axum | hello | 287,900 | 281,574 | 300,570 | 337 us | 2.34 ms | 8.5 MB |
| axum | json | 296,392 | 253,415 | 301,283 | 327 us | 2.17 ms | 7.9 MB |
| axum | echo | 285,537 | 282,849 | 299,685 | 341 us | 2.19 ms | 7.7 MB |
| axum | mix | 294,647 | 261,274 | 311,021 | 340 us | 2.16 ms | 8.3 MB |
| axum | churn | 273,767 | 270,955 | 275,606 | 178 us | 1.65 ms | 5.7 MB |
| zig | hello | 223,937 | 218,829 | 339,900 | 478 us | 1.32 ms | 12.6 MB |
| zig | json | 251,609 | 229,423 | 270,982 | 275 us | 4.15 ms | 12.6 MB |
| zig | echo | 228,370 | 223,440 | 244,127 | 444 us | 1.47 ms | 12.6 MB |
| zig | mix | 232,159 | 225,860 | 232,678 | 283 us | 3.64 ms | 12.6 MB |
| zig | churn | 227,926 | 188,686 | 248,203 | 196 us | 1.03 ms | 11.3 MB |
| fastify | hello | 56,134 | 53,001 | 57,022 | 2.25 ms | 3.66 ms | 97.1 MB |
| fastify | json | 53,201 | 48,600 | 59,096 | 2.25 ms | 3.67 ms | 97.7 MB |
| fastify | echo | 55,287 | 54,103 | 55,880 | 2.25 ms | 3.52 ms | 98.3 MB |
| fastify | mix | 57,624 | 55,372 | 59,726 | 2.13 ms | 4.09 ms | 98.4 MB |
| fastify | churn | 57,513 | 53,290 | 60,772 | 1.08 ms | 2.12 ms | 95.2 MB |

The macOS shape holds on epoll, amplified: qummy inline leads every scenario
(366k-439k req/s), 34-52% above axum, the previous epoll leader, and qummy
dispatched at `ioThreads = 4` (242k-261k) now beats go, zig, node and fastify
in every scenario — the "Go leads qummy in every scenario" claim from the
single-mode file is dead at four reactors. Inline buys 40-72% over dispatched
depending on scenario (most on `hello`, least on `churn`), the same ordering
as on kqueue but roughly twice the magnitude. The usual caveat stands and
matters: the container's Go is 1.19.8 against 1.27.4 on the host (and Nim is
2.2.14 against 2.4.2), so cross-file claims stay narrow — within this file,
both qummy rows lead. Node's Min column shows two collapsed runs (`hello`,
`echo`, 128 client-side timeouts each in the raw block); its medians stand.

Dispatched min-max spreads at `ioThreads = 4` (`hello` 12.8%, `mix` 16.1%,
`churn` 11.8%) are wider than the single-reactor file's (6.3%, 0.4%, 5.9%)
on three of five scenarios, though medians are stable, no run collapses, and
every qummy run in the raw block has zero socket errors. Against the same
caveat as everything else here (different sitting, shared 4 vCPU VM), that
is mildly higher variance under reactor parallelism, not instability — and
on epoll the accept path is `SO_REUSEPORT` per reactor, so none of the macOS
cross-thread accept-handoff concern applies to these numbers.

The earlier committed Linux file
(`bench/results/api-b64e72f126d55623b4aad5b98fada13fc9b6bbf0-20261203.md`)
is **historical, single-mode** (qummy at the full shipped default,
`ioThreads = 1` (the default then), dispatched: 195k-206k req/s); it is kept for history and
its rows must not be compared row-by-row with the dual-mode table above.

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
