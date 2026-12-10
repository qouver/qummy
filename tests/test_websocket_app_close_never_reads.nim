## FIX 4: an application `close()` on a peer that stopped reading is timed out.
##
## `close()` waited for the queue to drain and was timed from `closeFrameSentAt`.
## A peer that never reads keeps the Close frame queued behind its own unread
## bytes forever, so that stamp is never set and nothing else watched the
## connection: the sweep branch required a protective close and skipped any
## socket with bytes still queued. The slot was pinned for the life of the
## process.
##
## The Close frame here is an application one (code 0, not counted by
## `slowConsumersClosed`), queued behind 2 MB the peer will not take. The test
## asserts one `onClose` inside the deadline, `onError` 1 because the frame was
## still queued at teardown, and that a fresh connection is served afterwards
## with `maxConnections = 1`. With all three inactivity timeouts at 0 the sweep
## only runs because the close dance counts as pending.

import qummy, ./raw_ws
import std/atomics, std/monotimes, std/nativesockets, std/os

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

proc waitFor(counter: var Atomic[int], value: int, ms: int): bool =
  let deadline = getMonoTime().ticks + int64(ms) * 1_000_000
  while getMonoTime().ticks < deadline:
    if counter.load(moRelaxed) >= value:
      return true
    sleep(10)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  let stuck = openTcpSocket(port, receiveBufferBytes = 1024)
  try:
    let head = stuck.handshake()
    doAssert head.startsWith("HTTP/1.1 101"), repr(head)
    doAssert waitFor(openEvents, 1, 2000), "onOpen did not fire"

    # From here the peer reads nothing. The application's Close frame is queued
    # behind the frames above it and cannot be written.
    doAssert waitFor(closeEvents, 1, closeWindowMs),
      "onClose did not fire within the close deadline + 2s for an app close " &
      "behind unread bytes"
    sleep(200)
    doAssert closeEvents.load(moRelaxed) == 1,
      "onClose fired " & $closeEvents.load(moRelaxed) & " times, want exactly 1"
    doAssert errorEvents.load(moRelaxed) == 1,
      "onError was " & $errorEvents.load(moRelaxed) &
      ", want 1: the connection was torn down with the Close frame still queued"
    doAssert server.slowConsumersClosed() == 0,
      "this was not an application close: " & $server.slowConsumersClosed()
    echo "  onClose once after " & $closeDeadlineMs &
      "ms for an application close the peer never read"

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
