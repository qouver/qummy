## Per-reactor worker lanes: three pins.
##
## 1. Requests distribute across lanes: with `ioThreads = 2` and
##    `workerThreads = 2` each reactor owns a one-worker lane, so sequential
##    connections spread over both reactors must run on more than one worker
##    thread.
## 2. The global `maxQueuedTasks` bound still sheds with lanes: the bound is
##    one shared counter across all lane queues, so a burst past it answers
##    503 and every rejection is counted.
## 3. A request queued but never started must NOT run once shutdown
##    is signalled. `close()` with an expired drain deadline leaves the task
##    in the lane; `destroy()` then signals the lanes, and the worker that
##    finishes its in-flight handler must exit without dispatching it.

import qummy, qummy/server_types, ./raw_tcp
import std/[atomics, monotimes, nativesockets, os, times]

const port = Port(8187)

var
  activeServer: Server
  serveThread: Thread[void]
  firstWorkerId: Atomic[uint]
  distinctWorkerSeen: Atomic[bool]
  threadMarker {.threadvar.}: int

proc serveProc() {.thread.} =
  try:
    activeServer.serve(port)
  except Exception as e:
    raise e

proc recordingHandler(request: Request) {.gcsafe.} =
  let id = cast[uint](addr threadMarker)
  var expected = firstWorkerId.load(moAcquire)
  while expected == 0:
    if firstWorkerId.compareExchange(
      expected, id, moAcquireRelease, moAcquire
    ):
      break
  if expected != 0 and expected != id:
    distinctWorkerSeen.store(true, moRelease)
  request.respond(200, body = "ok")

proc slowHandler(request: Request) {.gcsafe.} =
  sleep(400)
  request.respond(200, body = "ok")

var
  holdEntered: Atomic[bool]
  holdRelease: Atomic[bool]
  queuedRan: Atomic[bool]

proc drainDeadlineHandler(request: Request) {.gcsafe.} =
  if request.path == "/hold":
    holdEntered.store(true, moRelease)
    while not holdRelease.load(moAcquire):
      sleep(5)
    request.respond(200, body = "held")
  else:
    queuedRan.store(true, moRelease)
    request.respond(200, body = "queued")

template awaitWithin5s(what: string, done: untyped) =
  ## Polls `done` on the monotonic clock, so a wall-clock jump cannot fire or
  ## skip the deadline.
  let giveUp = getMonoTime() + initDuration(seconds = 5)
  while not done:
    doAssert getMonoTime() < giveUp, what
    sleep(5)

# Part 1: sequential connections land on more than one lane's worker.
block:
  var cfg = defaultServerConfig()
  cfg.workerThreads = 2
  cfg.ioThreads = 2
  cfg.shutdownDrainTimeout = 3.0
  activeServer = newServer(
    recordingHandler,
    config = cfg
  )
  createThread(serveThread, serveProc)
  activeServer.waitUntilReady()

  for i in 0 ..< 64:
    let resp = exchange(
      port, "GET /lane HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
    )
    doAssert resp.startsWith("HTTP/1.1 200"), repr(resp)

  doAssert distinctWorkerSeen.load(moAcquire),
    "64 sequential connections at ioThreads=2 ran on a single worker " &
      "thread; lanes did not distribute"
  echo "  lane distribution: more than one distinct worker thread"

  activeServer.close()
  joinThread(serveThread)

# Part 2: the 503 shed path still triggers at maxQueuedTasks with lanes.
block:
  const
    maxQueuedTasks = 3
    requests = 8
  var cfg = defaultServerConfig()
  cfg.workerThreads = 2
  cfg.ioThreads = 2
  cfg.maxQueuedTasks = maxQueuedTasks
  cfg.shutdownDrainTimeout = 3.0
  activeServer = newServer(
    slowHandler,
    config = cfg
  )
  createThread(serveThread, serveProc)
  activeServer.waitUntilReady()

  var sockets: seq[SocketHandle]
  try:
    # Every request is sent before any answer is read, so the lanes are full
    # for the later ones while the two workers are still sleeping.
    for _ in 0 ..< requests:
      let socket = openTcpSocket(port)
      sendAll(socket, "GET /slow HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
      sockets.add socket

    var answered_200, answered_503 = 0
    for socket in sockets:
      let response = recvUntilClose(socket)
      if response.startsWith("HTTP/1.1 200"):
        inc answered_200
      elif response.startsWith("HTTP/1.1 503"):
        inc answered_503
      else:
        doAssert false, "neither 200 nor 503: " & repr(response)

    doAssert answered_503 > 0,
      "lane bound did not answer 503, all " & $requests & " were queued"
    doAssert answered_200 + answered_503 == requests
    doAssert activeServer.tasksRejected() == answered_503,
      "rejected tasks not counted: counter " & $activeServer.tasksRejected() &
        ", 503s " & $answered_503
    echo "  lanes shed: ", answered_200, " answered 200, ", answered_503,
      " answered 503 past maxQueuedTasks ", maxQueuedTasks
  finally:
    for socket in sockets:
      socket.close()

  block:
    # The bound frees up as the lanes drain: a later request is served.
    let response = exchange(
      port, "GET /slow HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 200"),
      "lanes stayed full after they drained: " & repr(response.splitLines()[0])
    doAssert activeServer.queuedTaskCount() == 0,
      "queuedTasks did not return to 0: " & $activeServer.queuedTaskCount()
    echo "  after the lanes drained: ", response.splitLines()[0]

  activeServer.close()
  joinThread(serveThread)

# Part 3: a queued-but-never-started handler must not run after close() with
# an expired drain deadline.
block:
  holdEntered.store(false)
  holdRelease.store(false)
  queuedRan.store(false)
  var cfg = defaultServerConfig()
  cfg.workerThreads = 1
  cfg.ioThreads = 1
  cfg.shutdownDrainTimeout = 0.3
  activeServer = newServer(
    drainDeadlineHandler,
    config = cfg
  )
  createThread(serveThread, serveProc)
  activeServer.waitUntilReady()

  let held = openTcpSocket(port)
  sendAll(held, "GET /hold HTTP/1.1\r\nHost: x\r\n\r\n")
  awaitWithin5s("the /hold handler never started"):
    holdEntered.load(moAcquire)

  # The one worker is parked in /hold, so this request waits in the lane.
  let queued = openTcpSocket(port)
  sendAll(queued, "GET /queued HTTP/1.1\r\nHost: x\r\n\r\n")
  awaitWithin5s("the second request never queued"):
    activeServer.queuedTaskCount() != 0

  activeServer.close()
  # The drain waits on the in-flight /hold, expires after 0.3s, and destroy()
  # stores ssClosed on entry. Release the handler only after that (plus a
  # margin for the lane broadcast that follows the store), so the worker
  # loops back with shutdown already signalled.
  awaitWithin5s("destroy() never ran"):
    activeServer.impl.lifecycleState.load(moAcquire) == ssClosed.uint8
  sleep(50)
  holdRelease.store(true, moRelease)

  joinThread(serveThread)
  held.close()
  queued.close()
  doAssert not queuedRan.load(moAcquire),
    "a queued handler ran after close() past the drain deadline"
  echo "  drain-deadline shutdown: queued handler never dispatched"

echo "Done"
