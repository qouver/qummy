## A WebSocket closed because the worker task queue is full is delivered to the
## application and its close dance is timed.
##
## The queue here is one worker and `maxQueuedTasks = 1`. One slow request keeps
## the worker busy, a second one waits, and a text frame at that moment is the
## update whose worker task cannot be posted. The client must receive close code
## 1013, the application must get exactly one `onClose`, and the client must
## reach EOF inside the 10 s close window without sending a close frame back.

import qummy, ./raw_ws
import std/atomics, std/nativesockets, std/os

const
  port = Port(8111)
  maxQueuedTasks = 1

var
  openEvents, closeEvents, errorEvents, slowStarted: Atomic[int]

proc handler(request: Request) =
  if request.path == "/ws":
    discard request.upgradeToWebSocket()
    return
  # Holds the only worker for 1.2 s, so the next request fills the task queue.
  discard slowStarted.fetchAdd(1, moRelaxed)
  sleep(1200)
  request.respond(200, body = "slow")

proc websocketHandler(
  websocket: qummy.WebSocket,
  event: WebSocketEvent,
  message: qummy.Message
) =
  case event:
  of OpenEvent:
    discard openEvents.fetchAdd(1, moRelaxed)
  of CloseEvent:
    discard closeEvents.fetchAdd(1, moRelaxed)
  of ErrorEvent:
    discard errorEvents.fetchAdd(1, moRelaxed)
  of MessageEvent:
    discard

var cfg = defaultServerConfig()
cfg.workerThreads = 1
cfg.maxQueuedTasks = maxQueuedTasks
let server = newServer(
  handler,
  websocketHandler,
  config = cfg
)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  let websocketSocket = openWebSocket(port)
  try:
    doAssert waitFor(openEvents, 1, 2000), "onOpen did not fire"

    # One slow request holds the only worker; a second one sits in the queue,
    # which is now at maxQueuedTasks. The third is answered 503, and that is
    # the queue being full, not a failure of this test.
    let busy = openTcpSocket(port)
    let waiting = openTcpSocket(port)
    try:
      busy.sendAll("GET /slow HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
      doAssert waitFor(slowStarted, 1, 3000),
        "the worker never picked up the slow request"
      # The worker is inside the first request now, so this one is queued: with
      # maxQueuedTasks = 1 that makes the queue exactly full.
      waiting.sendAll("GET /slow HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
      # Poll until it is queued: the task queue is then exactly full.
      for _ in 0 ..< 300:
        if server.queuedTaskCount() >= maxQueuedTasks: break
        sleep(10)
      doAssert server.queuedTaskCount() >= maxQueuedTasks,
        "the second request never reached the task queue"

      # This frame's MessageEvent cannot get a worker task: the queue is full
      # and this connection has no worker draining it.
      websocketSocket.sendAll(clientFrame(0x1, "fills the queue"))

      let bytes = websocketSocket.readFor()
      let frames = frames(bytes)
      var closePayload = ""
      var gotClose = false
      for frame in frames:
        if frame.opcode == 0x8:
          gotClose = true
          closePayload = frame.payload

      doAssert gotClose, "no close frame: " & repr(bytes)

      let code =
        if closePayload.len >= 2:
          (closePayload[0].uint8.int shl 8) or closePayload[1].uint8.int
        else:
          -1
      doAssert code == 1013,
        "want close code 1013 (Try Again Later), got " & $code
      echo "  close frame received with code ", code

      # The peer never answers the close frame on purpose: the connection has
      # to reach EOF on its own inside the 10 s window.
      doAssert closedWithin(websocketSocket, 12_000),
        "socket still open 12s after the close frame (the close dance is untimed)"
      doAssert waitFor(closeEvents, 1, 3000),
        "onClose did not fire for a queue-full close"
      sleep(200) # window for a duplicate onClose to show up
      doAssert closeEvents.load(moRelaxed) == 1,
        "onClose fired " & $closeEvents.load(moRelaxed) & " times, want exactly 1"
      doAssert errorEvents.load(moRelaxed) == 0,
        "onError fired for a close frame that was sent: " &
        $errorEvents.load(moRelaxed)
      doAssert server.tasksRejected() == 1,
        "rejected task not counted: " & $server.tasksRejected()
      echo "  onClose once, onError 0, EOF inside the close window"
    finally:
      busy.close()
      waiting.close()
  finally:
    websocketSocket.close()

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
