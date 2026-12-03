# Qummy

Multithreaded HTTP/1.1 and WebSocket server for Nim, forked from
[Mummy](https://github.com/guzba/mummy). Every socket lives on an IO reactor
thread and each request or WebSocket event is dispatched to a pool of worker
threads, so handlers are ordinary blocking Nim code: no `{.async.}`, no
`Future[]`, no
[coloured functions](https://journal.stuffwithstuff.com/2015/02/01/what-color-is-your-function/).
A blocking call holds one worker thread instead of stalling the event loop,
and an uncaught exception in a handler does not take the server down. Qummy
targets API servers (REST, JSON, RPC, WebSockets, SSE, HTML from templates),
memory-light workloads, and is memory-light itself.

## Install

```sh
nimble install qummy
```

Or pin a specific release:

```sh
nimble install qummy@0.11.2
```

```nim
import qummy
```

The `qummy.nimble` dependency floors (`zippy >= 0.10.20`, `webby >= 0.2.1`,
`crunchy >= 0.1.11`) are minimums; a consumer build resolves the newest
compatible release. The exact CI-tested pins are listed in
[docs/DEPENDENCIES.md](docs/DEPENDENCIES.md). Needs Nim 2.2.6 or newer,
`--threads:on` and `--mm:orc` (or `--mm:arc`). CI tests Nim 2.2.6 and 2.4.2
on glibc, and 2.2.6 on Alpine/musl, which is what production runs.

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

`examples/` has the rest: WebSocket servers, routers with path and query
parameters, multipart uploads, custom 404 pages, file logging and a database
handler. Most need only the packages above; `basic_database.nim` also needs
`waterpark`, and `advanced_websockets.nim` needs `ready` plus a running Redis
server.

## Capabilities

- HTTP/1.1 and WebSockets: keep-alive, pipelining, RFC 9110 `Accept-Encoding`
  `q`-value gzip/deflate compression with `Vary: Accept-Encoding`, and RFC
  6455 WebSocket upgrades and framing.
- Networking: IPv6 and dual-stack listeners, a UNIX socket listener
  (`serveUnix`), and one IO reactor per core by default (`ioThreads`), with
  `SO_REUSEPORT` accept on Linux.
- Streaming: chunked responses and Server-Sent Events via
  `startStream`/`writeChunk`/`finish`, plus streaming multipart parsing with
  temp-file spilling (`MultipartStreamParser`, `decodeMultipartToDir`).
- Router: `qummy/routers` precompiles static routes into a hash table,
  supports `router.use` and `router.group` middleware chains,
  `router.mount`, optional `router.autoHead`, RFC 9110 `Allow` on `405`, and
  dynamic segments without per-request allocations.
- Bounds and observability: `serverConfig(...)` sets connection, queue,
  timeout and shutdown limits with fail-closed validation; `server.metrics()`
  returns a lock-free `ServerMetrics` snapshot, rendered in Prometheus text
  format 0.0.4 by `qummy/metrics`.
- Static files: `qummy/static_files` serves `respondFile` (kernel `sendfile`,
  `ETag`/`304`, `Range`) and `staticDirHandler` with descriptor-based
  containment and precompressed `.br`/`.gz` sidecar negotiation.
- Middleware and helpers: `qummy/middlewares` (CORS, security headers,
  request ID, recovery, logging, per-route body limits), `qummy/cookies`,
  `qummy/helpers`, `qummy/health` probes, `qummy/trusted_proxy` and
  `qummy/ratelimit`.

`request.body` is received in RAM up to `maxBodyLen` before dispatch. For
multi-GB uploads or raw large-file transfers, put a reverse proxy in front of
that traffic.

## Performance

`bench/run.sh` builds every server it can build on the machine it runs on,
measures each one with wrk, and writes the table to `bench/results/`, named
after the commit whose tree it measured. Nothing in this repository is a
typed number. Method, workloads and how to read the rows:
[docs/benchmarks.md](docs/benchmarks.md).

### Choosing a configuration

Qummy has two canonical configurations:

- Default (dispatched): handlers run on the worker pool, so they may block
  (database calls, `sleep`, blocking I/O) without stalling other connections.
  This is the shipped default and the safe choice. Reactors scale with cores
  by default (`ioThreads`).
- Inline: `serverConfig(inlineHandler = true)` runs handlers on the reactor
  threads and removes the dispatch handoff, the highest-throughput setup for
  non-blocking handlers. Any blocking call inside an inline handler stalls
  every connection on that reactor until it returns; if a handler can block,
  keep the default.

### Supported platforms

The selector backend is Nim's `selectors` default per OS: epoll on Linux,
kqueue on macOS and the BSDs, `select` on Windows (no IOCP).

| Platform | Selector backend | Evidence | Known deltas | Status |
| --- | --- | --- | --- | --- |
| Linux glibc (amd64) | epoll | `ci.yml` full suite on Nim 2.2.6 and 2.4.2 | none known | supported |
| Linux musl (Alpine, amd64) | epoll | `ci.yml` `musl`: HTTP, router, helpers, middlewares, cookies suites | production target; WebSocket and static-file paths untested on musl | supported |
| macOS | kqueue | `macos.yml` (non-required): style, quality gate, `test_sendfile`, `test_unix_socket` | the kqueue event loop is not exercised by the test suite | best-effort |
| Windows | `select` | `windows.yml` (non-required): typecheck plus ten portable suites | closing a connection with unread data sends RST, which can discard a queued response | best-effort |
| FreeBSD, OpenBSD, NetBSD | kqueue | `bsd-check.yml`: compile gate, no runtime runner yet | static-file containment never executed on a BSD | compile-gated |
| Linux arm64 | epoll | benchmarks only | no CI job | not gated |
| 32-bit and big-endian | n/a | none | the pinned musl image digest covers `linux/armv7`; the job runs amd64 only | out of scope |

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

API reference: <https://qouver.github.io/qummy/>, generated from `src/` with
`nim doc` and rebuilt with each release.

Bugs and pull requests go to <https://github.com/qouver/qummy/issues>.
Security reports go through [SECURITY.md](SECURITY.md), never a public issue.

## License

MIT. Qummy is a fork of [Mummy](https://github.com/guzba/mummy) by Ryan
Oldenburg; [LICENSE](LICENSE) keeps his copyright byte-identical and
[NOTICE](NOTICE) records the fork point and the first changes after it. The
full post-fork change record is [CHANGELOG.md](CHANGELOG.md) and the git
history.
