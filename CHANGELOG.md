# Changelog

Notable changes to Qummy, newest first. Qummy versions do not track upstream
Mummy version numbers after the fork; the tag in this repository is the
release.

## 0.16.0 - 2026-12-31

Minor release. Adds detached responses, with no breaking API change. Four
WebSocket behaviours change, and the library now answers Ping frames itself, so
read "Behaviour changes" before you upgrade.

### Added

- **Detached responses:** `detach(request): DetachedRequest` takes a request out
  of its handler, so the worker returns to the pool while the reply waits. It
  returns nil when the request is already answered, not live, or the server is
  closing (issue #69).
- `answer(detached, statusCode, headers, body): bool` sends the response from
  any thread. The first answer wins.
- `answerStream(detached, statusCode, headers): ResponseStream` starts a
  streamed reply, ended with `finish` (issue #69).
- `ServerConfig.detachTimeout` (float64, default `30.0`, `0.0` disables) bounds
  the wait for the first answer. At the deadline the request gets a 503 with
  `Retry-After` from `overloadRetryAfter`. Shutdown drains detached requests
  (issue #70).
- `examples/sse_detach.nim` streams server-sent events from one broadcaster
  thread (issue #71). RUNBOOK has a "Detached responses" section.

### Behaviour changes

- **WebSocket Ping is answered by the library.** Each Ping gets a Pong with the
  same payload (RFC 6455 5.5.2), and the handler still receives the Ping. If
  your handler also sends a Pong, remove it, or each Ping gets two Pongs. See
  [MIGRATING.md](MIGRATING.md#upgrading-from-015x-to-0160).
- **The inbound byte cap closes a WebSocket.** The handler gets exactly one
  `onClose`, after the events it already got. No message or `onError` follows.
  A handler that frees state in `onClose` now frees it here too (issue #151).
  See [MIGRATING.md](MIGRATING.md#upgrading-from-015x-to-0160).
- **Per-claim event cap with a full task queue.** The WebSocket yields its
  worker and waits on the retry path. If that table is also full, the peer
  gets close 1013 (issue #150).
- **Handler events stop at shutdown.** No WebSocket handler event runs once the
  worker lanes are signalled to shut down. Migration: messages still queued
  then are not delivered (issue #149).
- **Known limit:** a WebSocket dropped because the awaiting-dispatch table is
  full still gets no `onClose`. The peer still gets close 1013.

### Security

- **Parse rejection reasons escape client text.** The request URI, the
  `Transfer-Encoding` value and the `Host` value are escaped before they reach
  the debug log, C1 control characters included.
- **Cookie parsing.** Cookie name dedupe is linear, and a quoted value such as
  `name="value"` is accepted on parse. The first occurrence still wins.
- **WebSocket Ping gets a Pong** that carries the Ping payload. See the
  migration note under Behaviour changes.
- **Receive buffers stay within their caps.** HTTP and WebSocket receive
  buffers no longer grow past the configured caps. Before, a connection could
  hold about twice its cap.
- **Operator guidance.** RUNBOOK says which responses to keep uncompressed when
  they carry secrets, and gives a WebSocket origin check example for
  `validateOrigin`.
- **CI checks the Nim archive.** The Linux Nim archive is checked against a
  pinned SHA-256.
- **Issue chooser.** Blank issues are disabled, and the chooser links to private
  vulnerability reporting.

### Fixed

- **Reactor failure releases the server.** After a reactor failure, `serve`
  frees the server object once its reactor threads have joined and its workers
  exit within the grace period. A worker that does not exit keeps it allocated,
  so a failed `serve` must not be retried in the same process (issue #133).
- **HTTP/1.0 streams** omit `Transfer-Encoding`. The body ends when the
  connection closes, which is the framing HTTP/1.0 uses (issue #125).
- **Stray CRLF before a request line** is skipped, at most four pairs per
  request. A longer run still gets 400 (issue #128).
- **Wake-ups are retried.** A failed wake-up on the send or response path is
  tried again. If the retries fail, the armed flag is cleared, so the next
  enqueue wakes the reactor again (issue #127).
- **Close-on-exec failures are reported.** On non-Linux platforms and for the
  Unix listener, a failed close-on-exec call closes the accepted socket or fails
  listener setup with `QummyError` (issue #131).
- **Write timer after idle.** A frame queued after idle starts the write timeout
  at queue time, not at the last write (issue #130).
- **Listener re-registration failures** are logged at error level (issue #129).
- **Signal watch failures are logged.** `serve` and `serveUnix` log at error
  level when the SIGTERM and SIGHUP watch cannot start (issue #132).

### Changed

- `serve` and `serveUnix` share one startup path, and bundled modules read
  request state through internal helpers (issues #100, #111). No API change.
- Private modules (not public API) drop test-only overloads and unused export
  markers (issues #102, #103). A direct import may need a change.

### Dependencies

- qippy is pinned to 0.2.6 (commit `7c4a0e7`), up from 0.2.0. Gzip and zlib
  output on the test fixtures is unchanged.

### Docs and CI

- The chat example page declares its language, title, viewport, UTF-8 charset
  and input label (issue #144).
- Benchmark notes record the dispatched handoff cost and wake profile (issue
  #122). The measurement changes no library code, and no speed-up is claimed.
- Markdown-only pull requests skip the heavy required steps and still report
  success (issue #147). The PR title lint moved to `pr-title.yml` (issue #146).
  The test job compiles test binaries in parallel (issue #148).
- Other CI cleanup: duplicate runs removed (issues #81, #82, #83), superseded
  reruns skipped (issue #80), PR-only cancellation (issue #85), docs-only pull
  requests skip macOS and Windows (issue #86), and release verify reads the ASan
  and mutation results from `ci.yml` (issue #84).
- The accept backoff test polls for the EMFILE failure instead of sleeping
  (issue #56). The fuzzers mutate replayed corpus seeds (issue #126). Two test
  files now compile on Nim 2.4.4 (issue #99).

## 0.15.1 - 2026-12-29

Adds `ServerConfig.rejectHeaders`: extra response headers that qummy sends on
its own transport-level rejections (400, 413, 503). The list is empty by
default, so existing behaviour does not change.

## 0.15.0 - 2026-12-20

Minor release. Adds `request.config`, the only public API change. No breaking
changes. The rest is internal.

- `request.config` (issue #60): read-only view of the `ServerConfig` that the
  server owning the request runs with.
- HTTP request parsing is a pure core in `qummy/private/http_request_parse`,
  and the connection code applies its verdicts (issues #61, #62). Response and
  stream delivery share one seam (issue #63).
- Test tooling: one shared Nim lexer for the gates (issue #58), a ratchet on
  duplicated test lines (issue #59), and the API surface gate covers the
  private modules (issue #64).
- Fuzzing: the committed seed corpus replays on every test run, and a scheduled
  workflow runs longer fuzzing (issue #68).
- Docs: the benchmark notes describe the optional build flags for applications
  (issue #72).

## 0.14.2 - 2026-12-19

Patch release. Adds an opt-in SO_REUSEPORT for overlapping restarts on Linux.

- `ServerConfig.reusePort` (default `false`). Set it to `true` on Linux with
  `ioThreads = 1` to set `SO_REUSEPORT` so overlapping restarts can bind the
  same port (issue #54). While it is on, any process of the same user can bind
  the port.

## 0.14.1 - 2026-12-16

Patch release. Adds an opt-out for the signal handlers and moves the
compression dependency to qippy 0.2.0. No change to the public API of 0.14.0.

- Compression dependency moves from zippy (master commit) to qippy 0.2.0. Output stays valid gzip and zlib; no API change.
- `ServerConfig.installSignalHandlers` (default `true`). Set it to `false` and
  `serve` / `serveUnix` leave SIGTERM and SIGHUP alone: the application keeps
  its own handlers and calls `close()` itself (issue #49).

## 0.14.0 - 2026-12-14

Removes the APIs deprecated in 0.13.0, trims the internal surface that was
exported by accident, and fixes defects found by the 0.14.0 audit. The breaking
changes have upgrade recipes in
[MIGRATING.md](MIGRATING.md#upgrading-from-013x-to-0140).

### Breaking changes

- **Internal modules moved to `qummy/private/`:** `common`, `compression`,
  `http_conn`, `http_parse`, `internal`, `ip_limits`, `lifecycle`, `listener`,
  `log_escape`, `reactor`, `response_io`, `server_types`, `shutdown_signals`,
  `static_encoding`, `stream_registry`, `workers`, `ws_conn` and `ws_frames`.
  Import `qummy` instead; it re-exports the public symbols of these modules.
  The public modules (`cookies`, `fileloggers`, `health`, `helpers`, `metrics`,
  `middlewares`, `multipart`, `ratelimit`, `routers`, `static_files`,
  `trusted_proxy`) keep their paths.
- **Deprecated 0.13.0 APIs removed:** `serverConfig()`, `request.responded`,
  `RateLimiter.destroy()`, and the `PathParams` `toBase` converter. Use
  `defaultServerConfig()` with field assignments, `request.isResponded`,
  `limiter.close()`, and the `PathParams` accessors.
- **Deprecated `ResponseStream` procs removed:** `clearActiveStream`,
  `streamRegistered`, `isStreamAlive`, and `enqueueStreamBuffer`, with their
  reactor hooks and types. Use the procs in `qummy/private/stream_registry`.
- **`httpDateOf` removed:** use `formatHttpDate`, which takes the same Unix
  seconds.
- **Internal helpers unexported:** `waitCloseSignaling`, `stopStartedReactors`,
  `acceptClientWindows`, `printCloseReasons`, `afterRecv`, `headIsSent`,
  `sendCloseFrame`, `updateHandle2`, `noteClose`, and `unquoteEtag`.
- **Signature changes:** `headerContainsToken` takes `HttpHeaders` by value, and
  `rejectHttp` returns nothing.
- **Counter accessors removed:** the 15 single-counter procs on `Server`
  (`activeConnections`, `requestsTotal`, `tasksRejected` and the rest). Read
  the matching field of `server.metrics()`; MIGRATING.md maps each one.
- **Internal removals that show in the API gate:** the 3-argument
  `afterRecvHttp(Reactor, ...)` overload, `rejectForCapacity`, and
  `DataEntry.closeFrameSent`.
- **Cookies default to `Secure`:** `newCookie`, `deleteCookie` and the
  `Cookie` object default `secure` to true. Pass `secure = false` for
  plain-HTTP use.

### Added

- `httpDayNames` and `httpMonthNames` are exported from `qummy/http_parse`.
- `MultipartConfig` and `RequestIdConfig`, with `decodeMultipartToDir` and
  `requestIdMiddleware` overloads that take them. The parameter forms are
  unchanged.

### Deprecated

- `lfJson` is marked deprecated and still works. Use `lfText` for plain lines or
  `alfJson` for access logs.

### Fixed

- A failed signal install no longer starts the watcher thread it just rolled back.
- A WebSocket event dropped at the dispatch retry deadline is logged with that
  reason, not as "too many awaiting dispatch".
- The Linux `-d:nimdoc` build compiles again.
- Compressed responses are valid gzip/zlib again for bodies that put more than
  255 Huffman symbols at one code length: `qummy.nimble` requires zippy commit
  `e41dfa36` (guzba/zippy#111, untagged), because 0.10.20 emits an invalid
  stream for such bodies, `BestSpeed` included.

### Changed

- The default `echoLogger` drops `DebugLevel` lines, so a client sending bad
  requests no longer drives stdout writes. Pass a custom `logHandler` to see
  them.
- The test suite is free of deprecation and unused-import warnings. Shared
  helpers live in `tests/raw_tcp.nim` and `tests/raw_ws.nim`, and obsolete test
  files were removed or folded into their successors.
- The benchmark harness shares its plumbing in `bench/lib.sh`. Result files
  without a committed run record were removed; the remaining results are not
  re-measured.

### Known gaps

- Some audit items are partial. Test sleeps remain where they separate TCP
  segments or simulate slow handlers.
- The Zig benchmark source was not built for this release. The Rust and Fastify
  benchmark sources were checked on macOS only.

## 0.13.0 - 2026-12-06

Architectural cleanup, handle encapsulation, error-taxonomy unification, and
API quality improvements. Contains targeted breaking changes documented with
exact upgrade recipes in [MIGRATING.md](MIGRATING.md#upgrading-from-012x-to-0130).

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

Zero breaking API changes. Fixes shutdown semantics, hardens log escaping,
adds graceful SIGTERM/SIGHUP handling, and tightens the CI quality gates.

### Added

- **SIGTERM/SIGHUP graceful shutdown (POSIX):** `serve` installs handlers
  that run the full `close()` drain when a supervisor stops the process,
  instead of the default hard terminate. In-flight requests complete within
  `shutdownDrainTimeout`. See `docs/RUNBOOK.md` for operations guidance.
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
  reactor-core -> its lane's worker cores and back instead of contending on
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
  -0.6% median; ioThreads=1 control -0.1% median. Regression coverage in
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
  runs also wait for the macOS TIME_WAIT table to drain (real
  `Connection: close` churn exhausts the ephemeral-port range between
  back-to-back runs). The corrected result files
  (`bench/results/api-0e8aaa801105d34c48d5c47ec5a854822b3c791d-20261203.md` for macOS and
  `bench/results/api-18a4ee1e9f6c358491749b54d1fb0159c937c9f2-20261203.md` for the Linux container)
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

Zero breaking API changes. Version truth, release gates, platform evidence,
and documentation corrections.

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
hardening of `0.9.0`.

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
  `docs/RELEASING.md`, `docs/benchmarks.md`, and the 0.9 security hotspot
  review (removed in 0.14.0; frozen at
  <https://github.com/qouver/qummy/blob/0.9.1/docs/security-hotspot-review-0.9.md>).

## 0.9.0 - 2026-12-01

Zero breaking API changes. Kernel-assisted file transfer, a UNIX-domain
listener, a portable UTF-8 fast path, opt-in per-peer limits, a rate limiter,
Prometheus metrics, and a trusted-proxy resolver. Everything added is opt-in or
additive; a 0.8.0 server keeps its behavior unless it asks for a 0.9.0 feature.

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
deterministic CI quality gate. Includes three breaking API changes
(see `MIGRATING.md` for exact 1-line upgrades).

### Breaking changes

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

- Split the 4,523-line `src/qummy.nim` monolith into internal modules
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
- Atomic observability getters on `Server`: `activeConnections()`,
  `queuedTaskCount()`, `busyWorkerCount()`, `requestsTotal()`, `bytesRead()`,
  and `bytesWritten()`, alongside the existing rejection and WebSocket
  counters.
- Multi-reactor `ioThreads` option on `newServer` (default `1`): per-reactor
  `SO_REUSEPORT` listeners on Linux, a round-robin acceptor elsewhere, and
  `maxConnections` enforced globally.
- Opt-in `inlineHandler` option on `newServer` (default `false`) to run fast,
  non-blocking HTTP handlers directly on the owning IO reactor thread.
- Resource bounds that fail visibly instead of growing silently:
  - `maxConnections` (4096) and `maxQueuedTasks` (4096): a connection or
    request past the cap is answered `503` (WebSockets get a close frame) and
    counted by `connectionsRejected()` and `tasksRejected()`; rejections log at
    most once per five seconds. Failed `accept` calls are now logged
    (rate-limited) and counted by `acceptFailureCount()`.
  - `headerTimeout` (10 s), `bodyTimeout` (60 s), and `idleTimeout` (10 s)
    close silent or half-sent connections. `writeTimeout` (30 s) closes slow
    readers; `websocketIdleTimeout` (default `0.0`, disabled).
  - `maxQueuedBytes` (4 MB) bounds bytes queued for one connection. A
    WebSocket past it is closed with `1013` and counted by
    `slowConsumersClosed()`; `0` or less restores the old unbounded behavior.
  - `maxQueuedEventBytes` (1 MB) bounds inbound WebSocket events waiting for a
    worker. Past it, events are dropped and the connection closes with `1013`;
    see `eventBytesDropped()` and `retainedEventBytes()`.
  - `maxAwaitingDispatch` (1024) bounds WebSockets waiting for a worker slot;
    drops are counted by `websocketsDropped()`. Unlike the other bounds, `0`
    does not disable it.
- `shutdownDrainTimeout` (10 s): `close()` now stops accepting and reading but
  delivers every response already in flight before exiting; peers that stop
  reading are cut at the deadline. `0` or less restores the immediate destroy.
  Open WebSockets receive a `1001` (Going Away) Close frame.
- `QUMMY_CLOSE_REASONS=1` prints a per-reason count of closed connections (and
  accepted vs. failed `accept` calls) to stderr on drain and teardown. A
  diagnostic only; nothing is printed without the variable.
- `bench/run.sh` supports `QUMMY_WORKERS` and reports median `p50`/`p99`
  latency and `Peak RSS`.
- ThreadSanitizer (`-fsanitize=thread`) multithreaded tests in the `asan` CI
  job, keeping the five required CI check contexts unchanged.

### Fixed

HTTP/1.1 parsing and framing:

- Pipelined requests that arrive together are all answered, in order, at most
  16 per select pass; previously a client that pipelined hung. A peer that
  half-closes (`shutdown(SHUT_WR)`) after a complete request, or after coalesced
  pipelined requests, now gets its responses before the connection closes.
- `Transfer-Encoding` is read as a coding list: a request whose only coding is
  not `chunked`, or where `chunked` is not final, gets `400` and a close.
- Header lines are validated before becoming fields: names must be tokens,
  obs-fold lines and empty or malformed `Host` values are `400` (guards against
  request-smuggling disagreements with front-ends). Also `400`: a missing colon,
  an empty request-target, bad request-line delimiters or method tokens,
  control characters in targets and trailers, and an invalid `Host` port or
  IPv6 literal.
- Chunked bodies: trailing CRLF validated, trailer size bounded, overflow-safe
  chunk-size parsing, `Content-Length` leading zeros and whitespace before chunk
  extensions accepted, and zero-byte receive-buffer shifts guarded.
- A keep-alive connection no longer holds the receive buffer a large body grew
  (263 KB down to 31 KB per connection in the probe).

HTTP responses:

- Handlers that return without responding get an automatic `500` and a close
  instead of leaving the client hanging.
- A response that sets its own `Content-Length` is never compressed (the old
  order sent a gzipped body under the uncompressed length). Compression also
  parses `Accept-Encoding` `q`-values, merges `Vary`, and skips
  already-compressed MIME types.
- The status line keeps the space after the code when the reason is empty
  (`"200 "`, RFC 9112). 2xx, 3xx, and 4xx responses carry a `Date` header
  (a caller-set `Date` is kept). A response to `HEAD` carries no body but keeps
  the `Content-Length` the `GET` would send; a handler that relied on the body
  being written for `HEAD` loses it.
- `trySendHead` retries on `EAGAIN`/`EWOULDBLOCK` instead of closing. A queued
  response is written in the select pass that queued it, saving a loop wake per
  response.
- A log handler that raises no longer loses lines silently: the first failure
  writes one line to stderr.

Multipart:

- Bounded before decoding: the boundary is capped at 70 characters and the part
  loop at 256 parts (exactly 256 is allowed). Both answer `400` with
  `Connection: close` via the new `BadRequestError` (a `QummyError` subtype).
- Quote-aware `Content-Disposition` parsing, per-part header size caps, and
  strict CRLF boundary matching.

WebSocket:

- A handshake offering a version other than 13 gets `426` with
  `Sec-WebSocket-Version: 13`; `upgradeToWebSocket` raises the new
  `WebSocketVersionError` (a `QummyError`).
- Text messages that are not valid UTF-8 close with `1007` and never reach the
  handler. The check runs on the assembled message, so characters split across
  fragments still arrive. Coalesced frames after a queued `1007` close are no
  longer parsed.
- Ping, Pong, and Close frames between fragments of a data message are processed
  in place instead of ending the message (RFC 6455 5.4); control payloads no
  longer count toward `maxMessageLen`.
- The 64-bit frame payload length is read in full. Before, only the low 32 bits
  were read, so a frame declaring 2^32 + 5 bytes was parsed as 5 bytes plus
  smuggled frames (the shape behind CVE-2026-27889 and CVE-2026-43678). Bit 63
  set, or a length past `maxMessageLen`, now closes the connection first.
- Close-frame payloads, upgrade handshake fields, reserved opcodes, and
  outgoing control-frame sizes are validated.
- A close forced by a full task queue now reaches `onClose`/`onError` and has a
  deadline; previously the peer could hold a `maxConnections` slot with no timer.
  An application `close()` toward a peer that stopped reading is also timed out
  after 10 s.
- WebSocket queue state is keyed by connection identity instead of the socket
  descriptor, so a stale `WebSocket` handle on a reused descriptor is inert
  (`send()` and `close()` do nothing) instead of charging another connection.
  `send()` from `onClose` is a no-op.
- Entries for connections that vanished during an upgrade race are swept, and
  `activeWebSocketCount()` reads the live set.

Lifecycle, shutdown, and internals:

- The deadline sweep runs at most once per 500 ms instead of on every select
  pass (wrk `/fast` with 5,833 idle connections: 46k back to the 72k baseline
  req/s). A connection can live up to 500 ms past its deadline.
- `headerTimeout` and `bodyTimeout` are total phase deadlines, not reset by each
  received byte, so slow-trickle sockets cannot hold connections open.
- Atomic lifecycle transitions, bounded worker join on shutdown, guarded
  `destroy` for partially initialized servers, and a monotonic clock in
  `waitUntilReady`. Remaining queued requests are freed on forced `destroy`.
- `FileLogger` bounds its pending queue, exposes `droppedLines()`, guards
  `destroy`, and reports write errors. Rate-limited log timestamps use
  compare-and-swap (fixes a ThreadSanitizer data race).
- Router: incomplete `**` wildcard matches are rejected and stale `pathParams`
  are cleared before `404`/`405` handlers.
- `createListenerSocket` re-raises typed `OSError` for Nim 2.2.6, and the
  Alpine/musl test harness is portable.
- `tests/mutation_overlappingrecv.sh` finds the `moveMem` guards by
  `# overlap-shift-guard` anchors instead of line numbers.
- `bench/run.sh` builds again when `tests/config.nims` defines `useMalloc`
  (the benchmark build uses `--undef:useMalloc`), and every benchmark server
  reads `$PORT`.
- `tests/soak.py` phase `ws-cap` samples RSS every 200 ms and judges the peak
  instead of a single post-window reading.

### Changed

- The compression threshold is 2,048 bytes instead of 860, chosen from
  measurements in `docs/benchmarks.md` ("Compression Threshold"). A body above
  both this and a fronting proxy's threshold may be compressed twice.
- Hot-path HTTP and WebSocket performance:
  - Per-thread 1-second `httpDate()` cache, single-buffer response encoding with
    `writev`/`sendmsg` and `SO_NOSIGPIPE`, value-type `OutgoingBuffer`, pooled
    `RequestObj` slots, and pooled idle `recvBuf`.
  - Accept loop drains up to 64 sockets per pass with listen backlog 4096.
  - Cheaper URI parsing, header flag scanning, and CRLF scanning; no-op
    selector mask updates skipped.
  - 64-bit word-at-a-time WebSocket unmasking and same-pass frame writes.
  - Precompiled O(1) static route lookup and zero-allocation segment matching
    in `qummy/routers`.
  - Batched worker dispatch, O(1) queue swaps, coalesced reactor wakeups, and a
    cheaper timeout sweep.
  - Documented `workerThreads` tuning guidance in `newServer`.
- Internal modularization: HTTP parsing, response compression, and WebSocket
  framing moved to `src/qummy/http_parse.nim`, `src/qummy/compression.nim`, and
  `src/qummy/ws_frames.nim` without changing the public API.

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

### Breaking changes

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
