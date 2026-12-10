## A queued response is written in the same select pass.
##
## A status line and a small body go out inside the pass that queued them; when
## the socket would block, the rest is written from the Write event as before.
## The damage a wrong fast path does is a short response: wrk counts complete
## responses only, so a truncated body can still look like a pass there. This
## test asserts the byte count a `Content-Length` promised, for a body large
## enough to be written in pieces, with enough connections that some of them
## block in the middle of a body.

import qummy, ./raw_tcp
import std/[monotimes, nativesockets, strutils]
when defined(posix):
  import std/posix

const
  port = Port(8124)
  # Large enough that the kernel takes only part of it in one send(), so the
  # remainder is the Write-event path; the boundary between the two is what
  # must not lose or repeat a byte.
  bodyBytes = 900 * 1024
  connections = 40
  headerEnd = "\r\n\r\n"

var server: Server
var body: string

proc handler(request: Request) {.gcsafe.} =
  if request.path == "/big":
    {.gcsafe.}:
      request.respond(200, body = body)
  elif request.path == "/small":
    request.respond(200, body = "small")
  else:
    request.respond(404)

proc serveProc() {.thread.} =
  server.serve(port)

proc readOneResponse(socket: SocketHandle): string =
  ## Reads until one response with its declared Content-Length has arrived, or
  ## the server closes, or 30 s pass.
  var buffer = newString(64 * 1024)
  let deadline = getMonoTime().ticks + int64(30_000) * 1_000_000
  while true:
    let splitAt = result.find(headerEnd)
    if splitAt >= 0:
      var contentLength = -1
      for line in result[0 ..< splitAt].split("\r\n"):
        if line.toLowerAscii.startsWith("content-length:"):
          contentLength = parseInt(line[line.find(':') + 1 .. ^1].strip)
      if contentLength >= 0 and
        result.len >= splitAt + headerEnd.len + contentLength:
        return
    let remaining = int((deadline - getMonoTime().ticks) div 1_000_000)
    doAssert remaining > 0, "no complete response within 30 s"
    var readable = @[socket]
    if selectRead(readable, remaining) == 0:
      doAssert false, "no complete response within 30 s"
    let bytesReceived = socket.recv(buffer[0].addr, buffer.len.cint, 0)
    doAssert bytesReceived > 0,
      "connection closed after " & $result.len & " bytes, no full response"
    result.add buffer[0 ..< bytesReceived]

body = newStringOfCap(bodyBytes)
for i in 0 ..< bodyBytes:
  body.add char(ord('a') + i mod 26)

var cfg = defaultServerConfig()
cfg.workerThreads = 2 # the loop below is sequential
server = newServer(handler, config = cfg)
var serveThread: Thread[void]
createThread(serveThread, serveProc)
server.waitUntilReady()

block: # A body larger than one send() arrives whole, on every connection.
  var ok = 0
  for i in 0 ..< connections:
    let client = openTcpSocket(port, receiveBufferBytes = 8192)
    try:
      client.sendAll(
        "GET /big HTTP/1.1\r\n" &
        "Host: localhost\r\n" &
        "Connection: close\r\n" &
        "\r\n"
      )
      let response = readOneResponse(client)
      let splitAt = response.find(headerEnd)
      doAssert splitAt > 0, "no header block in the response"
      let receivedBody = response[splitAt + headerEnd.len .. ^1]
      doAssert receivedBody.len == bodyBytes,
        "connection " & $i & " received " & $receivedBody.len &
        " body bytes, Content-Length promised " & $bodyBytes
      doAssert receivedBody == body, "connection " & $i & " body differs"
      inc ok
    finally:
      client.close()
  doAssert ok == connections, $ok & "/" & $connections & " full bodies"
  echo "  same-pass write: " & $connections & "/" & $connections &
    " connections read all " & $bodyBytes & " bytes"

server.close()
joinThread(serveThread)
