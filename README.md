# Qummy

Multithreaded HTTP/1.1 and WebSocket server for Nim.

Every socket lives on one thread and each request or WebSocket event is
dispatched to a pool of worker threads, so handlers are ordinary blocking Nim
code. HTTP keep-alive, gzip response compression and WebSockets ship with the
server.

## Install

```sh
nimble install "https://github.com/qouver/qummy@0.6.1"
```

```nim
import qummy
```

Needs Nim 2.2.6 or newer, `--threads:on` and `--mm:orc` (or `--mm:arc`);
`config.nims` sets the last two for compilers older than 2.0. Dependencies
resolve through nimble. CI tests Nim 2.2.6 and 2.4.2 on glibc, and 2.2.6 on
Alpine/musl, which is what production runs.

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

It is built for API servers: REST, JSON, RPC, WebSockets, HTML from templates.
Those are memory-light, and Qummy is too.

It is a poor fit for moving very large files. A request is dispatched fully
received and held in memory, so a large body costs its size in RAM per request
in flight. Put a reverse proxy or a streaming server in front of that traffic.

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

Method, workloads and how to read the rows: [docs/benchmarks.md](docs/benchmarks.md).

## Documentation

| Document | Contents |
| --- | --- |
| [docs/benchmarks.md](docs/benchmarks.md) | benchmark method, workloads, caveats |
| [docs/upstream-sync.md](docs/upstream-sync.md) | syncing from upstream Mummy, and the sync log |
| [MIGRATING.md](MIGRATING.md) | moving a project from Mummy to Qummy |
| [CHANGELOG.md](CHANGELOG.md) | release notes |
| [CONTRIBUTING.md](CONTRIBUTING.md) | building, testing, sending a change |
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
[NOTICE](NOTICE) records the fork point and every change after it.
