## The set of WebSockets whose events wait for a worker task is bounded by
## `maxAwaitingDispatch`.
##
## `postWebSocketUpdate` keeps a connection's queue entry when the task queue is
## full so a worker can still deliver the terminal Error/Close, and the select
## loop scans that set every pass, so it must not grow with connection churn.
##
## Setup: `maxAwaitingDispatch = 4`, eight live WebSockets, the one worker held
## inside a slow request and the task queue full. Closing all eight posts each
## teardown with no worker slot free: four connections are retained and four are
## dropped, so at most four `onClose` events fire once the worker frees.

import qummy, ./raw_ws
import std/atomics, std/nativesockets, std/os

const
  port = Port(8114)
  websockets = 8
  maxAwaitingDispatch = 4
  maxQueuedTasks = 1

var
  openEvents, closeEvents, slowStarted, releaseWorker: Atomic[int]

proc handler(request: Request) =
  if request.path == "/ws":
    discard request.upgradeToWebSocket()
    return
  if request.path != "/slow":
    request.respond(200, body = "ok")
    return
  discard slowStarted.fetchAdd(1, moRelaxed)
  while releaseWorker.load(moAcquire) == 0:
    sleep(10)
  request.respond(200, body = "slow")

template pollUntil(cond: untyped, ms: int): bool =
  ## Polls `cond` every 10 ms until it holds or `ms` elapses.
  var ok = cond
  for _ in 0 ..< ms div 10:
    if ok: break
    sleep(10)
    ok = cond
  ok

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

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  # All eight upgrade while a worker is still free.
  var sockets: seq[SocketHandle]
  for i in 0 ..< websockets:
    let socket = openWebSocket(port)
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
    doAssert pollUntil(server.queuedTaskCount() >= maxQueuedTasks, 3000),
      "the second request never reached the task queue"

    # Closing a socket makes the server tear it down, which posts Error and
    # Close through `postWebSocketUpdate`. With the queue full those become
    # retained entries, and the retained set is what this test bounds.
    for socket in sockets:
      socket.close()
    sockets.setLen(0) # the finally block must not close these fds again

    # Teardown runs in the select loop; wait until it has hit the bound before
    # the worker is freed, otherwise the posts would find a free worker.
    doAssert pollUntil(
      server.websocketsDropped() >= websockets - maxAwaitingDispatch, 3000),
      "only " & $server.websocketsDropped() & " teardowns were dropped"
  finally:
    discard releaseWorker.fetchAdd(1, moRelease)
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
  # Each connection is either dropped or retained, and every retained one gets
  # its onClose: wait for exactly that many.
  doAssert waitFor(closeEvents, websockets - server.websocketsDropped(), 15_000),
    $closeEvents.load(moRelaxed) & " onClose for " & $server.websocketsDropped() &
    " dropped, want " & $websockets & " in total"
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
