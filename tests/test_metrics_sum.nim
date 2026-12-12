## Request-path counters live in per-reactor and per-worker slots.
## After a quiescent point, `metrics()` must sum them to exact totals across
## every reactor and worker thread, in dispatched and inline modes.

import qummy, qummy/private/server_types, ./raw_tcp
import std/[atomics, monotimes, strutils]

const
  clientThreads = 4
  perThread = 30
  total = clientThreads * perThread

var
  server: Server
  testPort: Port
  bytesSent, bytesReceived, notFound: Atomic[int]

proc clientProc(id: int) {.thread.} =
  for i in 0 ..< perThread:
    let path = if (id + i) mod 5 == 0: "/missing" else: "/ok"
    let req = "GET " & path & " HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
    let resp = exchange(testPort, req)
    doAssert resp.startsWith("HTTP/1.1 " & (if path == "/ok": "200" else: "404")), resp
    discard bytesSent.fetchAdd(req.len)
    discard bytesReceived.fetchAdd(resp.len)
    if path != "/ok": discard notFound.fetchAdd(1)

proc waitQuiet(): ServerMetrics =
  # Workers decrement busy and reactors count written bytes just after the
  # peer can already see the response, so poll briefly for the last stores.
  let deadline = getMonoTime().ticks + 3_000_000_000'i64
  while true:
    result = server.metrics()
    if (result.busyWorkers == 0 and
        result.bytesWrittenTotal == bytesReceived.load) or
        getMonoTime().ticks > deadline:
      return

proc driver() {.thread.} =
  server.waitUntilReady()
  var clients: array[clientThreads, Thread[int]]
  for i in 0 ..< clientThreads:
    createThread(clients[i], clientProc, i)
  joinThreads(clients)
  let m = waitQuiet()
  let nf = notFound.load
  doAssert m.requestsTotal == total, "requestsTotal " & $m.requestsTotal
  doAssert m.responses2xxTotal == total - nf, "2xx " & $m.responses2xxTotal
  doAssert m.responses4xxTotal == nf, "4xx " & $m.responses4xxTotal
  doAssert m.busyWorkers == 0, "busyWorkers " & $m.busyWorkers
  doAssert m.bytesReadTotal == bytesSent.load, "read " & $m.bytesReadTotal
  doAssert m.bytesWrittenTotal == bytesReceived.load,
    "written " & $m.bytesWrittenTotal & " != " & $bytesReceived.load
  var reactorsUsed = 0
  for r in server.impl.reactors:
    if r.counters.requests.load(moRelaxed) > 0: inc reactorsUsed
  doAssert reactorsUsed >= 2, "requests reached only " & $reactorsUsed & " reactor"
  server.close()

proc run(cfg: ServerConfig, port: Port, label: string) =
  testPort = port
  bytesSent.store(0)
  bytesReceived.store(0)
  notFound.store(0)
  server = newServer(proc(request: Request) =
    if request.uri == "/ok": request.respond(200, body = "ok")
    else: request.respond(404, body = "nope"),
    config = cfg)
  var t: Thread[void]
  createThread(t, driver)
  server.serve(port)
  joinThread(t)
  echo "  ", label, ": ok"

var dispatched = defaultServerConfig()
dispatched.ioThreads = 4
dispatched.workerThreads = 8
run(dispatched, Port(8323), "dispatched ioThreads=4 workers=8")

var inline = defaultServerConfig()
inline.ioThreads = 2
inline.inlineHandler = true
inline.workerThreads = 0
run(inline, Port(8324), "inline ioThreads=2")

echo "test_metrics_sum: PASS"
