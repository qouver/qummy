# Qummy

**Qummy is the maintained fork of [Mummy](https://github.com/guzba/mummy), the
multithreaded HTTP 1.1 and WebSocket server written in Nim by Ryan Oldenburg.**
Upstream Mummy is no longer maintained: its last commit was 2026-04-30, three
pull requests have sat unmerged since 2025, and its author has said he is not
programming anymore. Qummy carries the fixes we need in production. It is
maintained by [qouver](https://github.com/qouver).

`nimble install qummy` once the package is in the nim-lang/packages registry.
Until then, install it straight from git:

`nimble install "https://github.com/qouver/qummy@0.6.1"`

```nim
import qummy
```

## Migrating from Mummy

Qummy 0.5.0 renamed the module. In every file that used Mummy:

| Before | After |
| --- | --- |
| `import mummy` | `import qummy` |
| `import mummy/routers` | `import qummy/routers` |
| `import mummy/multipart` | `import qummy/multipart` |
| `MummyError` | `QummyError` |
| `requires "mummy"` (or the vendored path) | `requires "qummy"` |

Nothing else in the API changed. Qummy **replaces** Mummy; never install both.
Qummy ships no `mummy` module, so a leftover `import mummy` either fails to
compile (only Qummy installed) or silently resolves to upstream Mummy 0.4.8
(both installed), bug included. Remove `mummy` from your dependencies in the
same change and grep the tree for `mummy` before you ship.

## What changed from upstream

The four overlapping receive-buffer fixes are `copyMem` -> `moveMem` in the HTTP
receive path, with `tests/test_overlappingrecv.nim` as the regression test: it
fails on the 0.4.8 source under AddressSanitizer and passes on Qummy. The module
rename landed in 0.5.0. Details are in [NOTICE](NOTICE) and the git history.

Bugs and pull requests: <https://github.com/qouver/qummy/issues>. Security
reports go through [SECURITY.md](SECURITY.md), never a public issue. Release
notes are in [CHANGELOG.md](CHANGELOG.md); how to build, test and send a change
is in [CONTRIBUTING.md](CONTRIBUTING.md).
Contact: 54365414+nferdazel@users.noreply.github.com.

## API reference

Generated from this repository at 0.5.0: <https://qouver.github.io/qummy/>
(`qummy.html` for the server, `routers.html`, `multipart.html`,
`fileloggers.html`). `src/` has not changed since 0.5.0, so the reference still
describes the latest release.

Everything below is upstream's README, rebranded to Qummy; the prose and the
benchmark numbers are Ryan Oldenburg's and refer to the upstream code.

---

![Github Actions](https://github.com/qouver/qummy/workflows/CI/badge.svg)

Qummy is a multi-threaded HTTP 1.1 and WebSocket server written entirely in Nim.

*A return to the ancient ways of threads.*

Qummy has been written specifically to maximize the performance of your server hardware without compromising on programmer happiness.

* Supports HTTP keep-alive and gzip response compression automatically.
* Built-in first-class WebSocket support.
* Multiplexed socket IO without the `{.async.}` price.

Qummy requires `--threads:on` and `--mm:orc` or `--mm:arc`, and Nim 2.2.6 or
newer. CI tests Nim 2.2.6 and 2.4.2 on glibc, and 2.2.6 on Alpine/musl, which
is what production runs.

The Qummy name is a play on Mummy, which refers to [historical Egypt stuff](docs/qummy.jpg).

## Sites using Mummy (upstream reports)

* [Mummy in Production #1](https://forum.nim-lang.org/t/9902) - 500+ HTTP requests per second on a small VM, very light use of CPU+RAM
* [Mummy in Production #2](https://forum.nim-lang.org/t/10066) - 100k concurrent WebSocket connections, room for 1M+

## Other libraries built to work with Mummy

* [Curly](https://github.com/guzba/curly/) - Makes using libcurl efficiently easy, great for HTTP RPC.
* [Ready](https://github.com/guzba/ready) - A Redis client for multi-threaded servers.

## How is Qummy different?

Qummy operates with this basic model: handle all socket IO on one thread and dispatch incoming HTTP requests and WebSocket events to a pool of worker threads. Your HTTP handlers probably won't even need to think about threads at all.

This model has many great benefits and is ready to take advantage of continued server core count increases (AMD just announced a 96 core 192 thread server CPU!).

## Why use Qummy instead of async?

* No more needing to use `{.async.}`, `Future[]`, `await` etc and deal with [functions having colors](https://journal.stuffwithstuff.com/2015/02/01/what-color-is-your-function/).

* Maintain the same excellent throughput of multiplexed nonblocking socket IO.

* No concern that one blocking or expensive call will stall your entire server.

* Async blocks on surprising things like DNS resolution and file reads which will stall all request handling.

* Simpler to write request handlers. Blocking the thread is totally fine! Need to make a Postgres query? No problem, just wait for the results.

* There is substantial advantage to writing simpler code vs theoretically fast but possibly convoluted and buggy code.

* Much simpler debugging. Async stack traces are huge and confusing.

* Easier error handling, just `try except` like you normally do. Uncaught exceptions in Qummy handlers also do not bring down your entire server.

* Qummy handles the threading and dispatch so your handlers may not need to think about threads at all.

* Takes advantage of multiple cores and the amazing work of the Nim team on ARC / ORC and Nim 2.0.

## Why prioritize WebSockets?

WebSockets are wonderful and can have substantial advantages over more traditional API paradigms like REST and various flavors of RPC.

Unfortunately, most HTTP servers pretend WebSockets don't exist.

This means developers need to hack support in through additional dependencies, hijacking connections etc and it all rarely adds up into something really great.

I see no reason why Websockets should not work exceptionally well right out of the box, saving developers a lot of uncertainty and time researching which of the possible ways to wedge WebSocket support in to an HTTP server is "best".

## What is Qummy not great for?

Everything comes with trade-offs. Qummy is focused on being an exceptional API server. Think REST, JSON, RPC, WebSockets, HTML from templates etc.

The property these share in common is they are all relatively memory-light. Most things are, which is great, but if you're specifically going to be serving a lot of very large files or expect large file uploads, Qummy is probably not the best choice unless your server has the RAM to handle the large files.

Why is Qummy not great for large files? This is because Qummy dispatches fully received in-memory requests to worker threads and sends in-memory responses. This is great for everything except very large files.

## Example HTTP server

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

`nim c --threads:on --mm:orc -r examples/basic_router.nim`

## Example WebSocket server

```nim
import qummy, qummy/routers

proc indexHandler(request: Request) =
  var headers: HttpHeaders
  headers["Content-Type"] = "text/html"
  request.respond(200, headers, """
  <script>
    var ws = new WebSocket("ws://localhost:8080/ws");
    ws.onmessage = function (event) {
      document.body.innerHTML = event.data;
    };
  </script>
  """)

proc upgradeHandler(request: Request) =
  let websocket = request.upgradeToWebSocket()
  websocket.send("Hello world from WebSocket!")

proc websocketHandler(
  websocket: WebSocket,
  event: WebSocketEvent,
  message: Message
) =
  case event:
  of OpenEvent:
    discard
  of MessageEvent:
    echo message.kind, ": ", message.data
  of ErrorEvent:
    discard
  of CloseEvent:
    discard

var router: Router
router.get("/", indexHandler)
router.get("/ws", upgradeHandler)

let server = newServer(router, websocketHandler)
echo "Serving on http://localhost:8080"
server.serve(Port(8080))
```

See the examples/ folder for more sample code, including an example WebSocket chat server.

`nim c --threads:on --mm:orc -r examples/basic_websockets.nim`

## Performance

Benchmarking HTTP servers is a bit like benchmarking running shoes.

Certainly, there are some terrible shoes to run in (heels, clogs, etc), but once you're in a reasonable pair of shoes it's the runner that's going to matter, not the shoes.

In this analogy, the runner is what your handlers are actually doing and the shoes are the HTTP server choice.

With that in mind, I suggest three priorities:

1) Ensure your HTTP server choice does not unnecessarily hamper performance.

2) Avoid HTTP servers that have easy performance vulnerabilities.

3) Prioritize what will enable you to write and maintain performant and reliable handlers.

I believe Qummy clears all three priorities:

1) Qummy prioritizes efficiency in receiving and dispatching incoming requests and sending outgoing responses. This means things like avoiding unnecessary memory copying, ensuring the CPU spends all of its time in your handlers.

2) Because Qummy uses multiplexed IO just like async, Qummy is not vulnerable to attacks like low-and-slow which traditionally multi-threaded servers are vulnerable to. Additionally, while a single blocking or CPU heavy operation can stall an entire async server, this is not a problem for Qummy.

3) Request handlers with Qummy are just plain-old inline Nim code. They have a straightforward request-in-response-out API. Keeping things simple is great for maintenance, reliability and performance.

## Benchmarks

Benchmarking was done on an Ubuntu 22.04 server with a 4 core / 8 thread CPU.

The tests/wrk_ servers that are being benchmarked attempt to simulate requests that take ~10ms to complete.

All benchmarks were tested by:

`wrk -t10 -c100 -d10s http://localhost:8080`

The exact commands for each server are:

### Qummy

`nim c --mm:orc --threads:on -d:release -r tests/wrk_qummy.nim`

Requests/sec: 9,547.56

### AsyncHttpServer

`nim c --mm:orc --threads:off -d:release -r tests/wrk_asynchttpserver.nim`

Requests/sec: 7,979.67

### HttpBeast

`nim c --mm:orc --threads:on -d:release -r tests/wrk_httpbeast.nim`

Requests/sec: 9,862.00

### Jester

`nim c --mm:orc --threads:off -d:release -r tests/wrk_jester.nim`

Requests/sec: 9,692.81

### Prologue

`nim c --mm:orc --threads:off -d:release -r tests/wrk_prologue.nim`

Requests/sec: 9,749.22

### NodeJS

`node tests/wrk_node.js`

Requests/sec:   8,544.60

### Go

`go run tests/wrk_go.go`

Requests/sec:   9,171.55

## Testing

A fuzzer has been run against Mummy's socket reading and parsing code to ensure Mummy does not crash or otherwise misbehave on bad data from sockets. You can run the fuzzer any time by running `nim c -r tests/fuzz_recv.nim`.
