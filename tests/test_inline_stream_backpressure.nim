## Inline-mode HTTP streams must enforce `maxQueuedBytes` just like dispatched
## streams: a runaway inline `writeChunk` loop against a non-reading peer must
## refuse past the cap, bump `slowConsumersClosedTotal`, and close the
## connection instead of growing `outgoingBuffers` unbounded.

import qummy, ./raw_tcp
import std/[atomics, nativesockets, strutils]

const port = Port(8320)

var
  floodRefused: Atomic[int]
  oversizeRefused: Atomic[int]

proc handler(request: Request) {.gcsafe.} =
  case request.path
  of "/flood":
    var stream = request.startStream(200)
    let chunk = repeat('x', 8 * 1024)
    # 32 MB if unchecked; the 64 KB cap must refuse long before.
    for i in 0 ..< 4096:
      if not stream.writeChunk(chunk):
        floodRefused.store(1, moRelease)
        break
    stream.finish()
  of "/oversize":
    # Single chunk larger than maxQueuedBytes while outgoingBuffers is empty.
    var stream = request.startStream(200)
    if not stream.writeChunk(repeat('y', 128 * 1024)):
      oversizeRefused.store(1, moRelease)
    stream.finish()
  else:
    var stream = request.startStream(200)
    for i in 0 ..< 8:
      doAssert stream.writeChunk("chunk" & $i)
    stream.finish()

var cfg = defaultServerConfig()
cfg.ioThreads = 1
cfg.workerThreads = 0
cfg.inlineHandler = true
cfg.maxQueuedBytes = 64 * 1024
cfg.writeTimeout = 2.0
let server = newServer(handler, config = cfg)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  block floodCap:
    let socket = openTcpSocket(port, receiveBufferBytes = 4096)
    sendAll(socket,
      "GET /flood HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert waitFor(floodRefused, 1, 5000),
      "inline writeChunk never enforced maxQueuedBytes cap"
    let capture = recvUntilClose(socket)
    socket.close()
    doAssert capture.len < 8 * 1024 * 1024,
      "inline server queued/flushed far more than the cap allows: " & $capture.len
    doAssert server.metrics().slowConsumersClosedTotal >= 1
    echo "  inline trickling reader: writeChunk refused at cap, connection closed"

  block oversizeCap:
    let before = server.metrics().slowConsumersClosedTotal
    let response = exchange(port,
      "GET /oversize HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert response.startsWith("HTTP/1.1 200"), repr(response)
    doAssert oversizeRefused.load(moAcquire) == 1,
      "inline oversize writeChunk was not refused"
    doAssert server.metrics().slowConsumersClosedTotal >= before + 1
    echo "  inline oversize chunk: refused immediately, connection closed"

  block healthyReader:
    let response = exchange(port,
      "GET /ok HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert response.startsWith("HTTP/1.1 200"), repr(response)
    for i in 0 ..< 8:
      doAssert "chunk" & $i in response, repr(response)
    doAssert "\r\n0\r\n\r\n" in response, repr(response)
    echo "  inline reading client: all chunks delivered, stream terminated"

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)
server.serve(port)
joinThread(requesterThread)
