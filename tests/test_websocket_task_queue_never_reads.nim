## Stability rows 3 and 8: the task-queue-full close also gets a deadline.
##
## `send()` has always closed a peer that stopped reading with a deadline from
## when the Close frame was queued, because the frame can sit behind megabytes
## that peer never reads and never go out at all. The other protective close,
## the one `postWebSocketUpdate` queues when `maxQueuedTasks` is reached, only
## got its frame queued: nothing marked the connection, so the sweep skipped it,
## `closeFrameSentAt` stayed 0 for a peer that reads nothing, and that peer held
## its `maxConnections` slot forever.
##
## This test is that peer. One worker, `maxQueuedTasks = 1`, a slow request
## holding the worker, and a WebSocket with a 1 KB receive buffer that reads
## exactly the handshake and then stops. Its OpenEvent queues 3.2 MB of frames,
## below `maxQueuedBytes`, so the send-queue protective close does not fire and
## the bytes stay in the outgoing buffers because the peer never reads. Then its
## own frame cannot get a worker task, and the Close frame is queued behind those
## 3.2 MB: it is never written, so only a deadline measured from when it was
## queued can close the connection. The close frame carries 1013, which
## `test_websocket_queue_full_close.nim` asserts on the wire with a peer that
## does read; here the observable is `onClose`.

import qummy, ./raw_ws
import std/atomics, std/monotimes, std/nativesockets, std/os

const
  port = Port(8115)
  maxQueuedTasks = 1
  maxQueuedBytes = 8 * 1024 * 1024
  frameSize = 16 * 1024
  framesOnOpen = 200
  closeDeadlineMs = 10_000
  closeWindowMs = closeDeadlineMs + 2000

var
  openEvents, closeEvents, errorEvents, slowStarted: Atomic[int]

proc handler(request: Request) =
  if request.path == "/ws":
    discard request.upgradeToWebSocket()
    return
  if request.path != "/slow":
    request.respond(200, body = "ok")
    return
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
    # Fill this connection below `maxQueuedBytes`. The peer reads nothing, so
    # these stay in the outgoing buffers and the Close frame queued later sits
    # behind them and is never written.
    for _ in 0 ..< framesOnOpen:
      websocket.send(newString(frameSize))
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
cfg.maxQueuedBytes = maxQueuedBytes
let server = newServer(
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

  # Small receive buffer: the frames the server queues stay here, unread.
  let stuck = openTcpSocket(port, receiveBufferBytes = 1024)
  try:
    let head = stuck.handshake()
    doAssert head.startsWith("HTTP/1.1 101"), repr(head)
    doAssert waitFor(openEvents, 1, 3000), "onOpen did not fire"

    # Hold the only worker, then fill the queue behind it. From here no
    # WebSocket update can get a task, so the frame this peer sends is the
    # update that triggers the protective close.
    let busy = openTcpSocket(port)
    let waiting = openTcpSocket(port)
    try:
      busy.sendAll("GET /slow HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
      doAssert waitFor(slowStarted, 1, 3000), "the worker never started"
      waiting.sendAll("GET /slow HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
      sleep(100)
      stuck.sendAll(clientFrame(0x1, "fills the queue"))

      # The peer reads nothing at all from here. Only the queue-time deadline
      # can close this connection.
      doAssert waitFor(closeEvents, 1, closeWindowMs),
        "onClose did not fire within the close deadline with the peer not reading"
      sleep(200)
      doAssert closeEvents.load(moRelaxed) == 1,
        "onClose fired " & $closeEvents.load(moRelaxed) & " times, want exactly 1"
      echo "  onClose once on the task-queue-full path with the peer reading nothing"
    finally:
      busy.close()
      waiting.close()
  finally:
    stuck.close()

  # The server still serves after the stuck connection is gone.
  doAssert exchange(
    port,
    "GET /ok HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
  ).startsWith("HTTP/1.1 200"), "the server stopped serving"

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
