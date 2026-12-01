## Stability rows 3 and 8: a WebSocket peer that never reads a byte is still
## closed, and its `maxConnections` slot comes back.
##
## The server queues frames until `maxQueuedBytes` is passed, which marks the
## connection for a protective close and queues a Close frame behind the bytes
## the peer is not reading. On a peer that never reads, the last byte of that
## Close frame is never written, so `closeFrameSentAt` stays 0 and the 10 s
## deadline that used to start there never started: the socket stayed open and
## held its slot. The deadline now runs from when the frame was queued.
##
## The send queue is 8 MB on purpose. A loopback socket absorbs a few hundred
## KB, so the Close frame cannot leave however the kernel sizes its buffers,
## and the peer really never reads after the handshake response.
##
## `onClose` is the observable: the peer cannot see EOF through megabytes it
## never read. `onError` is 1 because the Close frame never went out, which is
## how this asserts the frame was still queued at teardown rather than written.
## `maxConnections` is 1, so the plain request at the end is only served if the
## slot really came back. All three inactivity timeouts are 0: the sweep must
## still run, which it only does while the close dance counts as pending.

import qummy, ./raw_ws
import std/atomics, std/monotimes, std/nativesockets, std/os

const
  port = Port(8112)
  maxQueuedBytes = 8 * 1024 * 1024
  frameSize = 64 * 1024
  closeDeadlineMs = 10_000
  closeWindowMs = closeDeadlineMs + 2000

var
  openEvents, closeEvents, errorEvents: Atomic[int]
  server: Server

proc handler(request: Request) =
  if request.path == "/ws":
    discard request.upgradeToWebSocket()
    return
  request.respond(200, body = "ok")

proc websocketHandler(
  websocket: qummy.WebSocket,
  event: WebSocketEvent,
  message: qummy.Message
) =
  case event:
  of OpenEvent:
    discard openEvents.fetchAdd(1, moRelaxed)
    # Fill the connection past `maxQueuedBytes`. The peer reads nothing, so the
    # frames stay queued and the protective Close frame queues behind them.
    for _ in 0 ..< 400:
      websocket.send(newString(frameSize))
      if server.slowConsumersClosed() > 0:
        break
  of CloseEvent:
    discard closeEvents.fetchAdd(1, moRelaxed)
  of ErrorEvent:
    discard errorEvents.fetchAdd(1, moRelaxed)
  of MessageEvent:
    discard

server = newServer(
  handler,
  websocketHandler,
  config = serverConfig(
    maxConnections = 1,
    maxQueuedBytes = maxQueuedBytes,
    # No inactivity deadline at all: the sweep must keep running because a close
    # dance is pending, not because a timeout happens to be on.
    headerTimeout = 0,
    bodyTimeout = 0,
    idleTimeout = 0
  )
)

proc waitFor(counter: var Atomic[int], value: int, ms: int): bool =
  let deadline = getMonoTime().ticks + int64(ms) * 1_000_000
  while getMonoTime().ticks < deadline:
    if counter.load(moRelaxed) >= value:
      return true
    sleep(10)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  # A small receive buffer keeps the kernel from swallowing the queued frames.
  let stuck = openTcpSocket(port, receiveBufferBytes = 1024)
  try:
    let head = stuck.handshake()
    doAssert head.startsWith("HTTP/1.1 101"), repr(head)
    doAssert waitFor(openEvents, 1, 2000), "onOpen did not fire"

    # From here the peer reads nothing at all. The server has queued past its
    # bound, so the protective close is queued behind bytes this peer will not
    # take; only the deadline closes it.
    doAssert waitFor(closeEvents, 1, closeWindowMs),
      "onClose did not fire within the close deadline + 2s with the peer not reading"
    sleep(200)
    doAssert closeEvents.load(moRelaxed) == 1,
      "onClose fired " & $closeEvents.load(moRelaxed) & " times, want exactly 1"
    doAssert errorEvents.load(moRelaxed) == 1,
      "onError was " & $errorEvents.load(moRelaxed) &
      ", want 1: the Close frame was written, not still queued"
    doAssert server.slowConsumersClosed() == 1,
      "the protective close was not the one that fired: " &
      $server.slowConsumersClosed()
    echo "  onClose once after " & $closeDeadlineMs &
      "ms with the peer reading nothing"

    # maxConnections is 1: this is answered only if the stuck peer's slot was
    # released.
    let fresh = exchange(
      port,
      "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
    )
    doAssert fresh.startsWith("HTTP/1.1 200"), repr(fresh)
    echo "  a fresh connection is served after the stuck one was closed"
  finally:
    stuck.close()

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
