## Once `close()` has signalled the worker lanes, a WebSocket's queued events
## are not dispatched: no handler call starts after `serve` has returned.

import qummy, ./raw_ws
import std/atomics, std/nativesockets, std/os

const
  port = Port(8404)
  queuedEvents = 40
  eventDelayMs = 50

var
  upgraded, delivered, lateCalls: Atomic[int]
  serveDone: Atomic[bool]

proc route(request: Request) =
  if request.path == "/ws":
    discard request.upgradeToWebSocket()
  else:
    request.respond(200, body = "ok")

proc onEvent(
  websocket: qummy.WebSocket,
  event: WebSocketEvent,
  message: qummy.Message
) =
  if event == OpenEvent:
    discard upgraded.fetchAdd(1, moRelaxed)
  elif event == MessageEvent:
    if serveDone.load(moAcquire):
      discard lateCalls.fetchAdd(1, moRelaxed)
    sleep(eventDelayMs)
    discard delivered.fetchAdd(1, moRelease)

var settings = defaultServerConfig()
settings.workerThreads = 1
settings.ioThreads = 1
settings.shutdownDrainTimeout = 1.0
let server = newServer(route, onEvent, config = settings)

var driver: Thread[void]

proc drive() =
  server.waitUntilReady()
  let ws = openWebSocket(port)
  try:
    doAssert waitFor(upgraded, 1, 3000), "onOpen did not fire"
    var batch = ""
    for i in 0 ..< queuedEvents:
      batch.add clientFrame(0x1, $i)
    ws.sendAll(batch)
    doAssert waitFor(delivered, 2, 3000), "no message was handled"
    # Most of the forty events are still queued when shutdown starts.
    server.close()
  finally:
    ws.close()

createThread(driver, drive)
server.serve(port)
serveDone.store(true, moRelease)
joinThread(driver)

# A worker that ignores the lane signal keeps running after serve returns, so
# its handler calls show up here.
sleep(300)
doAssert lateCalls.load(moAcquire) == 0,
  $lateCalls.load(moAcquire) & " handler calls started after serve returned, want 0"
echo "  no handler call started after serve returned"
