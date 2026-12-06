# Changelog

Notable changes to Qummy, newest first. Qummy versions do not track upstream
Mummy version numbers after the fork; the tag in this repository is the
release.

## 0.13.0 - 2026-12-06

Architectural cleanup, handle encapsulation, error-taxonomy unification, and
API quality improvements. Contains targeted breaking changes documented with
exact upgrade recipes in [MIGRATING.md](MIGRATING.md#012x-to-0130).

### Breaking changes

- **`ServerObj` nests `config: ServerConfig` and drops dead fields:** the 21
  duplicated configuration fields moved under `server.config`, and five unused
  legacy fields (`taskQueue`, `taskQueueLock`, `taskQueueCond`,
  `waitingWorkers`, `destroyCalled`) were removed.
- **Internal handle fields hidden:** internal runtime state on `ServerObj`,
  `RequestObj`, `ResponseStream`, and `WebSocket` moved behind unexported
  sub-objects unreachable via `import qummy`. Curated data fields, `metrics()`,
  and accessors stay public.
- **Unified `QummyError` taxonomy and explicit `{.raises.}` pragmas:**
  `Router.mount` / `RouteGroup.mount` and `bodyLimitMiddleware` now raise
  `QummyError` instead of `ValueError`; `compressBody` wraps `ZippyError` in
  `QummyError`; `waitUntilReady`, router registration procs, and metric getters
  declare explicit `{.raises.}` pragmas.
- **Write-only `ReactorObj.activeStreams` removed:** collapsed into
  `activeStreamSerials` inside `qummy/stream_registry`.
- **`qummy/static_files` no longer re-exports `std/times`:** callers using
  `times` symbols import `std/times` directly.

### Added

- **`newInlineServer`:** explicit, greppable constructor for inline mode
  (`config.inlineHandler = true`, defaulting `workerThreads = 0` when
  `websocketHandler == nil`).
- **`FileLogger.logHandler(minLevel = DebugLevel)`:** returns a `LogHandler`
  closure so `FileLogger` plugs directly into `newServer` without a manual
  wrapper proc.
- **`ServerConfig.compressionThreshold`:** configures the minimum body length
  for automatic gzip/deflate compression (default `2048`; `0` disables).
- **Consistent aliases and container accessors:** `request.isResponded()`,
  `limiter.close()` on `RateLimiter`, `RequestLocals.items`, and `PathParams`
  `len`/`items`/`clear`.
- **Inline stream `maxQueuedBytes` cap and `Request` generation guard:**
  `qummy/stream_registry` enforces per-connection stream byte limits in inline
  mode and rejects retained `Request` copies past handler return.
- **Internal `Request` delivery port (`DeliverResponseProc`):** enables
  socket-free unit testing of `respond*`, routers, and middlewares
  (`tests/test_delivery_port.nim`).
- **Concurrency spec and CI lints:** `docs/CONCURRENCY.md`, single-sourced
  20-leg `tests/tsan_suite.sh`, `tests/port_lint.py`, `tests/docs_lint.py`,
  `tests/lock_order_lint.py`, `tests/commit_lint.sh`, and exact baseline
  waivers plus re-export resolution in `tests/api_surface_gate.py`.

### Changed

- **Duplicate response calls log at `ErrorLevel`:** duplicate `respond()`,
  `respondFile()`, `startStream()`, and `upgradeToWebSocket()` calls now log
  at `ErrorLevel` instead of `InfoLevel`.
- **`Middleware` and `RequestErrorHandler` relocated:** moved from
  `qummy/routers` to `qummy/server_types` and re-exported from both `qummy`
  and `qummy/routers` (source-compatible). `qummy/middlewares` and
  `qummy/ratelimit` no longer import `qummy/routers`, and `qummy/routers` and
  `qummy/multipart` no longer import the root facade.
- **Deprecated symbols (scheduled for removal in 0.14.0):** `serverConfig()`,
  `request.responded()`, `RateLimiter.destroy()`, and `PathParams` `toBase`
  converters.
- **`sendEvent` / `sendComment` take `sink string`.**
- **Internal decomposition:** server lifecycle machinery evicted from
  `src/qummy.nim` (632 to 499 lines) into `src/qummy/lifecycle.nim`;
  `reactor.loopForever` and `http_conn.parseRequests` split into driver-aligned
  inline helpers (`quality_gate.py` duplication down to 0.00%).

## 0.12.0 - 2026-12-04

Zero breaking API changes. Remediation of the 2026-12-04 audit
(`docs/audits/`): concurrency shutdown semantics, log-escaping hardening,
graceful signal handling, and gates that now gate.

### Added

- **SIGTERM/SIGHUP graceful shutdown (POSIX):** `serve` installs handlers
  that run the full `close()` drain when a supervisor stops the process,
  instead of the default hard terminate. In-flight requests complete within
  `shutdownDrainTimeout`. See `docs/RUNBOOK.md` for the operations story.
- **`docs/RUNBOOK.md`:** sizing a deployment (file descriptors, memory,
  threads), the two canonical configurations, signal behavior, and the
  observability known-gaps list.

### Fixed

- **No handler dispatch after shutdown deadline:** a worker could pop and
  run a queued task after the drain deadline had expired, contradicting the
  documented `close()` contract; leftover tasks are now freed unrun.
- **JSON log escaping:** the JSON access-log and FileLogger escapers now
  escape C1 controls (U+0080-U+009F) and DEL like the text format does; a
  percent-encoded CSI sequence can no longer reach a JSON log line raw.
- **Read-drain memory bound:** the read loop stops draining a connection
  once its unparsed bytes exceed `maxHeadersLen`, so header-flooding peers
  hold ~2 x maxHeadersLen each instead of ~2 MiB.
- **Steal-poll efficiency:** idle workers gate their cross-lane scan on a
  global enqueue epoch instead of scanning every 25 ms (measured: 157k to 0
  foreign-lane lock attempts per 10 s idle at 64 workers); the scan-coverage
  bug this exposed (every second scan probed nothing at two lanes) is fixed,
  and lane condvars now use a monotonic clock where the platform allows.
- **Pipelined fairness across connections:** buffered pipelined requests
  were parsed newest-first with a 16-per-pass cap, so with 17 or more
  backlogged connections the oldest was never reached and its connection
  closed on the header timeout with legal requests unanswered. Entries are
  now taken oldest-first, and stale entries no longer spend the per-pass
  budget.
- **Malformed multipart answers 400, not 500:** structural multipart errors
  (truncated body, bad boundary framing, bad Content-Disposition, wrong
  Content-Type) raised plain `QummyError` and became a 500 with a
  stack-trace log counted in `responses5xxTotal`; they now raise
  `BadRequestError` (still a `QummyError`, so existing catches keep working)
  and get the quiet 400 the bounds errors already had.
- **Shutdown and close deadlines run on the monotonic clock:** the drain
  deadline, both WebSocket close-dance deadlines, the awaiting-dispatch
  retry window, and the gone-event retention were stamped with wall-clock
  time; a backward NTP step during `close()` could stall the drain past
  `shutdownDrainTimeout` into a SIGKILL, and a forward step closed every
  in-flight close dance at once.
- **HTTP streaming is byte-bounded per connection:** a handler pumping
  `writeChunk` to a client that reads a byte at a time grew the send queue
  until OOM with no metric covering it. Chunk bytes now count against the
  connection's `maxQueuedBytes` exactly like WebSocket frames; past the cap
  the write is refused (`writeChunk` returns false) and the connection
  closes once queued bytes flush, counted in `slowConsumersClosedTotal`.
  Stream liveness is keyed by a per-stream serial, so a stream retained from
  one request can never touch a later stream on the same keep-alive
  connection, and a refused chunk never leaks counted bytes.
- **A `ResponseStream` retained past the handler's return is inert:** its
  `finish` read response state out of a pooled request slot (stamping
  whatever request reused it), and in inline mode it could drive response
  bytes through a stale connection entry. The handler-scoped lifetime is now
  documented on `ResponseStream` and `RequestHandler` and enforced through
  the shared stream registry in both worker and inline modes.

- **Idle workers back off the steal poll instead of waking every 25 ms:** a
  worker whose lane stays empty while the global enqueue epoch is unchanged
  doubles its poll timeout toward a 250 ms ceiling; any enqueue bumps the
  epoch and resets the poll, so steal latency under load stays at 25 ms and
  only a server that has been quiet pays up to 250 ms on the first request
  after idle.
- **The accept path backs off under fd exhaustion instead of spinning:** a
  failing accept (EMFILE/ENFILE) deregisters the listener for 100 ms and
  probes on expiry, with each failure counted; previously every reactor
  retried the failing accept on every pass, pinning a core per reactor for
  as long as the descriptor table stayed full. The server recovers on its
  own once descriptors free up.
- **`serveUnix` runs the SIGTERM/SIGHUP graceful drain:** the unix-socket
  entry point installs the same signal watch as `serve`, so a supervisor
  stopping a unix-socket deployment gets the full `close()` drain and the
  owned socket file is removed on the way out.
- **The shutdown signal watch is stopped before the server is destroyed:** a
  signal landing between reactor teardown and the deferred watch stop called
  `close()` on freed memory; the watch is now stopped and joined first, and
  the `Server` doc states the handle is invalid once `close` or `serve`
  returns. One SIGTERM closes every watching server in the process.
- **Send and receive syscall lengths clamp at `cint.high`:** a buffer past
  2 GiB wrapped the `.cint` length conversion negative, failing the syscall
  and closing the connection mid-response; lengths now go out in `cint.high`
  steps.
- **IPv4-mapped trusted-proxy CIDRs match their IPv4 range:**
  `::ffff:10.0.0.0/8` built an IPv6 block no normalized peer could ever
  match, silently disabling X-Forwarded-For trust, per-client rate limiting,
  and per-peer caps for that spelling. A mapped literal with prefix 0..32
  now means the IPv4 prefix directly; the meaningless 33..95 range raises
  `ValueError` at startup.
- **The `RouteGroup` lifetime contract is defined and enforced:** a group
  borrows its Router and is valid only inside the `group` body; a detached
  or default-constructed group raises a defined error instead of
  dereferencing a dangling Router pointer.

### Changed

- **Hot counters padded to one cache line each:** eight `ServerObj` counters
  shared a single 64-byte line and the reactor wakeup flags sat in adjacent
  bytes, so every request ping-ponged them across cores. Each hot counter
  and wakeup flag now has its own 128-byte slot (Apple M-series line width),
  grouped by writer; field names and types are unchanged.
- **JSON log lines emit C0 controls as canonical `\u00XX`:** the
  access-log and FileLogger escapers share one `log_escape` leaf and write
  `\u000a` where FileLogger previously wrote `\n` (likewise `\b \f \r
  \t`). Both forms decode to the same string, so JSON consumers are
  unaffected; only byte-level comparisons of log output see a difference.
- **One IMF-fixdate formatter:** the `Date` and `Last-Modified` header
  formatters share one core; `Last-Modified` years are now always four
  digits, as RFC 9110 requires.

### Changed (CI and gates)

- **api-surface gate hardened and required-ready:** comma-grouped exported
  fields (26 of 87 `ServerObj` fields were invisible), generic and
  pragma-annotated headers, and macro exports are now parsed; adding
  `{.deprecated.}` is reported as non-breaking per the compatibility policy;
  the gate runs on every PR. Coverage gate gains `workers.nim` and
  `reactor.nim` with measured per-module floors, and runs on main and
  release branches.
- **TSan in CI** now covers the lane, stealing, sleep, queue-bound, and
  multi-reactor tests.
- **Soak workflow** gains an ioThreads=4 matrix leg with a calibrated fd
  limit, and both legs run on schedule and on dispatch.
- **bsd-check** triggers on any `src/**` change.
- **SECURITY.md is gated at tag time:** the release verify job checks its
  `nimble install qummy@<version>` upgrade pin and its supported-minor line
  against the tag, using the same anchored pattern as the README pin, and
  the RELEASING pre-flight names the file.
- **api-surface gate parses indented `type` sections:** a ptr-alias export
  inside a `when` block (the `shutdown_signals` shape) now classifies as an
  alias instead of tripping the fail-closed net, so the gate exits clean on
  the 0.12.0 line. The workflow header no longer claims the required-check
  promotion happened: the check is required-ready as of 2026-12-04, and the
  branch-protection flip is a recorded manual release step with a read-back
  verification.

## 0.11.2 - 2026-12-03

Zero breaking API changes. Dispatched-mode throughput, CI resilience, and
measured performance guidance.

### Changed

- **Per-reactor worker lanes with work stealing.** The single global task
  queue is now one lane per reactor (`min(ioThreads, workerThreads)`
  lanes): a reactor enqueues parsed requests into its own lane's
  lock+condvar queue, so on the common path a request's cache lines travel
  reactor-core → its lane's worker cores and back instead of contending on
  one pool-wide queue. Blocking capacity stays global: a worker that finds
  its own lane empty steals from the other lanes before sleeping, and idle
  workers re-poll on a bounded 25 ms condvar timeout, so a request never
  waits behind another lane's busy (e.g. sleeping) workers. That restores
  the sleep10-class guarantee of the old global pool; the first lanes cut
  failed `tests/test_sleep.nim` on 4-core CI runners. The
  `maxQueuedTasks` bound stays global and exact (one compare-exchange
  reserves each batch's slots on the shared `queuedTasks` counter), so the
  503 shed path and its counters behave as before, and shutdown wakes and
  drains every lane. Handlers still run on worker threads, one in-flight
  request per connection. Paired interleaved A/B vs 0.11.1 (10 s runs,
  dispatched, c128): Linux epoll container (4 vCPU, ioThreads=4, default
  workers) hello +13.3% and mix +16.0% pair-delta median (8 pairs each,
  every pair positive); macOS kqueue (M2, ioThreads=8, 32 workers) hello
  −0.6% median; ioThreads=1 control −0.1% median. Regression coverage in
  `tests/test_worker_lanes.nim` (lane distribution across reactors, global
  shed bound with lanes) and `tests/test_sleep.nim` (blocking capacity is
  fungible across lanes).

## 0.11.1 - 2026-12-03

Zero breaking API changes. Read-path fix and corrected benchmark data.

### Added

- **CI:** `macos-retry.yml` re-runs a macOS workflow run automatically when
  the hosted scheduler cancels it with zero steps executed (runner never
  acquired: a fixed ~15-minute platform timeout, actions/runner#4833),
  bounded to two attempts. Cancellations that executed steps are left
  alone.
- **Benchmarks:** `bench/paired_ab.sh`, a paired interleaved A/B harness
  for noisy hosts, with committed flag-ladder and worker-count studies.
  `docs/benchmarks.md` gains "Building for performance" (the house flags
  already win; danger/LTO/arc are within 1-2.4%) and "Worker count:
  throughput vs memory" (w=32 is +6% and 6 MB smaller for non-blocking
  load but -60% for blocking sleep-class load, so the
  `countProcessors() * 10` default stays; set `workerThreads` per workload
  class).

### Fixed

- **Read-drain: one event-loop pass per readiness event.** The reactor's
  Read handler now drains all pending bytes per readiness event (bounded
  by a 1 MiB per-event fairness cap, stopping on a short read) instead of
  one 4087-byte recv per pass, growing the buffer as needed. Multi-buffer
  request bodies previously took one extra event-loop pass per buffer (a
  4 KiB POST needed three passes), visible as elevated echo latency at
  low reactor counts. Same-sitting A/B (ioThreads=1, macOS): +3.8% echo
  req/s, -6.7% echo p50; 4 KiB requests now complete in one read event.
  Regression coverage in `tests/test_read_drain.nim`.
- **Bench harness scenario selection.** wrk 4.x hands script arguments to
  an `init(args)` callback, not a global `arg`, so `bench/api_mix.lua`
  silently ran the hello workload for every scenario; `bench/run_api.sh`
  now exports `SCENARIO`, which the script reads as a fallback. Churn
  runs additionally wait for the macOS TIME_WAIT table to drain (real
  `Connection: close` churn exhausts the ephemeral-port range between
  back-to-back runs). The corrected result files
  (`bench/results/api-0e8aaa80…-20261203.md` for macOS and
  `bench/results/api-18a4ee1e…-20261203.md` for the Linux container)
  replace the invalid 2026-12-03 scenario rows; the morning files remain
  as history with only their hello rows valid.

## 0.11.0 - 2026-12-03

One default-behavior change (multi-reactor by default, migration note in
MIGRATING.md) and a new cross-language benchmark suite. Zero breaking API
changes.

### Changed

- **Default `ioThreads` is now one reactor per core** (`max(countProcessors(), 1)`,
  previously `1`). On the API-mix suite the default dispatched mode gains
  17-33% on epoll and 4-15% on kqueue at four reactors (cross-sitting
  comparison; `docs/benchmarks.md` has the files and caveats), and the
  inline mode gains more. `SO_REUSEPORT` keeps the Linux accept path
  kernel-balanced. Set `ioThreads = 1` to restore
  the previous single-reactor behavior. Each reactor costs about three file
  descriptors at startup (selector plus wakeup pipe), so deployments with a
  tight `ulimit -n` must size `ioThreads` explicitly; startup fails fast with
  `Too many open files` otherwise.

### Added

- **API-mix benchmark suite** (`bench/run_api.sh`): five scenarios (hello,
  1 KiB json, 4 KiB echo POST, weighted mix, connection churn) across qummy
  in both canonical configurations, go, node, axum, zig and fastify, with
  median-of-3 statistics, latency percentiles and peak RSS. Committed
  result files for macOS (kqueue) and the Linux container (epoll);
  `BENCH_SUITE=api bench/run_linux_container.sh` reproduces the Linux run.
  Known issue in the committed 2026-12-03 files: a harness bug (wrk 4.x
  passes script arguments to `init(args)`, not a global `arg`) made every
  scenario row measure the hello workload at that row's concurrency, so
  only the hello rows and the relative server comparisons within a row are
  valid; the fix and corrected files follow in a patch release. The
  `ioThreads` figures above rest on hello rows and stand.

### Fixed

- **API-surface gate classification:** default-value-only signature changes
  are reported as non-breaking (per the compatibility policy) instead of
  failing the gate; structural changes still fail.

## 0.10.1 - 2026-12-02

Zero breaking API changes. Audit remediation: version truth, release gates,
platform evidence, and documentation corrections from the 2026-12-02
full-package audit.

### Added

- **`qummyVersion` (`qummy/metrics`):** the library version as a single
  exported constant. `prometheusMetrics` now labels its build-info gauge from
  it instead of a hand-edited literal, and the release workflow compares it
  against the tag, so a stale version string fails a test or the pre-flight
  instead of shipping.
- **Release gates:** `release.yml` now refuses a tag whose README install
  pin, CHANGELOG heading, metrics version constant, or gh-pages reference
  rebuild does not match it.
- **CI:** the musl job runs six suites instead of one (overlapping-recv,
  HTTP, router, helpers, middlewares, cookies); new non-required workflows
  `bsd-check.yml` (FreeBSD cross-compile gate), `api-surface.yml`
  (export-surface diff plus requirements lint on PRs), and `dep-drift.yml`
  (weekly dependency drift watcher).
- **Docs:** compatibility policy in `MIGRATING.md`, requirements registry in
  `docs/REQUIREMENTS.md`, upstream triage in `docs/UPSTREAM.md`, dependency
  inventory in `docs/DEPENDENCIES.md`, supported-platform table in the
  README, DCO sign-off in `CONTRIBUTING.md`, and `CODE_OF_CONDUCT.md`.

### Fixed

- **Documentation accuracy:** the README no longer claims NOTICE records
  every post-fork change; `MIGRATING.md` attributes the `openat` containment
  walk to 0.9.1 (not 0.9.2) and names the 0.9.2 `413` change as the reason
  to move; `docs/benchmarks.md` replaces the VmHWM claim with the RSS
  measurement the tooling actually performs and labels `sleep10` a
  regression net; `SECURITY.md` dates its review and states the BSD
  evidence level.

## 0.10.0 - 2026-12-02

Zero breaking API changes and zero new runtime dependencies. Cross-language
quick wins: production middleware and probes, precompressed static assets,
typed request helpers, composable sub-routers, and broader platform proof.

### Added

- **`accessLogMiddleware` (`qummy/middlewares`):** text or JSON access logs
  with monotonic latency, status, client IP, and request ID. Query strings
  and User-Agent are off by default; paths, IDs, and User-Agent are escaped
  against CR/LF log forging and C1 terminal escapes; exceptions raised before
  the response commits are still logged.
- **`bodyLimitMiddleware` (`qummy/middlewares`):** per-route 413 ceiling on
  top of the global `serverConfig(maxBodyLen)` socket-level bound; negative
  limits raise `ValueError` at construction.
- **Health and readiness probes (`qummy/health`):** `healthHandler` and
  `readinessHandler` (liveness/readiness are path-agnostic; mount at
  `/healthz` and `/readyz`), plus `server.isDraining()` backed by a lock-free
  atomic set before the shutdown drain wait. Readiness answers 503 with
  `Retry-After` while draining and runs caller-supplied checks that fail
  closed on exceptions.
- **Precompressed static assets (`qummy/static_files`):**
  `precompressedBrotli` / `precompressedGzip` (both default `false`) serve
  `.br`/`.gz` sidecars via `sendfile` with RFC 9110 `Accept-Encoding`
  q-value negotiation, `Vary: Accept-Encoding`, per-encoding weak `ETag`s,
  and transparent fallback to the identity file. Sidecars resolve through
  the same descriptor-validated containment path, never use `indexFile`,
  and `Range` requests keep the uncompressed file.
- **Typed request helpers (`qummy/helpers`):** `param`/`paramInt`/`query`/
  `queryInt` plus non-raising `tryParamInt`/`tryQueryInt` (strict base-10
  `int64`, overflow-safe), `bearerToken` (case-insensitive scheme, strict
  RFC 6750 token), `respondNoContent`, and RFC 9457 `respondProblem` with
  `application/problem+json`.
- **`Router.mount` (`qummy/routers`):** compose sub-routers into a router or
  route group with snapshot semantics and middleware order
  `router.global -> group -> subRouter.global -> subRoute`. Opt-in
  `router.autoHead` (default `false`) answers `HEAD` from the matching `GET`
  handler; an explicit `HEAD` route always wins.
- **Windows runtime CI:** `.github/workflows/windows.yml` (non-required,
  isolated like `macos.yml`) runs `nim check` plus ten portable test suites
  on `windows-latest`.
- **Cross-language benchmark rows:** optional `fastify` and `axum` servers
  in `bench/run.sh` (clean `Skipped` rows when the toolchain is absent) and
  `bench/run_linux_container.sh` for a reproducible Linux run.

### Changed

- **BSD static-file containment:** on FreeBSD/OpenBSD/NetBSD the
  component-wise `openat` walk from the pinned root descriptor is now the
  containment proof; the `/proc/self/fd` / `F_GETPATH` canonical-path
  re-verification is no longer required there. With `allowDotfiles = false`,
  intermediate path segments with dot-names are rejected before symlink
  expansion on every platform (`404`; previously served on Linux and macOS).

## 0.9.2 - 2026-12-02

Zero breaking API changes.

### Fixed

- **413 on oversized request bodies:** a request whose declared
  `Content-Length` or accumulated chunked body exceeds `maxBodyLen` is now
  answered with `413` and `Connection: close` instead of a silent connection
  close, so clients can tell "body too large" apart from a network failure.
  Protocol framing errors (Transfer-Encoding + Content-Length conflict,
  invalid chunk termination, invalid Content-Length) still close without a
  response, matching upstream.

## 0.9.1 - 2026-12-02

Zero breaking API changes. Security, reliability, protocol, Windows, and CI
hardening from a full six-sector adversarial audit of `0.9.0`.

### Security

- **`static_files` HTTP-date parser & FD ownership guard:** replaced
  `std/times.parse` in `parseHttpDate` with a strict, allocation-free 29-byte
  IMF-fixdate parser and added a `defer` FD guard in `serveOpenedFile`,
  preventing malformed conditional date headers from raising a `Defect` or
  leaking open file descriptors.
- **`staticDirHandler` single-decode & symlink dotfile containment:** removed
  redundant URL decoding of `request.path` (which `http_conn` already decodes
  once) and enforced `allowDotfiles` against the resolved canonical relative
  path (with Linux `readlink` truncation guard and `openat` component
  traversal) so in-root symlinks cannot expose dotfiles.
- **WebSocket 0-byte frame queue accounting:** `MessageEvent` updates now charge
  `sizeof(WebSocketUpdate)` in addition to payload length against
  `maxQueuedEventBytes`, preventing unbounded inbound queue growth from empty
  frames.
- **HTTP/1.1 framing hardening:** reject control characters and bare CR/LF
  inside chunk extensions, enforce `field-name ":"` syntax on non-empty
  trailers, reject duplicate `Host` headers and `Transfer-Encoding` on HTTP/1.0
  requests, and reject non-minimal WebSocket payload length encodings
  (RFC 6455 §5.2).
- **`trusted_proxy`, `ip_limits`, and `ratelimit`:** reject leading-zero IPv4
  octets, handle IPv4-mapped IPv6 CIDR prefixes (`/96`..`/128` vs `/0`..`/95`)
  accurately, reject dotted-quad IPv4 before `::` in IPv6 literals, require a
  single `Origin` header in `validateOrigin`, cap `burst` below the `float64`
  precision boundary, and seed shard hashing per instance via `std/sysrand`.

### Fixed

- **HTTP/1.1 pipelining serialization:** `parseRequests` now defers subsequent
  pipelined requests arriving across separate `Read` events while a request is
  in flight on the connection (with read backpressure), preventing out-of-order
  responses and mid-stream framing corruption.
- **Reactor lifecycle and error safety:** abort secondary reactors immediately
  on primary reactor failure and avoid tearing down shared resources for
  unjoined threads; run `sentTo` before `receivedFrom` and guard empty deques in
  `afterSend` (fixing an `IndexDefect` under `inlineHandler = true`); skip
  closing sockets and catch `IOSelectorsException` in `encodedResponses` without
  leaking `fileFd`s; catch `OSError`/`IOSelectorsException` in the accept loop;
  treat `EINTR`/`EAGAIN`/`EWOULDBLOCK` on `recv()` as transient; allow POSIX
  listener sockets on fd `0`; yield 512 KiB per pass in `writeQueuedNow` and use
  monotonic `getMonoTime()` for `fileTransferTimeout`.
- **WebSocket and HTTP edge cases:** preserve `Connection: Upgrade` on `101`
  responses even when the request included `Connection: Upgrade, close`; stop
  decoding frames after a peer Close frame or invalid-UTF-8 error; omit
  `Content-Length: 0` and suppress bodies on `304`/`204`/`1xx` responses.
- **Compression & `Expect: 100-continue`:** emit RFC 1950 zlib (`dfZlib`) for
  `Content-Encoding: deflate` (RFC 9110 §8.4.1.2), honor `identity` q-values in
  `Accept-Encoding`, skip automatic compression on strong `ETag` responses,
  always emit `Vary: Accept-Encoding` on compression-eligible responses, and
  respond to `Expect: 100-continue` (or `417` on unknown expectations).
- **Multipart & 32-bit safety:** parse `Content-Type` `boundary` parameters
  case-insensitively with `;` delimiting and quoted-string support via
  `formDataValue`; fix 32-bit `bigEndian64` frame-length read and
  `strictParseHex` width guard.
- **`ratelimit` concurrency:** only refill and advance `lastRefill` when
  monotonic time moves forward (sampling the default clock under the shard
  lock), preventing concurrent out-of-order timestamps from minting extra
  tokens.
- **`FileLogger` lifecycle:** guard `nil` loggers, add a `var FileLogger`
  `close()` overload for idempotent double-close, serialize `destroy()` with
  in-flight `log()`/`ErrorLevel` writes, reject `File(nil)` in `newFileLogger`,
  and avoid closing caller-owned `File` handles on thread creation failure.
- **Routers, middlewares, cookies, helpers, metrics:** add backtracking for `**`
  multi-wildcard routes (including static-shadowing detection in
  `compileRoutes`); fix wildcard CORS caching, empty-`allowOrigins` `OPTIONS`
  passthrough, preflight header guards, and `nil` `request.server` logging in
  `recoveryMiddleware`; parse all `Cookie` header lines, default `Cookie.maxAge`
  to `-1`, enforce ASCII case-insensitive `__Host-`/`__Secure-` prefixes, and
  reject non-ASCII cookie attribute bytes; validate `redirect` `Location`
  headers safely (responding `500` on control/non-ASCII bytes), drop SSE `id:`
  fields containing NUL, and return `405` (`Allow: GET, HEAD`) on non-read
  methods in `metricsHandler`.
- **Windows compatibility:** move `listenBacklogLen` from `const` to `let`
  (`SOMAXCONN` is runtime-imported on Windows) and replace `nativesockets.accept`
  with direct `winlean.accept` using `Sockaddr_storage`.
- **CI, soak harness, examples, and docs:** isolate `macos (sendfile, AF_UNIX)`
  into `.github/workflows/macos.yml` so hosted macOS runner capacity outages do
  not turn `CI` on `main` red; run unmutated `tests/test_multipart_stream.nim`
  under ASan in `ci.yml` and `release.yml`; add Windows type-check to `ci.yml`;
  raise `soak.yml` FD limit and fix `tests/soak.py` deadline busy-spin and FD
  handling; fix `clientToChannel` leak on disconnect in
  `examples/advanced_websockets.nim`; update `CONTRIBUTING.md`, `SECURITY.md`,
  `docs/RELEASING.md`, `docs/benchmarks.md`, and
  `docs/security-hotspot-review-0.9.md`.

## 0.9.0 - 2026-12-01

Zero breaking API changes. Kernel-assisted file transfer, a UNIX-domain
listener, a portable UTF-8 fast path, opt-in per-peer limits, a rate limiter,
Prometheus metrics, and a trusted-proxy resolver. Everything added is opt-in or
additive; a 0.8.0 server keeps its behaviour unless it asks for a 0.9.0 feature.

### Added

- **`respondFile` and `staticDirHandler` (`qummy/static_files`, `PERF-1..7`):**
  kernel-assisted `sendfile` for file bodies, `ETag`/`If-None-Match` (`304`),
  `Range`/`206`/`416` with overflow-safe parsing, and a `staticDirHandler` whose
  containment check runs on the open descriptor (`/proc/self/fd` on Linux,
  `fcntl(F_GETPATH)` on macOS), so a symlink or a path swap cannot escape the
  root. `EMFILE` answers `503`. `fileTransferTimeout` bounds one file body, and
  the descriptor is released at every teardown path, including a client that
  stops reading.
- **`serveUnix` (`AF_UNIX`, `PERF-7`):** `server.serveUnix("/run/app.sock",
  permissions = 0o660)` listens on a UNIX stream socket. An existing socket is
  replaced only when nothing is listening on it; a regular file at the path
  raises `QummyError`. `close()` unlinks the socket only while it is still the
  one this server bound (`(st_dev, st_ino)` match).
- **`qummy/middlewares` (`DX-2`, `DX-4`):** `corsMiddleware` (origin allowlist,
  `Vary: Origin`, refuses `*` next to credentials), `securityHeadersMiddleware`,
  `requestIdMiddleware`, and `recoveryMiddleware`. `request.responseHeaders`
  lets a handler add headers that are folded into `respond()`'s output with the
  right multi-value rules: `Set-Cookie` stays on separate lines, `Vary` is
  token-merged, `Link` is comma-appended, and an explicit header on the
  response wins.
- **`qummy/cookies` (`DX-5`):** RFC 6265 parsing and formatting, with
  `__Host-`/`__Secure-` prefix enforcement and `SameSite=None` requiring
  `Secure`. A value that could break out of its header line is rejected with
  `ValueError`. Parsing is cached per request.
- **`qummy/helpers` (`DX-6`):** `respondText`, `respondHtml`, `respondJson`,
  `redirect`, `startSse`, `sendEvent`, `sendComment`, `lastEventId`, and
  `isOpen` for a stream.
- **`maxConnectionsPerPeer` (`SEC-2`):** sharded per-transport-peer connection
  cap. IPv6 peers are counted by their `/64` and IPv4-mapped IPv6 collapses to
  the IPv4 address, so one host cannot multiply its allowance by walking its own
  address space. `perPeerConnectionsRejected()` reports the count.
- **`qummy/trusted_proxy` (`SEC-1`, `SEC-4`, `SEC-5`):** `trustedProxies` CIDR
  parsing and a fail-closed `clientIp()` that walks `X-Forwarded-For` right to
  left and stops at the first untrusted entry, so a client cannot prepend a
  spoofed address. `validateOrigin` is the opt-in exact-match WebSocket `Origin`
  check.
- **`qummy/ratelimit` (`SEC-3`):** token-bucket limiter with an O(1) LRU bound,
  `maxKeys >= 32`, an injectable clock, `destroy()`, and a `middleware` that
  answers `429` with `Retry-After` and adds `X-RateLimit-Limit` /
  `X-RateLimit-Remaining`.
- **`qummy/metrics` (`OPS-1`):** `metricsHandler`, `prometheusMetrics`, and
  `formatPrometheus` for the Prometheus text exposition format **0.0.4**,
  including a `qummy_build_info{version=...}` gauge. `ServerMetrics` and
  `metrics()` give a weakly consistent snapshot of every counter without taking
  a lock.
- **Overload shedding (`OPS-1`, `OPS-2`):** `overloadRetryAfter` adds
  `Retry-After` to every `503` the server answers, and four status-class
  counters (`2xx`..`5xx`) plus `countStatusClass` expose the response mix.
- **`LogFormat.lfJson` (`OPS-4`):** `newFileLogger(path, format = lfJson)` writes
  one RFC 8259 object per line, sanitising invalid UTF-8 to U+FFFD so one bad
  byte cannot corrupt the log.
- **Portable UTF-8 fast path (`PERF-8`):** `validUtf8` validates ASCII eight
  bytes at a time on both 64-bit targets, with a differential test against the
  byte-by-byte oracle over every alignment and length.
- **Tooling:** `tests/coverage_gate.sh --min-pct 80` measures line coverage of
  every 0.9.0 module, `tests/soak.py` gained a `chaos` phase (mixed load under an
  RSS ceiling, a post-warm-up growth bound, and an fd-baseline check) plus
  `--duration`/`--max-rss-mb`/`--max-growth-mb`, and
  `.github/workflows/soak.yml` runs the whole soak weekly. A non-required
  `macos-latest` CI job builds and runs the `sendfile` and `AF_UNIX` suites.

### Changed

- `retainedEventBytes` is now an atomic, so `metrics()` reads it without taking
  `websocketQueuesLock`; the lock taken during a scrape would stall the reactor.

### Notes

- `metricsHandler` is unauthenticated by design. Mount it behind a proxy, a
  middleware allowlist, or on an internal listener.
- Only `X-Forwarded-For` is read. RFC 7239 `Forwarded` is not, and a deployment
  that emits only `Forwarded` gets the transport peer.
- The 5 required CI check contexts are unchanged; `macos` is non-required.

## 0.8.0 - 2026-12-01

Core modularization, `ServerConfig`, response lifecycle safety, composable
`Router` middleware and route groups, 8/8 ASan mutation coverage, and a
deterministic CI quality gate. Includes three focused breaking API changes
(see `MIGRATING.md` for exact 1-line upgrades).

### Breaking Changes

- **`ServerConfig` replaces 18 `newServer` tuning kwargs (`BK-01`):**
  `newServer` now takes `(handler, websocketHandler = nil, logHandler = nil,
  config = defaultServerConfig())`, with a convenience `serverConfig(...)`
  constructor and strict fail-closed `validate(config)` rejecting negative,
  `NaN`, or `+Inf` timeouts, invalid bounds, and `workerThreads == 0` when
  `inlineHandler == false` or `websocketHandler != nil`. Simple callers
  (`newServer(handler)`, `newServer(handler, wsHandler)`) are unchanged.
- **Duplicate `respond()` is now a safe no-op (`BK-02`):** calling `respond()`
  after a non-1xx response, `startStream()`, or `upgradeToWebSocket()` logs at
  `InfoLevel` and returns without writing a second response on the wire.
  Copied `ResponseStream.finish()` calls are also strictly idempotent.
- **`Router.routes` is now private and `405` emits `Allow` (`BK-03`):** use
  `router.routeCount()` instead of `router.routes.len`. Default `405 Method Not
  Allowed` responses now emit the RFC 9110 §15.5.6 `Allow` header (accessible
  to custom `methodNotAllowedHandler` procs via `request.allowedMethods()`).

### Added

- **Composable `Router` middleware and `RouteGroup`:** `router.use(mw)` wraps
  the entire router dispatch (observing `request.responseStatus` on `200`,
  `404`, and `405`), `router.group("/prefix", ...)` and nested `g.group(...)`
  scope prefixes and group middlewares, and every `next()` call is guarded to
  run at most once. Routes without group middlewares keep zero wrapper overhead.
- **`Request.locals` (`RequestLocals`) and `Request.responseStatus`:**
  lightweight per-request key-value storage (`[]`, `[]=`, `contains`,
  `getOrDefault`, `del`, `clear`) automatically reset across pooled requests.
- **Reproducible Autobahn|Testsuite runner (`tests/run_autobahn.sh` +
  `tests/autobahn_echo.nim`):** containerized 301-case RFC 6455 conformance
  check asserting 0 failures.
- **Deterministic CI quality gate (`tests/quality_gate.py`):** enforces file
  length ceilings, `< 3%` duplication, zero `TODO`/`FIXME` in `src/`, strict
  `nim check --styleCheck:error --warningAsError:UnusedImport` (without
  `--warnings:off`) across all 16 `src/` modules, and compile checks for
  self-contained `examples/*.nim`.

### Changed

- Split the 4,523-line `src/qummy.nim` monolith into focused internal modules
  (`server_types`, `listener`, `response_io`, `workers`, `ws_conn`, `http_conn`,
  `reactor`) behind a 480-line public facade with verified zero throughput
  regression in alternating A/B `wrk` benchmarks vs `0.7.1` (`+0.37%` worker,
  `+0.64%` inline) and zero internal type leakage (`test_public_api_facade`).
- Expanded `tests/mutation_overlappingrecv.sh` from 4 to **8/8** overlapping
  `moveMem(` sites (`http_conn` 5, `ws_conn` 2, `multipart` 1), rejecting any
  untagged `moveMem(` in `src/` with per-file backup/restore safety.
- Added `tests/test_router_middleware.nim` to the ThreadSanitizer CI step
  inside the existing `asan` job (keeping the 5 required CI checks unchanged).

## 0.7.1 - 2026-12-01

Minor release with zero breaking API changes: HTTP/1.1, WebSocket, compression,
and multipart security hardening; bounded queues, deadlines, graceful shutdown
draining, and ThreadSanitizer CI coverage; hot-path performance work (including
O(1) static routing, multi-reactor `ioThreads`, and opt-in `inlineHandler`);
additive IPv6/dual-stack listeners, chunked streaming/SSE, incremental
multipart parsing with safe temp-file spilling, and atomic metrics getters;
plus Nim 2.2.6 compatibility, Autobahn|Testsuite RFC 6455 verification, and
updated benchmark results.

Note: `0.7.0` was never tagged; all `0.7.0` work shipped directly in `0.7.1`.

### Verified & Benchmarked

- Passed Autobahn|Testsuite RFC 6455 conformance (`1.*` to `10.*`, 301 cases:
  286 `OK`, 12 `NON-STRICT` with `behaviorClose=OK`, 3 `INFORMATIONAL`,
  0 `FAILED`).
- Recorded fresh macOS benchmark results in
  `bench/results/455499c69dc38f99a6126625e230f3467572e15c.md` and documented
  Linux glibc vs Alpine/musl allocator findings in `docs/benchmarks.md`.

### Added

- IPv6 and dual-stack listener support in `serve()`: accepts `"::"` (dual-stack
  where supported), `"::1"`, `"0.0.0.0"`, and `"localhost"`.
- Chunked streaming response and Server-Sent Events (SSE) API: `startStream`,
  `writeChunk`, and `finish` on `ResponseStream`.
- Incremental streaming multipart parser (`MultipartStreamParser` with
  `initMultipartParser`, `feed`, `finish`) and safe temporary-file spilling
  (`decodeMultipartToDir` and `cleanup`) that writes oversized parts to
  randomized `0600` files inside `tempDir` (never client filenames) and deletes
  all temp files on parse or I/O error.
- Atomic observability metric getters on `Server`: `activeConnections()`,
  `queuedTaskCount()`, `busyWorkerCount()`, `requestsTotal()`, `bytesRead()`,
  and `bytesWritten()` (alongside the existing rejection and WebSocket
  counters).
- `newServer` now accepts `writeTimeout` (default `30.0` s) to close slow
  readers whose outgoing buffers make no progress, and `websocketIdleTimeout`
  (default `0.0` s, disabled); on shutdown drain, open WebSockets now receive a
  `1001` (Going Away) Close frame.
- Multi-reactor `ioThreads` option on `newServer` (default `1`): binds
  per-reactor `SO_REUSEPORT` listeners on Linux and uses a round-robin acceptor
  on other platforms, with `maxConnections` enforced globally.
- Strictly opt-in `inlineHandler` option on `newServer` (default `false`) to
  run fast, non-blocking HTTP handlers directly on the owning IO reactor thread
  without queue locks or wakeups.
- ThreadSanitizer (`-fsanitize=thread`) multithreaded tests inside the `asan`
  CI job (`test_http`, `test_websocket_never_reads`, `test_max_connections`),
  keeping the five required CI check contexts unchanged.
- `bench/run.sh` now supports `QUMMY_WORKERS` to override Qummy's worker count
  and reports median `p50`/`p99` latency and `Peak RSS`.

- `QUMMY_CLOSE_REASONS=1` prints why each client connection was closed, one
  line per reason with its count, to stderr when the server drains and when it
  is torn down. Every close path in the select loop names itself: a peer's EOF
  or reset (with the `recv` errno), a send error, a selector error, a parser
  refusal, a response `Connection: close`, the idle / header / body deadline,
  the half-close sweep, the WebSocket close deadlines, the 503 past
  `maxConnections`, the drain, and teardown. It is a diagnostic: nothing reads
  a counter to decide anything, and without the variable nothing is printed.
  The same run also reports how many connections were accepted and how many
  `accept` calls failed, so the two can be compared. Measured with it: at
  `-c4000` every cut on this machine is the peer's RST, and the accept queue
  (one accept per select pass, backlog 128) is what produces it.

- Two bounds that fail visibly instead of growing silently. `newServer` takes
  `maxConnections` (4096) and `maxQueuedTasks` (4096). A connection past the
  connection cap is answered `503` with `Connection: close` and counted, never
  read and never handed to a handler; a request past the task-queue bound is
  answered `503` instead of being queued, and a WebSocket past it is closed
  with a close frame instead of queueing events that cannot be dispatched.
  Before this, 5,000 queued requests held 94MB and every later request waited
  behind them. `server.connectionsRejected()`, `server.tasksRejected()` and
  `server.acceptFailureCount()` read the counters, and each rejection logs at
  most one line per five seconds.
- When `accept` itself fails there is no socket to answer: that path now logs
  one rate-limited line with the error and counts it. Before this it was a bare
  `continue`, so an exhausted descriptor table produced no log line at all.
- A connection that goes silent is now closed: `newServer` takes
  `headerTimeout` (10 s), `bodyTimeout` (60 s) and `idleTimeout` (10 s), and the
  select loop sweeps for connections past the deadline of the phase they are
  in. Before this, 250 silent or half-sent connections held 250 sockets until
  the client closed them, and a keep-alive socket stayed open indefinitely.

- The gzip threshold is now 2,048 bytes instead of 860, and it is a measured
  number rather than a round one. Compressing a 860-byte body at `BestSpeed`
  costs ~2.9 µs (gzip) and saves ~14%, while 2 KB costs about the same ~5 µs and
  halves the body; past 3 KB the cost jumps to 39-50 µs for a slowly improving
  ratio. The measurement, its command and the table are in `docs/benchmarks.md`
  ("Gzip threshold"). It also notes that Caddy in front of the server sets
  `encode zstd gzip`, so a body above both thresholds is compressed twice.

### Fixed

- Re-raise typed `OSError` in `createListenerSocket` so builds on Nim 2.2.6
  satisfy `{.raises: [OSError].}` cleanly.
- Guard zero-byte chunked receive-buffer shifts against out-of-bounds `moveMem`
  indexing when no trailing bytes remain.
- Keep selector `{Write}` armed after inline half-close pipelined parsing so
  queued responses flush cleanly.
- Track `lastWriteAt` separately from read activity so `writeTimeout` closes
  stalled outbound buffers even while incoming reads continue.
- Stop parsing coalesced WebSocket frames after queuing a `1007` Close for an
  invalid UTF-8 text payload.
- Reject HTTP/1.1 requests with an empty request-target with `400 Bad Request`.
- Reject incomplete `**` wildcard matches in `qummy/routers` and clear stale
  `request.pathParams` before invoking `404`/`405` handlers.
- Allow payloads with exactly `defaultMaxParts` (256) parts in
  `decodeMultipart` instead of rejecting the boundary count.
- Drain and free remaining `taskQueue` requests during forced server `destroy`.
- Make `activeWebSocketCount()` lock-free using the atomic
  `activeWebSocketsLen` counter.
- Fix Alpine/musl test harness portability (Linux `/proc/self/status` RSS read,
  explicit socket cleanup in `test_http2`, and unused import removal in
  `test_half_close`).
- Overflow-safe length validation for chunked transfer-encoding sizes and
  WebSocket frame payload lengths so oversized values fail closed before
  buffer arithmetic or allocation.
- Rate-limited log timestamps now use atomic compare-and-swap instead of
  unsynchronized shared writes, eliminating data races under ThreadSanitizer.
- HTTP/1.1 framing and header validation hardening:
  - Validate trailing CRLF after chunked payload data, bound cumulative chunked
    trailer size, and reject control characters in trailers.
  - Accept RFC-legal `Content-Length` leading zeros and optional whitespace
    before chunk extensions (`;`).
  - Reject HTTP header lines missing a colon with `400`, and bound the header
    value right-trim loop to avoid out-of-bounds reads on whitespace-only values.
  - Validate request-line single-SP delimiters, HTTP method token characters,
    and reject control characters in request targets.
  - Validate `Host` port numeric bounds and IPv6 literal syntax.
- WebSocket protocol hardening:
  - Validate Close frame payload lengths, status code ranges, and UTF-8 reason
    strings.
  - Validate WebSocket upgrade handshake method (`GET`), HTTP version (`1.1`),
    and decoded `Sec-WebSocket-Key` length.
  - Reject reserved opcodes during frame header parsing and cap outgoing
    control frames to 125 bytes.
- Response compression hardening: parse RFC 9110 `Accept-Encoding` `q`-values
  (respecting `q=0` exclusions), merge `Vary: Accept-Encoding` without
  clobbering existing `Vary` values, and skip already-compressed MIME types.
- Multipart parser hardening: quote-aware `Content-Disposition` parameter
  tokenization, per-part header size caps, and strict CRLF-delimited boundary
  matching.
- Handlers that return without calling `respond`, `startStream`, or
  `upgradeToWebSocket` now receive an automatic `500` response and connection
  close instead of leaving the client hanging.
- `headerTimeout` and `bodyTimeout` now enforce total phase deadlines rather
  than resetting on every received byte, preventing slow-trickle sockets from
  holding connections open indefinitely.
- `trySendHead` now retries on transient `EAGAIN`/`EWOULDBLOCK` instead of
  closing the connection.
- Server lifecycle and teardown hardening: atomic lifecycle state transitions,
  bounded worker thread join on shutdown, guarded `destroy` cleanup for
  partially initialized `ServerObj`, and a monotonic clock in `waitUntilReady`.
- `FileLogger` now bounds its pending log queue, exposes `droppedLines()`,
  guards `destroy` cleanup, and reports write errors instead of dropping them
  silently.
- `tests/mutation_overlappingrecv.sh` now locates the four `moveMem` guards via
  `# overlap-shift-guard` comment anchors in `src/qummy.nim` instead of brittle
  hardcoded line numbers, and multithreaded test harnesses join worker and
  requester threads cleanly before process exit.

- A keep-alive connection no longer keeps the receive buffer a large body grew
  on it. `recvBuf` doubles whenever it is full and is reset to its initial
  length only on a new connection, so a connection that carried one 200 KB POST
  held the grown buffer for the rest of its life: 263 KB per connection in the
  row's own 50-connection probe. When a body is copied out and the remainder
  fits in one initial buffer, the remainder is copied into a fresh buffer of
  that size, which measures 31 KB per connection. A request that fits in the
  buffer never enters the branch, so the steady-state path copies nothing.

- A log handler that raises no longer loses its lines silently. The logging
  path caught every exception from the caller's handler with a bare `discard`,
  so a broken handler dropped each line with no signal at all. The first
  failure now writes one line to stderr naming the exception and the message;
  later failures of the same handler stay quiet, so a caller's bug cannot fill
  stderr. The handler is not called twice for the same line and its signature is
  unchanged, and the request path is untouched: a handler raising a normal
  exception still logs "Handler exception" and answers 500 when nothing was
  sent.
  `tests/test_log_handler.nim` pins both directions.

- A pipelined request is still answered when the peer half-closes. A peer that
  sends two coalesced GETs and then `shutdown(SHUT_WR)` got one response: the
  first response emptied the outgoing queue, and the EOF path closed the
  connection without parsing the request already sitting in the receive buffer.
  Rows 4+5 make a half-close the end of the peer's requests, not an abort, so
  the buffered request is parsed before the close; bytes that cannot complete a
  request still close the connection immediately instead of waiting for the
  idle deadline. The pipelined-parse list now carries `clientId` next to the
  socket, so a reused descriptor cannot drain another connection's bytes.
  `tests/test_pipelined_half_close.nim` pins both directions.

- A response that states its own `Content-Length` is never compressed. The
  compression block ran before the `Content-Length` block, so a caller who set
  the header for a body over 860 bytes got a gzipped body under the old length:
  the client read the wrong number of bytes and the next response on that
  connection started mid-body. Compression now skips a response whose length
  the caller set, and still adds the header itself when the caller did not.
  `tests/test_response_compression.nim` pins both directions and HEAD.

- Requests that arrive together are answered together. The parser used to stop
  after dispatching the first request in the receive buffer, so two coalesced
  GETs got one response and a GET behind a POST body waited for a byte the
  client had already sent; a client that pipelines hung instead of being slow.
  One request per connection is still in flight at a time, which is what keeps
  the responses in request order (RFC 9112 9.3.2): the next buffered request is
  parsed when the previous response is queued, at most 16 per select pass.
  Every parser close path and both smuggling cases are unchanged, and
  `tests/test_pipelined_parse.nim` pins two coalesced GETs, a POST with a
  pipelined GET and 20 pipelined GETs across more than one pass.

- `bench/run.sh` produces a table again on a tree where `tests/config.nims`
  defines `useMalloc`. The benchmark build opts out with `--undef:useMalloc`:
  httpbeast 0.4.1 SIGSEGVs at startup under that allocator, and the harness was
  building it from `tests/`, so a full run died at `wrk_httpbeast (sleep10)`
  with no results file. `nimble test`, `tests/config.nims`, `ci.yml` and
  `release.yml` keep their own `-d:useMalloc`. Every benchmark server now reads
  `$PORT` as well: the `sleep10` harness and the `plain` servers were split
  between reading it and hardcoding `8080`, so `PORT=8090 ./bench/run.sh` could
  never finish. Servers: `bench/servers/srv_qummy.nim`,
  `srv_asynchttpserver.nim`, `srv_httpbeast.nim`, `srv_jester.nim`,
  `srv_prologue.nim`, and the `go` and `node` rows (`bench_go.go`,
  `bench_node.js`), which were the last two hardcoded listeners and made
  `PORT=8090` die at `go (sleep10)`.
- A multipart body is bounded before it is decoded. The boundary out of
  `Content-Type` is capped at 70 characters (RFC 2046 5.1.1) before the
  delimiter is built from it, and the part loop stops at 256 parts instead of
  walking however many the body declares. Both are answered `400` with
  `Connection: close`; before this an over-long boundary was searched for
  across the whole body and a thousand-part body was decoded in full. The two
  refusals raise the new `BadRequestError`, which the worker answers quietly
  with `400` (no `ErrorLevel` stack trace, no `500`); every other
  `decodeMultipart` failure keeps its old `QummyError` path.
  `tests/test_multipart_bounds.nim` pins an 8,192-character boundary, a
  1,000-part body and a normal three-part form.
- A WebSocket handshake that offers a version other than 13 is answered `426`
  with `Sec-WebSocket-Version: 13` and `Connection: close` (RFC 6455 4.2.2)
  instead of a `500` with a stack trace. `upgradeToWebSocket` still raises a
  `QummyError` (the new `WebSocketVersionError` subtype), so a caller that
  catches `QummyError` keeps working, and the worker answers this one quietly
  because a client offering version 8 is not a server error.
- A Text message that is not valid UTF-8 is closed with status `1007`
  (RFC 6455 8.1, 5.5.1) and never reaches the handler. The check runs on the
  assembled message, not per fragment, so a multi-byte character split across
  two fragments still arrives; `std/unicode.validateUtf8` accepts encoded
  surrogates and code points past U+10FFFF, so the validator here rejects
  overlong forms, surrogates and anything above U+10FFFF explicitly.
  `tests/test_rfc6455_5_6_utf8.nim` pins the valid 2-byte, 3-byte and
  split-fragment cases and five invalid ones.
- A Ping, Pong or Close that arrives between the fragments of a data message
  is processed where it lands instead of ending the message (RFC 6455 5.4). The
  fragment check closed the connection on any non-zero opcode while fragments
  were buffered, so a conforming client that pings during a large message lost
  its connection; a frame that got past the check would have been appended to
  the message buffer and delivered as its own field at `fin`. Every control
  frame now leaves the fragment state untouched: Close keeps its answer-and-close
  path, and Ping and Pong reach the handler as `MessageEvent` with their payload,
  which is what lets an application answer a Ping once (the library does not
  auto-answer, so no second Pong is sent). A control frame's payload no longer
  counts toward `maxMessageLen`, and a fragmented control frame, a control
  payload over 125 bytes, a data frame during buffering and a continuation with
  nothing to continue all still close the connection.
  `tests/test_rfc6455_5_4_control_frames.nim` covers both in-fragment cases and
  the idle-Ping and Close guards.
- A WebSocket frame's 64-bit payload length is read as all 8 bytes. Before
  this only the low 32 bits were read, so a frame declaring 2^32 + 5 was
  served as a 5-byte frame and the rest of the declared payload was parsed as
  frames of its own, the shape behind CVE-2026-27889 (NATS) and
  CVE-2026-43678 (swift-nio). A length with bit 63 set, or one past
  `maxMessageLen`, now closes the connection before the receive buffer is
  grown or the payload is unmasked, and no event reaches the handler.
- A header line is validated before it becomes a field. The name must be a
  token (RFC 9110 5.6.2), so `X Test: 1` is a 400 instead of the field
  `X-Test`; a line that starts with a space or tab while headers are being
  parsed is a 400 instead of a field of its own (RFC 9112 5.2, obs-fold); and
  `Host` must parse as `uri-host[:port]`, so an empty value and `Host: a, b`
  are 400. Both shapes let this parser and a front-end disagree about where
  the next field and the body begin (CVE-2021-22960, CVE-2023-4527). A comma
  inside a reg-name is legal and `Host: a,b` still answers 200. Refusing the
  empty Host is stricter than RFC 9110 4.2.3, which allows an empty reg-name:
  there is nothing to route on, so it is a stated policy choice.
- A peer that sends a complete request and then half-closes its side
  (`shutdown(SHUT_WR)`) now gets its response. Before this, `recv` returning 0
  was treated as an abort and the connection was closed on the spot, so the
  response was written to a socket the server had already reset: the soak phase
  `half-close` read 0 of 20. The EOF is now recorded on the connection, Read is
  dropped from its selector mask instead of being re-armed on an EOF that a
  level-triggered selector would report on every pass, and the connection is
  closed once the response has been flushed. A half-closed connection with a
  request in flight is kept until that request is answered; one with nothing in
  flight and nothing half-sent is closed at once, so an incomplete request
  cannot pin a socket. A reset is unchanged and still closes immediately.
  `tests/test_half_close.nim` pins it: 20 of 20 get `200` and a close, and an
  incomplete request is closed without an answer.
- A WebSocket peer that stops reading can no longer make the server hold
  unbounded memory for it. `newServer` takes `maxQueuedBytes` (4 MB by
  default): the bytes queued for one connection and not yet written. Past the
  bound the connection is closed with code `1013` (Try Again Later) instead of
  queuing another frame, later `send()` calls on it are dropped, and
  `server.slowConsumersClosed()` counts the closes. Before this the queue had no
  bound at all: five peers that never read made the server hold 320 MB, and the
  close had to wait behind every frame already queued. A bound of 0 or less
  restores the old behaviour.
- `tests/soak.py` phase `ws-cap` measured the wrong number. It read RSS once,
  after the window, and printed `+2 MB` while the peak inside the same window
  was `+374 MB`: the queue drains in a second or two and only the peak shows it.
  The phase now samples RSS every 200 ms and judges the peak, prints peak and
  end separately, and starts reading the peers inside the window so the close
  frame is actually delivered instead of the connection being cut at the close
  deadline first. It also prints why each peer ended, so a peer that never got
  its close frame says so.
- A WebSocket closed because the worker task queue is full now reaches the
  application, and its close dance is timed. `postWebSocketUpdate` deleted the
  connection's queue entry and then queued a close frame, so the teardown that
  followed posted Error and Close through a table entry that no longer existed
  and returned early: the client received the frame, `onClose` and `onError`
  never fired, and with `closeFrameQueuedAt` only checked on a Read event the
  peer held its `maxConnections` slot with no timer. The entry is now kept so a
  worker can deliver the terminal Error/Close, the events that cannot be posted
  are retried by the select loop as soon as a worker slot frees, and the sweep
  closes a connection whose Close frame went out more than 10 s ago with no
  answer from the peer. That clock starts when the frame goes out, except for a
  protective close (send queue past `maxQueuedBytes`): its frame can sit behind
  the bytes the peer never reads and never go out at all, so its deadline starts
  when the frame was queued, and the connection counts as a pending close dance
  from that point, so the sweep keeps running even with all three inactivity
  timeouts off. `tests/test_websocket_never_reads.nim` asserts it: a peer with a
  1 KB receive buffer upgrades, reads nothing, and still gets exactly one
  `onClose` inside the deadline before a fresh connection is served. That close
  frame carries code `1013` too, so a queue-full close and a send-queue close
  look the same on the wire. The existing `close()` frame (code 0) is unchanged.
- The per-connection WebSocket queue state is keyed by the connection identity
  (`WebSocket`, which carries `clientId`), not by the socket descriptor. A
  `WebSocket` is a copyable value a handler may keep past its connection; once
  the descriptor was reused, a `send()` on that stale handle charged the new
  connection's `maxQueuedBytes`, put it in `closingWebSockets`, and muted every
  later `send()` on it, silently and with no timer. A handle whose connection is
  gone is now inert: `send()` and `close()` do nothing on it.
  `tests/test_websocket_stale_handle.nim` asserts it against a reused descriptor.
- A protective close opened from the task-queue-full path (`postWebSocketUpdate`,
  code `1013`) now gets the same queue-time deadline as the send-queue one: it
  marks the connection when the frame is queued, so a peer that reads nothing no
  longer holds its slot until the close window expires unanswered on a frame that
  never left. `close()` (code 0) still drains the queue first; what changed is
  that a Close frame it cannot write within `webSocketCloseDeadline` now closes
  the connection instead of waiting for the peer forever.
- The set of WebSockets waiting for a worker task because `maxQueuedTasks` was
  reached is bounded, `newServer` takes `maxAwaitingDispatch` (1024 by default).
  Without a bound, a task queue that stays full under connection churn added one
  entry per dead connection, kept it forever and scanned all of them on every
  select pass. Past the bound the arriving connection's events are dropped, and
  an entry whose connection is gone for longer than the retry deadline is dropped
  too; both are counted by `server.websocketsDropped()` and logged at most once
  per interval. `tests/test_websocket_awaiting_dispatch_cap.nim` asserts the
  bound.
- The incoming side of one WebSocket is bounded too. `maxQueuedBytes` counts
  what the server sends; events a peer sends while no worker can take them are
  queued as well, and that queue had no byte bound. With every worker blocked
  and fifty open WebSockets sending, the server went from 5 MB to 160 MB and
  still held 160 MB 120 s after every socket had closed: it was retained state,
  not allocator high-water. `newServer` now takes `maxQueuedEventBytes` (1 MB by
  default). Past it the queued events are dropped and the connection is closed
  with code `1013`, counted by `server.eventBytesDropped()` and
  `server.slowConsumersClosed()`. `server.retainedEventBytes()` reads what is
  held right now; it returns to 0 once every connection's events are delivered
  or dropped, and a process that keeps its memory after that is high-water.
  Events left for a connection that is gone are released
  `webSocketCloseDeadline` after teardown even when no worker ever runs, and the
  select loop keeps waking while any such queue is held.
  `tests/test_websocket_inbound_queue_bound.nim` asserts both halves: the bound
  holds under fifty stalled peers, and the retained bytes reach 0 with every
  socket closed and the only worker still blocked. A bound of 0 or less restores
  the old behaviour.
- A `send()` made from `onClose` is now a no-op. The connection is removed from
  `activeWebSockets` before the teardown posts the terminal Error/Close, so a
  handler that answers a Close by sending does not queue a frame for a socket
  that is already being closed. Before the queue state was keyed by connection
  identity the frame was queued and then dropped when it was drained, so the
  observable behaviour is the same and the work is just skipped.
- The deadline sweep no longer runs on every pass of the select loop. It is the
  only work in a pass where nothing happened, and once a socket is ready the
  loop can pass hundreds of thousands of times a second, so it scanned every
  connection on each one. Measured at that commit: wrk on `/fast` fell from 72k
  to 46k req/s with 5,833 idle connections held, and a 10,000-connection burst
  accepted about 5,200 and was refused the rest. A monotonic
  stamp on the loop now runs the scan at most once per 500 ms; the comparison
  per connection is unchanged. A connection can therefore live up to one
  interval (500 ms) past its deadline. Thresholds: `tests/soak.py` phases
  `sweep-scale` (within 5% of baseline with 10,000 held) and `sweep-burst`
  (10,000 connections answered, none reset).
- Three ways a WebSocket connection could still outlive the peer that asked for
  it, and the per-pass cost of the retry that was added above. `activeWebSockets`
  gains its entry on the handler thread and loses it only at teardown, so a
  client that sends a valid upgrade and closes immediately could be torn down
  before its handler reached the add: the key then had no owner, nothing swept
  it, and a stale handle kept passing the guard in `send()`. The select loop's
  deadline sweep now drops entries whose connection is gone, with their
  `queuedBytes` and `closingWebSockets` state, and `server.activeWebSocketCount()`
  reads the set. `tests/test_websocket_upgrade_race.nim` makes the ordering
  deterministic with a delayed upgrade and asserts the entry appears and is then
  healed. An application `close()` (code 0) on a peer that stopped reading was
  never timed out at all: `closeFrameSentAt` stays 0 while the frame sits behind
  unread bytes, and the sweep's queued-close branch only applied to protective
  closes, so the slot was pinned for the life of the process. That branch no
  longer looks at `closingWebSockets` and requires `closeFrameSentAt == 0`
  instead, so any queued Close unwritten past the 10 s deadline closes the
  connection, while a frame that went out keeps the existing sent-time clock.
  `tests/test_websocket_app_close_never_reads.nim` asserts one `onClose` inside
  the deadline and a fresh connection served after it. `dispatchPendingWebSockets`
  ran on every select pass and copied the whole retry set with two lock
  acquisitions per entry, the shape `c2817ad` removed from the deadline sweep;
  it now runs on the same 500 ms interval, and the loop keeps waking for it via
  an `Atomic` count of retained entries, because a worker deletes an entry when
  it delivers a Close and an unlocked `.len` would race that.
- `maxAwaitingDispatch` is the one bound a value of 0 does not disable. It reads
  like the others in `newServer`, so this is now stated there and here: the set
  exists only so that it is bounded, retaining every entry would be the
  unbounded behaviour it was added to remove, and with `maxAwaitingDispatch <= 0`
  a connection is forgotten at its first undeliverable update.
- The status line keeps the space after the status code when the reason phrase
  is empty, as RFC 9112 4 requires. A Nim client reading `response.status` now
  sees `"200 "` rather than `"200"`.
- Responses with a 2xx, 3xx or 4xx status carry a `Date` header, as RFC 9110
  6.6.1 requires from an origin server with a clock. A `Date` the caller set is
  kept, not duplicated. 1xx and 5xx responses still carry none.
- A response to `HEAD` no longer carries a body, as RFC 9110 9.3.2 requires.
  It keeps the `Content-Length` the equivalent `GET` would send, so a client
  that stops after the headers no longer finds the next response on the
  connection preceded by body bytes. A handler that relied on the body being
  written for `HEAD` loses it.

### Changed

- Hot-path HTTP and WebSocket performance improvements:
  - Per-thread 1-second `httpDate()` header cache.
  - Single-buffer HTTP response encoding with POSIX `writev`/`sendmsg` and
    `SO_NOSIGPIPE`.
  - Value-type `OutgoingBuffer`, pooled `RequestObj` slots, and IO-thread idle
    `recvBuf` pooling.
  - Accept loop now drains up to 64 sockets per select pass with listen backlog
    4096 and raised selector limits.
  - Fast-path simple URI parsing, cached reactor loop timestamps, single-pass
    header flag scanning, fast CRLF scanning, and skipped no-op selector mask
    updates.
  - 64-bit word-at-a-time WebSocket payload unmasking and same-pass frame
    writes.
  - Precompiled O(1) static route lookup table and zero-allocation path segment
    matching in `qummy/routers`.
  - Batched worker task dispatch, O(1) queue swaps, Dekker-coalesced reactor
    wakeups, optimized timeout sweep, and cleaned compiler hints.
  - Documented `workerThreads` tuning guidance in `newServer`.
- Internal modularization: extracted HTTP parsing, response compression, and
  WebSocket framing helpers into `src/qummy/http_parse.nim`,
  `src/qummy/compression.nim`, and `src/qummy/ws_frames.nim` without changing
  the public API.

- A queued response is written in the select pass that queued it instead of
  waking the loop again for a Write event. Before this, every response cost a
  wake, a mask update and a kevent drop; now the non-blocking `send()` is tried
  as soon as the worker's response reaches the loop, and only bytes the socket
  would not take keep it armed for Write, which finishes them exactly as
  before. `trySendHead` is now the single place the buffer1/buffer2 offset is
  computed, used by both paths, so `bytesSent` cannot disagree between them.
  `tests/test_write_same_pass.nim` drives a 900 KB body over 40 connections and
  asserts each one received the full `Content-Length`.

- `close()` delivers the response already in flight instead of discarding it.
  Before this, the shutdown event reached the select loop and destroyed the
  selector and every client socket at once, so a response a worker was about to
  produce was written nowhere: a client that sent a slow request and got
  `close()` at +300 ms read 0 bytes. `newServer` now takes
  `shutdownDrainTimeout` (10 s): on shutdown the server stops accepting, closes
  and unregisters the listener, and stops reading so no new request is
  dispatched, while the response for every request already in flight is still
  written and flushed. A connection with no request in flight and nothing left
  to send is closed as it drains, and the process leaves once the last one is
  gone. The deadline bounds the wait for a peer that stops reading, which would
  otherwise hold the shutdown open forever; a value of 0 or less restores the
  immediate destroy. `tests/test_close_drain.nim` pins both: the in-flight
  response reads `200` and the process exits inside 11 s, a never-reading peer
  is cut by a 0.5 s deadline, and a fresh connection after `close()` is refused.

- `Transfer-Encoding` is read as a coding list. A request whose only coding is
  not `chunked` (an unknown coding such as `gzip`, or `chunked` that is not
  final) now gets 400 and a closed connection instead of being framed as
  identity: that is the RFC-permitted answer for a coding we never decoded, but
  it is a visible behaviour change for a client that sent one.

## 0.6.1 - 2026-11-28

Documentation only. No source or test change from 0.6.0.

### Added

- `CHANGELOG.md`, `CONTRIBUTING.md` and `SECURITY.md`.
- `README.md`: install line points at the current release, states the Nim 2.2.6
  floor, and links the three documents.

`0.6.0` was tagged before these landed, so its tree still says `0.5.1` in the
install line. Use 0.6.1 or newer.

## 0.6.0 - 2026-11-28

No source changes from 0.5.1. This release is the foundation pass: a newer
toolchain floor, every test actually running in CI, and gates that stop the
receive-buffer regression from coming back.

### Changed

- `qummy.nimble`: `nim >= 1.6.8` raised to `nim >= 2.2.6`. Nim 1.6.x can no
  longer install this version.
- `qummy.nimble`: `zippy >= 0.10.9` raised to `zippy >= 0.10.20`.
- CI runs all nine tests plus `fuzz_recv` on Nim 2.2.6 and 2.4.2. Before this
  release only five test files ran; `test_routers`, `test_multipart`,
  `test_requestsmuggling` and `test_sleep` never ran in CI at all.
- CI installs exact dependency versions (`zippy@0.10.20`, `webby@0.2.1`,
  `crunchy@0.1.11`, `whisky@0.1.3`, `jsony@1.1.6`) instead of trusting the
  floors in `qummy.nimble`.
- The Alpine/musl job pins `nimlang/nim:2.2.6-alpine-regular` by digest. There
  is no 2.4.x Alpine image, so musl stays on 2.2.6.

### Added

- `tests/mutation_overlappingrecv.sh` reverts each of the four `moveMem`
  shifts to `copyMem` (`src/qummy.nim:703`, `962`, `1030`, `1069`) and requires
  AddressSanitizer to abort with `memcpy-param-overlap` at every one. A
  non-zero exit without that report counts as survived and fails the job.
- `tests/test_overlappingrecv.nim` covers two pipelined POST requests in one
  `send()` and two WebSocket frames in one `send()`, sized so the leftover tail
  is larger than the removed chunk. Those shapes are what make the overlap
  real; an equal-size second write does not.
- `release.yml` splits into a read-only `verify` job (rebuilds the tag, reruns
  ASan and the mutation gate) and a `publish` job that only creates the GitHub
  release, so installing packages and building Nim never happen with a write
  token.

## 0.5.1 - 2026-11-28

No code change from 0.5.0.

### Fixed

- README install command: the nimble CLI needs `@` between the URL and the
  version; `#` fails with `Unable to identify url`. `requires` inside a
  `.nimble` file still uses `#`.
- NOTICE: the fork point is `01deb1f` (upstream master on 2026-04-29, seven
  workflow-only commits after the 0.4.8 tag), not the 0.4.8 release itself.

## 0.5.0 - 2026-11-28

### Changed (breaking)

- The module is renamed from `mummy` to `qummy`: `src/qummy.nim` and
  `src/qummy/*`. Every import changes, `MummyError` becomes `QummyError`, and
  the package name is `qummy`. Submodules keep their names, so
  `import mummy/routers` becomes `import qummy/routers`.
- The repository ships no `mummy` module. A leftover `import mummy` either
  fails to compile or silently resolves to upstream Mummy 0.4.8 when that
  package is installed too. Drop `mummy` from dependencies in the same change.
- The public API is otherwise unchanged.

## 0.4.9 - 2026-11-28

First Qummy release, forked from Mummy 0.4.8 (upstream master `01deb1f`,
2026-04-29).

### Fixed

- Four overlapping receive-buffer shifts used `copyMem` with overlapping
  source and destination (`src/qummy.nim:703`, `962`, `1030`, `1069`). On
  Alpine/musl this surfaced as a SIGILL in production. They now use `moveMem`.
  These are the fixes qouver-api carried as a vendored patch before the fork.

### Added

- `tests/test_overlappingrecv.nim`, which fails on the 0.4.8 source under
  AddressSanitizer.

## 0.4.8 and earlier

Tags up to 0.4.8 are upstream Mummy releases, mirrored unchanged. Upstream's
last commit was 2026-04-30; see <https://github.com/guzba/mummy>.
