# Benchmarks

Every table produced by `bench/run.sh` and `bench/run_api.sh` is saved under
`bench/results/` (`<commit>.md` and `api-<commit>-<date>.md` respectively)
alongside the commit, machine, toolchain, `wrk` command, socket errors,
and raw output (`bench/run.sh` files also carry per-run CPU usage). Quote
numbers with the file they came from:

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
req/s (with min-max range), median `p50`/`p99` latency, and peak RSS.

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

No fastify or axum numbers from `bench/run.sh` (the hello suite) have been
recorded on the 4-vCPU Linux container setup yet; the API-mix container
table below does carry both. Run `./bench/run_linux_container.sh` there and
quote the result file it writes; do not compare rows across machines.

Per-row configuration, so the table can be read as a ranking only where the
rows match. Every row serves plain HTTP/1.1 with keep-alive on and no TLS, and
no row pins cores; `wrk` shares the machine with the server.

| Server | Runtime | Concurrency model | Keep-alive | TLS | Logging | Cores pinned |
| --- | --- | --- | :---: | :---: | --- | :---: |
| qummy | Nim 2.4.2 (2.2.14 in the committed Linux container files) | IO reactor threads (`ioThreads`) + worker pool (`QUMMY_WORKERS`); the API-mix table also carries an inline row (handlers on the reactors) | ✓ | — | — | — |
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
  span 6,909-8,079 req/s across the nine committed result files (Go's rows reach 8,705), and Go leads
  qummy by 7.7-16.7% in every one of them (for example
  `bench/results/455499c69dc38f99a6126625e230f3467572e15c.md`,
  `bench/results/3f7247cfd3487845c95616ce5f6fa9c4eb9c5453.md`). That spread is
  structured, not scheduling noise; the "converge near 10,000 req/s" text
  older result files carry from the script's boilerplate is stale (the script
  has since been corrected).
- **Compare on equal footing:** only compare rows from the same hardware, Nim
  version, and `wrk` flags. A min-max spread wider than the gap between two
  servers means the difference is noise.
- **Alternating A/B for code changes:** there is no fixed req/s target across
  sittings. Gate hot-path changes with three alternating runs against a baseline
  commit in one sitting.
- **Watch client limits:** when `wrk` and the server share cores, check the
  `CPU, per server and per client` and `Socket errors:` blocks in the result
  file before reading high-concurrency rows (`-c4000` is also bounded by OS
  `somaxconn`, file descriptor caps, and ephemeral ports).

### Measurement practice

Two rules keep every performance claim in this repository checkable:

- **Code changes are measured with `bench/paired_ab.sh`, not cross-sitting
  comparisons.** The harness builds two commits, alternates them in one
  sitting, and reports the pair-delta median, which cancels the ±15%
  background-load swing of this host; a delta read across two sittings can
  be that swing, not the change. A claim like "+13% hello req/s" means the
  pair-delta median of a committed paired file, with the pair count and
  scenario named.
- **Every published performance number cites a committed artifact.** A
  CHANGELOG, README, or doc claim that quotes req/s, latency, or memory
  must name a file under `bench/results/` that contains the number. A
  measurement that was never committed may be described only as an
  uncommitted same-sitting observation, never quoted as a precise figure.

## API-mix suite (macOS)

> **Validity note (2026-12-03):** the five `api-*.md` files committed on the
> morning of this date (`5655eea`, `c7782fef`, `936c6ed`, `9e20959`,
> `b64e72f1`) were
> produced with a harness bug: wrk 4.x hands script arguments to
> `init(args)`, not a global `arg`, so the scenario selector in
> `bench/api_mix.lua` silently fell back to `hello` for every row. Their
> non-hello rows are invalid (every row measures the hello workload at the
> row's concurrency); they remain in `bench/results/` as history. The
> corrected files are
> `bench/results/api-0e8aaa801105d34c48d5c47ec5a854822b3c791d-20261203.md`
> (macOS, below) and the Linux container file cited in its own section;
> both were produced after the `SCENARIO` harness fix, and their raw blocks
> show the scenarios actually differ (echo transfers hundreds of MB/s, not
> ~10 MB/s).

`bench/run_api.sh` measures representative API traffic instead of the
26-byte hello-world alone: three endpoints (`GET /`, `GET /json`,
`POST /echo`) served byte-identically by `bench/servers/srv_api_qummy.nim`,
`srv_api_go.go`, `srv_api_node.js`, `srv_api_axum/` and `srv_api_zig/`,
driven through the five scenarios in `bench/api_mix.lua`. Every number below
is quoted from
`bench/results/api-0e8aaa801105d34c48d5c47ec5a854822b3c791d-20261203.md`
(Apple M2, Darwin arm64, Nim 2.4.2, Go 1.27.4, Node 26.14.0, Rust 1.100.1,
Zig 0.17.1); the fastify row was skipped because no `fastify` module
resolves from `bench/servers/` on that machine.

Qummy appears as two rows, the two canonical configurations:

- **`qummy (dispatched)`**: worker-pool handlers, blocking-safe. This run
  used `ioThreads = 4` (the `BENCH_QUMMY_IO=4` in the file's command row);
  the default at the time of the run was one reactor per core.
- **`qummy (inline)`**: `inlineHandler = true` with `ioThreads = 4`.
  Handlers run on the reactor threads, no dispatch handoff. Safe only for
  non-blocking handlers.

| Server | Scenario | Median req/s | Min | Max | p50 | p99 | Peak RSS |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| qummy (dispatched) | hello | 108,233 | 107,419 | 112,408 | 721 us | 12.91 ms | 16.9 MB |
| qummy (dispatched) | json | 110,632 | 81,504 | 111,630 | 723 us | 8.56 ms | 25.6 MB |
| qummy (dispatched) | echo | 83,712 | 82,110 | 86,066 | 0.90 ms | 42.87 ms | 64.6 MB |
| qummy (dispatched) | mix | 99,371 | 93,409 | 103,749 | 765 us | 20.10 ms | 26.5 MB |
| qummy (dispatched) | churn | 12,166 | 11,815 | 12,283 | 1.79 ms | 10.02 ms | 14.9 MB |
| qummy (inline) | hello | 131,807 | 131,563 | 133,289 | 555 us | 1.61 ms | 13.8 MB |
| qummy (inline) | json | 127,623 | 127,227 | 127,818 | 565 us | 2.07 ms | 15.0 MB |
| qummy (inline) | echo | 113,218 | 111,158 | 116,867 | 637 us | 2.51 ms | 15.6 MB |
| qummy (inline) | mix | 120,582 | 117,254 | 120,999 | 578 us | 1.73 ms | 15.4 MB |
| qummy (inline) | churn | 15,674 | 15,673 | 15,786 | 1.77 ms | 23.01 ms | 5.6 MB |
| go | hello | 112,348 | 112,104 | 114,097 | 693 us | 6.96 ms | 23.2 MB |
| go | json | 110,966 | 110,163 | 111,208 | 717 us | 7.11 ms | 22.4 MB |
| go | echo | 60,056 | 57,349 | 60,643 | 1.60 ms | 17.57 ms | 26.3 MB |
| go | mix | 93,723 | 87,027 | 95,132 | 0.89 ms | 8.73 ms | 25.6 MB |
| go | churn | 15,257 | 15,052 | 15,623 | 1.91 ms | 25.09 ms | 18.9 MB |
| node | hello | 56,361 | 54,446 | 58,581 | 2.17 ms | 15.71 ms | 79.9 MB |
| node | json | 57,215 | 57,110 | 57,594 | 2.22 ms | 4.39 ms | 89.4 MB |
| node | echo | 50,980 | 50,284 | 51,244 | 2.49 ms | 4.99 ms | 106.3 MB |
| node | mix | 55,510 | 51,426 | 56,425 | 2.28 ms | 4.50 ms | 91.7 MB |
| node | churn | 13,405 | 12,906 | 13,843 | 2.08 ms | 29.51 ms | 68.4 MB |
| axum | hello | 111,141 | 103,724 | 113,473 | 699 us | 9.20 ms | 8.2 MB |
| axum | json | 103,950 | 94,914 | 106,122 | 762 us | 14.06 ms | 8.4 MB |
| axum | echo | 86,562 | 59,384 | 99,571 | 830 us | 146.09 ms | 7.8 MB |
| axum | mix | 107,946 | 107,831 | 108,172 | 727 us | 11.88 ms | 8.1 MB |
| axum | churn | 15,097 | 15,028 | 15,097 | 1.67 ms | 33.35 ms | 3.4 MB |
| zig | hello | 104,007 | 100,337 | 106,286 | 0.99 ms | 11.83 ms | 4.2 MB |
| zig | json | 107,137 | 103,006 | 107,535 | 0.94 ms | 5.12 ms | 4.7 MB |
| zig | echo | 85,570 | 83,438 | 91,909 | 1.17 ms | 21.83 ms | 5.4 MB |
| zig | mix | 92,885 | 91,726 | 94,278 | 1.01 ms | 18.34 ms | 5.3 MB |
| zig | churn | 14,733 | 14,709 | 14,864 | 1.60 ms | 16.09 ms | 3.0 MB |

- **`hello`** (`GET /`, 26-byte body) is the syscall floor. Qummy inline
  (131.8k) leads everything by 17%; go (112.3k), axum (111.1k), qummy
  dispatched (108.2k) and zig (104.0k) sit within each other's spread;
  node trails at 56.4k.
- **`json`** (`GET /json`, a fixed 961-byte body) keeps the same order:
  inline 127.6k, then a four-way band: go 111.0k, dispatched 110.6k,
  zig 107.1k, axum 104.0k. Dispatched's Min of 81.5k is one collapsed
  run; the other two are 110.6k/111.6k, so the median stands.
- **`echo`** (`POST /echo` with a fixed 4 KiB body) is the first honest
  body-heavy measurement this suite has produced. The morning files'
  echo rows were hello. Every server drops against its own hello: go
  falls hardest (-47%, to 60.1k, its worst scenario), qummy dispatched
  -23% (83.7k), inline only -14% (113.2k, the row's leader). Dispatched
  beats go by 39% here; axum (86.6k) and zig (85.6k) edge dispatched on
  median but both show a collapsed run (axum Min 59.4k with a 146 ms p99,
  zig Min 83.4k).
- **`mix`** (counter-based 70/20/10 rotation) lands between its
  components, as it should: inline 120.6k, axum 107.9k, dispatched
  99.4k, go 93.7k, zig 92.9k, node 55.5k.
- **`churn`** (`GET /` with `Connection: close`, `-c64`) is real
  connection-per-request churn for the first time. The morning files'
  churn rows were keep-alive hello at `-c64`, which is why they read
  54-103k. Every server now lands in a narrow 12-16k band bounded by the
  host's connection-setup path (ephemeral-port recycling on loopback),
  not by server internals: inline 15.7k, go 15.3k, axum 15.1k, zig
  14.7k, node 13.4k, dispatched 12.2k. Read churn rows as a host ceiling
  check, not a server ranking.

Reading the two qummy rows against each other: inline buys 15-35% over
dispatched depending on the scenario (least on `json`, most on `echo`),
leads every scenario, and holds p99 under 2.6 ms on every keep-alive
scenario. The
dispatch handoff, not the reactor, is what the 4 KiB body stresses. Peak RSS now separates the configurations as much as the
runtimes: real bodies in flight push dispatched to 64.6 MB on echo (the
100-worker pool each holding a 4 KiB request), while inline stays at
15.6 MB; axum (3.4-8.4 MB) and zig (3.0-5.4 MB) remain the memory
leaders, node the outlier at 68-106 MB.

What the read-drain fix changed for echo cannot be read from any previous
file. Their echo rows were hello. The corrected file is the first valid
echo measurement; the fix's own same-sitting A/B (ioThreads=1, macOS:
+3.8% echo req/s, -6.7% echo p50, and 3 read events per 4 KiB request
down to 1) is recorded in the changelog's 0.11.1 entry. That A/B
predates the paired harness, so it had no committed file; a 2026-12-04
reproduction with `bench/paired_ab.sh` (0.11.0 binary vs main, echo,
8 pairs, ioThreads=1, macOS, under heavy background load) is committed
at `bench/results/paired-read-drain-echo.md`: +5.10% req/s pair-delta
median (-0.56..+21.61) and an echo p50 pair-delta median of about
-5.7%, the same direction and magnitude class as the shipped claim.

Method: each scenario starts the server fresh, discards a 2 s warmup run,
then takes the median of 3 measured runs of `wrk -t4 -c128 -d10s --latency`
(`-c64` for churn) with p50/p99 and peak RSS (200 ms `ps -o rss=` polling)
from the median run; the script curls every endpoint and asserts byte counts
before benchmarking a server. On macOS each churn run first waits for the
TIME_WAIT table to drain below 2,000 entries so every run starts with a
fresh ephemeral-port range. All runs were loopback on one Apple M2 under
macOS. These numbers are explicitly **not comparable** to the Linux
container table below: different kernel, different toolchain versions,
different `wrk` flags.

The five morning files
(`bench/results/api-5655eea946477ca5d46fc861523798e045ac1692-20261203.md`,
`bench/results/api-c7782fefa1f2b9b80f603d142dacc21f82956fa5-20261203.md`,
`bench/results/api-936c6ed3660a56d026a23e42e1df670b6d1b70f8-20261203.md`
and the Linux `api-9e20959…` and `api-b64e72f1…` files) are **historical**: their non-hello
rows measured the wrong workload (see the validity note above). Their
hello rows and within-row server comparisons stand, including the
cross-sitting variance lesson (go's hello median moved 93.4k → 77.9k on
the same host with no go code change). Do not compare rows across files.

### Reactor count: `ioThreads` 1 vs 4 (same-sitting, kqueue)

The 0.11.0 default change (one reactor per core) was justified in the
changelog and migration notes by a cross-sitting comparison (+17-33%
epoll, +4-15% kqueue at four reactors) that was never committed as a
result file. The same-sitting measurement is now committed:
`bench/results/paired-iothreads-hello.md` runs one
`srv_api_qummy.nim` binary (dispatched mode) with `QUMMY_IO_THREADS=1`
against `QUMMY_IO_THREADS=4` under `bench/paired_ab.sh` (hello scenario
from `bench/api_mix.lua`, `wrk -t4 -c128 -d10s`, 6 pairs, order
alternating), Apple M2 on 2026-12-04 under background load (loadavg
~12 at end):

| ioThreads | Median req/s | pair-Δ vs io=1 (min..max) | Peak RSS |
| ---: | ---: | ---: | ---: |
| 1 | 78,672 | — | 17.3 MB |
| 4 | 106,305 | +36.2% (+25.9..+38.7) | 18.3 MB |

The fresh same-sitting kqueue figure (+36.2%) sits well above the
shipped +4-15% kqueue range: that range was assembled across sittings,
which this document's own reading rules forbid comparing, and it
understated the reactor effect. The 0.11.0 changelog entry is a
historical record and stays as shipped; quote the committed file for
the same-sitting number. There is still no committed epoll measurement
of this comparison, so the +17-33% epoll figure remains unverified.

### Worker lanes: 0.11.2 vs 0.11.1 (paired, kqueue)

The 0.11.2 changelog's headline number (worker lanes: hello +13.3% and mix
+16.0% pair-delta median on the Linux epoll container, hello −0.6% on macOS)
was recorded without committed result files. The macOS leg is now committed:
`srv_api_qummy.nim` built at tag 0.11.1 (pre-lanes, single global task queue)
against the same source built at tag 0.11.2, `QUMMY_IO_THREADS=8
QUMMY_WORKERS=32` (the configuration the changelog's macOS figure names),
hello and mix scenarios from `bench/api_mix.lua`, `wrk -t4 -c128 -d10s`,
6 pairs each, Apple M2 on 2026-12-04. One caveat on what this measures:
0.11.2 shipped the work-stealing restore in the same tag as the lanes, so
the comparison is **lanes plus the stealing fix vs pre-lanes**, not lanes
alone. Both runs started at loadavg < 4:

| Scenario | 0.11.1 median req/s | 0.11.2 median req/s | pair-Δ median (min..max) | Peak RSS (A / B) | File |
| --- | ---: | ---: | --- | --- | --- |
| hello | 102,660 | 104,123 | +1.19% (−2.27..+14.42) | 11.8 / 11.8 MB | `bench/results/paired-lanes-hello.md` |
| mix | 97,738 | 96,093 | −0.82% (−10.33..+7.05) | 13.9 / 13.9 MB | `bench/results/paired-lanes-mix.md` |

The paired run of tag 0.11.2 against the 0.12.0 pre-release tree
(`paired-bb86136b3c2ba2468111d74c23db1041242f3c73-20261204-29082.md`, hello,
pair-delta median -1.96% with a spread straddling zero) is the no-regression
evidence for the 0.12.0 correctness wave.

Both spreads straddle zero, so on this host the honest reading is the
changelog's own macOS reading: lanes are throughput-neutral on kqueue at
this configuration (its hello −0.6% sits inside both spreads), while the
committed Linux container figures (+13.3% hello, +16.0% mix) remain the
only evidence for a positive effect and still have no committed artifact.
Every pair passed the curl byte-checks and no run reported non-2xx
responses.

### API-mix suite (Linux container)

These numbers come from a docker VM (linux/aarch64, 4 vCPU / 8 GB) on the
same Apple M2, with `wrk` and the server sharing those 4 vCPUs, so they are
**not comparable** to the macOS host table above or to bare-metal Linux; only
same-file, same-run comparisons are valid. Every number below is quoted from
`bench/results/api-18a4ee1e9f6c358491749b54d1fb0159c937c9f2-20261203.md`
(Debian bookworm, kernel 6.8, epoll; Nim 2.2.14, Go 1.19.8, Node 18.20.4,
Rust 1.100.1, Zig 0.17.1, wrk 4.1.0: the container toolchains, not the
host's), run via `BENCH_SUITE=api BENCH_QUMMY_MODE=both BENCH_QUMMY_IO=4
./bench/run_linux_container.sh` after the `SCENARIO` harness fix; like the
macOS file, its raw block shows the scenarios genuinely differ (dispatched
echo transfers 845 MB/s against hello's 32 MB/s). As in the macOS table,
qummy runs as two rows, `qummy (dispatched)` (worker-pool handlers,
blocking-safe) and `qummy (inline)` (`inlineHandler = true`), both with
`ioThreads = 4`, matching the VM's 4 vCPUs (also the per-core default on
this VM).

| Server | Scenario | Median req/s | Min | Max | p50 | p99 | Peak RSS |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| qummy (dispatched) | hello | 269,107 | 267,213 | 276,430 | 408 us | 7.29 ms | 11.8 MB |
| qummy (dispatched) | json | 277,884 | 269,591 | 280,200 | 403 us | 2.78 ms | 21.4 MB |
| qummy (dispatched) | echo | 209,535 | 199,282 | 209,694 | 529 us | 9.44 ms | 62.2 MB |
| qummy (dispatched) | mix | 260,525 | 249,795 | 268,118 | 425 us | 3.47 ms | 21.2 MB |
| qummy (dispatched) | churn | 70,630 | 70,217 | 71,762 | 400 us | 4.12 ms | 12.5 MB |
| qummy (inline) | hello | 481,793 | 441,575 | 485,008 | 113 us | 3.96 ms | 8.4 MB |
| qummy (inline) | json | 457,354 | 434,196 | 461,140 | 121 us | 4.75 ms | 8.4 MB |
| qummy (inline) | echo | 319,136 | 303,698 | 329,146 | 122 us | 7.79 ms | 9.1 MB |
| qummy (inline) | mix | 434,361 | 432,130 | 436,838 | 122 us | 4.99 ms | 8.8 MB |
| qummy (inline) | churn | 115,000 | 99,929 | 115,839 | 262 us | 4.61 ms | 9.2 MB |
| go | hello | 245,100 | 244,816 | 246,146 | 420 us | 5.77 ms | 14.5 MB |
| go | json | 228,291 | 223,631 | 228,442 | 448 us | 9.56 ms | 13.9 MB |
| go | echo | 91,455 | 90,963 | 92,008 | 1.48 ms | 11.21 ms | 15.2 MB |
| go | mix | 179,639 | 175,016 | 187,411 | 603 us | 9.42 ms | 14.2 MB |
| go | churn | 75,313 | 74,606 | 78,467 | 581 us | 10.38 ms | 13.2 MB |
| node | hello | 62,385 | 61,674 | 62,554 | 1.97 ms | 10.66 ms | 88.0 MB |
| node | json | 60,995 | 59,540 | 61,169 | 2.00 ms | 15.84 ms | 87.6 MB |
| node | echo | 41,394 | 41,372 | 41,957 | 2.91 ms | 13.93 ms | 108.6 MB |
| node | mix | 59,669 | 57,580 | 59,942 | 2.05 ms | 14.66 ms | 90.0 MB |
| node | churn | 17,648 | 17,201 | 18,098 | 2.32 ms | 25.98 ms | 100.0 MB |
| axum | hello | 333,668 | 286,681 | 336,716 | 289 us | 5.86 ms | 8.5 MB |
| axum | json | 337,018 | 299,654 | 343,011 | 286 us | 5.52 ms | 9.4 MB |
| axum | echo | 302,922 | 287,964 | 317,067 | 288 us | 5.43 ms | 7.7 MB |
| axum | mix | 344,191 | 337,240 | 352,681 | 275 us | 3.13 ms | 8.4 MB |
| axum | churn | 97,952 | 96,029 | 97,966 | 481 us | 3.37 ms | 3.6 MB |
| zig | hello | 134,555 | 69,903 | 259,810 | 592 us | 50.97 ms | 12.6 MB |
| zig | json | 307,115 | 165,928 | 335,735 | 214 us | 11.17 ms | 12.6 MB |
| zig | echo | 259,507 | 252,562 | 260,027 | 392 us | 3.75 ms | 13.4 MB |
| zig | mix | 312,436 | 312,240 | 316,432 | 248 us | 5.10 ms | 13.2 MB |
| zig | churn | 99,755 | 95,169 | 101,946 | 212 us | 10.41 ms | 11.3 MB |
| fastify | hello | 56,844 | 54,265 | 57,033 | 2.12 ms | 17.91 ms | 97.1 MB |
| fastify | json | 55,967 | 55,019 | 58,171 | 2.16 ms | 14.64 ms | 98.6 MB |
| fastify | echo | 45,675 | 45,648 | 46,068 | 2.67 ms | 11.00 ms | 115.6 MB |
| fastify | mix | 55,220 | 55,121 | 56,122 | 2.20 ms | 13.52 ms | 100.5 MB |
| fastify | churn | 17,943 | 17,732 | 17,946 | 2.27 ms | 17.92 ms | 120.2 MB |

Qummy inline leads every scenario on epoll (115k-482k), 5-44% above axum,
the runner-up in every keep-alive scenario; the lead is smallest on body-heavy `echo`
(319.1k vs 302.9k) and largest on `hello`. Qummy dispatched (209k-278k on
keep-alive scenarios) beats go in every scenario except `churn` (70.6k vs
75.3k). On real bodies the margin is largest: echo 209.5k against go's
91.5k, because go drops -63% from its own hello while dispatched drops
-22%. Real churn works on Linux loopback without the macOS settle
(`tcp_tw_reuse` handles the tuple recycling): inline 115.0k, zig 99.8k,
axum 98.0k, go 75.3k, dispatched 70.6k, with node and fastify an order of
magnitude behind at ~18k. Zig's `hello` row is unstable (Min 69.9k, Max
259.8k: the spread is wider than most inter-server gaps, so read that
row's median with care); its other scenarios are tight. The container
caveats stand: Go here is 1.19.8 against 1.27.4 on the host, Nim 2.2.14
against 2.4.2, and `wrk` shares the VM's 4 vCPUs with every server.

Peak RSS tells the same story as on macOS, amplified by epoll's higher
request rates: real 4 KiB bodies in flight push dispatched to 62.2 MB on
echo (the 100-worker pool each holding a request) while inline stays at
9.1 MB; axum peaks at 9.4 MB, zig at 13.4 MB, go at 15.2 MB, and node and
fastify at 88-120 MB.

The morning's Linux files
(`bench/results/api-9e20959c1ef28a0d18b802056d13fd18682521cc-20261203.md`
and `bench/results/api-b64e72f126d55623b4aad5b98fada13fc9b6bbf0-20261203.md`)
are **historical**: like the macOS morning files, every scenario row in
them measured the hello workload (see the validity note in the macOS
section), so their non-hello rows, including the "mix at -8.7% of go"
reading quoted from them elsewhere, do not describe the scenarios they
name. They are kept for history; do not compare their rows with the
corrected table above.

## Building for performance

The house benchmark build is `nim c -d:release --undef:useMalloc --mm:orc
--threads:on`. Four candidate flag sets were measured against it on
`bench/servers/srv_api_qummy.nim` (dispatched mode, `QUMMY_WORKERS=32`,
scenarios `hello` and `echo` from `bench/api_mix.lua`, `wrk -t4 -c128 -d10s`)
with `bench/paired_ab.sh`: the two builds alternate within every pair, so the
per-pair delta cancels the ±15% background-load swing of this host. Every
candidate passed the curl byte-checks (26-byte `/`, 961-byte `/json`, 4 KiB
`/echo` round-trip) before benching. Pair-delta medians (B vs baseline;
`danger`/`lto` pooled over 12 pairs, `arc`/`size` over 6):

| Variant | Flags vs baseline | hello pair-Δ (min..max) | echo pair-Δ (min..max) |
| --- | --- | ---: | ---: |
| `-d:danger` | `-d:danger` for `-d:release` | +0.8% (-5.4..+11.5) | +2.4% (-0.5..+15.2) |
| LTO | + `--passC:-flto --passL:-flto` | +1.5% (-6.6..+5.8) | +1.2% (-1.1..+5.8) |
| ARC | `--mm:arc` for `--mm:orc` | -0.3% (-2.8..+2.8) | +1.4% (-9.2..+13.3) |
| size (control) | + `--opt:size` | -4.1% (-8.7..+18.8) | -0.2% (-3.1..+2.0) |

No variant clears the +5%-on-both-scenarios bar, and the `--opt:size` control
lands negative as expected, so the method does detect direction. **The house
flags are already right; build servers with the baseline set above.** The
small positive `danger`/LTO medians (1-2.4%) are within what this noisy
kqueue host can resolve; if a future variant does win, re-verify on a quiet
machine before changing the standard. Per-cell data:
`bench/results/paired-o5-{danger,lto,arc,size}-{hello,echo}*.md`.

## Worker count: throughput vs memory

`serverConfig.workerThreads` defaults to `max(countProcessors() * 10, 1)`
(80 on this 8-core M2). A lower default was proposed because fewer workers
are faster and smaller for non-blocking load; the blocking side was measured
before deciding. Paired A/B (`bench/paired_ab.sh`, 6 pairs per cell, order
alternating per pair; hello = plain `GET /` at `-t4 -c128`, sleep10 =
`-d:sleep10` 10 ms blocking handler at `-t10 -c100`, both on
`bench/servers/srv_qummy.nim`, Apple M2, kqueue host with background load):

| Workers | hello pair-Δ vs w80 | sleep10 pair-Δ vs w80 | Peak RSS hello | Peak RSS sleep10 |
| ---: | ---: | ---: | ---: | ---: |
| 80 (default) | n/a (76.9k req/s) | n/a (6.7k req/s) | 16.4 MB | 15.2 MB |
| 64 | +2.6% (0.8..3.1) | -20.0% (-20.4..-19.5) | 14.4 MB | 13.5 MB |
| 32 | +6.1% (4.7..7.9) | -60.0% (-63.8..-60.0) | 10.5 MB | 9.8 MB |

The tradeoff is real and workload-dependent: for non-blocking handlers, 32
workers are ~6% faster and ~6 MB smaller; for blocking handlers, throughput
is capped at roughly `workers / handler-latency` (32 workers × 100 req/s per
worker = the measured 2.7k, -60%), so the same setting collapses blocking
capacity. **The default stays `countProcessors() * 10`: it is sized for the
blocking case, which is the case that cannot be fixed after the fact**.
Non-blocking deployments should set `workerThreads` explicitly (32 here) and
collect the ~6% and the memory. Per-cell data:
`bench/results/paired-o7-{hello,sleep10}-w80-w{32,64}*.md` (the first
sleep10 w64 attempt has one collapsed w80 run, a 10 s wrk run that took
9.1 min under host load, and is superseded by the `-x` rerun).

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
around ~250k req/s and pushes p99 to 12-35 ms). Leave `-d:useMalloc` off to use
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
