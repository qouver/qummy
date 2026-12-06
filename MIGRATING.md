# Moving from Mummy to Qummy

Qummy 0.5.0 renamed the module. The API is otherwise unchanged: this is a
mechanical rename plus a dependency swap.

## The rename

| Before | After |
| --- | --- |
| `import mummy` | `import qummy` |
| `import mummy/routers` | `import qummy/routers` |
| `import mummy/multipart` | `import qummy/multipart` |
| `import mummy/fileloggers` | `import qummy/fileloggers` |
| `MummyError` | `QummyError` |
| `requires "mummy"` (or a vendored path) | `requires "qummy"` |

## Never install both

Qummy ships no `mummy` module. A leftover `import mummy` therefore either fails
to compile (only Qummy installed) or silently resolves to upstream Mummy 0.4.8
(both installed), receive-buffer bug included. That second case compiles and
runs, which is why it is worth checking.

Remove `mummy` from your dependencies in the same change, then before you ship:

```sh
grep -rn "import mummy\|requires \"mummy\"" .
```

## Upgrading from 0.7.x to 0.8.0

Qummy `0.8.0` ships a modular internal core, composable `Router` middleware and
route groups, `Request.locals`, and **three focused breaking API changes**:

### 1. `newServer` tuning kwargs moved to `ServerConfig`

Simple call sites (`newServer(handler)`, `newServer(handler, wsHandler)`,
`newServer(handler, logHandler = logger)`) are **unchanged**. Call sites that
passed tuning kwargs now pass `config = serverConfig(...)`:

```nim
# Before (0.7.x):
let server = newServer(handler, workerThreads = 8, maxConnections = 2048, idleTimeout = 15.0)

# After (0.8.0):
let server = newServer(
  handler,
  config = serverConfig(workerThreads = 8, maxConnections = 2048, idleTimeout = 15.0)
)
```

`validate(config)` now fails closed with `QummyError` on any negative, `NaN`,
or `+Inf` timeout (`0.0` explicitly disables a timeout), invalid bounds, or
`workerThreads = 0` when `inlineHandler = false` or `websocketHandler != nil`.

### 2. Duplicate `respond()` is now a no-op

Calling `request.respond(...)` a second time after a non-1xx response (or after
`startStream` / `upgradeToWebSocket`) now logs at `InfoLevel` and returns
immediately instead of writing a second response on the wire. This protects
keep-alive pipelining in middleware chains.

### 3. `Router.routes` is now private and `405` emits `Allow`

`Router.routes` is no longer exported directly; use `router.routeCount()` to
inspect how many routes are registered (for example, replace
`router.routes.len` with `router.routeCount()`). Default `405 Method Not Allowed`
responses now include the RFC 9110 §15.5.6 `Allow` header, and custom
`methodNotAllowedHandler` procs can read it via `request.allowedMethods()`.

## Upgrading from 0.8.0 to 0.9.0

**No breaking changes.** Every 0.9.0 addition is opt-in or additive; a server
that compiles against 0.8.0 compiles unchanged. The things worth knowing about:

- **New config fields.** `serverConfig(...)` gained `trustedProxies`,
  `maxConnectionsPerPeer`, `overloadRetryAfter`, and `fileTransferTimeout`.
  Their defaults keep the 0.8.0 behaviour: no proxy is trusted, there is no
  per-peer cap, `fileTransferTimeout` defaults to `300.0` seconds for
  `sendfile` transfers, and `503`s do carry the new `Retry-After: 1`. Set
  `overloadRetryAfter = 0` to keep the old header-less `503`.
- **`retainedEventBytes` is still a `proc` with the same signature** and now
  reads an atomic. Nothing to change.
- **`respond()` gained no new required arguments.** Headers added through
  `request.responseHeaders` are folded in; an explicitly passed header wins.

```sh
nimble install qummy@0.9.1
```

## Upgrading from 0.10.x to 0.11.0

No API changes; one default changes behavior.

- **`ioThreads` now defaults to one reactor per core** (previously `1`).
  Measured effect on the default dispatched mode: +17-33% throughput on
  epoll, +4-15% on kqueue (`docs/benchmarks.md`). Those figures were
  cross-sitting; a committed same-sitting kqueue A/B now exists at
  `bench/results/paired-iothreads-hello.md` and reads higher (+36%
  median). Two things to check when upgrading:
  - **File descriptors:** each reactor costs about three fds at startup
    (selector plus wakeup pipe). Under a tight `ulimit -n` (roughly below
    `10 + 3 x cores`), either raise the limit or set `ioThreads`
    explicitly; startup fails fast with `Too many open files` otherwise.
  - **Per-connection ordering assumptions:** connections are now spread
    across reactors, so two connections from one client may be served by
    different threads. Anything keyed to a single reactor (in-process
    connection registries without a lock, for example) needs the same
    synchronization it would need for any multi-threaded server.
  - To keep the previous behavior exactly: `serverConfig(ioThreads = 1)`.
- **`inlineHandler` stays opt-in.** If your handlers never block, see
  "Choosing a configuration" in the README: `inlineHandler = true` removes
  the dispatch handoff and is the highest-throughput setup on both
  selector backends.

## Upgrading from 0.9.x to 0.10.0

Move past 0.9.1 to get `413` on oversized bodies instead of a dropped
connection: 0.9.2 changed the parser to answer `413 Payload Too Large` where
0.9.1 silently closed the socket.

**No breaking changes.** Every 0.10.0 addition is opt-in or additive; a server
that compiles against 0.9.1 compiles unchanged. The things worth knowing
about:

- **New middlewares.** `accessLogMiddleware` logs each request as text or
  JSON (query strings are off by default so tokens do not land in logs), and
  `bodyLimitMiddleware` enforces a per-route `413` ceiling under the global
  `maxBodyLen`.
- **Health and readiness probes.** `qummy/health` adds `healthHandler` and a
  drain-aware `readinessHandler`; `server.isDraining()` flips as soon as
  `close()` starts draining, so a readiness probe reports `503` during the
  drain window.
- **Precompressed static assets.** `StaticDirConfig` gained
  `precompressedBrotli` and `precompressedGzip` (both default `false`). When
  enabled, `staticDirHandler` serves `.br`/`.gz` sidecars through the same
  descriptor-validated containment path with `Vary: Accept-Encoding` and
  per-encoding `ETag`s; `Range` requests keep the uncompressed file.
- **Router `mount` and opt-in `HEAD`.** `router.mount(prefix, subRouter)`
  copies a sub-router's routes with composed middleware. Setting
  `router.autoHead = true` (default `false`, so existing `405` behavior is
  unchanged) answers `HEAD` requests to a `GET`-only route with the `GET`
  handler; the wire body is stripped and `Content-Length` is kept. An
  explicit `HEAD` route always wins over the fallback.
- **Typed helpers.** `qummy/helpers` adds `param`/`paramInt`/`query`/
  `queryInt` (plus non-raising `tryParamInt`/`tryQueryInt`), `bearerToken`,
  `respondNoContent`, and RFC 9457 `respondProblem`.
- **BSD static-file containment.** On FreeBSD, OpenBSD and NetBSD,
  `staticDirHandler` no longer needs the canonical-path re-verification
  (`/proc/self/fd`, `F_GETPATH`): the component-wise `openat` walk from a
  pinned root descriptor that 0.9.1 introduced is now itself the containment
  proof.
- **Dot-segment hardening.** With `allowDotfiles = false`, intermediate path
  segments with dot-names are now rejected before symlink expansion even when
  the final target is a non-dot in-root file (`404`; previously served on
  Linux and macOS).

```sh
nimble install qummy@0.10.0
```

## 0.12.x to 0.13.0

### `ServerObj` nests `config: ServerConfig` and drops dead fields

`newServer(...)`, `defaultServerConfig()`, and `serverConfig(...)` call sites
are unchanged. Code that read configuration fields directly off a `Server`
handle now reads them through `server.config`:

```nim
# Before (0.12.x):
let limit = server.maxBodyLen
let threads = server.ioThreads

# After (0.13.0):
let limit = server.config.maxBodyLen
let threads = server.config.ioThreads
```

The 21 duplicated fields moved under `server.config` are: `ioThreads`,
`inlineHandler`, `tcpNoDelay`, `maxHeadersLen`, `maxBodyLen`, `maxMessageLen`,
`maxConnections`, `maxQueuedTasks`, `maxQueuedBytes`, `maxQueuedEventBytes`,
`maxAwaitingDispatch`, `headerTimeout`, `bodyTimeout`, `idleTimeout`,
`writeTimeout`, `websocketIdleTimeout`, `shutdownDrainTimeout`,
`fileTransferTimeout`, `trustedProxies`, `maxConnectionsPerPeer`, and
`overloadRetryAfter`.

Five unused legacy fields were removed from `ServerObj`: `taskQueue`,
`taskQueueLock`, `taskQueueCond`, `waitingWorkers`, and `destroyCalled`.

### Internal handle fields hidden on `ServerObj`, `RequestObj`, `ResponseStream`, and `WebSocket`

Internal runtime state on all four handle types is now unexported and
unreachable via `import qummy`:

- **`ServerObj`**: keeps `config: ServerConfig` public; internal reactors,
  worker lanes, locks, queues, sockets, handlers, and raw atomic counters are
  hidden. Use `server.metrics()`, `server.isDraining()`, and the counter
  accessors (`activeConnections()`, `queuedTaskCount()`, `busyWorkerCount()`,
  `requestsTotal()`, `bytesRead()`, `bytesWritten()`, and rejection counters).
- **`RequestObj`**: keeps the 12 HTTP request fields public (`httpVersion`,
  `httpMethod`, `uri`, `path`, `queryParams`, `pathParams`, `headers`, `body`,
  `responseHeaders`, `remoteAddress`, `locals`, `responseStatus`). Transport,
  inline-dispatch, stream, and memoization internals (`server`, `clientSocket`,
  `clientId`, `reactorIdx`, `reqClose`, `reqKeepAlive`, `responseState`,
  `allowMethods`, `inlineDataEntry`, `inlineNeedsClose`, `streamSerial`,
  `requestGeneration`, `cookiesParsed`, `parsedCookies`, `clientIpCached`,
  `cachedClientIp`) are hidden. Use `request.responded()`,
  `request.allowedMethods()`, `request.cookies()`, and `request.clientIp()`.
- **`ResponseStream`**: all internal fields (`server`, `clientSocket`,
  `clientId`, `reactorIdx`, `serial`, `requestGeneration`, `request`,
  `inlineDataEntry`, `inlineNeedsClose`, `closeConnection`, `isHead`, `closed`)
  are hidden. Interact via `startStream`, `writeChunk`, `finish`, and
  `qummy/helpers` (`isOpen`, `sendEvent`, `sendComment`).
- **`WebSocket`**: all internal fields (`server`, `clientSocket`, `clientId`,
  `reactorIdx`) are hidden and raw struct construction is disallowed. Interact
  via `upgradeToWebSocket`, `send`, `close`, `$`, `hash`, and `==`.

### `Middleware` and `RequestErrorHandler` relocated (no code change required)

`Middleware` and `RequestErrorHandler` moved from `qummy/routers` to
`qummy/server_types` and are re-exported from both `qummy` and `qummy/routers`
with identical type identity. `qummy/middlewares` and `qummy/ratelimit` no
longer pull in `qummy/routers`.

### Predictability updates (`newInlineServer` and duplicate-response log level)

- **`newInlineServer(...)`** is available as an explicit, greppable constructor
  for inline mode (`config.inlineHandler = true`, defaulting `workerThreads = 0`
  when `websocketHandler == nil`). Existing `newServer(..., config = serverConfig(inlineHandler = true))`
  call sites keep working.
- **Duplicate `respond()`, `respondFile()`, `startStream()`, and `upgradeToWebSocket()`**
  calls on an already-answered request now log at `ErrorLevel` instead of
  `InfoLevel`, so handler double-response bugs remain visible under error-only
  log filters.

### `serverConfig()` deprecated (removed in 0.14.0)

`serverConfig(...)` is now marked `{.deprecated.}`. Start from
`defaultServerConfig()` and override fields directly, or construct
`ServerConfig` directly:

```nim
var cfg = defaultServerConfig()
cfg.workerThreads = 8
cfg.maxConnections = 2048
let server = newServer(handler, config = cfg)
```

### Unified `QummyError` taxonomy and explicit `{.raises.}` annotations

- **`Router.mount` / `RouteGroup.mount` and `bodyLimitMiddleware`** now raise
  `QummyError` on invalid prefixes, detached groups, or negative limits
  (previously `ValueError`), matching `addRoute`, `joinRoutePath`,
  `corsMiddleware`, and `validate(config)`. Standalone value parsers and
  formatters (`parseCidr`, `formatSetCookie`, `setCookie`, `deleteCookie`)
  continue to raise `ValueError`.
- **`compressBody`** (`qummy/compression`) now wraps `ZippyError` in
  `QummyError` (`{.raises: [QummyError], gcsafe.}`), removing the third-party
  exception from Qummy's effect contract.
- **`waitUntilReady` and router registration procs** (`use`, `addRoute`,
  `mount`, `get`, `head`, `post`, `put`, `delete`, `options`, `patch`) now
  declare explicit `{.raises: [QummyError].}` pragmas; `toHandler` declares
  `{.raises: [].}`.

### `ReactorObj.activeStreams` removed

The write-only `activeStreams` `HashSet` on `ReactorObj` was collapsed into
`activeStreamSerials` inside `qummy/stream_registry` (`activeStreamsLen`
remains as the atomic length mirror).

### API quality additions, deprecations, and notes

- **`FileLogger.logHandler(minLevel = DebugLevel)`** (`qummy/fileloggers`):
  returns a `LogHandler` closure so `newServer(handler, logHandler = logger.logHandler(InfoLevel))`
  works without a hand-written wrapper proc.
- **`ServerConfig.compressionThreshold`**: configures the minimum body size in
  bytes for automatic gzip/deflate compression (default `2048`, matching
  `responseCompressionThreshold`; `0` disables automatic compression; negative
  values fail `validate(config)` with `QummyError`).
- **Naming aliases and deprecations (removed in 0.14.0)**:
  - `request.isResponded()` replaces `request.responded()` (deprecated).
  - `limiter.close()` replaces `limiter.destroy()` on `RateLimiter` (deprecated).
  - `RequestLocals` gains `items`; `PathParams` gains `len`, `items`, and
    `clear`, and its `toBase` converters are deprecated.
- **Effect and `sink` tightenings**:
  - Metric getters in `qummy` (`connectionsRejected`, `activeWebSocketCount`,
    `perPeerConnectionsRejected`, `tasksRejected`, `acceptFailureCount`,
    `slowConsumersClosed`, `websocketsDropped`, `retainedEventBytes`,
    `eventBytesDropped`) now declare `{.raises: [], gcsafe.}`.
  - `sendEvent` and `sendComment` (`qummy/helpers`) now accept `sink string`.
- **`qummy/static_files` no longer re-exports `std/times`**: callers that
  relied on transitive `times` symbols should add `import std/times`.
- **Documented conventions kept for compatibility**:
  - `respond(request, statusCode, headers, body)` keeps headers-before-body
    for httpbeast/mummy lineage, `respondText`/`respondHtml`/`respondJson`
    keep body-before-headers, `redirect(request, location, statusCode = 302, headers)`
    keeps `location` second, and `getCookie` stays alongside `setCookie` and
    `deleteCookie` in `qummy/cookies`.
  - `qummy` re-exports `webby/httpheaders` and `webby/queryparams`;
    `qummy/middlewares` re-exports `qummy/ratelimit`.

---

## One release at a time

Nothing in the public API broke between 0.4.8 and 0.7.x beyond the 0.5.0 rename
and the additive options and fixes in [CHANGELOG.md](CHANGELOG.md). `0.8.0`
introduces the three breaking changes documented above. If you were running a
vendored 0.4.8 with the `copyMem` -> `moveMem` patches copied in by hand, delete
the vendor directory and install the package through Nimble:

```sh
nimble install qummy
```

Qummy carries those patches with regression and mutation gates that upstream's
tree does not have.

## Requirements change

Since 0.6.0 Qummy requires Nim 2.2.6 or newer, `--threads:on` and `--mm:orc`
(or `--mm:arc`). A project still on Nim 1.6.x cannot install it; raise the
toolchain first. On the 2.4 line use 2.4.2: 2.4.0 has an ORC destructor
segfault under `-d:release` (nim-lang/Nim#26707, fixed in 2.4.2) and no
2.4.1 exists.

## Compatibility policy

Qummy follows SemVer 2.0.0, read for a 0.x line as follows:

- **Minor releases are additive by default.** New procs, new modules, new
  config fields with behaviour-preserving defaults. A server that compiles
  against the previous minor compiles unchanged, unless that minor's
  migration note says otherwise.
- **Breaking changes ship only in a minor release and only with a migration
  note in this file.** 0.8.0 is the model: three breaking changes, each with
  an exact upgrade recipe above.
- **Patch releases are fixes only.** No API additions and no behaviour change
  beyond the defect being fixed.

Deprecations use Nim's `deprecated` pragma on the symbol, so the compiler
warns at every call site. A deprecation is announced in the changelog one
minor release before the symbol is removed, and the removal itself carries a
migration note here.

`ServerObj` fields are governed by this policy: renaming or removing an
exported field is a breaking change that ships in a minor release with a
migration note.

This policy governs API shape. The support window is the adjacent promise in
[SECURITY.md](SECURITY.md): only the latest minor release gets security fixes.

## What Qummy changes after the fork point

The upstream project stopped at 0.4.8, and Qummy preserves its API with
additive capabilities and hardening:

- **0.4.9**: four overlapping receive-buffer fixes, `copyMem` -> `moveMem`,
  with `tests/test_overlappingrecv.nim` as the regression test. It fails on the
  0.4.8 source under AddressSanitizer and passes here.
- **0.5.0**: the module and package are `qummy`. The API is unchanged apart
  from the import path and `MummyError` -> `QummyError`.
- **0.6.0**: Nim floor raised to 2.2.6, all tests plus fuzzers run in
  CI, and two gates keep the receive-buffer fix from regressing: ASan on
  `test_overlappingrecv`, and a mutation job that puts `copyMem` back at every
  fixed site and requires the abort.
- **0.7.1**: RFC 9110/9112/6455 and multipart security hardening, connection
  and queue bounds/timeouts, ThreadSanitizer CI coverage, hot-path performance
  optimizations (including O(1) static routing, multi-reactor `ioThreads`, and
  opt-in `inlineHandler`), plus additive IPv6/dual-stack listeners, chunked
  streaming/SSE, incremental multipart parsing/temp-file spilling, and atomic
  metrics getters. Zero breaking API changes.
- **0.8.0**: modular internal architecture (`src/qummy.nim` reduced to a clean
  public facade over focused internal modules), `ServerConfig`,
  strict HTTP response lifecycle and duplicate-`respond()` no-op,
  `Request.locals`, `Router` middleware/groups and RFC 9110 `405 Allow`,
  8/8 ASan mutation coverage (including `multipart.nim`), and a
  deterministic quality gate.
- **0.9.0**: `sendfile` file responses and `staticDirHandler`, `serveUnix`,
  portable UTF-8 fast path, `request.responseHeaders` and the middleware suite,
  cookies, helpers, `maxConnectionsPerPeer`, trusted-proxy resolution with a
  fail-closed `X-Forwarded-For` walk, an O(1) LRU token-bucket rate limiter,
  Prometheus 0.0.4 metrics and a lock-free `ServerMetrics` snapshot, `503
  Retry-After`, JSON file logging, an 80% coverage gate, and a chaos soak
  harness. Zero breaking API changes.
- **0.9.1**: security, reactor, protocol, and CI hardening across the entire
  codebase (strict allocation-free HTTP date parsing and FD ownership guard in
  `static_files`, serialized cross-segment HTTP/1.1 pipelining, bounded 0-byte
  WebSocket frame queuing, `FileLogger` nil/double-close and shutdown write
  serialization, reactor shutdown/inline/accept safety, RFC 9110 zlib `deflate`,
  `Router` `**` backtracking, multi-`Cookie` parsing with `maxAge = -1` default,
  Windows `SOMAXCONN`/`accept` fixes, and isolated macOS + higher-FD soak CI).
  Zero breaking API changes.
- **0.10.0**: `accessLogMiddleware` and `bodyLimitMiddleware`, drain-aware
  health/readiness probes with `server.isDraining()`, precompressed `.br`/`.gz`
  `sendfile` sidecars, `Router.mount` with opt-in `autoHead`,
  typed request helpers (`paramInt`, `queryInt`, `bearerToken`) with RFC 9457
  `respondProblem` and `respondNoContent`, BSD `openat` static-file
  containment, Windows runtime CI, and optional cross-language benchmark rows
  (`axum`, `fastify`). Zero breaking API changes.
- CI also builds and tests on Alpine/musl, which is what production runs.

Fork point, upstream commits and attribution: [NOTICE](NOTICE). Release notes:
[CHANGELOG.md](CHANGELOG.md).
