## A worker hands a bounded number of one WebSocket's events to the handler,
## then re-queues the connection behind other work: with one worker, an HTTP
## request sent while a chatty WebSocket has a long queue is answered before
## that queue drains, and the WebSocket's events still arrive in order.

import qummy, ./raw_ws
import std/atomics, std/nativesockets, std/os

const
  port = Port(8346)
  frames = 200

var
  openEvents, handledMessages, outOfOrder: Atomic[int]

proc handler(request: Request) =
  if request.path == "/ws":
    discard request.upgradeToWebSocket()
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
    sleep(5)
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
  try:
    doAssert waitFor(openEvents, 1, 3000), "onOpen did not fire"
    var burst = ""
    for i in 0 ..< frames:
      burst.add clientFrame(0x1, $i)
    ws.sendAll(burst)
    doAssert waitFor(handledMessages, 1, 3000), "no message was handled"

    let response = exchange(
      port, "GET /count HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 200"), repr(response)
    let handledBefore = response.bodyOf().parseInt()
    doAssert handledBefore < frames,
      "the HTTP request waited for all " & $handledBefore &
      " WebSocket events: the worker never yielded"

    doAssert waitFor(handledMessages, frames, 10_000),
      "only " & $handledMessages.load(moAcquire) & " of " & $frames &
      " messages were handled"
    doAssert outOfOrder.load(moAcquire) == 0,
      $outOfOrder.load(moAcquire) & " messages arrived out of order"
    echo "  HTTP answered after ", handledBefore, " of ", frames, " events"
  finally:
    ws.close()
    server.close()

createThread(requesterThread, requesterProc)
server.serve(port)
joinThread(requesterThread)
