## Pipelined responses under backpressure: `trySendBatch` leaves bytesSent
## untouched on EAGAIN, a blocked real socket recovers, and a pipelined parse
## pass whose responses fill the kernel buffer still delivers every response
## in order once the client reads.

import qummy/private/[response_io, server_types], qummy, ./raw_tcp
import std/[deques, nativesockets, os]
when defined(posix):
  import std/posix

when defined(posix):
  const
    port = Port(8382)
    pipelineDepth = 16
    bodyLen = 128 * 1024

  signal(SIGPIPE, SIG_IGN)

  var server: Server

  proc handler(request: Request) {.gcsafe.} =
    request.respond(200, body = "[" & request.path & "]" & repeat('x', bodyLen))

  proc serveProc() {.thread.} =
    server.serve(port)

  block: # unit: EAGAIN does not advance any buffer
    var fds: array[0 .. 1, cint]
    doAssert socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0
    let writer = SocketHandle(fds[0])
    let reader = SocketHandle(fds[1])
    defer:
      writer.close()
      reader.close()
    writer.setBlocking(false)
    reader.setBlocking(false)
    writer.setSockOptInt(SOL_SOCKET, SO_SNDBUF, 4096)
    reader.setSockOptInt(SOL_SOCKET, SO_RCVBUF, 4096)
    var
      entry = DataEntry(kind: ClientSocketEntry)
      expected = ""
    for i in 0 ..< 8:
      var buf = OutgoingBuffer()
      buf.buffer1 = repeat(char(ord('a') + i), 256 * 1024)
      expected.add buf.buffer1
      entry.outgoingBuffers.addLast(move buf)
    var blocked = false
    for _ in 0 ..< 400:
      let before = block:
        var sum = 0
        for buf in entry.outgoingBuffers: sum += buf.bytesSent
        sum
      let r = trySendBatch(nil, writer, entry)
      if r == srWouldBlock:
        blocked = true
        var after = 0
        for buf in entry.outgoingBuffers: after += buf.bytesSent
        doAssert after == before, "srWouldBlock advanced bytesSent"
        break
      doAssert r == srSent, $r
    doAssert blocked, "never reached EAGAIN on a small send buffer"
    var
      got = ""
      chunk = newString(8192)
    while expected.len > 0:
      # Drain, then resume the batch until the reader has the whole stream.
      while true:
        let n = reader.recv(chunk[0].addr, chunk.len.cint, 0)
        if n <= 0: break
        got.add chunk[0 ..< n]
      var sent = 0
      for buf in entry.outgoingBuffers: sent += buf.bytesSent
      if got.len == expected.len:
        doAssert sent == expected.len
        break
      let r = trySendBatch(nil, writer, entry)
      doAssert r in {srSent, srWouldBlock}, $r
      if r == srWouldBlock: os.sleep(1)
    doAssert got == expected, "stream corrupted across EAGAIN"
    echo "  EAGAIN leaves bytesSent untouched, resume is lossless: ok"

  block: # integration: pipelined responses under a tiny client window
    var cfg = defaultServerConfig()
    cfg.inlineHandler = true
    cfg.workerThreads = 0
    cfg.ioThreads = 1
    server = newServer(handler, config = cfg)
    var serveThread: Thread[void]
    createThread(serveThread, serveProc)
    server.waitUntilReady()

    let client = openTcpSocket(port, receiveBufferBytes = 4096)
    try:
      var burst = ""
      for i in 0 ..< pipelineDepth:
        burst.add "GET /e" & $i & " HTTP/1.1\r\nHost: localhost\r\n"
        if i == pipelineDepth - 1: burst.add "Connection: close\r\n"
        burst.add "\r\n"
      sendAll(client, burst)
      os.sleep(150) # let the server fill its send buffer without a reader
      var
        raw = ""
        chunk = newString(4096)
      while true:
        var ready = @[client]
        if selectRead(ready, 5000) == 0:
          doAssert false, "timed out draining backpressured pipeline"
        let n = client.recv(chunk[0].addr, chunk.len.cint, 0)
        if n <= 0: break
        raw.add chunk[0 ..< n]
      doAssert responseCount(raw) == pipelineDepth,
        "expected " & $pipelineDepth & " responses, got " & $responseCount(raw) &
          " bytes " & $raw.len
      var at = -1
      for i in 0 ..< pipelineDepth:
        let pos = raw.find("[/e" & $i & "]")
        doAssert pos > at, "response /e" & $i & " out of order or missing"
        at = pos
      doAssert raw.endsWith(repeat('x', bodyLen)), "last body truncated"
      echo "  ", pipelineDepth, " pipelined responses under EAGAIN: ok"
    finally:
      client.close()
      server.close()
      joinThread(serveThread)
else:
  echo "test_pipelined_eagain: skipped, needs POSIX"
echo "Done"
