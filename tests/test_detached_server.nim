## Detached requests over real sockets: an unanswered request gets 503 once
## `detachTimeout` expires (and a late answer is refused), and `close()` drains
## a detached request that is answered while the drain window is open.

import qummy, ./raw_tcp
import std/[atomics, monotimes, nativesockets, os]

const
  timeoutPort = Port(8440)
  drainPort = Port(8441)

var
  server: Server
  servePort: Port
  serveThread: Thread[void]
  serveFailed: Atomic[bool]
  parkedFlag: Atomic[bool]
  # Written by the worker that ran /park; read here after `parkedFlag`.
  parked: DetachedRequest

proc handler(request: Request) {.gcsafe.} =
  case request.path
  of "/park":
    {.cast(gcsafe).}:
      parked = request.detach()
    parkedFlag.store(true, moRelease)
  else:
    request.respond(200, body = "fast")

proc serveProc() {.thread.} =
  try:
    server.serve(servePort)
  except Exception:
    serveFailed.store(true, moRelaxed)

proc startParkServer(config: ServerConfig, port: Port) =
  parkedFlag.store(false, moRelaxed)
  serveFailed.store(false, moRelaxed)
  servePort = port
  server = newServer(handler, config = config)
  createThread(serveThread, serveProc)
  server.waitUntilReady()

proc waitParked(ms: int): bool =
  let deadline = getMonoTime().ticks + int64(ms) * 1_000_000
  while getMonoTime().ticks < deadline:
    if parkedFlag.load(moAcquire):
      return true
    sleep(5)
  false

# An unanswered request gets 503 with Retry-After once detachTimeout expires,
# and a late answer returns false.
block detachTimeoutAnswers503:
  var config = defaultServerConfig()
  config.detachTimeout = 0.3
  startParkServer(config, timeoutPort)
  let started = getMonoTime().ticks
  let response = exchange(timeoutPort,
    "GET /park HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
  let elapsed = float64(getMonoTime().ticks - started) / 1e9
  doAssert statusOf(response) == 503, repr(response)
  doAssert headerValue(response, "Retry-After") == "1", repr(response)
  doAssert elapsed >= 0.25, "503 came after " & $elapsed & "s, before the deadline"
  # The socket read gives no happens-before edge to the worker's write of `parked`.
  doAssert parkedFlag.load(moAcquire), "the /park handler never ran"
  doAssert not parked.answer(200, body = "late"),
    "a late answer after the timeout was accepted"
  server.close()
  joinThread(serveThread)
  doAssert not serveFailed.load(moRelaxed), "serve raised during the timeout test"

# close() drains a detached request: the answer that arrives inside the drain
# window reaches the client, and serve returns only after it is written.
block shutdownDrainsDetachedRequest:
  var config = defaultServerConfig()
  config.shutdownDrainTimeout = 5.0
  startParkServer(config, drainPort)
  let client = openTcpSocket(drainPort)
  client.sendAll("GET /park HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
  doAssert waitParked(3000), "the /park handler never ran"
  server.close()
  sleep(200)
  doAssert parked.answer(200, body = "drained"),
    "the answer inside the drain window was refused"
  let response = client.recvUntilClose()
  client.close()
  doAssert statusOf(response) == 200, repr(response)
  doAssert bodyOf(response) == "drained", repr(response)
  joinThread(serveThread)
  doAssert not serveFailed.load(moRelaxed), "serve raised during the drain test"
