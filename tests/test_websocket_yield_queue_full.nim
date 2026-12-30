## With the task queue full, a WebSocket that keeps its queue non-empty still
## yields its worker after the per-claim cap: an HTTP request queued behind it
## is answered before the socket's events are all handled, and the events stay
## in order.

import qummy, ./raw_ws
import std/atomics, std/nativesockets, std/os, std/strutils

const
  port = Port(8405)
  burstSize = 200

var
  opened, handledCount, misordered: Atomic[int]

proc route(request: Request) =
  if request.path == "/ws":
    discard request.upgradeToWebSocket()
  else:
    request.respond(200, body = $handledCount.load(moAcquire))

proc onEvent(
  websocket: qummy.WebSocket,
  event: WebSocketEvent,
  message: qummy.Message
) =
  if event == OpenEvent:
    discard opened.fetchAdd(1, moRelaxed)
  elif event == MessageEvent:
    sleep(5)
    if message.data != $handledCount.load(moAcquire):
      discard misordered.fetchAdd(1, moRelaxed)
    discard handledCount.fetchAdd(1, moRelease)

var settings = defaultServerConfig()
settings.workerThreads = 1
settings.ioThreads = 1
settings.maxQueuedTasks = 1
let server = newServer(route, onEvent, config = settings)

var driver: Thread[void]

proc drive() =
  server.waitUntilReady()
  let ws = openWebSocket(port)
  let http = openTcpSocket(port)
  try:
    doAssert waitFor(opened, 1, 3000), "onOpen did not fire"
    var burst = ""
    for i in 0 ..< burstSize:
      burst.add clientFrame(0x1, $i)
    ws.sendAll(burst)
    doAssert waitFor(handledCount, 1, 3000), "no message was handled"

    # The only worker is busy with this socket, so the request waits in the
    # queue, which is then exactly full.
    http.sendAll("GET /count HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    var queued = false
    for _ in 0 ..< 300:
      if server.metrics().queuedTasks >= 1:
        queued = true
        break
      sleep(10)
    doAssert queued, "the request never reached the task queue"

    let reply = http.recvFor()
    doAssert reply.startsWith("HTTP/1.1 200"), repr(reply)
    let seenBefore = reply.bodyOf().parseInt()
    doAssert seenBefore < burstSize,
      "the queued request waited for all " & $seenBefore &
      " WebSocket events: the claim never yielded"

    doAssert waitFor(handledCount, burstSize, 10_000),
      "only " & $handledCount.load(moAcquire) & " of " & $burstSize &
      " messages were handled"
    doAssert misordered.load(moAcquire) == 0,
      $misordered.load(moAcquire) & " messages arrived out of order"
    echo "  queued request answered after ", seenBefore, " of ", burstSize, " events"
  finally:
    http.close()
    ws.close()
    server.close()

createThread(driver, drive)
server.serve(port)
joinThread(driver)
