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
runs, so check for it.

Remove `mummy` from your dependencies in the same change, then before you ship:

```sh
grep -rn "import mummy\|requires \"mummy\"" .
```

## Upgrading from 0.7.x to 0.8.0

Qummy `0.8.0` ships a modular internal core, composable `Router` middleware and
route groups, `Request.locals`, and three breaking API changes:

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

`serverConfig` was removed in 0.14.0. On 0.14.0, build the config from
`defaultServerConfig()` as shown in
[Upgrading from 0.13.x to 0.14.0](#upgrading-from-013x-to-0140).

`validate(config)` now fails closed with `QummyError` on any negative, `NaN`,
or `+Inf` timeout (`0.0` explicitly disables a timeout), invalid bounds, or
`workerThreads = 0` when `inlineHandler = false` or `websocketHandler != nil`.

### 2. Duplicate `respond()` is now a no-op

Calling `request.respond(...)` a second time after a non-1xx response (or after
`startStream` / `upgradeToWebSocket`) now logs at `InfoLevel` and returns
immediately instead of writing a second response on the wire. This protects
keep-alive pipelining in middleware chains. The log level became `ErrorLevel`
in 0.13.0; see [Predictability updates](#predictability-updates-newinlineserver-and-duplicate-response-log-level).

### 3. `Router.routes` is now private and `405` emits `Allow`

`Router.routes` is no longer exported directly; use `router.routeCount()` to
inspect how many routes are registered (for example, replace
`router.routes.len` with `router.routeCount()`). Default `405 Method Not Allowed`
responses now include the RFC 9110 §15.5.6 `Allow` header, and custom
`methodNotAllowedHandler` procs can read it via `request.allowedMethods()`.

## Upgrading from 0.8.0 to 0.9.0

**No breaking changes.** Every 0.9.0 addition is opt-in or additive; a server
that compiles against 0.8.0 compiles unchanged. Changes:

- **New config fields.** `serverConfig(...)` gained `trustedProxies`,
  `maxConnectionsPerPeer`, `overloadRetryAfter`, and `fileTransferTimeout`.
  Their defaults keep the 0.8.0 behavior: no proxy is trusted, there is no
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

## Upgrading from 0.9.x to 0.10.0

Move past 0.9.1 to get `413` on oversized bodies instead of a dropped
connection: 0.9.2 changed the parser to answer `413 Payload Too Large` where
0.9.1 silently closed the socket.

**No breaking changes.** Every 0.10.0 addition is opt-in or additive; a server
that compiles against 0.9.1 compiles unchanged. Changes:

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

## Upgrading from 0.10.x to 0.11.0

No API changes; one default changes behavior.

- **`ioThreads` now defaults to one reactor per core** (previously `1`).
  The committed measurement is a kqueue A/B in
  `bench/results/paired-iothreads-hello.md`, discussed in
  [docs/benchmarks.md](docs/benchmarks.md); there is no committed epoll
  measurement. Two things to check when upgrading:
  - **File descriptors:** each reactor holds about 6 fds on Linux (derived
    from the code) and 10 on macOS (measured). Size
    `ulimit -n >= maxConnections + 10 x ioThreads + 10`, or set `ioThreads`
    explicitly; startup fails fast with `Too many open files` otherwise. See
    [docs/RUNBOOK.md](docs/RUNBOOK.md).
  - **Per-connection ordering assumptions:** connections are now spread
    across reactors, so two connections from one client may be served by
    different threads. Anything keyed to a single reactor (in-process
    connection registries without a lock, for example) needs the same
    synchronization it would need for any multi-threaded server.
  - To keep the previous behavior exactly, set `ioThreads = 1` on the config.
- **`inlineHandler` stays opt-in.** If your handlers never block,
  `inlineHandler = true` removes the dispatch handoff; see
  [Choosing a configuration](README.md#choosing-a-configuration).

## Upgrading from 0.11.x to 0.12.0

**No breaking API changes.** Three behaviors change at runtime:

- **`serve` and `serveUnix` handle SIGTERM and SIGHUP (POSIX).** They now run
  the full `close()` drain instead of letting the process terminate hard.
  In-flight requests complete within `shutdownDrainTimeout`. See
  [docs/RUNBOOK.md](docs/RUNBOOK.md).
- **Malformed multipart bodies answer `400`, not `500`.** Structural errors
  now raise `BadRequestError`, which is still a `QummyError`, so existing
  `except QummyError` blocks keep working.
- **`writeChunk` can return `false`.** Streamed bytes now count against the
  connection's `maxQueuedBytes`; past the cap the chunk is refused and the
  connection closes once queued bytes flush. Stop writing when it returns
  `false`.

## Upgrading from 0.12.x to 0.13.0

### `ServerObj` nests `config: ServerConfig` and drops dead fields

`newServer(...)` and `defaultServerConfig()` call sites are unchanged
(`serverConfig(...)` still works but is deprecated, see below). Code that read
configuration fields directly off a `Server` handle now reads them through
`server.config`:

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
  `cachedClientIp`) are hidden. Use `request.isResponded()`,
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

## Upgrading from 0.13.x to 0.14.0

### Internal modules moved to `qummy/private/`

The public API is `qummy` plus `qummy/cookies`, `fileloggers`, `health`,
`helpers`, `metrics`, `middlewares`, `multipart`, `ratelimit`, `routers`,
`static_files` and `trusted_proxy`, which keep their paths. Every other module
moved under `qummy/private/` and is internal: it can change in any release.

| 0.13.x import | 0.14.0 |
| --- | --- |
| `qummy/common` | `qummy` (re-exports the whole module) |
| `qummy/server_types` | `qummy` (`Request`, `Server`, `ServerConfig`, `WebSocket`, `Message`, handler types) |
| `qummy/response_io` | `qummy` (`respond`, `send`, `close`, `startStream`, `writeChunk`, `finish`, `upgradeToWebSocket`, `mergeResponseHeaders`) |
| `qummy/ip_limits` | `qummy` (`normalizePeerKey`) |
| any other moved module | `qummy/private/<name>` (internal, no stability promise) |

### Deprecated APIs from 0.13.0 removed

- `serverConfig(...)` is removed. Start from `defaultServerConfig()` and set the
  fields you need:

  ```nim
  var cfg = defaultServerConfig()
  cfg.workerThreads = 4
  cfg.maxQueuedBytes = 1024 * 1024
  let server = newServer(handler, config = cfg)
  ```

  Before 0.14.0 the two constructors gave the same defaults, so this changes no
  behavior.
- `CorsConfig()`, `SecurityHeadersConfig()` and `RateLimitConfig()` now start
  with the defaults that `defaultCorsConfig()` and its siblings return. Before,
  a bare constructor gave empty or zero fields. If you build these types
  directly, check every field you did not set.
- `request.responded` is removed. Use `request.isResponded`.
- `RateLimiter.destroy()` is removed. Use `limiter.close()`.
- The `PathParams` `toBase` converter is removed. Use the accessors:
  `request.pathParams["id"]`, `len`, `items`, and `clear`.

### Deprecated stream procs removed

The `ResponseStream` procs deprecated in 0.13.0 are gone. They were reactor
plumbing, exported by accident. Stream from a handler with the public API:
`startStream`, `writeChunk` and `finish`. The `qummy/private/stream_registry`
procs behind them have no stability promise.

| Removed | Public replacement |
| --- | --- |
| `clearActiveStream` | `finish`. Returning from the handler without it also finishes and closes the stream |
| `streamRegistered` | none needed: `writeChunk` returns `false` once the stream is unusable |
| `isStreamAlive` | the result of `writeChunk`: `false` when the stream is closed, `HEAD`, or the peer is gone |
| `enqueueStreamBuffer` | `writeChunk` |

The reactor hook fields and the `ClearStreamProc`, `EnqueueStreamProc` and
`StreamRegisteredProc` types that served them are internal and removed too.

### `httpDateOf` renamed to `formatHttpDate`

`httpDateOf(epochSeconds)` is removed. `formatHttpDate(sec)` takes the same
`int64` Unix seconds and returns the same IMF-fixdate string.

### Internal helpers are no longer exported

`waitCloseSignaling`, `stopStartedReactors`, `acceptClientWindows`,
`printCloseReasons`, `afterRecv`, `headIsSent`, `sendCloseFrame`,
`updateHandle2`, `noteClose` and `unquoteEtag` were exported by accident. Code
outside the library should call `close()` and `serve` instead.

### Other internal changes that show in the API gate

- `headerContainsToken` takes `HttpHeaders` by value instead of `var`. Existing
  call sites still compile.
- `rejectHttp` returns nothing, and the 3-argument `afterRecvHttp(Reactor, ...)`
  overload and `rejectForCapacity` are removed.
- `DataEntry.closeFrameSent` is removed; `closeFrameSentAt > 0` says the same.
- `httpDayNames` and `httpMonthNames` are new exports of `qummy/private/http_parse`.

### Counter accessors removed: use `metrics()`

The single-counter procs on `Server` are removed. `server.metrics()` returns a
`ServerMetrics` snapshot with every counter; read the field you need.

| Removed | 0.14.0 |
| --- | --- |
| `activeConnections()` | `server.metrics().activeConnections` |
| `activeWebSocketCount()` | `server.metrics().activeWebSockets` |
| `queuedTaskCount()` | `server.metrics().queuedTasks` |
| `busyWorkerCount()` | `server.metrics().busyWorkers` |
| `requestsTotal()` | `server.metrics().requestsTotal` |
| `bytesRead()` | `server.metrics().bytesReadTotal` |
| `bytesWritten()` | `server.metrics().bytesWrittenTotal` |
| `connectionsRejected()` | `server.metrics().connectionsRejectedTotal` |
| `perPeerConnectionsRejected()` | `server.metrics().perPeerConnectionsRejectedTotal` |
| `tasksRejected()` | `server.metrics().tasksRejectedTotal` |
| `acceptFailureCount()` | `server.metrics().acceptFailuresTotal` |
| `slowConsumersClosed()` | `server.metrics().slowConsumersClosedTotal` |
| `websocketsDropped()` | `server.metrics().websocketsDroppedTotal` |
| `retainedEventBytes()` | `server.metrics().retainedEventBytes` |
| `eventBytesDropped()` | `server.metrics().eventBytesDroppedTotal` |

### `lfJson` is deprecated

`lfJson` still works in 0.14.0 and is marked `{.deprecated.}`. For plain log
lines use `lfText`. For access logs use `accessLogMiddleware(AccessLogConfig(format: alfJson))`.
Pairing `lfJson` with `alfJson` double-encodes the message.

### Cookies are Secure by default

`newCookie`, `deleteCookie` and a bare `Cookie(...)` now default `secure` to
true, so every `Set-Cookie` carries `Secure` unless you opt out. Browsers drop
`Secure` cookies over plain HTTP, so a plain-HTTP setup (local development
without TLS) must restore the old behaviour explicitly:

```nim
request.setCookie(newCookie("session", id, secure = false))
```

### `request.rawPath` and path decoding

`request.path` is unchanged: it decodes `%2F` to `/` and keeps `..` segments,
so a handler that builds a file path from it must use a safe join; the new
`request.rawPath` returns the path as sent, undecoded.

### Config objects for multipart and request IDs

`decodeMultipartToDir` and `requestIdMiddleware` gain overloads that take
`MultipartConfig` and `RequestIdConfig`. The parameter forms still work; no
change is required.

```nim
let entries = request.decodeMultipartToDir(MultipartConfig(tempDir: dir))
router.use(requestIdMiddleware(RequestIdConfig(headerName: "X-Trace-Id")))
```

## Upgrading from 0.15.x to 0.16.0

0.16.0 changes how WebSocket handlers see Ping frames and the inbound byte cap.
Neither change alters a signature, so the code still compiles. Check these
items if your handlers reply to Ping or release state in `onClose`.

### WebSocket Ping is answered by the library

Each Ping now gets a Pong with the same payload (RFC 6455 5.5.2). The handler
still receives the Ping event. An application that also replies with a Pong
makes each Ping get two Pongs, so remove the reply. Before (0.15.x):

```nim
of MessageEvent:
  if message.kind == Ping:
    websocket.send("", Pong)
```

In 0.16.0 that branch needs no code for Ping. Delete the reply and keep any
other handling of the event.

### WebSocket closed by the inbound byte cap

When the inbound byte cap closes a WebSocket, the handler now receives exactly
one `onClose`, after the events it already got. No message event and no
`onError` follows. A handler that frees per-connection state in `onClose` now
frees it on this path too. Check any code that assumed this path sent no close
event.

### Connection dropped from a full awaiting-dispatch table

A WebSocket dropped because the awaiting-dispatch table is full still receives
no `onClose`. The peer gets close 1013. This limitation remains in 0.16.0, so
do not rely on `onClose` alone to release state for such a connection.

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

The supported Nim versions and build flags are in the README's
[Requirements](README.md#requirements); 0.14.0 raises the floor to Nim 2.4.2.
A project on an older toolchain cannot install it; raise the toolchain first.

## Compatibility policy

Qummy follows SemVer 2.0.0, read for a 0.x line as follows:

- **Minor releases are additive by default.** New procs, new modules, new
  config fields with behavior-preserving defaults. A server that compiles
  against the previous minor compiles unchanged, unless that minor's
  migration note says otherwise.
- **Breaking changes ship only in a minor release and only with a migration
  note in this file.** 0.8.0 is the model: three breaking changes, each with
  an exact upgrade recipe above.
- **Patch releases are fixes only.** No API additions and no behavior change
  beyond the defect being fixed.

Deprecations use Nim's `deprecated` pragma on the symbol, so the compiler
warns at every call site. A deprecation is announced in the changelog one
minor release before the symbol is removed, and the removal itself carries a
migration note here.

Exported fields on public types (`ServerConfig`, `RequestObj`,
`ServerObj.config`) are governed by this policy: renaming or removing one is a
breaking change that ships in a minor release with a migration note.

This policy governs API shape. The support window is the adjacent promise in
[SECURITY.md](SECURITY.md): only the latest minor release gets security fixes.

Fork point, upstream commits and attribution: [NOTICE](NOTICE).
