## Stability row 3 / row 8 follow-up: the incoming WebSocket event queue is
## bounded per connection, and its bytes go back to 0 when the connection does.
##
## The outbound bound (`maxQueuedBytes`) counts what the server sends. Events a
## peer sends while no worker can take them are queued too, and that queue had
## no byte bound: with every worker blocked and fifty open WebSockets sending,
## the server climbed to 160 MB and still held it 120 s after every socket was
## closed. The bytes were state, not allocator high-water.
##
## This test is that shape in miniature. Fifty WebSockets upgrade while the one
## worker is free, then the worker is held inside a slow request and the task
## queue filled. Forty of them push past `maxQueuedEventBytes`; those are closed
## with 1013 and their queued events dropped. Ten send one small frame each and
## stay below the bound, so their bytes are retained until the select loop
## notices the connection is gone and releases them.

import qummy, ./raw_ws
import std/atomics, std/monotimes, std/nativesockets, std/os

const
  port = Port(8116)
  websockets = 50
  overBoundSockets = 40
  maxQueuedTasks = 1
  maxQueuedEventBytes = 64 * 1024
  maxQueuedBytes = 8 * 1024 * 1024
  frameSize = 16 * 1024
  framesToExceedBound = 5   # 5 * 16 KB = 80 KB > 64 KB
  releaseWindowMs = 20_000

var
  openEvents, slowStarted, releaseWorker: Atomic[int]

proc handler(request: Request) =
  if request.path == "/ws":
    discard request.upgradeToWebSocket()
    return
  if request.path != "/slow":
    request.respond(200, body = "ok")
    return
  discard slowStarted.fetchAdd(1, moRelaxed)
  # Hold the only worker for as long as this test needs it blocked, then let it
  # go so the server can shut down.
  for _ in 0 ..< 400:
    if releaseWorker.load(moRelaxed) > 0:
      break
    sleep(50)
  request.respond(200, body = "slow")

proc websocketHandler(
  websocket: qummy.WebSocket,
  event: WebSocketEvent,
  message: qummy.Message
) =
  case event:
  of OpenEvent:
    discard openEvents.fetchAdd(1, moRelaxed)
  else:
    discard

var cfg = defaultServerConfig()
cfg.workerThreads = 1
cfg.maxQueuedTasks = maxQueuedTasks
cfg.maxQueuedBytes = maxQueuedBytes
cfg.maxQueuedEventBytes = maxQueuedEventBytes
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

proc waitForRetainedBytes(value: int, ms: int): bool =
  let deadline = getMonoTime().ticks + int64(ms) * 1_000_000
  while getMonoTime().ticks < deadline:
    if server.retainedEventBytes() <= value:
      return true
    sleep(50)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  # All fifty upgrade while the worker is still free.
  var sockets: seq[SocketHandle]
  for i in 0 ..< websockets:
    let socket = openTcpSocket(port)
    let head = socket.handshake()
    doAssert head.startsWith("HTTP/1.1 101"), repr(head)
    doAssert waitFor(openEvents, i + 1, 3000), "onOpen " & $(i + 1) & " did not fire"
    sockets.add socket

  # Now hold the only worker, then fill the task queue behind it, so no
  # WebSocket update can be given to a worker from here on.
  let busy = openTcpSocket(port)
  let waiting = openTcpSocket(port)
  try:
    busy.sendAll("GET /slow HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
    doAssert waitFor(slowStarted, 1, 3000), "the worker never started"
    waiting.sendAll("GET /slow HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
    sleep(100)

    # Forty peers push past the per-connection bound. Each frame is 16 KB and
    # the bound is 64 KB, so the fifth one is over it.
    for i in 0 ..< overBoundSockets:
      for _ in 0 ..< framesToExceedBound:
        sockets[i].sendAll(clientFrame(0x1, repeat('a', frameSize)))

    # Ten peers stay under the bound: one 1 KB frame each.
    for i in overBoundSockets ..< websockets:
      sockets[i].sendAll(clientFrame(0x1, repeat('b', 1024)))

    # The select loop reads all of that and fills the queues. Give it a moment.
    sleep(1500)
    let retained = server.retainedEventBytes()
    doAssert retained <= maxQueuedEventBytes * websockets,
      "retained " & $retained & " bytes, want at most " &
      $(maxQueuedEventBytes * websockets)
    doAssert server.eventBytesDropped() > 0,
      "no event bytes were dropped, so the bound never fired"
    doAssert server.slowConsumersClosed() >= overBoundSockets,
      "only " & $server.slowConsumersClosed() &
      " connections were closed past the inbound bound, want at least " &
      $overBoundSockets
    echo "  retained ", retained, " bytes under the bound, ",
      server.eventBytesDropped(), " dropped, ",
      server.slowConsumersClosed(), " closed"
  finally:
    busy.close()
    waiting.close()

  # Every socket goes away. The over-bound queues are already gone; the ten
  # small ones are held only for a worker that never comes, so the release
  # sweep has to give their bytes back. The worker stays blocked throughout.
  for socket in sockets:
    socket.close()

  doAssert waitForRetainedBytes(0, releaseWindowMs),
    "retained event bytes stuck at " & $server.retainedEventBytes() &
    " with every socket closed, want 0"
  echo "  retained event bytes back to 0 with every socket closed and the worker blocked"

  echo "Done, shut down the server"
  discard releaseWorker.fetchAdd(1, moRelaxed)
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
