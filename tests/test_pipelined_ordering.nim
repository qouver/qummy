## Regression tests for P0-01: HTTP/1.1 pipelined requests arriving across
## separate TCP segments must remain strictly serialized per connection
## (RFC 9112 9.3.2), never race ahead of a slow or streaming first response,
## and apply backpressure when buffered bytes reach `maxHeadersLen`.

import qummy, ./raw_tcp
import std/[nativesockets, os, strutils]

const port = Port(8170)

proc handler(request: Request) {.gcsafe.} =
  case request.path
  of "/slow":
    sleep(120) # slow first response that a fast second one could overtake
    request.respond(200, body = "[SLOW-1]")
  of "/fast":
    request.respond(200, body = "[FAST-2]")
  of "/stream":
    var s = request.startStream(200)
    for i in 1 .. 3:
      s.writeChunk("chunk-" & $i & ";")
      sleep(35) # spreads the stream so Request 2 arrives mid-stream
    s.finish()
  elif request.path.startsWith("/seq/"):
    if request.path == "/seq/0":
      sleep(80) # holds Request 0 while the burst fills the buffer
    request.respond(200, body = "[" & request.path & "]")
  else:
    request.respond(404)

var cfg = defaultServerConfig()
cfg.workerThreads = 4
cfg.maxHeadersLen = 512
cfg.shutdownDrainTimeout = 1.5
let server = newServer(handler, config = cfg)

var serveThread: Thread[void]

proc serveProc() {.thread.} =
  server.serve(port)

createThread(serveThread, serveProc)
server.waitUntilReady()

try:
  # 1. Slow Request 1 in segment 1, fast Request 2 in segment 2 after 50ms.
  for iter in 0 ..< 3:
    let sock = openTcpSocket(port)
    defer: sock.close()
    sock.sendAll("GET /slow HTTP/1.1\r\nHost: localhost\r\n\r\n")
    sleep(50) # sends Request 2 in a separate TCP segment
    sock.sendAll("GET /fast HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    let raw = sock.recvUntilClose()
    doAssert responseCount(raw) == 2, "iter " & $iter & ": " & repr(raw)
    let p1 = raw.find("[SLOW-1]")
    let p2 = raw.find("[FAST-2]")
    doAssert p1 >= 0 and p2 > p1,
      "Response 2 raced ahead of Response 1: " & repr(raw)
  echo "  slow seg1 + fast seg2 ordered: ok"

  # 2. Streaming Request 1 in segment 1, fast Request 2 in segment 2 mid-stream.
  block:
    let sock = openTcpSocket(port)
    defer: sock.close()
    sock.sendAll("GET /stream HTTP/1.1\r\nHost: localhost\r\n\r\n")
    sleep(25) # sends Request 2 in a separate TCP segment, mid-stream
    sock.sendAll("GET /fast HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    let raw = sock.recvUntilClose()
    doAssert responseCount(raw) == 2, repr(raw)
    let endStream = raw.find("0\r\n\r\n")
    let fastResp = raw.find("HTTP/1.1 200", start = 1)
    doAssert endStream > 0 and fastResp == endStream + 5,
      "Response 2 interleaved with chunked stream: " & repr(raw)
    let firstPart = raw[0 ..< endStream]
    doAssert "chunk-1;" in firstPart and "chunk-2;" in firstPart and
      "chunk-3;" in firstPart, repr(firstPart)
    doAssert "[FAST-2]" in raw[fastResp .. ^1], repr(raw[fastResp .. ^1])
  echo "  streaming seg1 + fast seg2 zero interleaving: ok"

  # 3. Streaming Request 1 followed by malformed Request 2 in segment 2:
  #    Response 1 must complete cleanly before the 400 is emitted.
  block:
    let sock = openTcpSocket(port)
    defer: sock.close()
    sock.sendAll("GET /stream HTTP/1.1\r\nHost: localhost\r\n\r\n")
    sleep(25) # sends Request 2 in a separate TCP segment, mid-stream
    sock.sendAll("BAD REQUEST LINE\r\nHost: localhost\r\n\r\n")
    let raw = sock.recvUntilClose()
    let endStream = raw.find("0\r\n\r\n")
    doAssert endStream > 0, "stream interrupted before finish: " & repr(raw)
    let firstPart = raw[0 ..< endStream]
    doAssert "chunk-1;" in firstPart and "chunk-2;" in firstPart and
      "chunk-3;" in firstPart, repr(firstPart)
  echo "  streaming seg1 + malformed seg2 stream intact: ok"

  # 4. Backpressure test: > maxHeadersLen (512B) of pipelined requests sent
  #    while Request 0 is slow -> Read pauses and re-arms, all answered in order.
  block:
    let sock = openTcpSocket(port)
    defer: sock.close()
    sock.sendAll("GET /seq/0 HTTP/1.1\r\nHost: localhost\r\n\r\n")
    sleep(20) # sends the burst in a separate TCP segment
    var burst = ""
    for i in 1 .. 40:
      burst.add("GET /seq/" & $i & " HTTP/1.1\r\nHost: localhost\r\n")
      if i == 40:
        burst.add("Connection: close\r\n")
      burst.add("\r\n")
    doAssert burst.len > 1024
    sock.sendAll(burst)
    let raw = sock.recvUntilClose()
    doAssert responseCount(raw) == 41,
      "expected 41 responses, got " & $responseCount(raw)
    var prevPos = -1
    for i in 0 .. 40:
      let pos = raw.find("[/seq/" & $i & "]")
      doAssert pos > prevPos, "out-of-order response at /seq/" & $i
      prevPos = pos
  echo "  backpressure (> maxHeadersLen) FIFO drain: ok"
finally:
  server.close()
  joinThread(serveThread)
echo "Done"
