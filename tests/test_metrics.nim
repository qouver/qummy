## AUD-CODE-06 (QUM-014): verifies zero-lock atomic observability getters on
## Server (`activeConnections`, `queuedTaskCount`, `busyWorkerCount`,
## `requestsTotal`, `bytesRead`, `bytesWritten`) across HTTP, worker-busy /
## queued-task pressure, WebSocket echo, inlineHandler, and multi-reactor.

import qummy, ./raw_ws
import std/[atomics, monotimes, nativesockets, os]

const port = Port(8150)

var
  activeServer: Server
  serveThread: Thread[void]
  holdSlow: Atomic[bool]
  inSlow: Atomic[bool]
  slowClients: array[2, Thread[int]]
  mrClients: array[4, Thread[int]]
  clientFailed: Atomic[bool]

proc waitUntil(pred: proc(): bool {.gcsafe.}, ms = 3000): bool =
  let deadline = getMonoTime().ticks + int64(ms) * 1_000_000
  while getMonoTime().ticks < deadline:
    if pred():
      return true
    sleep(5)
  pred()

proc httpHandler(request: Request) {.gcsafe.} =
  case request.path
  of "/hello":
    request.respond(200, body = "hello-metrics")
  of "/slow":
    inSlow.store(true, moRelease)
    while holdSlow.load(moAcquire):
      sleep(5)
    request.respond(200, body = "slow-done")
  of "/ws":
    discard request.upgradeToWebSocket()
  else:
    request.respond(404, body = "nope")

proc wsHandler(
  websocket: WebSocket,
  event: WebSocketEvent,
  message: Message
) {.gcsafe.} =
  if event == MessageEvent:
    websocket.send("echo:" & message.data)

proc serveProc() {.thread.} =
  try:
    activeServer.serve(port)
  except Exception as e:
    stderr.writeLine("serveProc failed: ", e.msg)

proc slowClientProc(id: int) {.thread.} =
  try:
    let resp = exchange(
      port,
      "GET /slow HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
    )
    if "slow-done" notin resp:
      clientFailed.store(true, moRelease)
  except Exception:
    clientFailed.store(true, moRelease)

proc mrClientProc(id: int) {.thread.} =
  try:
    let sock = openTcpSocket(port)
    defer:
      sock.close()
    for i in 0 ..< 5:
      sock.sendAll("GET /hello HTTP/1.1\r\nHost: localhost\r\n\r\n")
      let resp = sock.readUntil("hello-metrics")
      if not resp.startsWith("HTTP/1.1 200"):
        clientFailed.store(true, moRelease)
        return
  except Exception:
    clientFailed.store(true, moRelease)

# Part 1: single worker + HTTP + queued/busy pressure + WebSocket.
block:
  holdSlow.store(false, moRelease)
  inSlow.store(false, moRelease)
  clientFailed.store(false, moRelease)

  activeServer = newServer(
    httpHandler,
    websocketHandler = wsHandler,
    config = serverConfig(
      workerThreads = 1,
      shutdownDrainTimeout = 1.0
    )
  )
  doAssert activeServer.activeConnections() == 0
  doAssert activeServer.queuedTaskCount() == 0
  doAssert activeServer.busyWorkerCount() == 0
  doAssert activeServer.requestsTotal() == 0
  doAssert activeServer.bytesRead() == 0
  doAssert activeServer.bytesWritten() == 0

  createThread(serveThread, serveProc)
  activeServer.waitUntilReady()

  # Simple HTTP request on a keep-alive connection.
  let sock = openTcpSocket(port)
  let req = "GET /hello HTTP/1.1\r\nHost: localhost\r\n\r\n"
  sock.sendAll(req)
  let resp = sock.readUntil("hello-metrics")
  doAssert resp.startsWith("HTTP/1.1 200")
  doAssert activeServer.activeConnections() == 1
  doAssert activeServer.requestsTotal() == 1
  doAssert activeServer.bytesRead() >= req.len
  doAssert activeServer.bytesWritten() >= resp.len
  sock.close()
  doAssert waitUntil(proc(): bool {.gcsafe.} = activeServer.activeConnections() == 0)

  # Hold the lone worker busy so a second request queues behind it.
  holdSlow.store(true, moRelease)
  inSlow.store(false, moRelease)
  createThread(slowClients[0], slowClientProc, 0)
  doAssert waitUntil(proc(): bool {.gcsafe.} = inSlow.load(moAcquire))
  createThread(slowClients[1], slowClientProc, 1)
  doAssert waitUntil(proc(): bool {.gcsafe.} =
    activeServer.busyWorkerCount() == 1 and activeServer.queuedTaskCount() >= 1
  )
  holdSlow.store(false, moRelease)
  joinThreads(slowClients)
  doAssert not clientFailed.load(moAcquire)
  doAssert waitUntil(proc(): bool {.gcsafe.} =
    activeServer.busyWorkerCount() == 0 and
    activeServer.queuedTaskCount() == 0 and
    activeServer.activeConnections() == 0
  )
  doAssert activeServer.requestsTotal() == 3

  # WebSocket upgrade + message echo increments bytesRead/bytesWritten and tracks connection.
  let beforeRead = activeServer.bytesRead()
  let beforeWritten = activeServer.bytesWritten()
  let wsSock = openTcpSocket(port)
  let head = wsSock.handshake()
  doAssert head.startsWith("HTTP/1.1 101")
  doAssert activeServer.activeConnections() == 1
  doAssert activeServer.requestsTotal() == 4
  wsSock.sendAll(clientFrame(0x1, "ping-metrics"))
  var wire: string
  var gotFrames = frames(wire)
  while gotFrames.len == 0:
    var buf = newString(1024)
    var r = @[wsSock]
    doAssert selectRead(r, 3000) > 0
    let n = wsSock.recv(buf[0].addr, buf.len.cint, 0)
    doAssert n > 0
    wire.add buf[0 ..< n]
    gotFrames = frames(wire)
  doAssert gotFrames[0].payload == "echo:ping-metrics"
  doAssert activeServer.bytesRead() > beforeRead
  doAssert activeServer.bytesWritten() > beforeWritten
  wsSock.close()
  doAssert waitUntil(proc(): bool {.gcsafe.} = activeServer.activeConnections() == 0)

  activeServer.close()
  joinThread(serveThread)
  echo "  single-reactor HTTP + busy/queued + WS metrics: ok"

# Part 2: multi-reactor (ioThreads = 2) + concurrent keep-alive requests.
block:
  clientFailed.store(false, moRelease)
  activeServer = newServer(
    httpHandler,
    config = serverConfig(
      workerThreads = 2,
      ioThreads = 2,
      shutdownDrainTimeout = 1.0
    )
  )
  createThread(serveThread, serveProc)
  activeServer.waitUntilReady()

  for i in 0 ..< mrClients.len:
    createThread(mrClients[i], mrClientProc, i)
  joinThreads(mrClients)
  doAssert not clientFailed.load(moAcquire)
  doAssert activeServer.requestsTotal() == mrClients.len * 5
  doAssert activeServer.bytesRead() > 0
  doAssert activeServer.bytesWritten() > 0
  doAssert waitUntil(proc(): bool {.gcsafe.} =
    activeServer.activeConnections() == 0 and
    activeServer.busyWorkerCount() == 0 and
    activeServer.queuedTaskCount() == 0
  )

  activeServer.close()
  joinThread(serveThread)
  echo "  multi-reactor (ioThreads=2) metrics: ok"

echo "Done"
