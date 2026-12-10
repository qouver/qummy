## A WebSocket peer that never reads a byte is still closed, and its
## `maxConnections` slot comes back.
##
## The server queues frames until `maxQueuedBytes` is passed, which marks the
## connection for a protective close and queues a Close frame behind the bytes
## the peer is not reading. That frame is never written, so the 10 s deadline
## must run from when the frame was queued, not from when it was sent.
##
## The send queue is 8 MB on purpose: a loopback socket absorbs a few hundred
## KB, so the Close frame cannot leave however the kernel sizes its buffers.
##
## `onClose` is the observable, since the peer cannot see EOF through megabytes
## it never read. `onError` is 1 because the Close frame was still queued at
## teardown. `maxConnections` is 1, so the plain request at the end is only
## served if the slot came back. All three inactivity timeouts are 0: the sweep
## must still run, which it only does while the close dance counts as pending.

import qummy, ./raw_ws
import std/atomics, std/nativesockets, std/os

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

var cfg = defaultServerConfig()
cfg.maxConnections = 1
cfg.maxQueuedBytes = maxQueuedBytes
# No inactivity deadline at all: the sweep must keep running because a close
# dance is pending, not because a timeout happens to be on.
cfg.headerTimeout = 0
cfg.bodyTimeout = 0
cfg.idleTimeout = 0
server = newServer(handler, websocketHandler, config = cfg)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  # A small receive buffer keeps the kernel from swallowing the queued frames.
  let stuck = openWebSocket(port, receiveBufferBytes = 1024)
  try:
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
