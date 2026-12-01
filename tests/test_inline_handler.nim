## AUD-PERF-10 (QUM-023): opt-in `inlineHandler = true` fast path executes HTTP
## handlers directly on the owning reactor thread while preserving error mapping
## (426 / 400 / 500), unresponded-handler protection, keep-alive, pipelining,
## half-close, WebSocket upgrade handoff, and graceful shutdown drain.

import qummy, ./raw_ws
import std/[atomics, monotimes, nativesockets, os, strutils]
when defined(posix):
  import std/posix

const port = Port(8148)

var
  activeServer: Server
  serveThread: Thread[void]
  unrespondedLogs: Atomic[int]
  wsOpens: Atomic[int]
  wsCloses: Atomic[int]

proc logHandler(level: LogLevel, args: varargs[string]) {.gcsafe.} =
  if level == ErrorLevel:
    for arg in args:
      if "Handler returned without responding" in arg:
        discard unrespondedLogs.fetchAdd(1, moRelaxed)

proc httpHandler(request: Request) {.gcsafe.} =
  case request.path
  of "/echo":
    request.respond(200, body = request.body)
  of "/big":
    request.respond(200, body = repeat('B', 1024 * 1024))
  of "/boom":
    raise newException(ValueError, "intentional boom")
  of "/bad":
    raise newException(BadRequestError, "malformed input")
  of "/norespond":
    return
  of "/ws":
    let ws = request.upgradeToWebSocket()
    ws.send("welcome")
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
  of MessageEvent:
    websocket.send("echo:" & message.data)
  of ErrorEvent:
    discard
  of CloseEvent:
    discard wsCloses.fetchAdd(1, moRelaxed)

proc serveProc() {.thread.} =
  try:
    activeServer.serve(port)
  except Exception as e:
    stderr.writeLine("serveProc failed: ", e.msg)

proc readUntilEof(sock: SocketHandle, ms: int): (string, bool) =
  var buf = newString(4096)
  let deadline = getMonoTime().ticks + int64(ms) * 1_000_000
  while true:
    let remaining = int((deadline - getMonoTime().ticks) div 1_000_000)
    if remaining <= 0:
      return (result[0], false)
    var readable = @[sock]
    if selectRead(readable, remaining) == 0:
      return (result[0], false)
    let n = sock.recv(buf[0].addr, buf.len.cint, 0)
    if n <= 0:
      return (result[0], true)
    result[0].add buf[0 ..< n]

# Part 1: inlineHandler = true with workerThreads = 0 (pure HTTP, zero workers).
block:
  unrespondedLogs.store(0, moRelease)
  activeServer = newServer(
    httpHandler,
    logHandler = logHandler,
    config = serverConfig(
      workerThreads = 0,
      idleTimeout = 2.0,
      shutdownDrainTimeout = 2.0,
      inlineHandler = true
    )
  )
  createThread(serveThread, serveProc)
  activeServer.waitUntilReady()

  # Keep-alive across multiple requests on one connection.
  block:
    let sock = openTcpSocket(port)
    try:
      for i in 1 .. 5:
        sock.sendAll(
          "GET /ka" & $i & " HTTP/1.1\r\nHost: localhost\r\n\r\n"
        )
        let resp = sock.readUntil("[/ka" & $i & "]")
        doAssert resp.startsWith("HTTP/1.1 200"), repr(resp)
      echo "  inline (workerThreads=0) keep-alive x5: ok"
    finally:
      sock.close()

  # Pipelined burst (3 coalesced requests) + half-close.
  block:
    let sock = openTcpSocket(port)
    try:
      sock.sendAll(
        "GET /p1 HTTP/1.1\r\nHost: localhost\r\n\r\n" &
        "GET /p2 HTTP/1.1\r\nHost: localhost\r\n\r\n" &
        "GET /p3 HTTP/1.1\r\nHost: localhost\r\n\r\n"
      )
      when defined(posix):
        doAssert shutdown(sock, SHUT_WR) == 0
      let (resp, closed) = readUntilEof(sock, 3000)
      doAssert responseCount(resp) == 3, repr(resp)
      doAssert "[/p1]" in resp and "[/p2]" in resp and "[/p3]" in resp, repr(resp)
      when defined(posix):
        doAssert closed, "pipelined half-close did not close connection"
      echo "  inline pipelined x3 + half-close: ok"
    finally:
      sock.close()

  # Pipelined large responses + half-close: afterSend -> closeReadClosedOrParse
  # must keep Write armed when a subsequent inline response hits srWouldBlock.
  when defined(posix):
    block:
      const count = 12
      const bigLen = 1024 * 1024
      let sock = openTcpSocket(port)
      try:
        var reqs = ""
        for i in 0 ..< count:
          reqs.add "GET /big HTTP/1.1\r\nHost: localhost\r\n\r\n"
        sock.sendAll(reqs)
        doAssert shutdown(sock, SHUT_WR) == 0
        var buf = newString(65536)
        var totalBytes = 0
        var closed = false
        let deadline = getMonoTime().ticks + 5_000_000_000'i64
        while getMonoTime().ticks < deadline:
          let remaining = int((deadline - getMonoTime().ticks) div 1_000_000)
          if remaining <= 0:
            break
          var readable = @[sock]
          if selectRead(readable, remaining) == 0:
            break
          let n = sock.recv(buf[0].addr, buf.len.cint, 0)
          if n <= 0:
            closed = true
            break
          totalBytes += n
        doAssert closed,
          "inline pipelined large half-close hung after " & $totalBytes & " bytes"
        doAssert totalBytes > count * bigLen,
          "truncated pipelined large responses: " & $totalBytes
        echo "  inline pipelined x12 1MB + half-close: ok"
      finally:
        sock.close()

  # 500 on handler exception.
  block:
    let resp = exchange(
      port, "GET /boom HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
    )
    doAssert resp.startsWith("HTTP/1.1 500"), repr(resp)
    echo "  inline exception -> 500: ok"

  # 400 on BadRequestError.
  block:
    let resp = exchange(
      port, "GET /bad HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
    )
    doAssert resp.startsWith("HTTP/1.1 400"), repr(resp)
    doAssert "Connection: close" in resp, repr(resp)
    echo "  inline BadRequestError -> 400: ok"

  # 426 on WebSocketVersionError.
  block:
    let sock = openTcpSocket(port)
    try:
      let resp = sock.handshake(version = "8")
      doAssert resp.startsWith("HTTP/1.1 426"), repr(resp)
      doAssert "Sec-WebSocket-Version: 13" in resp, repr(resp)
      echo "  inline WebSocketVersionError -> 426: ok"
    finally:
      sock.close()

  # 500 + Connection: close + ErrorLevel log on unresponded handler.
  block:
    let resp = exchange(
      port,
      "GET /norespond HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive\r\n\r\n"
    )
    doAssert resp.startsWith("HTTP/1.1 500"), repr(resp)
    doAssert "Connection: close" in resp, repr(resp)
    doAssert unrespondedLogs.load(moAcquire) == 1
    echo "  inline unresponded -> 500 + close + log: ok"

  # Graceful close drain finishes promptly.
  let closedAt = getMonoTime().ticks
  activeServer.close()
  joinThread(serveThread)
  let elapsed = float64(getMonoTime().ticks - closedAt) / 1e9
  doAssert elapsed < 1.5, "inline close() stalled: " & $elapsed & "s"
  echo "  inline graceful close (workerThreads=0): ok"

# Part 2: inlineHandler = true with WebSocket upgrade + worker pool for WS events.
block:
  wsOpens.store(0, moRelease)
  wsCloses.store(0, moRelease)
  activeServer = newServer(
    httpHandler,
    websocketHandler = wsHandler,
    logHandler = logHandler,
    config = serverConfig(
      workerThreads = 2,
      shutdownDrainTimeout = 2.0,
      inlineHandler = true
    )
  )
  createThread(serveThread, serveProc)
  activeServer.waitUntilReady()

  let sock = openTcpSocket(port)
  try:
    let head = sock.handshake()
    doAssert head.startsWith("HTTP/1.1 101"), repr(head)

    # Receive the welcome message sent inside the inline upgrade handler,
    # then send a frame and verify the worker-dispatched echo.
    sock.sendAll(clientFrame(0x1, "ping-inline"))
    let raw = sock.readFor(300)
    # The welcome frame can arrive in the same TCP segment as the 101, in which
    # case `handshake` captured it and `readFor` cannot see it. Parse both.
    var got = frames(head[head.find("\r\n\r\n") + 4 .. ^1])
    got.add frames(raw)
    var sawWelcome, sawEcho = false
    for f in got:
      if f.opcode == 0x1 and f.payload == "welcome":
        sawWelcome = true
      elif f.opcode == 0x1 and f.payload == "echo:ping-inline":
        sawEcho = true
    doAssert sawWelcome, "missing welcome frame: " & repr(got)
    doAssert sawEcho, "missing echo frame: " & repr(got)
    doAssert wsOpens.load(moAcquire) == 1
    echo "  inline WebSocket upgrade + send + worker echo: ok"
  finally:
    sock.close()

  let deadline = getMonoTime().ticks + 2_000_000_000'i64
  while wsCloses.load(moAcquire) < 1 and getMonoTime().ticks < deadline:
    sleep(10)
  doAssert wsCloses.load(moAcquire) == 1, "CloseEvent not delivered"

  activeServer.close()
  joinThread(serveThread)
  echo "  inline WebSocket close + graceful drain: ok"

echo "Done"
