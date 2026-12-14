## `close()` delivers the response already in flight and then stops, and a peer that stopped reading
## cannot hold shutdown past the drain deadline.

import qummy, ./raw_tcp
import std/atomics, std/monotimes, std/nativesockets, std/os, std/strutils

const
  port = Port(8120)
  drainExitDeadlineS = 11.0
  bigBody = 4 * 1024 * 1024
  smallDrainS = 0.5

var
  server: Server
  serveFinished: Atomic[bool]
  # Set by the in-flight /slow handler: isDraining() as seen while close() is draining.
  drainSeenInFlight: Atomic[bool]
  serveFailed: Atomic[bool]
  # Module scope, not a local in `startServing`: `createThread` hands the OS
  # thread `addr(t)` and the thread reads `dataFn` from it after it starts. A
  # stack local is gone by then, and under Linux the frame gets reused, so the
  # thread jumped through a garbage function pointer (SIGSEGV in CI, never on
  # macOS).
  serveThread: Thread[void]

proc handler(request: Request) {.gcsafe.} =
  case request.path
  of "/slow":
    sleep(1000)
    # Read while the request is still in flight: serve() cannot destroy the server
    # until this response is written and the reactors have drained.
    {.cast(gcsafe).}:
      drainSeenInFlight.store(server.isDraining(), moRelease)
    request.respond(200, body = "slow")
  of "/big":
    request.respond(200, body = repeat('x', bigBody))
  else:
    request.respond(200, body = "fast")

proc serveProc() {.thread.} =
  try:
    server.serve(port)
  except Exception:
    serveFailed.store(true, moRelaxed)
  serveFinished.store(true, moRelaxed)

proc startServing(server: Server) =
  serveFinished.store(false, moRelaxed)
  serveFailed.store(false, moRelaxed)
  createThread(serveThread, serveProc)
  server.waitUntilReady()
  # `serve` returning is observed through `serveFinished`; the caller joins
  # `serveThread` afterwards.

proc waitServeFinished(ms: int): bool =
  let deadline = getMonoTime().ticks + int64(ms) * 1_000_000
  while getMonoTime().ticks < deadline:
    if serveFinished.load(moRelaxed):
      return true
    sleep(5)

# (a) the soak acceptance, with (c) inside the same drain window.
block:
  server = newServer(handler)
  server.startServing()
  let client = openTcpSocket(port)
  client.sendAll("GET /slow HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
  sleep(300) # The handler is inside its 1 s sleep: the response is in flight.
  doAssert not server.isDraining(), "draining before close() was called"
  let closedAt = getMonoTime().ticks
  server.close()
  # isDraining() is checked from inside the in-flight /slow request below, not
  # from this thread: once close() returns, the handle may be freed by serve().

  # The listener is gone, so a connection attempt now is refused rather than
  # queued behind a server that is on its way out.
  sleep(150)
  var refused = false
  try:
    let probe = openTcpSocket(port)
    probe.close()
  except OSError:
    refused = true
  doAssert refused, "a fresh connection was accepted after close() began"

  let response = client.recvUntilClose()
  client.close()
  doAssert response.startsWith("HTTP/1.1 200"), repr(response)
  doAssert bodyOf(response) == "slow", repr(response)

  doAssert waitServeFinished(int(drainExitDeadlineS * 1000)),
    "serve did not return within " & $drainExitDeadlineS & "s of close()"
  joinThread(serveThread)
  doAssert drainSeenInFlight.load(moAcquire),
    "isDraining() was false while /slow was in flight after close()"
  doAssert not serveFailed.load(moRelaxed), "serve raised during shutdown"
  let elapsed = float64(getMonoTime().ticks - closedAt) / 1e9
  doAssert elapsed <= drainExitDeadlineS,
    "serve returned after " & $elapsed & "s, want <= " & $drainExitDeadlineS
  echo "  in-flight /slow answered 200 'slow' after close(), serve returned at +" &
    formatFloat(elapsed, ffDecimal, 2) & "s"

# (b) a peer that never reads cannot hold the shutdown beyond the deadline.
block:
  var cfg = defaultServerConfig()
  cfg.shutdownDrainTimeout = smallDrainS
  server = newServer(handler, config = cfg)
  server.startServing()
  let client = openTcpSocket(port, receiveBufferBytes = 1024)
  client.sendAll("GET /big HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
  sleep(150) # The server has started writing and the peer is not reading.
  let closedAt = getMonoTime().ticks
  server.close()
  doAssert waitServeFinished(2000),
    "serve did not return within 2s of close() with a 0.5s drain"
  joinThread(serveThread)
  doAssert not serveFailed.load(moRelaxed), "serve raised during shutdown"
  let elapsed = float64(getMonoTime().ticks - closedAt) / 1e9
  doAssert elapsed <= 2.0,
    "the drain deadline did not force the close: serve returned at +" & $elapsed
  let remaining = client.recvFor(500)
  client.close()
  doAssert remaining.len < bigBody,
    "the peer received the whole 4 MB body, so the deadline never fired"
  echo "  a peer that never reads was closed by the 0.5s drain deadline at +" &
    formatFloat(elapsed, ffDecimal, 2) & "s"
