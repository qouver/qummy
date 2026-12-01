## Stability row 2, part 2: a request past `maxQueuedTasks` is answered 503
## instead of being queued. Before this, `postTask` appended with no bound, so
## 5,000 queued requests held 94MB and every later request waited behind them.
##
## The queue has to actually fill, so the pool is one worker and the handler is
## slow on purpose: with `maxQueuedTasks = 2` the first request runs, two wait,
## and the rest see 503 while being counted.

import qummy, ./raw_tcp, std/atomics, std/nativesockets, std/os, std/strutils

const
  port = Port(8109)
  maxQueuedTasks = 2
  requests = 8

var handled: Atomic[int]

proc handler(request: Request) {.gcsafe.} =
  discard handled.fetchAdd(1, moRelaxed)
  sleep(400)
  request.respond(200, body = "ok")

let server = newServer(
  handler,
  config = serverConfig(
    workerThreads = 1,
    maxQueuedTasks = maxQueuedTasks
  )
)

var requesterThread: Thread[void]

proc requesterProc() {.thread.} =
  server.waitUntilReady()

  var sockets: seq[SocketHandle]
  try:
    # Every request is sent before any answer is read, so the queue is full for
    # the later ones while the single worker is still sleeping on the first.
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
      "queue bound did not answer 503, all " & $requests & " were queued"
    doAssert server.tasksRejected() == answered_503,
      "rejected tasks not counted: counter " & $server.tasksRejected() &
      ", 503s " & $answered_503
    echo "  " & $answered_200 & " answered 200, " & $answered_503 &
      " answered 503 past maxQueuedTasks " & $maxQueuedTasks
  finally:
    for socket in sockets:
      socket.close()

  block:
    # The bound frees up as the queue drains: a later request is served.
    let response = exchange(
      port,
      "GET /slow HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 200"),
      "queue stayed full after it drained: " & repr(response.splitLines()[0])
    echo "  after the queue drained: " & response.splitLines()[0]

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
