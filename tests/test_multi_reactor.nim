## AUD-PERF-11 (QUM-024): multi-reactor engine (`ioThreads = 4`) scales across
## independent event loops while enforcing global `maxConnections`, WebSocket
## echo and `maxQueuedBytes` slow-consumer protection, graceful `close()` drain,
## and `ioThreads = 4, inlineHandler = true`, all TSan-clean with zero leaks.

import qummy, ./raw_ws
import std/[atomics, monotimes, nativesockets, os, strutils]

const port = Port(8149)

var
  activeServer: Server
  serveThread: Thread[void]
  httpClients: array[8, Thread[int]]
  clientFailures: Atomic[int]
  wsOpens: Atomic[int]
  wsCloses: Atomic[int]
  handledCount: Atomic[int]
  floodWs: Atomic[bool]

proc testConfig(
  workerThreads: int,
  maxQueuedBytes = defaultServerConfig().maxQueuedBytes,
  maxConnections = defaultServerConfig().maxConnections,
  shutdownDrainTimeout: float,
  inlineHandler = false
): ServerConfig =
  ## Four-reactor config; every test here overrides only a few fields.
  result = defaultServerConfig()
  result.ioThreads = 4
  result.workerThreads = workerThreads
  result.maxQueuedBytes = maxQueuedBytes
  result.maxConnections = maxConnections
  result.shutdownDrainTimeout = shutdownDrainTimeout
  result.inlineHandler = inlineHandler

proc httpHandler(request: Request) {.gcsafe.} =
  discard handledCount.fetchAdd(1, moRelaxed)
  case request.path
  of "/slow":
    sleep(350)
    request.respond(200, body = "slow-ok")
  of "/ws":
    discard request.upgradeToWebSocket()
  else:
    request.respond(200, body = "[" & request.path & "]")

proc wsHandler(
  websocket: WebSocket,
  event: WebSocketEvent,
  message: Message
) {.gcsafe.} =
  case event
  of OpenEvent:
    discard wsOpens.fetchAdd(1, moRelaxed)
    if floodWs.load(moAcquire):
      let payload = repeat('z', 4096)
      for _ in 0 ..< 128:
        websocket.send(payload)
  of MessageEvent:
    websocket.send("mr:" & message.data)
  of ErrorEvent:
    discard
  of CloseEvent:
    discard wsCloses.fetchAdd(1, moRelaxed)

proc serveProc() {.thread.} =
  try:
    activeServer.serve(port)
  except Exception as e:
    raise e

proc httpClientWorker(id: int) {.thread.} =
  try:
    let sock = openTcpSocket(port)
    try:
      # 10 sequential keep-alive requests on one connection.
      for i in 0 ..< 10:
        let tag = "/c" & $id & "-" & $i
        sock.sendAll("GET " & tag & " HTTP/1.1\r\nHost: localhost\r\n\r\n")
        let resp = sock.readUntil("[" & tag & "]")
        if not resp.startsWith("HTTP/1.1 200"):
          discard clientFailures.fetchAdd(1, moRelaxed)
          return
      # 3 pipelined requests in a single write.
      sock.sendAll(
        "GET /p" & $id & "-1 HTTP/1.1\r\nHost: localhost\r\n\r\n" &
        "GET /p" & $id & "-2 HTTP/1.1\r\nHost: localhost\r\n\r\n" &
        "GET /p" & $id & "-3 HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
      )
      let piped = sock.recvUntilClose()
      if responseCount(piped) != 3 or
        ("[/p" & $id & "-1]") notin piped or
        ("[/p" & $id & "-2]") notin piped or
        ("[/p" & $id & "-3]") notin piped:
        discard clientFailures.fetchAdd(1, moRelaxed)
    finally:
      sock.close()
  except Exception:
    discard clientFailures.fetchAdd(1, moRelaxed)

# Part 1: ioThreads = 4, workerThreads = 4 (HTTP keep-alive/pipelining, WS echo,
# WS slow consumer maxQueuedBytes, and graceful close drain).
block:
  clientFailures.store(0, moRelease)
  wsOpens.store(0, moRelease)
  wsCloses.store(0, moRelease)
  handledCount.store(0, moRelease)
  floodWs.store(false, moRelease)

  activeServer = newServer(
    httpHandler,
    websocketHandler = wsHandler,
    config = testConfig(
      workerThreads = 4,
      maxQueuedBytes = 16 * 1024,
      shutdownDrainTimeout = 3.0
    )
  )
  createThread(serveThread, serveProc)
  activeServer.waitUntilReady()

  # Concurrent HTTP keep-alive + pipelining across 8 connections (spread over 4 reactors).
  for i in 0 ..< httpClients.len:
    createThread(httpClients[i], httpClientWorker, i)
  joinThreads(httpClients)
  doAssert clientFailures.load(moAcquire) == 0, "concurrent HTTP client failed"
  echo "  ioThreads=4 concurrent HTTP keep-alive & pipelining (8x13): ok"

  # WebSocket echo across 6 connections (spread over all 4 reactors).
  block:
    var socks: seq[SocketHandle]
    try:
      for i in 0 ..< 6:
        let s = openTcpSocket(port)
        socks.add(s)
        let head = s.handshake()
        doAssert head.startsWith("HTTP/1.1 101"), repr(head)
      for i, s in socks:
        let msg = "hello-" & $i
        s.sendAll(clientFrame(0x1, msg))
        let raw = s.readUntil("mr:" & msg)
        let got = frames(raw)
        var matched = false
        for f in got:
          if f.opcode == 0x1 and f.payload == "mr:" & msg:
            matched = true
        doAssert matched, "missing WS echo for client " & $i & ": " & repr(got)
      echo "  ioThreads=4 WebSocket echo across 6 clients: ok"
    finally:
      for s in socks:
        s.close()

    let deadline = getMonoTime().ticks + 3_000_000_000'i64
    while (wsCloses.load(moAcquire) < 6 or activeServer.metrics().activeWebSockets > 0) and
      getMonoTime().ticks < deadline:
      sleep(15)
    doAssert wsCloses.load(moAcquire) == 6,
      "expected 6 WS CloseEvents, got " & $wsCloses.load(moAcquire)
    doAssert activeServer.metrics().activeWebSockets == 0,
      "leaked activeWebSocketCount: " & $activeServer.metrics().activeWebSockets

  # Slow WebSocket consumer past maxQueuedBytes triggers 1013 close.
  block:
    floodWs.store(true, moRelease)
    let sock = openTcpSocket(port, receiveBufferBytes = 1024)
    try:
      let head = sock.handshake()
      doAssert head.startsWith("HTTP/1.1 101"), repr(head)
      let deadline = getMonoTime().ticks + 3_000_000_000'i64
      while activeServer.metrics().slowConsumersClosedTotal == 0 and
        getMonoTime().ticks < deadline:
        sleep(15)
      doAssert activeServer.metrics().slowConsumersClosedTotal >= 1,
        "slow consumer was not closed past maxQueuedBytes"
      echo "  ioThreads=4 WebSocket slow-consumer maxQueuedBytes: ok"
    finally:
      sock.close()
      floodWs.store(false, moRelease)

  # Graceful close drain with in-flight /slow request.
  block:
    let slowSock = openTcpSocket(port)
    slowSock.sendAll("GET /slow HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    sleep(100)
    activeServer.close()
    let resp = slowSock.recvUntilClose()
    slowSock.close()
    doAssert resp.startsWith("HTTP/1.1 200"), repr(resp)
    doAssert bodyOf(resp) == "slow-ok", repr(resp)
    joinThread(serveThread)
    echo "  ioThreads=4 graceful close() drain: ok"

# Part 2: Global maxConnections enforcement across ioThreads = 4.
block:
  handledCount.store(0, moRelease)
  activeServer = newServer(
    httpHandler,
    config = testConfig(
      workerThreads = 2,
      maxConnections = 6,
      shutdownDrainTimeout = 1.0
    )
  )
  createThread(serveThread, serveProc)
  activeServer.waitUntilReady()

  var held: seq[SocketHandle]
  try:
    for _ in 0 ..< 6:
      held.add openTcpSocket(port)
    sleep(150)

    let over = openTcpSocket(port)
    try:
      let resp = over.recvUntilClose()
      doAssert resp.startsWith("HTTP/1.1 503"), repr(resp)
      doAssert "Connection: close" in resp, repr(resp)
    finally:
      over.close()

    doAssert handledCount.load(moAcquire) == 0
    doAssert activeServer.metrics().connectionsRejectedTotal == 1

    # Closing one held connection frees a global slot regardless of reactor.
    held[0].close()
    held.delete(0)
    sleep(150)

    let okResp = exchange(
      port, "GET /after-free HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
    )
    doAssert okResp.startsWith("HTTP/1.1 200"), repr(okResp)
    doAssert "[/after-free]" in okResp, repr(okResp)
    echo "  ioThreads=4 global maxConnections=6 enforcement & recovery: ok"
  finally:
    for s in held:
      s.close()

  activeServer.close()
  joinThread(serveThread)

# Part 3: ioThreads = 4 with inlineHandler = true and workerThreads = 0.
block:
  clientFailures.store(0, moRelease)
  activeServer = newServer(
    httpHandler,
    config = testConfig(
      workerThreads = 0,
      shutdownDrainTimeout = 1.0,
      inlineHandler = true
    )
  )
  createThread(serveThread, serveProc)
  activeServer.waitUntilReady()

  for i in 0 ..< httpClients.len:
    createThread(httpClients[i], httpClientWorker, i)
  joinThreads(httpClients)
  doAssert clientFailures.load(moAcquire) == 0,
    "ioThreads=4 inlineHandler=true client failed"

  activeServer.close()
  joinThread(serveThread)
  echo "  ioThreads=4, inlineHandler=true, workerThreads=0: ok"

echo "Done"
