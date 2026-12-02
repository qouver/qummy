## Stability row 4: `close()` must deliver the response already in flight and
## then stop, instead of destroying the selector and every client socket at
## once. Both halves are measured here, plus the two edges that come with a
## drain: the deadline that bounds a peer which stopped reading, and the fresh
## connection that must be refused once the shutdown has begun.
##
## (a) is the soak acceptance: a `/slow` request is in flight when `close()` is
## called at +300 ms; the client must still read `200` with body `slow`, and the
## process must be gone within 11 s of the close. (c) rides along in the same
## window: a fresh connect while the drain is open is refused, not accepted.
## (b) is the deadline: a peer that never reads a 4 MB response cannot hold the
## shutdown, so `serve` returns inside ~2 s and the peer did not get the body.

import qummy, ./raw_tcp
import std/atomics, std/monotimes, std/nativesockets, std/os, std/strutils

const
  port = Port(8120)
  drainExitDeadlineS = 11.0
  bigBody = 4 * 1024 * 1024
  smallDrainS = 0.5

var
  server: Server
  served: Atomic[bool]
  serveFinished: Atomic[bool]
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
    request.respond(200, body = "slow")
  of "/big":
    request.respond(200, body = repeat('x', bigBody))
  else:
    request.respond(200, body = "fast")

proc serveProc() {.thread.} =
  try:
    server.serve(port)
  except Exception as e:
    discard
  serveFinished.store(true, moRelaxed)

proc startServing(server: Server) =
  served.store(false, moRelaxed)
  serveFinished.store(false, moRelaxed)
  createThread(serveThread, serveProc)
  server.waitUntilReady()
  # The thread handle is not joined: `serve` returning is observed through
  # `serveFinished`, and the process exits with the test. It must stay alive
  # until then, which is why it is not a local here.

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
  # The flag is stored before the drain wait: with /slow still in flight, the
  # drain window is open and isDraining() must already be true.
  doAssert server.isDraining(),
    "isDraining() was false while the drain window was still open"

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
  let elapsed = float64(getMonoTime().ticks - closedAt) / 1e9
  doAssert elapsed <= drainExitDeadlineS,
    "serve returned after " & $elapsed & "s, want <= " & $drainExitDeadlineS
  echo "  in-flight /slow answered 200 'slow' after close(), serve returned at +" &
    formatFloat(elapsed, ffDecimal, 2) & "s"

# (b) a peer that never reads cannot hold the shutdown beyond the deadline.
block:
  server = newServer(handler, config = serverConfig(shutdownDrainTimeout = smallDrainS))
  server.startServing()
  let client = openTcpSocket(port, receiveBufferBytes = 1024)
  client.sendAll("GET /big HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
  sleep(150) # The server has started writing and the peer is not reading.
  let closedAt = getMonoTime().ticks
  server.close()
  doAssert waitServeFinished(2000),
    "serve did not return within 2s of close() with a 0.5s drain"
  joinThread(serveThread)
  let elapsed = float64(getMonoTime().ticks - closedAt) / 1e9
  doAssert elapsed <= 2.0,
    "the drain deadline did not force the close: serve returned at +" & $elapsed
  let remaining = client.recvFor(500)
  client.close()
  doAssert remaining.len < bigBody,
    "the peer received the whole 4 MB body, so the deadline never fired"
  echo "  a peer that never reads was closed by the 0.5s drain deadline at +" &
    formatFloat(elapsed, ffDecimal, 2) & "s"
