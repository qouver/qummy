## A chunked stream whose reader trickles must not pin unbounded memory:
## chunk bytes count against the connection's `maxQueuedBytes` (the bound
## WebSocket sends already had), and past the cap `writeChunk` returns false
## and the connection closes once the queued bytes flush. Before this, the
## HTTP streaming path had no queued-byte bound at all: one SSE handler and
## one byte-at-a-time reader grew server RSS until OOM with no metric moving.
## A reader that keeps up is unaffected.

import qummy, ./raw_tcp
import std/[atomics, nativesockets, os]

const port = Port(8192)

var streamRefused: Atomic[bool]

proc handler(request: Request) =
  if request.path == "/flood":
    var stream = request.startStream(200)
    let chunk = repeat('x', 8 * 1024)
    # 32 MB if the reader kept up; the 64 KB cap must refuse long before.
    for i in 0 ..< 4096:
      if not stream.writeChunk(chunk):
        streamRefused.store(true)
        break
    stream.finish()
  else:
    var stream = request.startStream(200)
    for i in 0 ..< 8:
      doAssert stream.writeChunk("chunk" & $i)
    stream.finish()

var cfg = defaultServerConfig()
cfg.ioThreads = 1
cfg.workerThreads = 2
cfg.maxQueuedBytes = 64 * 1024
cfg.writeTimeout = 2.0 # closes the stalled connection once the cap has fired
let server = newServer(handler, config = cfg)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  block:
    # A reader that never reads: small receive window, then silence. The
    # handler's queue grows past the cap, writeChunk refuses, and the
    # connection closes (writeTimeout fires because the flush cannot move).
    let socket = openTcpSocket(port, receiveBufferBytes = 4096)
    sendAll(socket,
      "GET /flood HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    sleep(4000)
    let capture = recvUntilClose(socket)
    socket.close()
    doAssert streamRefused.load(),
      "writeChunk never reported the queued-byte cap"
    doAssert capture.len < 8 * 1024 * 1024,
      "server flushed far more than the cap allows: " & $capture.len
    doAssert server.metrics().slowConsumersClosedTotal >= 1
    echo "  trickling reader: writeChunk refused at the cap, connection closed"

  block:
    # A reader that keeps up gets every chunk and the terminator.
    let response = exchange(port,
      "GET /ok HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert response.startsWith("HTTP/1.1 200"), repr(response)
    for i in 0 ..< 8:
      doAssert "chunk" & $i in response, repr(response)
    doAssert "\r\n0\r\n\r\n" in response, repr(response)
    echo "  reading client: all chunks delivered, stream terminated"

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
