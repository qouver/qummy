## Stability row 8: the set of WebSockets whose events are waiting for a worker
## task is bounded.
##
## `postWebSocketUpdate` keeps the connection's queue entry when the task queue
## is full, so a worker can still deliver the terminal Error/Close (that is what
## makes `onClose` fire for a queue-full close). The retained set had no bound:
## every churned connection added one entry that only a worker or a successful
## retry removed, and the select loop scans the whole set every pass. Under
## connection churn against a task queue that stays full, it grew without limit.
##
## This test pins the bound: `maxAwaitingDispatch = 4`, eight live WebSockets,
## the one worker held inside a slow request and the task queue filled. Closing
## all eight makes each teardown post its terminal events with no worker slot
## available, so four connections are retained and four are dropped. The drop is
## the observable: with the old unbounded set, all eight eventually get their
## `onClose` once the worker frees; with the bound, at most four can.

import qummy, ./raw_ws
import std/atomics, std/monotimes, std/nativesockets, std/os

const
  port = Port(8114)
  websockets = 8
  maxAwaitingDispatch = 4
  maxQueuedTasks = 1

var
  openEvents, closeEvents, slowStarted: Atomic[int]

proc handler(request: Request) =
  if request.path == "/ws":
    discard request.upgradeToWebSocket()
    return
  if request.path != "/slow":
    request.respond(200, body = "ok")
    return
  discard slowStarted.fetchAdd(1, moRelaxed)
  sleep(5000)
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
  of ErrorEvent, MessageEvent:
    discard

var cfg = defaultServerConfig()
cfg.workerThreads = 1
cfg.maxQueuedTasks = maxQueuedTasks
cfg.maxAwaitingDispatch = maxAwaitingDispatch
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

  # All eight upgrade while a worker is still free.
  var sockets: seq[SocketHandle]
  for i in 0 ..< websockets:
    let socket = openTcpSocket(port)
    let head = socket.handshake()
    doAssert head.startsWith("HTTP/1.1 101"), repr(head)
    doAssert waitFor(openEvents, i + 1, 3000), "onOpen " & $(i + 1) & " did not fire"
    sockets.add socket

  # Now hold the only worker, then fill the task queue behind it, so no
  # WebSocket update can be posted from here on.
  let busy = openTcpSocket(port)
  let waiting = openTcpSocket(port)
  try:
    busy.sendAll("GET /slow HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
    doAssert waitFor(slowStarted, 1, 3000), "the worker never started"
    waiting.sendAll("GET /slow HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
    sleep(100)

    # Closing a socket makes the server tear it down, which posts Error and
    # Close through `postWebSocketUpdate`. With the queue full those become
    # retained entries, and the retained set is what this test bounds.
    for socket in sockets:
      socket.close()
    sockets.setLen(0) # the finally block must not close these fds again

    # Teardown runs in the select loop; give it a moment to hit the queue.
    sleep(300)
  finally:
    busy.close()
    waiting.close()
    for socket in sockets:
      socket.close()

  # Once the worker frees, the retained connections still get their onClose and
  # the server still answers a fresh connection. The count is the assertion: past
  # the bound, a connection's terminal events are dropped, so at most
  # `maxAwaitingDispatch` of the eight can reach the handler.
  doAssert waitFor(closeEvents, 1, 15_000),
    "none of the retained connections got onClose"
  # Let delivery settle: wait until the count stops moving for 2 s.
  var
    last = -1
    stable = 0
  while stable < 200:
    sleep(10)
    let current = closeEvents.load(moRelaxed)
    if current == last:
      inc stable
    else:
      stable = 0
      last = current
  let delivered = closeEvents.load(moRelaxed)
  doAssert delivered <= maxAwaitingDispatch,
    $delivered & " of " & $websockets & " churned connections got onClose, " &
    "want at most " & $maxAwaitingDispatch & " (the rest must be dropped)"
  doAssert server.websocketsDropped() >= websockets - maxAwaitingDispatch,
    "only " & $server.websocketsDropped() & " connections were dropped, want " &
    "at least " & $(websockets - maxAwaitingDispatch)
  echo "  ", delivered, " of ", websockets,
    " churned connections got onClose, ", server.websocketsDropped(),
    " were dropped at the bound of ", maxAwaitingDispatch
  doAssert exchange(
    port,
    "GET /fast HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
  ).startsWith("HTTP/1.1 200"), "the server stopped serving"

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
