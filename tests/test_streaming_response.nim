## QUM-013: verifies additive chunked streaming / SSE API (`startStream`,
## `writeChunk`, `finish`) across multi-chunk payloads, SSE incremental delivery,
## HEAD streams, keep-alive follow-up on the same socket, forgotten `finish()`
## auto-close (clean return + mid-stream exception), and `ioThreads = 2`, TSan clean.

import qummy, ./raw_tcp, ./harness
import std/[atomics, monotimes, nativesockets, os, strutils]

const port = Port(8152)

var
  activeServer: Server
  serveThread: Thread[ServeThreadArgs]
  mrClients: array[4, Thread[int]]
  mrFailed: Atomic[bool]

proc exchangeAndClose(
  port: Port,
  request: string
): tuple[data: string, closed: bool] =
  ## Sends `request` without asking for a close, then reports whether the
  ## server closed the connection itself within the read timeout.
  let socket = openTcpSocket(port)
  try:
    sendAll(socket, request)
    result = readUntilEof(socket)
  finally:
    socket.close()

proc decodeChunked(rawBody: string): string =
  var pos = 0
  while true:
    let crlf = rawBody.find("\r\n", start = pos)
    doAssert crlf >= pos, "missing chunk size CRLF in " & repr(rawBody[pos .. ^1])
    let sizeHex = rawBody[pos ..< crlf]
    let chunkSize = parseHexInt(sizeHex)
    pos = crlf + 2
    if chunkSize == 0:
      doAssert rawBody[pos ..< pos + 2] == "\r\n", "missing final CRLF"
      pos += 2
      doAssert pos == rawBody.len, "trailing bytes after final chunk"
      return
    doAssert pos + chunkSize + 2 <= rawBody.len, "truncated chunk"
    result.add rawBody[pos ..< pos + chunkSize]
    doAssert rawBody[pos + chunkSize ..< pos + chunkSize + 2] == "\r\n",
      "missing chunk trailing CRLF"
    pos += chunkSize + 2

proc splitHeadBody(raw: string): tuple[head, body: string] =
  let idx = raw.find("\r\n\r\n")
  doAssert idx >= 0, "missing header terminator: " & repr(raw)
  (raw[0 ..< idx], raw[idx + 4 .. ^1])

proc waitActiveZero(s: Server, ms = 3000): bool =
  let deadline = getMonoTime().ticks + int64(ms) * 1_000_000
  while getMonoTime().ticks < deadline:
    if s.metrics().activeConnections == 0:
      return true
    sleep(5)
  s.metrics().activeConnections == 0

proc handler(request: Request) {.gcsafe.} =
  case request.path
  of "/chunks":
    var h: HttpHeaders
    h["Content-Type"] = "text/plain"
    h["Content-Length"] = "999" # Must be stripped by startStream
    var s = request.startStream(200, h)
    doAssert request.isResponded
    s.writeChunk("") # No-op
    s.writeChunk("hello ")
    s.writeChunk("stream-")
    s.writeChunk(repeat('A', 40 * 1024)) # >32KB chunk path
    s.finish()
    s.finish() # Idempotent no-op
    s.writeChunk("ignored-after-finish") # No-op
  of "/sse":
    var h: HttpHeaders
    h["Content-Type"] = "text/event-stream"
    h["Cache-Control"] = "no-cache"
    var s = request.startStream(200, h)
    for i in 1 .. 3:
      s.writeChunk("data: event-" & $i & "\n\n")
      sleep(20)
    s.finish()
  of "/head":
    var h: HttpHeaders
    h["Content-Type"] = "text/plain"
    var s = request.startStream(200, h)
    s.writeChunk("must-not-be-sent")
    s.finish()
  of "/after":
    request.respond(200, body = "keep-alive-ok")
  of "/forgot-finish":
    var s = request.startStream(200)
    s.writeChunk("auto-closed-payload")
    # Deliberately omit s.finish()
  of "/raise-mid-stream":
    var s = request.startStream(200)
    s.writeChunk("partial-before-raise")
    raise newException(ValueError, "boom mid-stream")
  else:
    request.respond(404)

proc mrClientProc(id: int) {.thread.} =
  try:
    let sock = openTcpSocket(port)
    defer:
      sock.close()
    sock.sendAll("GET /sse HTTP/1.1\r\nHost: localhost\r\n\r\n")
    let sseRaw = sock.readUntil("0\r\n\r\n")
    let (sseHead, sseBody) = splitHeadBody(sseRaw)
    if not sseHead.startsWith("HTTP/1.1 200") or
      "Transfer-Encoding: chunked" notin sseHead:
      mrFailed.store(true, moRelease)
      return
    let decoded = decodeChunked(sseBody)
    if decoded != "data: event-1\n\ndata: event-2\n\ndata: event-3\n\n":
      mrFailed.store(true, moRelease)
      return

    # Follow-up normal request on the same keep-alive socket.
    sock.sendAll(
      "GET /after HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
    )
    let afterRaw = sock.recvUntilClose()
    if not afterRaw.startsWith("HTTP/1.1 200") or bodyOf(afterRaw) != "keep-alive-ok":
      mrFailed.store(true, moRelease)
  except Exception:
    mrFailed.store(true, moRelease)

# Part 1: single-reactor streaming tests.
block:
  var cfg = defaultServerConfig()
  cfg.workerThreads = 2
  cfg.shutdownDrainTimeout = 1.5
  activeServer = newServer(
    handler,
    config = cfg
  )
  serveInThread(serveThread, activeServer, port)

  # 1. Multi-chunk response + Content-Length stripped + large chunk + keep-alive follow-up.
  block:
    let sock = openTcpSocket(port)
    defer:
      sock.close()
    sock.sendAll("GET /chunks HTTP/1.1\r\nHost: localhost\r\n\r\n")
    let raw = sock.readUntil("0\r\n\r\n")
    let (head, body) = splitHeadBody(raw)
    doAssert head.startsWith("HTTP/1.1 200"), repr(head)
    doAssert "Transfer-Encoding: chunked" in head, repr(head)
    doAssert "Content-Length:" notin head, repr(head)
    doAssert "Date:" in head, repr(head)
    let expected = "hello stream-" & repeat('A', 40 * 1024)
    doAssert decodeChunked(body) == expected

    # Keep-alive follow-up request on the exact same socket.
    sock.sendAll("GET /after HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    let nextRaw = sock.recvUntilClose()
    doAssert nextRaw.startsWith("HTTP/1.1 200"), repr(nextRaw)
    doAssert bodyOf(nextRaw) == "keep-alive-ok"
  echo "  multi-chunk + large chunk + keep-alive follow-up: ok"

  # 2. SSE incremental response.
  block:
    let sock = openTcpSocket(port)
    defer:
      sock.close()
    sock.sendAll("GET /sse HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    let raw = sock.recvUntilClose()
    let (head, body) = splitHeadBody(raw)
    doAssert head.startsWith("HTTP/1.1 200"), repr(head)
    doAssert "Content-Type: text/event-stream" in head, repr(head)
    doAssert "Transfer-Encoding: chunked" in head, repr(head)
    doAssert decodeChunked(body) ==
      "data: event-1\n\ndata: event-2\n\ndata: event-3\n\n"
  echo "  SSE text/event-stream: ok"

  # 3. HEAD stream sends headers with Transfer-Encoding: chunked and 0 body bytes,
  #    and leaves keep-alive socket clean for a follow-up GET.
  block:
    let sock = openTcpSocket(port)
    defer:
      sock.close()
    sock.sendAll("HEAD /head HTTP/1.1\r\nHost: localhost\r\n\r\n")
    let headRaw = sock.readUntil("\r\n\r\n")
    doAssert headRaw.startsWith("HTTP/1.1 200"), repr(headRaw)
    doAssert "Transfer-Encoding: chunked" in headRaw, repr(headRaw)
    doAssert headRaw.endsWith("\r\n\r\n"), repr(headRaw)

    sock.sendAll("GET /after HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    let afterRaw = sock.recvUntilClose()
    doAssert afterRaw.startsWith("HTTP/1.1 200"), repr(afterRaw)
    doAssert bodyOf(afterRaw) == "keep-alive-ok", repr(afterRaw)
  echo "  HEAD stream + keep-alive follow-up: ok"

  # 4. Forgotten finish() auto-closes and releases requestCounter cleanly.
  block:
    let (raw1, closed1) = exchangeAndClose(
      port,
      "GET /forgot-finish HTTP/1.1\r\nHost: localhost\r\n\r\n"
    )
    doAssert closed1, "the fallback must close after a forgotten finish()"
    let (head1, body1) = splitHeadBody(raw1)
    doAssert head1.startsWith("HTTP/1.1 200"), repr(head1)
    doAssert decodeChunked(body1) == "auto-closed-payload"

    let (raw2, closed2) = exchangeAndClose(
      port,
      "GET /raise-mid-stream HTTP/1.1\r\nHost: localhost\r\n\r\n"
    )
    doAssert closed2, "the server must close after a mid-stream exception"
    let (head2, body2) = splitHeadBody(raw2)
    doAssert head2.startsWith("HTTP/1.1 200"), repr(head2)
    doAssert decodeChunked(body2) == "partial-before-raise"

    doAssert waitActiveZero(activeServer), "forgotten finish leaked active connection"
  echo "  forgotten finish() + mid-stream exception auto-close: ok"

  # 5. HTTP/1.0 streams carry no Transfer-Encoding (RFC 9112 6.1): the body is
  #    raw and close-delimited, whether or not the client asked for keep-alive.
  block:
    const sseBody = "data: event-1\n\ndata: event-2\n\ndata: event-3\n\n"
    for (req, expected) in [
      ("GET /sse HTTP/1.0\r\nHost: localhost\r\n\r\n", sseBody),
      ("GET /sse HTTP/1.0\r\nHost: localhost\r\nConnection: keep-alive\r\n\r\n", sseBody),
      ("GET /forgot-finish HTTP/1.0\r\nHost: localhost\r\n\r\n", "auto-closed-payload")
    ]:
      let (raw, closed) = exchangeAndClose(port, req)
      doAssert closed, "an HTTP/1.0 stream must be closed by the server: " & repr(raw)
      let (head, body) = splitHeadBody(raw)
      doAssert head.startsWith("HTTP/1.1 200"), repr(head)
      doAssert "transfer-encoding" notin head.toLowerAscii, repr(head)
      doAssert "Connection: close" in head, repr(head)
      doAssert body == expected, repr(body)
  echo "  HTTP/1.0 streams: no Transfer-Encoding, close-delimited body: ok"

  let closeStart = getMonoTime().ticks
  activeServer.close()
  joinThread(serveThread)
  let closeMs = (getMonoTime().ticks - closeStart) div 1_000_000
  doAssert closeMs < 1000, "close() hung due to leaked requestCounter: " & $closeMs & "ms"
  echo "  clean shutdown (no requestCounter leak): ok"

# Part 2: multi-reactor (ioThreads = 2) concurrent SSE + keep-alive follow-up.
block:
  mrFailed.store(false, moRelease)
  var cfg = defaultServerConfig()
  cfg.workerThreads = 2
  cfg.ioThreads = 2
  cfg.shutdownDrainTimeout = 1.5
  activeServer = newServer(
    handler,
    config = cfg
  )
  serveInThread(serveThread, activeServer, port)

  for i in 0 ..< mrClients.len:
    createThread(mrClients[i], mrClientProc, i)
  joinThreads(mrClients)
  doAssert not mrFailed.load(moAcquire), "multi-reactor streaming client failed"
  doAssert waitActiveZero(activeServer)

  activeServer.close()
  joinThread(serveThread)
  echo "  multi-reactor (ioThreads=2) concurrent streaming: ok"

echo "Done"
