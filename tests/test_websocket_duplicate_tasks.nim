## Frames that reach a WebSocket while its task is still queued must not each
## post a task of their own. With one busy worker, a burst of frames used to
## queue one task per frame ahead of a later HTTP request; after each yield a
## duplicate task claimed the socket again, so the request waited for every
## event instead of one claim's worth.

import qummy, ./raw_ws
import std/atomics, std/nativesockets, std/os

const
  port = Port(8348)
  frames = 200
  maxHandledBefore = 128

var
  openEvents, slowStarted, handledMessages, outOfOrder: Atomic[int]

proc handler(request: Request) =
  if request.path == "/ws":
    discard request.upgradeToWebSocket()
    return
  if request.path == "/slow":
    discard slowStarted.fetchAdd(1, moRelease)
    sleep(100)
    request.respond(200, body = "slow")
    return
  request.respond(200, body = $handledMessages.load(moAcquire))

proc websocketHandler(
  websocket: qummy.WebSocket,
  event: WebSocketEvent,
  message: qummy.Message
) =
  case event:
  of OpenEvent:
    discard openEvents.fetchAdd(1, moRelaxed)
  of MessageEvent:
    if message.data != $handledMessages.load(moAcquire):
      discard outOfOrder.fetchAdd(1, moRelaxed)
    discard handledMessages.fetchAdd(1, moRelease)
  of ErrorEvent, CloseEvent:
    discard

var cfg = defaultServerConfig()
cfg.workerThreads = 1
cfg.ioThreads = 1
let server = newServer(handler, websocketHandler, config = cfg)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()
  let ws = openWebSocket(port)
  let slow = openTcpSocket(port)
  try:
    doAssert waitFor(openEvents, 1, 3000), "onOpen did not fire"
    slow.sendAll("GET /slow HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert waitFor(slowStarted, 1, 3000), "the slow request did not start"

    # The only worker is busy: every frame lands while the first task waits.
    var burst = ""
    for i in 0 ..< frames:
      burst.add clientFrame(0x1, $i)
    ws.sendAll(burst)
    sleep(30)

    let response = exchange(
      port, "GET /count HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 200"), repr(response)
    let handledBefore = response.bodyOf().parseInt()
    doAssert handledBefore <= maxHandledBefore,
      "the HTTP request waited for " & $handledBefore & " of " & $frames &
      " WebSocket events: duplicate tasks reclaimed the socket"
    doAssert slow.recvUntilClose().startsWith("HTTP/1.1 200")

    doAssert waitFor(handledMessages, frames, 10_000),
      "only " & $handledMessages.load(moAcquire) & " of " & $frames &
      " messages were handled"
    doAssert outOfOrder.load(moAcquire) == 0,
      $outOfOrder.load(moAcquire) & " messages arrived out of order"
    echo "  HTTP answered after ", handledBefore, " of ", frames, " events"
  finally:
    slow.close()
    ws.close()
    server.close()

createThread(requesterThread, requesterProc)
server.serve(port)
joinThread(requesterThread)
