# Qummy

Multithreaded HTTP/1.1 and WebSocket server for Nim.

Every socket lives on an IO reactor thread and each request or WebSocket event
is dispatched to a pool of worker threads, so handlers are ordinary blocking Nim
code. HTTP/1.1 keep-alive, gzip/deflate compression, WebSockets, IPv6/dual-stack
listeners, chunked streaming/SSE, and streaming multipart parsing ship with the
server.

## Install

```sh
nimble install qummy
```

Or pin a specific release:

```sh
nimble install qummy@0.10.1
```

```nim
import qummy
```

The `qummy.nimble` dependency floors (`zippy >= 0.10.20`, `webby >= 0.2.1`,
`crunchy >= 0.1.11`) are minimums, not pins: a consumer build resolves the
newest compatible release. CI tests the exact pins listed in
[docs/DEPENDENCIES.md](docs/DEPENDENCIES.md) (zippy 0.10.20, webby 0.2.1,
crunchy 0.1.11, plus test-only whisky 0.1.3 and jsony 1.1.6), so those are the
versions tag 0.10.x is known to build and pass with.

Needs Nim 2.2.6 or newer, `--threads:on` and `--mm:orc` (or `--mm:arc`);
`config.nims` sets the last two for compilers older than 2.0. Dependencies
resolve through nimble. CI tests Nim 2.2.6 and 2.4.2 on glibc, and 2.2.6 on
Alpine/musl, which is what production runs. Isolated non-required workflows
additionally cover macOS (`sendfile`, `AF_UNIX`) and Windows (runtime test
suite).

## Capabilities

- **HTTP/1.1 and WebSockets**: keep-alive, pipelining, RFC 9110 `Accept-Encoding`
  `q`-value gzip/deflate compression with `Vary: Accept-Encoding`, and RFC 6455
  WebSocket upgrades and framing.
- **IPv6 and dual-stack**: `server.serve(Port(8080), "::")` binds a dual-stack
  listener where supported (`"::1"` for IPv6 loopback, `"0.0.0.0"` for IPv4).
- **Streaming responses and SSE**: `startStream`, `writeChunk`, and `finish`
  write chunked HTTP/1.1 responses and Server-Sent Events incrementally.
- **Streaming multipart and temp-file spilling**: `MultipartStreamParser`
  (`initMultipartParser`, `feed`, `finish`) parses multipart payloads
  incrementally, and `decodeMultipartToDir` spills parts above a threshold to
  randomized `0600` temp files (released via `cleanup`).
- **O(1) static router with middleware & route groups**: `qummy/routers`
  precompiles static routes into a hash table, supports global `router.use`
  and scoped `router.group` middleware chains, composes sub-routers with
  `router.mount(prefix, subRouter)`, optionally answers `HEAD` from the
  matching `GET` route via `router.autoHead`, emits RFC 9110 `Allow` on `405`,
  and matches dynamic segments without per-request allocations.
- **Bounds, timeouts, and observability**: `newServer(..., config = serverConfig(...))`
  configures `maxConnections`, `maxConnectionsPerPeer`, `maxQueuedTasks`,
  `maxQueuedBytes`, `maxQueuedEventBytes`, `maxAwaitingDispatch`,
  `headerTimeout`, `bodyTimeout`, `idleTimeout`, `writeTimeout`,
  `websocketIdleTimeout`, `shutdownDrainTimeout`, and `fileTransferTimeout` with
  fail-closed validation. `server.metrics()` returns a `ServerMetrics` snapshot
  (active connections and WebSockets, queue depths, `2xx`..`5xx` response
  classes, bytes, rejections, dropped events) read without taking a lock, and
  `qummy/metrics` renders it in the Prometheus text exposition format 0.0.4.
- **Static files over `sendfile`**: `qummy/static_files` provides `respondFile`
  (kernel `sendfile`, `ETag`/`304`, `Range`/`206`/`416`) and
  `staticDirHandler`, whose containment check runs on the open descriptor rather
  than the path string. With `precompressedBrotli`/`precompressedGzip` it
  serves `.br`/`.gz` sidecars through the same descriptor-validated path, with
  RFC 9110 `Accept-Encoding` q-value negotiation, `Vary: Accept-Encoding`, and
  per-encoding `ETag`s.
- **Health and readiness probes**: `qummy/health` provides `healthHandler`
  (liveness, mount at `/healthz`) and a drain-aware `readinessHandler` with
  pluggable checks, and `server.isDraining()` reports the shutdown drain
  state from an atomic, without taking a lock.
- **UNIX socket listener**: `server.serveUnix("/run/app.sock")` serves on an
  `AF_UNIX` stream socket, replacing a stale socket but never a live one, and
  unlinking only the socket it bound.
- **Opt-in connection and request limits**: `maxConnectionsPerPeer` (IPv6
  aggregated by `/64`), `qummy/trusted_proxy` for `X-Forwarded-For` resolution
  behind a known proxy plus an exact-match WebSocket `Origin` check, and
  `qummy/ratelimit` for a token-bucket limiter with `429`/`Retry-After`.
- **Middleware and helpers**: `qummy/middlewares` (CORS with `Vary: Origin`,
  security headers, request ID, recovery, text/JSON access logging with query
  strings off by default, per-route `413` body limits), `qummy/cookies`
  (RFC 6265 with `__Host-`/`__Secure-` and `SameSite=None`+`Secure`
  enforcement), and `qummy/helpers` (`respondText`/`Html`/`Json`, `redirect`,
  SSE, `paramInt`/`queryInt`, `bearerToken`, `respondNoContent`, RFC 9457
  `respondProblem`).
- **Scaling**: one IO reactor per core by default (`ioThreads`); on Linux
  each reactor accepts via `SO_REUSEPORT`, elsewhere reactor 0 accepts and
  distributes round-robin. Set `ioThreads = 1` to pin a single reactor.
  `inlineHandler = true`
  is strictly opt-in for fast, non-blocking HTTP handlers executed directly on
  the IO reactor thread — **any blocking I/O, sleep, or slow compute inside an
  inline handler stalls every connection on that reactor**.

### Supported platforms

The selector backend is Nim's `selectors` default per OS: epoll on Linux,
kqueue on macOS and the BSDs, `select` on Windows (no IOCP).

| Platform | Selector backend | Evidence | Known deltas | Status |
| --- | --- | --- | --- | --- |
| Linux glibc (amd64) | epoll | `ci.yml` `test`: full suite on Nim 2.2.6 and 2.4.2, fuzzers, examples, quality gate | none known | supported |
| Linux musl (Alpine, amd64) | epoll | `ci.yml` `musl`: overlapping-recv, HTTP, router, helpers, middlewares, cookies suites | production target; WebSocket and static-file paths still untested on musl | supported |
| macOS | kqueue | `macos.yml` (non-required): style, quality gate, `test_sendfile`, `test_unix_socket` | the kqueue event loop is not exercised by the test suite, only two syscall tests run | best-effort |
| Windows | `select` | `windows.yml` (non-required): typecheck of all modules plus ten portable suites | closing a connection with unread data sends RST, which can discard a queued response (`517a8f5`) | best-effort |
| FreeBSD, OpenBSD, NetBSD | kqueue | `bsd-check.yml`: compile gate via `nim check --os:freebsd`, no runtime runner yet (open item) | static-file containment is a compile-time-checked claim, never executed on a BSD | compile-gated |
| Linux arm64 | epoll | benchmarks only, on a laptop-class container | no CI job | not gated |
| 32-bit and big-endian | n/a | none | the pinned musl image digest covers `linux/armv7` but the job runs amd64 only | out of scope |

## Hello, world

```nim
import qummy, qummy/routers

proc indexHandler(request: Request) =
  var headers: HttpHeaders
  headers["Content-Type"] = "text/plain"
  request.respond(200, headers, "Hello, World!")

var router: Router
router.get("/", indexHandler)

let server = newServer(router)
echo "Serving on http://localhost:8080"
server.serve(Port(8080))
```

```sh
nim c --threads:on --mm:orc -r examples/basic_router.nim
curl http://localhost:8080/
```

## WebSockets

```nim
import qummy, qummy/routers

proc indexHandler(request: Request) =
  var headers: HttpHeaders
  headers["Content-Type"] = "text/html"
  request.respond(200, headers, """<script>
    var ws = new WebSocket("ws://localhost:8080/ws");
    ws.onmessage = function (event) { document.body.innerHTML = event.data; };
  </script>""")

proc upgradeHandler(request: Request) =
  let websocket = request.upgradeToWebSocket()
  websocket.send("Hello world from WebSocket!")

proc websocketHandler(
  websocket: WebSocket,
  event: WebSocketEvent,
  message: Message
) =
  case event:
  of MessageEvent: echo message.kind, ": ", message.data
  else: discard

var router: Router
router.get("/", indexHandler)
router.get("/ws", upgradeHandler)

let server = newServer(router, websocketHandler)
echo "Serving on http://localhost:8080"
server.serve(Port(8080))
```

```sh
nim c --threads:on --mm:orc -r examples/basic_websockets.nim
```

`examples/` has the rest: a chat server, routers with path and query
parameters, multipart uploads, custom 404 pages, file logging and a database
handler. Most need only the packages above; two need one more each.
`basic_database.nim` imports `waterpark`, and `advanced_websockets.nim` imports
`ready`:

```sh
nimble install -y "waterpark@0.1.7" "ready@0.1.9"
nim c --threads:on --mm:orc -r examples/basic_database.nim
```

`advanced_websockets.nim` also wants a Redis server running, since Ready is a
Redis client.

## Why threads instead of async

- No `{.async.}`, no `Future[]`, no `await`, and no
  [coloured functions](https://journal.stuffwithstuff.com/2015/02/01/what-color-is-your-function/).
- Multiplexed socket IO gives the throughput of async without its cost.
- A blocking or expensive call holds one worker thread instead of stalling the
  event loop.
- Handlers are plain inline Nim, so blocking on a query and `try`/`except` work
  the way they do everywhere else.
- An uncaught exception in a handler does not take the server down.

## When Qummy is not the right fit

It is built for API servers: REST, JSON, RPC, WebSockets, SSE, and HTML from
templates. Those are memory-light, and Qummy is too.

Outgoing responses can stream in chunks (`startStream`/`writeChunk`/`finish`)
and multipart bodies can be parsed incrementally or spilled to temporary files
(`MultipartStreamParser`, `decodeMultipartToDir`), but incoming `request.body`
is still received in RAM up to `maxBodyLen` before dispatch. For multi-GB
uploads or raw large-file transfers, put a reverse proxy in front of that
traffic.

## Performance

`bench/run.sh` builds every server it can build on the machine it runs on,
measures each one with wrk, and writes the table to `bench/results/<commit>.md`,
named after the commit whose tree it measured. The file records the date, the
machine, the toolchain, the wrk arguments and the raw output. Nothing in this
repository is a typed number.

```
brew install wrk
./bench/run.sh
```

The API-mix suite (`bench/run_api.sh`) measures qummy in its two canonical
configurations: the default dispatched mode (blocking-safe, handlers on a
worker pool) and inline mode (`inlineHandler = true`, handlers on the reactor
thread, higher throughput for non-blocking handlers).

Method, workloads and how to read the rows: [docs/benchmarks.md](docs/benchmarks.md).

### Choosing a configuration

- **Default (dispatched):** handlers run on the worker pool, so they may
  block (database calls, `sleep`, blocking I/O) without stalling other
  connections. This is the shipped default and the safe choice. Reactors
  scale with cores by default (`ioThreads`).
- **Inline:** `serverConfig(inlineHandler = true)` runs
  handlers on the reactor threads and removes the dispatch handoff — the
  highest-throughput setup, and the one to use for non-blocking handlers.
  Warning: any blocking call inside an inline handler stalls every
  connection on that reactor until it returns; if a handler can block, keep
  the default.

## Documentation

| Document | Contents |
| --- | --- |
| [docs/benchmarks.md](docs/benchmarks.md) | benchmark method, workloads, caveats |
| [docs/security-hotspot-review-0.9.md](docs/security-hotspot-review-0.9.md) | 0.9.x security hotspot sign-off |
| [MIGRATING.md](MIGRATING.md) | moving a project from Mummy to Qummy |
| [CHANGELOG.md](CHANGELOG.md) | release notes |
| [CONTRIBUTING.md](CONTRIBUTING.md) | building, testing, sending a change |
| [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md) | expected behavior in the project |
| [docs/UPSTREAM.md](docs/UPSTREAM.md) | per-item decisions on the upstream Mummy backlog |
| [SECURITY.md](SECURITY.md) | reporting a vulnerability, privately |
| [NOTICE](NOTICE) | fork point, attribution, license |

API reference: <https://qouver.github.io/qummy/>. It is generated from `src/`
with `nim doc` and rebuilt with each release, so it describes the tagged tree
rather than a hand-maintained copy.

Bugs and pull requests go to <https://github.com/qouver/qummy/issues>. Security
reports go through [SECURITY.md](SECURITY.md), never a public issue.

## License

MIT. Qummy is a fork of [Mummy](https://github.com/guzba/mummy) by Ryan
Oldenburg; [LICENSE](LICENSE) keeps his copyright byte-identical and
[NOTICE](NOTICE) records the fork point and the first changes after it. The
full post-fork change record is [CHANGELOG.md](CHANGELOG.md) and the git
history.
