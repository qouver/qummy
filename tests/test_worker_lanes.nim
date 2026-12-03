## O2 (per-reactor worker lanes): two pins.
##
## 1. Requests distribute across lanes: with `ioThreads = 2` and
##    `workerThreads = 2` each reactor owns a one-worker lane, so sequential
##    connections spread over both reactors must run on more than one worker
##    thread.
## 2. The global `maxQueuedTasks` bound still sheds with lanes: the bound is
##    one shared counter across all lane queues, so a burst past it answers
##    503 and every rejection is counted.

import qummy, ./raw_tcp
import std/[atomics, nativesockets, os]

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
    stderr.writeLine("serveProc failed: ", e.msg)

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

# Part 1: sequential connections land on more than one lane's worker.
block:
  activeServer = newServer(
    recordingHandler,
    config = serverConfig(
      workerThreads = 2,
      ioThreads = 2,
      shutdownDrainTimeout = 3.0
    )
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
  activeServer = newServer(
    slowHandler,
    config = serverConfig(
      workerThreads = 2,
      ioThreads = 2,
      maxQueuedTasks = maxQueuedTasks,
      shutdownDrainTimeout = 3.0
    )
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

echo "Done"
