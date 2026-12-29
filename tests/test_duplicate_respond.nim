## BK-02 / ARCH-2 / ARCH-3 / ARCH-4: narrow RequestLocals, explicit
## ResponseState transitions (INVARIANTS.md §2), duplicate respond() no-op on
## pipelined keep-alive connections, and full RequestObj pool reset.

import qummy, ./raw_ws
import std/[atomics, nativesockets, os, strutils]

# 1. Narrow RequestLocals API & no seq-converter leak.
block:
  var locals: RequestLocals
  doAssert locals.len == 0
  doAssert "a" notin locals
  doAssert locals["a"] == ""
  doAssert locals.getOrDefault("a", "fallback") == "fallback"

  locals["a"] = "one"
  doAssert locals.len == 1
  doAssert "a" in locals
  doAssert locals["a"] == "one"
  doAssert locals.getOrDefault("a", "fallback") == "one"

  # Updating existing key preserves uniqueness (no duplicate entry).
  locals["a"] = "two"
  doAssert locals.len == 1
  doAssert locals["a"] == "two"

  locals["b"] = "three"
  doAssert locals.len == 2
  locals.del("a")
  doAssert locals.len == 1
  doAssert "a" notin locals
  doAssert locals["b"] == "three"

  # Deleting absent key is a safe no-op.
  locals.del("missing")
  doAssert locals.len == 1

  locals.clear()
  doAssert locals.len == 0
  doAssert "b" notin locals

  # RequestLocals must NOT expose raw seq mutation via a toBase converter.
  doAssert not compiles(locals.add(("x", "y")))
  doAssert not compiles(locals.setLen(0))
  echo "  RequestLocals narrow API: ok"

const
  workerPort = Port(8312)
  inlinePort = Port(8162)

var
  activeServer: Server
  serveThread: Thread[void]
  errorLogs: Atomic[int]
  poolLeakCount: Atomic[int]
  handlerErrors: Atomic[int]
  disconnectStarted: Atomic[bool]

proc logHandler(level: LogLevel, args: varargs[string]) {.gcsafe.} =
  if level == ErrorLevel:
    for arg in args:
      if "Ignoring" in arg:
        discard errorLogs.fetchAdd(1, moRelaxed)

proc checkFreshPoolState(request: Request) {.gcsafe.} =
  if request.locals.len != 0 or
    "secret" in request.locals or
    request.pathParams.len != 0 or
    request.responseStatus != 0 or
    request.isResponded:
    discard poolLeakCount.fetchAdd(1, moRelaxed)

proc duplicateRespondIsIgnored(request: Request) {.gcsafe.} =
  request.respond(200, body = "first")
  if request.responseStatus != 200 or not request.isResponded:
    discard handlerErrors.fetchAdd(1, moRelaxed)
  request.respond(500, body = "second")
  if request.responseStatus != 200:
    discard handlerErrors.fetchAdd(1, moRelaxed)

proc informationalThenFinalIsKept(request: Request) {.gcsafe.} =
  request.respond(100)
  if request.isResponded:
    discard handlerErrors.fetchAdd(1, moRelaxed)
  request.respond(200, body = "after-100")
  if request.responseStatus != 200 or not request.isResponded:
    discard handlerErrors.fetchAdd(1, moRelaxed)
  request.respond(400, body = "ignored-third")

proc respondThenStreamIsIgnored(request: Request) {.gcsafe.} =
  request.respond(200, body = "plain")
  var s = request.startStream(201)
  s.writeChunk("must-not-write")
  s.finish()
  if request.responseStatus != 200:
    discard handlerErrors.fetchAdd(1, moRelaxed)

proc streamThenRespondIsIgnored(request: Request) {.gcsafe.} =
  var s = request.startStream(200)
  if request.responseStatus != 200 or not request.isResponded:
    discard handlerErrors.fetchAdd(1, moRelaxed)
  request.respond(500, body = "ignored-during-stream")
  var s2 = request.startStream(201)
  s2.writeChunk("ignored-second-stream")
  s2.finish()
  s.writeChunk("stream-ok")
  s.finish()
  request.respond(502, body = "ignored-after-finish")
  if request.responseStatus != 200:
    discard handlerErrors.fetchAdd(1, moRelaxed)

proc respondThenUpgradeIsRefused(request: Request) {.gcsafe.} =
  request.respond(200, body = "no-upgrade")
  var raised = false
  try:
    discard request.upgradeToWebSocket()
  except QummyError:
    raised = true
  if not raised:
    discard handlerErrors.fetchAdd(1, moRelaxed)

proc streamThenUpgradeIsRefused(request: Request) {.gcsafe.} =
  var s = request.startStream(200)
  s.writeChunk("chunk")
  var raised = false
  try:
    discard request.upgradeToWebSocket()
  except QummyError:
    raised = true
  if not raised:
    discard handlerErrors.fetchAdd(1, moRelaxed)
  s.finish()

proc upgradeThenRespondIsIgnored(request: Request) {.gcsafe.} =
  discard request.upgradeToWebSocket()
  if request.responseStatus != 101 or request.isResponded:
    discard handlerErrors.fetchAdd(1, moRelaxed)
  request.respond(200, body = "ignored-after-ws")
  var s = request.startStream(200)
  s.writeChunk("ignored-after-ws")
  s.finish()
  var raised = false
  try:
    discard request.upgradeToWebSocket()
  except QummyError:
    raised = true
  if not raised:
    discard handlerErrors.fetchAdd(1, moRelaxed)

proc respondThenRaiseKeepsResponse(request: Request) {.gcsafe.} =
  request.respond(200, body = "sent-before-raise")
  raise newException(ValueError, "boom after respond")

proc raiseBeforeRespondIsError(request: Request) {.gcsafe.} =
  raise newException(ValueError, "boom before respond")

proc slowHandlerAfterDisconnect(request: Request) {.gcsafe.} =
  disconnectStarted.store(true, moRelease)
  sleep(150)
  request.respond(200, body = "late")

proc defaultResponse(request: Request) {.gcsafe.} =
  request.respond(200, body = "ok")

proc httpHandler(request: Request) {.gcsafe.} =
  checkFreshPoolState(request)
  request.locals["secret"] = "req-only-" & request.path
  request.pathParams["id"] = "stale-id"

  case request.path
  of "/dup":
    duplicateRespondIsIgnored(request)
  of "/100-then-200":
    informationalThenFinalIsKept(request)
  of "/respond-then-stream":
    respondThenStreamIsIgnored(request)
  of "/stream-then-respond":
    streamThenRespondIsIgnored(request)
  of "/respond-then-upgrade":
    respondThenUpgradeIsRefused(request)
  of "/stream-then-upgrade":
    streamThenUpgradeIsRefused(request)
  of "/upgrade-then-respond":
    upgradeThenRespondIsIgnored(request)
  of "/respond-then-raise":
    respondThenRaiseKeepsResponse(request)
  of "/raise-before-respond":
    raiseBeforeRespondIsError(request)
  of "/disconnect-slow":
    slowHandlerAfterDisconnect(request)
  else:
    defaultResponse(request)


proc wsHandler(
  websocket: WebSocket,
  event: WebSocketEvent,
  message: Message
) {.gcsafe.} =
  discard

proc serveWorkerProc() {.thread.} =
  try:
    activeServer.serve(workerPort)
  except Exception as e:
    raise e

proc serveInlineProc() {.thread.} =
  try:
    activeServer.serve(inlinePort)
  except Exception as e:
    raise e

proc readExactlyNResponses(sock: SocketHandle, expected: int): string =
  for _ in 0 ..< 40:
    let chunk = sock.recvFor(100)
    if chunk.len > 0:
      result.add(chunk)
    if result.count("HTTP/1.1 ") >= expected:
      # Give a short window to catch any erroneous extra wire response.
      result.add(sock.recvFor(80))
      break

# 2. Worker-pool tests: lifecycle transitions, pipelining, and pool reset.
block:
  errorLogs.store(0, moRelaxed)
  poolLeakCount.store(0, moRelaxed)
  handlerErrors.store(0, moRelaxed)
  var cfg = defaultServerConfig()
  cfg.workerThreads = 2
  cfg.shutdownDrainTimeout = 2.0
  activeServer = newServer(
    httpHandler,
    websocketHandler = wsHandler,
    logHandler = logHandler,
    config = cfg
  )
  createThread(serveThread, serveWorkerProc)
  activeServer.waitUntilReady()

  try:
    # Pipelined keep-alive duplicate respond() -> exactly 2 responses, zero 500s.
    block:
      let sock = openTcpSocket(workerPort)
      try:
        sock.sendAll(
          "GET /dup HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive\r\n\r\n" &
          "GET /dup HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
        )
        let resp = sock.recvUntilClose()
        doAssert resp.count("HTTP/1.1 200") == 2, repr(resp)
        doAssert "HTTP/1.1 500" notin resp, repr(resp)
        doAssert "second" notin resp, repr(resp)
        doAssert resp.count("first") == 2, repr(resp)
      finally:
        sock.close()
      doAssert errorLogs.load(moRelaxed) >= 2
      echo "  pipelined duplicate respond() no-op: ok"

    # 100 Continue followed by 200 OK, then ignored 400.
    block:
      let resp = exchange(
        workerPort,
        "GET /100-then-200 HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
      )
      doAssert resp.startsWith("HTTP/1.1 100"), repr(resp)
      doAssert "HTTP/1.1 200" in resp, repr(resp)
      doAssert "after-100" in resp, repr(resp)
      doAssert "HTTP/1.1 400" notin resp and "ignored-third" notin resp, repr(resp)
      echo "  1xx then non-1xx then duplicate respond(): ok"

    # respond() then startStream() -> only 200 plain.
    block:
      let resp = exchange(
        workerPort,
        "GET /respond-then-stream HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
      )
      doAssert resp.count("HTTP/1.1 ") == 1, repr(resp)
      doAssert resp.startsWith("HTTP/1.1 200"), repr(resp)
      doAssert "plain" in resp and "must-not-write" notin resp, repr(resp)
      echo "  respond() then startStream(): ok"

    # startStream() then respond() / startStream() -> only chunked 200.
    block:
      let resp = exchange(
        workerPort,
        "GET /stream-then-respond HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
      )
      doAssert resp.count("HTTP/1.1 ") == 1, repr(resp)
      doAssert resp.startsWith("HTTP/1.1 200"), repr(resp)
      doAssert "stream-ok" in resp, repr(resp)
      doAssert "HTTP/1.1 500" notin resp and "HTTP/1.1 502" notin resp and "ignored" notin resp, repr(resp)
      echo "  startStream() then respond()/startStream(): ok"

    # respond() then upgradeToWebSocket() -> only 200, no 101/500.
    block:
      let resp = exchange(
        workerPort,
        "GET /respond-then-upgrade HTTP/1.1\r\n" &
        "Host: localhost\r\n" &
        "Upgrade: websocket\r\n" &
        "Connection: close\r\n" &
        "Sec-WebSocket-Key: " & nonce() & "\r\n" &
        "Sec-WebSocket-Version: 13\r\n\r\n"
      )
      doAssert resp.count("HTTP/1.1 ") == 1, repr(resp)
      doAssert resp.startsWith("HTTP/1.1 200"), repr(resp)
      doAssert "HTTP/1.1 101" notin resp and "HTTP/1.1 500" notin resp, repr(resp)
      echo "  respond() then upgradeToWebSocket(): ok"

    # startStream() then upgradeToWebSocket() -> only 200 stream, no 101/500.
    block:
      let resp = exchange(
        workerPort,
        "GET /stream-then-upgrade HTTP/1.1\r\n" &
        "Host: localhost\r\n" &
        "Upgrade: websocket\r\n" &
        "Connection: close\r\n" &
        "Sec-WebSocket-Key: " & nonce() & "\r\n" &
        "Sec-WebSocket-Version: 13\r\n\r\n"
      )
      doAssert resp.count("HTTP/1.1 ") == 1, repr(resp)
      doAssert resp.startsWith("HTTP/1.1 200"), repr(resp)
      doAssert "chunk" in resp and "HTTP/1.1 101" notin resp and "HTTP/1.1 500" notin resp, repr(resp)
      echo "  startStream() then upgradeToWebSocket(): ok"

    # upgradeToWebSocket() then respond() / startStream() / upgradeToWebSocket().
    block:
      let sock = openTcpSocket(workerPort)
      try:
        sock.sendAll(
          "GET /upgrade-then-respond HTTP/1.1\r\n" &
          "Host: localhost\r\n" &
          "Upgrade: websocket\r\n" &
          "Connection: Upgrade\r\n" &
          "Sec-WebSocket-Key: " & nonce() & "\r\n" &
          "Sec-WebSocket-Version: 13\r\n\r\n"
        )
        let resp = readExactlyNResponses(sock, 1)
        doAssert resp.count("HTTP/1.1 ") == 1, repr(resp)
        doAssert resp.startsWith("HTTP/1.1 101"), repr(resp)
        doAssert "HTTP/1.1 200" notin resp and "HTTP/1.1 500" notin resp, repr(resp)
      finally:
        sock.close()
      echo "  upgradeToWebSocket() then respond()/startStream()/upgrade: ok"

    # respond() then raise -> only 200, never 500.
    block:
      let resp = exchange(
        workerPort,
        "GET /respond-then-raise HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
      )
      doAssert resp.count("HTTP/1.1 ") == 1, repr(resp)
      doAssert resp.startsWith("HTTP/1.1 200"), repr(resp)
      doAssert "sent-before-raise" in resp and "HTTP/1.1 500" notin resp, repr(resp)
      echo "  respond() then raise exception: ok"

    # Raise before respond -> 500, and pooled RequestObj resets cleanly.
    block:
      let resp = exchange(
        workerPort,
        "GET /raise-before-respond HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
      )
      doAssert resp.startsWith("HTTP/1.1 500"), repr(resp)

    # Client disconnect mid-handler -> pooled RequestObj resets cleanly.
    block:
      disconnectStarted.store(false, moRelaxed)
      let sock = openTcpSocket(workerPort)
      sock.sendAll("GET /disconnect-slow HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      for _ in 0 ..< 100:
        if disconnectStarted.load(moAcquire):
          break
        sleep(10)
      sock.close()
      sleep(220)

    # Concurrent churn across pooled workers verifying zero RequestObj leaks.
    block:
      const
        numClients = 6
        reqsPerClient = 25
      var clientThreads: array[numClients, Thread[int]]
      proc clientProc(id: int) {.thread.} =
        let sock = openTcpSocket(workerPort)
        try:
          for i in 0 ..< reqsPerClient:
            let path =
              if i mod 5 == 0: "/dup"
              elif i mod 5 == 1: "/respond-then-raise"
              else: "/ok"
            sock.sendAll(
              "GET " & path & " HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive\r\n\r\n"
            )
            var got = ""
            for _ in 0 ..< 50:
              let c = sock.recvFor(50)
              if c.len > 0:
                got.add(c)
                if "\r\n\r\n" in got and (got.endsWith("ok") or got.endsWith("first") or got.endsWith("sent-before-raise")):
                  break
            doAssert got.startsWith("HTTP/1.1 200"), "client " & $id & " req " & $i & ": " & repr(got)
        finally:
          sock.close()
      for i in 0 ..< numClients:
        createThread(clientThreads[i], clientProc, i)
      joinThreads(clientThreads)
      doAssert poolLeakCount.load(moRelaxed) == 0,
        "pooled RequestObj leaked state: " & $poolLeakCount.load(moRelaxed)
      doAssert handlerErrors.load(moRelaxed) == 0,
        "handler invariant errors: " & $handlerErrors.load(moRelaxed)
      echo "  pooled worker reset (normal/raise/dup/disconnect/concurrent): ok"
  finally:
    activeServer.close()
    joinThread(serveThread)

# 3. Inline-handler mode (`inlineHandler = true`, `workerThreads = 0`) pool reset + dup respond.
block:
  poolLeakCount.store(0, moRelaxed)
  handlerErrors.store(0, moRelaxed)
  var cfg = defaultServerConfig()
  cfg.workerThreads = 0
  cfg.inlineHandler = true
  cfg.shutdownDrainTimeout = 2.0
  activeServer = newServer(
    httpHandler,
    logHandler = logHandler,
    config = cfg
  )
  createThread(serveThread, serveInlineProc)
  activeServer.waitUntilReady()

  try:
    let sock = openTcpSocket(inlinePort)
    try:
      sock.sendAll(
        "GET /dup HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive\r\n\r\n" &
        "GET /respond-then-raise HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive\r\n\r\n" &
        "GET /ok HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
      )
      let resp = sock.recvUntilClose()
      doAssert resp.count("HTTP/1.1 200") == 3, repr(resp)
      doAssert "HTTP/1.1 500" notin resp and "second" notin resp, repr(resp)
    finally:
      sock.close()

    let r500 = exchange(
      inlinePort,
      "GET /raise-before-respond HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
    )
    doAssert r500.startsWith("HTTP/1.1 500"), repr(r500)

    let rAfter = exchange(
      inlinePort,
      "GET /ok HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
    )
    doAssert rAfter.startsWith("HTTP/1.1 200"), repr(rAfter)
    doAssert poolLeakCount.load(moRelaxed) == 0
    doAssert handlerErrors.load(moRelaxed) == 0
    echo "  inlineHandler duplicate respond() + pool reset: ok"
  finally:
    activeServer.close()
    joinThread(serveThread)

echo "test_duplicate_respond: OK"
