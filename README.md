# Qummy

Multithreaded HTTP/1.1 and WebSocket server for Nim.

Qummy handles every socket on one thread and dispatches requests and WebSocket
events to a pool of worker threads, so your handlers stay ordinary blocking Nim
code. HTTP keep-alive, gzip response compression and WebSockets are part of the
server, not extra packages.

## Why this fork exists

Upstream [Mummy](https://github.com/guzba/mummy) has had no commits since
2026-04-30. We run it in production and need fixes nobody upstream will make,
so Qummy carries them. The fork is MIT, keeps upstream's copyright and
attribution (see [NOTICE](NOTICE)), and stays close enough to upstream that a
future sync remains possible.

## Requirements

- Nim 2.2.6 or newer.
- `--threads:on` and `--mm:orc` (or `--mm:arc`). `config.nims` sets both for
  compilers older than 2.0.
- `zippy`, `webby` and `crunchy`, resolved by nimble.

CI tests Nim 2.2.6 and 2.4.2 on glibc, and 2.2.6 on Alpine/musl, which is what
production runs.

## Install

From git, at the current release:

```
nimble install "https://github.com/qouver/qummy@0.6.1"
```

From the nim-lang registry, once published:

```
nimble install qummy
```

Then `import qummy`.

## Quick start: HTTP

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

```
nim c --threads:on --mm:orc -r examples/basic_router.nim
```

## Quick start: WebSocket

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

proc websocketHandler(websocket: WebSocket, event: WebSocketEvent, message: Message) =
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

```
nim c --threads:on --mm:orc -r examples/basic_websockets.nim
```

More sample code, including a chat server, is in `examples/`.

## Why threads instead of async

- No `{.async.}`, `Future[]`, `await` and no [coloured functions](https://journal.stuffwithstuff.com/2015/02/01/what-color-is-your-function/).
- Multiplexed socket IO gives the same throughput as async without its cost.
- One blocking or expensive call cannot stall the server, because it holds one
  worker thread, not the event loop.
- Handlers are plain inline Nim: blocking on a database query is fine, and
  `try`/`except` works the way you already use it.
- An uncaught exception in a handler does not bring the server down.

## What Qummy is not great for

Qummy is built for API servers (REST, JSON, RPC, WebSockets, HTML from
templates), and those are all memory-light. It is a poor fit for serving or
receiving very large files: requests are dispatched fully received and in
memory, so a large file costs its size in RAM per request in flight. Put a
reverse proxy or a streaming server in front of that traffic.

## What we changed from upstream

- **0.4.9**: four overlapping receive-buffer fixes, `copyMem` -> `moveMem`,
  with `tests/test_overlappingrecv.nim` as the regression test. It fails on the
  0.4.8 source under AddressSanitizer and passes here.
- **0.5.0**: the module and package are `qummy`. The API is unchanged apart
  from the import path and `MummyError` -> `QummyError`; see
  [docs/MIGRATING-FROM-MUMMY.md](docs/MIGRATING-FROM-MUMMY.md).
- **0.6.0**: Nim floor raised to 2.2.6, all nine tests plus the fuzzer run in
  CI, and two gates keep the receive-buffer fix from regressing: ASan on
  `test_overlappingrecv`, and a mutation job that puts `copyMem` back at every
  fixed site and requires the abort.
- **CI** also builds and tests on Alpine/musl, which is what production runs.

Fork point, upstream commits, attribution: [NOTICE](NOTICE). Release notes:
[CHANGELOG.md](CHANGELOG.md).

## Performance

`bench/run.sh` builds this repository and the comparable servers it can build
on the machine it runs on, measures all of them with wrk, and writes
`bench/results.md`. No number in this repository is typed by hand.

How to reproduce it, the current table, and why upstream's 2019 figures are
kept apart: [docs/benchmarks.md](docs/benchmarks.md).

## Documentation

| Document | What it covers |
| --- | --- |
| [docs/MIGRATING-FROM-MUMMY.md](docs/MIGRATING-FROM-MUMMY.md) | moving a project from mummy to qummy |
| [docs/benchmarks.md](docs/benchmarks.md) | benchmark method, current numbers, upstream history |
| [NOTICE](NOTICE) | fork point, attribution, license |
| [CHANGELOG.md](CHANGELOG.md) | release notes |
| [CONTRIBUTING.md](CONTRIBUTING.md) | building, testing, sending a change |
| [SECURITY.md](SECURITY.md) | reporting a vulnerability |

API reference: <https://qouver.github.io/qummy/>. It was generated at 0.5.0 and
`src/` has not changed since, so it describes the current release.

Bugs and pull requests go to <https://github.com/qouver/qummy/issues>. Security
reports go through [SECURITY.md](SECURITY.md), never a public issue.

## License

MIT. Upstream's copyright notice is kept byte-identical in [LICENSE](LICENSE);
the fork's changes are under the same license. See [NOTICE](NOTICE).
