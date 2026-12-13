## An application `close()` on a peer that stopped reading is timed out: one `onClose` inside the
## deadline, and the connection slot is freed for a fresh connection.

import qummy, ./raw_ws
import std/atomics, std/nativesockets

const
  port = Port(8118)
  frames = 32
  frameSize = 64 * 1024
  maxQueuedBytes = 64 * 1024 * 1024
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
    for _ in 0 ..< frames:
      websocket.send(newString(frameSize))
    # Application close, code 0: the queue is drained first, so the frame lands
    # behind everything above and this peer reads none of it.
    websocket.close()
  of CloseEvent:
    discard closeEvents.fetchAdd(1, moRelaxed)
  of ErrorEvent:
    discard errorEvents.fetchAdd(1, moRelaxed)
  of MessageEvent:
    discard

var cfg = defaultServerConfig()
cfg.maxConnections = 1
cfg.maxQueuedBytes = maxQueuedBytes
cfg.headerTimeout = 0
cfg.bodyTimeout = 0
cfg.idleTimeout = 0
server = newServer(
  handler,
  websocketHandler,
  config = cfg
)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  withNeverReadingPeer(port, openEvents, 2000):
    # From here the peer reads nothing. The application's Close frame is queued
    # behind the frames above it and cannot be written.
    expectOneClose(closeEvents, closeWindowMs,
      "onClose did not fire within the close deadline + 2s for an app close " &
      "behind unread bytes")
    doAssert errorEvents.load(moRelaxed) == 1,
      "onError was " & $errorEvents.load(moRelaxed) &
      ", want 1: the connection was torn down with the Close frame still queued"
    doAssert server.metrics().slowConsumersClosedTotal == 0,
      "a slow-consumer close was counted for an application close: " &
      $server.metrics().slowConsumersClosedTotal
    echo "  onClose once after " & $closeDeadlineMs &
      "ms for an application close the peer never read"

    expectServed(port)
    echo "  a fresh connection is served after the stuck one was closed"

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
