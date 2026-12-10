<p align="center">
  <img src="docs/qummy.jpg" alt="Qummy" width="160">
</p>

<h1 align="center">Qummy</h1>

<p align="center">
  Multithreaded HTTP/1.1 and WebSocket server for Nim, forked from
  <a href="https://github.com/guzba/mummy">Mummy</a>.<br>
  Handlers are ordinary blocking code: no <code>{.async.}</code>, no
  <code>Future[]</code>, no
  <a href="https://journal.stuffwithstuff.com/2015/02/01/what-color-is-your-function/">coloured functions</a>.
</p>

<p align="center">
  <a href="https://github.com/qouver/qummy/actions/workflows/ci.yml"><img src="https://github.com/qouver/qummy/actions/workflows/ci.yml/badge.svg" alt="CI status"></a>
  <a href="https://github.com/qouver/qummy/releases/latest"><img src="https://img.shields.io/github/v/release/qouver/qummy" alt="Latest release"></a>
  <img src="https://img.shields.io/badge/license-MIT-green" alt="License MIT">
  <img src="https://img.shields.io/badge/nim-%3E%3D%202.2.6-yellow" alt="Nim >= 2.2.6">
</p>

## Why qummy

- **Blocking handlers, no async coloring.** Every socket lives on an IO
  reactor thread and each request is dispatched to a worker pool, so a
  handler may block (database calls, `sleep`, blocking I/O) without stalling
  other connections, and an uncaught exception in a handler does not take the
  server down.
- **Benchmarks.** On the corrected Linux epoll API-mix table the inline
  configuration leads every scenario and the default dispatched configuration
  beats go in every keep-alive scenario; method and numbers are in
  [docs/benchmarks.md](docs/benchmarks.md).
- **Memory.** Peak RSS on the hello workloads runs 8.4-18.8 MB across the
  committed result files, depending on configuration and platform.
- **Fork provenance.** The fork point is recorded in [NOTICE](NOTICE), every
  upstream backlog item has a per-item decision in
  [docs/UPSTREAM.md](docs/UPSTREAM.md), and the full change record since the
  fork is [CHANGELOG.md](CHANGELOG.md).

## Quick start

```sh
nimble install qummy
```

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

`server.serve(Port(8080))` binds `localhost` by default; in containers or
public listeners pass an explicit address such as `server.serve(Port(8080), "0.0.0.0")`.
Protocol and overload rejections (`400`, `413`, `503`) include `Connection: close`
and close the socket after writing the response.

```sh
nim c --threads:on --mm:orc -r examples/basic_router.nim
curl http://localhost:8080/
```

Needs Nim 2.2.6 or newer, `--threads:on` and `--mm:orc` (or `--mm:arc`).
On the 2.4 line use 2.4.2: 2.4.0 ships an ORC destructor segfault under
`-d:release` ([nim-lang/Nim#26707](https://github.com/nim-lang/Nim/issues/26707),
fixed in 2.4.2) and no 2.4.1 exists.
Pin a specific release:

```sh
nimble install qummy@0.13.0
```

The dependency floors in
`qummy.nimble` are minimums; the exact CI-tested pins are in
[docs/DEPENDENCIES.md](docs/DEPENDENCIES.md). CI tests Nim 2.2.6 and 2.4.2 on
glibc and 2.2.6 on Alpine/musl, the production target.

`examples/` has the rest: WebSocket servers, path and query parameters,
multipart uploads, custom 404 pages, file logging and a database handler.
Most need only the packages above; `basic_database.nim` also needs
`waterpark`, and `advanced_websockets.nim` needs `ready` plus a running Redis
server.

<details>
<summary><strong>Capabilities</strong></summary>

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
- Bounds and observability: `ServerConfig` (start from `defaultServerConfig()`) sets connection, queue,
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

</details>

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
- Inline: `newInlineServer(handler)` (or `inlineHandler = true` in the config)
  runs handlers on the reactor threads and removes the dispatch handoff, the
  highest-throughput setup for non-blocking handlers. Any blocking call inside
  an inline handler stalls every connection on that reactor until it returns;
  if a handler can block, keep `newServer`.

<details>
<summary><strong>Supported platforms</strong></summary>

The selector backend is Nim's `selectors` default per OS: epoll on Linux,
kqueue on macOS and the BSDs, `select` on Windows (no IOCP).

| Platform | Selector backend | Evidence | Known deltas | Status |
| --- | --- | --- | --- | --- |
| Linux glibc (amd64) | epoll | `ci.yml` full suite on Nim 2.2.6 and 2.4.2 | none known | supported |
| Linux musl (Alpine, amd64) | epoll | `ci.yml` `musl`: overlapping-recv, HTTP, router, helpers, middlewares, cookies suites | production target; WebSocket and static-file paths untested on musl | supported |
| macOS | kqueue | `macos.yml` (non-required): style, quality gate, `test_sendfile`, `test_unix_socket` | only the sendfile and AF_UNIX suites run on kqueue; the HTTP and WebSocket suites are Linux-only | best-effort |
| Windows | `select` | `windows.yml` (non-required): typecheck plus ten portable suites | closing a connection with unread data sends RST, which can discard a queued response | best-effort |
| FreeBSD, OpenBSD, NetBSD | kqueue | `bsd-check.yml`: FreeBSD compile gate (OpenBSD/NetBSD unchecked), no runtime runner yet | static-file containment never executed on a BSD | compile-gated |
| Linux arm64 | epoll | benchmarks only | no CI job | not gated |
| 32-bit and big-endian | n/a | none | the pinned musl image digest covers `linux/armv7`; the job runs amd64 only | out of scope |

</details>

## Documentation

| Document | Contents |
| --- | --- |
| [docs/benchmarks.md](docs/benchmarks.md) | benchmark method, workloads, caveats |
| [docs/RUNBOOK.md](docs/RUNBOOK.md) | sizing a deployment: fds, memory, threads, signals |
| [docs/CONCURRENCY.md](docs/CONCURRENCY.md) | threading model and lock order |
| [docs/DEPENDENCIES.md](docs/DEPENDENCIES.md) | dependency policy |
| [docs/RELEASING.md](docs/RELEASING.md) | release procedure |
| [docs/REQUIREMENTS.md](docs/REQUIREMENTS.md) | requirements and their evidence |
| [MIGRATING.md](MIGRATING.md) | moving a project from Mummy to Qummy |
| [CHANGELOG.md](CHANGELOG.md) | release notes |
| [CONTRIBUTING.md](CONTRIBUTING.md) | building, testing, sending a change |
| [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md) | expected behavior in the project |
| [docs/UPSTREAM.md](docs/UPSTREAM.md) | per-item decisions on the upstream Mummy backlog |
| [SECURITY.md](SECURITY.md) | reporting a vulnerability, privately |
| [NOTICE](NOTICE) | fork point, attribution, license |
| [docs/security-hotspot-review-0.9.md](docs/security-hotspot-review-0.9.md) | historical: 0.9.x security hotspot sign-off |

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
