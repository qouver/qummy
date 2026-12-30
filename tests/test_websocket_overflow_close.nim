## A WebSocket whose inbound events pass `maxQueuedEventBytes` is closed with
## 1013, and its handler still gets exactly one onClose: the terminal event is
## delivered past the byte cap, and no onError fires for the server's close.

import qummy, ./raw_ws
import std/atomics, std/nativesockets, std/os

const
  port = Port(8406)
  byteCap = 64 * 1024
  frameBytes = 16 * 1024
  overflowingFrames = 5

var
  opened, closeEvents, errorEvents, busyStarted, releaseBusy: Atomic[int]

proc route(request: Request) =
  if request.path == "/ws":
    discard request.upgradeToWebSocket()
    return
  discard busyStarted.fetchAdd(1, moRelaxed)
  while releaseBusy.load(moAcquire) == 0:
    sleep(10)
  request.respond(200, body = "busy")

proc onEvent(
  websocket: qummy.WebSocket,
  event: WebSocketEvent,
  message: qummy.Message
) =
  case event:
  of OpenEvent:
    discard opened.fetchAdd(1, moRelaxed)
  of CloseEvent:
    discard closeEvents.fetchAdd(1, moRelaxed)
  of ErrorEvent:
    discard errorEvents.fetchAdd(1, moRelaxed)
  of MessageEvent:
    discard

var settings = defaultServerConfig()
settings.workerThreads = 1
settings.ioThreads = 1
settings.maxQueuedEventBytes = byteCap
let server = newServer(route, onEvent, config = settings)

var driver: Thread[void]

proc drive() =
  server.waitUntilReady()
  let busy = openTcpSocket(port)
  try:
    let ws = openWebSocket(port)
    doAssert waitFor(opened, 1, 3000), "onOpen did not fire"
    busy.sendAll("GET /busy HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
    doAssert waitFor(busyStarted, 1, 3000), "the worker never started"

    # One small event posts the socket's task behind the busy request. The
    # socket keeps that claim until the worker gets to it.
    ws.sendAll(clientFrame(0x1, "first"))
    var waiting = false
    for _ in 0 ..< 300:
      if server.metrics().queuedTasks >= 1:
        waiting = true
        break
      sleep(10)
    doAssert waiting, "the socket's task never reached the queue"

    for _ in 0 ..< overflowingFrames:
      ws.sendAll(clientFrame(0x1, repeat('a', frameBytes)))
    for _ in 0 ..< 300:
      if server.metrics().slowConsumersClosedTotal >= 1:
        break
      sleep(10)
    doAssert server.metrics().slowConsumersClosedTotal >= 1,
      "the byte cap never closed the connection"
    let code = closeCode(frames(ws.recvFor()))
    doAssert code == 1013, "want close code 1013, got " & $code

    # Only now does the worker reach the socket's task, which holds just the
    # terminal event.
    discard releaseBusy.fetchAdd(1, moRelease)
    doAssert waitFor(closeEvents, 1, 3000),
      "onClose did not fire after the byte-cap close"

    # The peer goes away: the teardown must not add a second onClose.
    ws.close()
    sleep(300)
    doAssert closeEvents.load(moAcquire) == 1,
      "onClose fired " & $closeEvents.load(moAcquire) & " times, want exactly 1"
    doAssert errorEvents.load(moAcquire) == 0,
      "onError fired " & $errorEvents.load(moAcquire) & " times, want 0"
    echo "  one onClose after the byte-cap close, no onError"
  finally:
    busy.close()
    server.close()

createThread(driver, drive)
server.serve(port)
joinThread(driver)
