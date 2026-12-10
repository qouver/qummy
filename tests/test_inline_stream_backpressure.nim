## A chunked stream whose reader trickles must not pin unbounded memory, in
## both dispatched (worker) and inline handler modes: chunk bytes count against
## the connection's `maxQueuedBytes` (the bound WebSocket sends already had),
## and past the cap `writeChunk` returns false, bumps
## `slowConsumersClosedTotal`, and the connection closes once the queued bytes
## flush. A reader that keeps up is unaffected.

import qummy, ./raw_tcp
import std/[atomics, nativesockets, strutils]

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

var server: Server

proc requesterProc(arg: tuple[port: Port, label: string]) {.thread.} =
  let (port, label) = arg
  server.waitUntilReady()

  block floodCap:
    # A reader that never reads: small receive window, then silence. The
    # handler's queue grows past the cap, writeChunk refuses, and the
    # connection closes (writeTimeout fires because the flush cannot move).
    let socket = openTcpSocket(port, receiveBufferBytes = 4096)
    sendAll(socket,
      "GET /flood HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert waitFor(floodRefused, 1, 10_000),
      label & " writeChunk never enforced maxQueuedBytes cap"
    let capture = recvUntilClose(socket)
    socket.close()
    doAssert capture.len < 8 * 1024 * 1024,
      label & " server flushed far more than the cap allows: " & $capture.len
    doAssert server.metrics().slowConsumersClosedTotal >= 1
    echo "  ", label, " trickling reader: writeChunk refused at cap, closed"

  block oversizeCap:
    let before = server.metrics().slowConsumersClosedTotal
    let response = exchange(port,
      "GET /oversize HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert response.startsWith("HTTP/1.1 200"), repr(response)
    doAssert oversizeRefused.load(moAcquire) == 1,
      label & " oversize writeChunk was not refused"
    doAssert server.metrics().slowConsumersClosedTotal >= before + 1
    echo "  ", label, " oversize chunk: refused immediately, closed"

  block healthyReader:
    let response = exchange(port,
      "GET /ok HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert response.startsWith("HTTP/1.1 200"), repr(response)
    for i in 0 ..< 8:
      doAssert "chunk" & $i in response, repr(response)
    doAssert "\r\n0\r\n\r\n" in response, repr(response)
    echo "  ", label, " reading client: all chunks delivered, terminated"

  server.close()

proc runMode(inline: bool, port: Port) =
  floodRefused.store(0, moRelease)
  oversizeRefused.store(0, moRelease)
  var cfg = defaultServerConfig()
  cfg.ioThreads = 1
  cfg.workerThreads = if inline: 0 else: 2
  cfg.inlineHandler = inline
  cfg.maxQueuedBytes = 64 * 1024
  cfg.writeTimeout = 2.0 # closes the stalled connection once the cap fires
  server = newServer(handler, config = cfg)
  var requesterThread: Thread[tuple[port: Port, label: string]]
  createThread(requesterThread, requesterProc,
    (port, if inline: "inline" else: "dispatched"))
  server.serve(port)
  joinThread(requesterThread)

runMode(inline = false, Port(8192))
runMode(inline = true, Port(8320))
