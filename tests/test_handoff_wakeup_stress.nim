## AUD-PERF-09: stress-tests batched task dispatch, O(1) queue swap, coalesced
## SelectEvent wakeups (both HTTP responseQueued and WebSocket sendQueued), and
## SIGPIPE-safe scatter-gather writes.
##
## All inactivity timeouts are disabled (`0.0`) so `selectInto` blocks with
## `timeout = -1`: any lost wakeup hangs the client and fails the read timeout.

import qummy, ./raw_ws, std/atomics, std/nativesockets, std/os, std/strutils

when defined(posix):
  from std/posix import signal, SIGPIPE, SIG_DFL

const
  port = Port(8147)
  httpClients = 8
  httpRequestsPerClient = 100
  wsClients = 4
  wsMessagesPerClient = 40
  largeBodyLen = 64 * 1024

var
  httpHandled: Atomic[int]
  wsEchoed: Atomic[int]

proc handler(request: Request) {.gcsafe.} =
  case request.path
  of "/ws":
    discard request.upgradeToWebSocket()
  of "/large":
    # >32 KB forces two-buffer scatter-gather sendmsg (buffer1 + buffer2).
    request.respond(200, body = repeat('L', largeBodyLen))
  of "/slow":
    # Tiny delay forces IO thread back into selectInto(-1) between responses.
    sleep(1)
    discard httpHandled.fetchAdd(1, moRelaxed)
    request.respond(200, body = "slow")
  else:
    discard httpHandled.fetchAdd(1, moRelaxed)
    request.respond(200, body = "ok:" & request.path)

proc wsHandler(
  websocket: WebSocket,
  event: WebSocketEvent,
  message: Message
) {.gcsafe.} =
  if event == MessageEvent:
    discard wsEchoed.fetchAdd(1, moRelaxed)
    websocket.send(message.data, message.kind)

let server = newServer(
  handler,
  wsHandler,
  config = serverConfig(
    workerThreads = 8,
    headerTimeout = 0.0,
    bodyTimeout = 0.0,
    idleTimeout = 0.0,
    writeTimeout = 0.0,
    websocketIdleTimeout = 0.0
  )
)

proc recvOneHttpResponse(socket: SocketHandle, buf: var string): string =
  var tmp = newString(8192)
  while true:
    let hdrEnd = buf.find("\r\n\r\n")
    if hdrEnd >= 0:
      var contentLen = 0
      for line in buf[0 ..< hdrEnd].split("\r\n"):
        if line.toLowerAscii().startsWith("content-length:"):
          contentLen = parseInt(line.split(":", 1)[1].strip())
      let totalLen = hdrEnd + 4 + contentLen
      if buf.len >= totalLen:
        result = buf[0 ..< totalLen]
        buf = buf[totalLen .. ^1]
        return
    var readable = @[socket]
    doAssert selectRead(readable, 5000) > 0, "lost wakeup waiting for HTTP response"
    let n = socket.recv(tmp[0].addr, tmp.len.cint, 0)
    doAssert n > 0, "unexpected EOF waiting for HTTP response"
    buf.add(tmp[0 ..< n])

proc httpClientProc(id: int) {.thread.} =
  let sock = openTcpSocket(port)
  defer: sock.close()
  var leftover = ""
  for i in 0 ..< httpRequestsPerClient:
    if i mod 10 == 0:
      # Exercise selectInto(-1) wakeup after workers pause briefly.
      sock.sendAll("GET /slow HTTP/1.1\r\nHost: localhost\r\n\r\n")
      let resp = recvOneHttpResponse(sock, leftover)
      doAssert resp.startsWith("HTTP/1.1 200") and resp.endsWith("slow")
    elif i mod 10 == 5:
      # Pipelined burst of 4 requests -> exercises drainPipelinedParse batching.
      var batch = ""
      for k in 0 ..< 4:
        batch.add("GET /p" & $id & "_" & $i & "_" & $k & " HTTP/1.1\r\nHost: localhost\r\n\r\n")
      sock.sendAll(batch)
      for k in 0 ..< 4:
        let resp = recvOneHttpResponse(sock, leftover)
        doAssert resp.startsWith("HTTP/1.1 200")
        doAssert resp.endsWith("ok:/p" & $id & "_" & $i & "_" & $k)
    else:
      let path = "/r" & $id & "_" & $i
      sock.sendAll("GET " & path & " HTTP/1.1\r\nHost: localhost\r\n\r\n")
      let resp = recvOneHttpResponse(sock, leftover)
      doAssert resp.startsWith("HTTP/1.1 200") and resp.endsWith("ok:" & path)

proc wsClientProc(id: int) {.thread.} =
  let sock = openTcpSocket(port)
  defer: sock.close()
  let hs = sock.handshake()
  doAssert hs.startsWith("HTTP/1.1 101"), "ws handshake failed: " & repr(hs)
  var received = 0
  var raw = ""
  var tmp = newString(4096)
  for i in 0 ..< wsMessagesPerClient:
    let payload = "ws:" & $id & ":" & $i
    sock.sendAll(clientFrame(0x1, payload))
    if i mod 8 == 0:
      # Occasional 1ms gap so IO thread re-enters selectInto(-1).
      sleep(1)
    while true:
      let fs = frames(raw)
      if fs.len > received:
        doAssert fs[received].opcode == 0x1
        doAssert fs[received].payload == payload
        inc received
        break
      var readable = @[sock]
      doAssert selectRead(readable, 5000) > 0, "lost wakeup waiting for WS frame"
      let n = sock.recv(tmp[0].addr, tmp.len.cint, 0)
      doAssert n > 0, "unexpected EOF waiting for WS frame"
      raw.add(tmp[0 ..< n])

proc driverProc() {.thread.} =
  server.waitUntilReady()

  when defined(posix):
    # Ensure SIGPIPE would kill the process if sendmsg/SO_NOSIGPIPE failed.
    discard signal(SIGPIPE, SIG_DFL)

  # 1. Verify scatter-gather sendmsg (>32 KB body) integrity and SIGPIPE safety.
  block:
    let resp = exchange(port, "GET /large HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert resp.startsWith("HTTP/1.1 200")
    doAssert bodyOf(resp).len == largeBodyLen

    # Trigger writes into a abruptly closed peer to verify no SIGPIPE crash.
    for _ in 0 ..< 8:
      let s = openTcpSocket(port, receiveBufferBytes = 4096)
      s.sendAll("GET /large HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      s.close()
    sleep(30)
    let afterResp = exchange(port, "GET /alive HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert afterResp.startsWith("HTTP/1.1 200") and bodyOf(afterResp) == "ok:/alive"

  # 2. Concurrent HTTP + WebSocket stress with selectInto(-1).
  var
    hThreads: array[httpClients, Thread[int]]
    wThreads: array[wsClients, Thread[int]]
  for i in 0 ..< httpClients:
    createThread(hThreads[i], httpClientProc, i)
  for i in 0 ..< wsClients:
    createThread(wThreads[i], wsClientProc, i)
  for i in 0 ..< httpClients:
    joinThread(hThreads[i])
  for i in 0 ..< wsClients:
    joinThread(wThreads[i])

  doAssert httpHandled.load(moRelaxed) >= httpClients * httpRequestsPerClient
  doAssert wsEchoed.load(moRelaxed) == wsClients * wsMessagesPerClient
  echo "  stress OK: HTTP=", httpHandled.load(moRelaxed),
    " WS=", wsEchoed.load(moRelaxed)

  server.close()

var driverThread: Thread[void]
createThread(driverThread, driverProc)
server.serve(port)
joinThread(driverThread)
echo "Done"
