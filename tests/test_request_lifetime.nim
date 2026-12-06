## A Request is valid only until its handler returns; retaining a Request (or a
## copy of RequestObj) past handler return must be inert in both inline and
## dispatched modes. Before the Request generation stamp, a retained copy in
## inline mode still reached `dispatchEncoded`, read/wrote `inlineNeedsClose[]`,
## and delivered stale bytes onto the connection; in dispatched mode, a retained
## copy injected a stale response onto the next keep-alive request.

import qummy, qummy/[response_io, server_types], ./raw_tcp
import std/[atomics, nativesockets, strutils]

const
  dispatchedPort = Port(8318)
  inlinePort = Port(8319)

var
  retainedInline: RequestObj
  retainedDispatched: RequestObj
  canaryNeedsClose: bool
  inlineStaleAttempted: Atomic[bool]
  dispatchedStaleAttempted: Atomic[bool]

proc inlineHandler(request: Request) {.gcsafe.} =
  case request.path
  of "/capture":
    {.cast(gcsafe).}:
      retainedInline = request[]
      canaryNeedsClose = false
      (addr retainedInline).impl.inlineNeedsClose = addr canaryNeedsClose
    request.respond(200, body = "first")
  of "/after":
    {.cast(gcsafe).}:
      var staleBuf = OutgoingBuffer(
        clientSocket: (addr retainedInline).impl.clientSocket,
        clientId: (addr retainedInline).impl.clientId,
        closeConnection: true,
        buffer1: "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nSTALE"
      )
      dispatchEncoded(addr retainedInline, move staleBuf)
      respond(addr retainedInline, 200, body = "STALE2")
      let s = startStream(addr retainedInline, 200)
      doAssert s.impl.closed, "startStream on stale inline Request must return closed"
      inlineStaleAttempted.store(true, moRelease)
    request.respond(200, body = "second")
  else:
    request.respond(404)

proc dispatchedHandler(request: Request) {.gcsafe.} =
  case request.path
  of "/capture":
    {.cast(gcsafe).}:
      retainedDispatched = request[]
    request.respond(200, body = "first")
  of "/after":
    {.cast(gcsafe).}:
      var staleCopy = retainedDispatched
      respond(addr staleCopy, 200, body = "STALE")
      var staleStreamCopy = retainedDispatched
      var staleStream = startStream(addr staleStreamCopy, 200)
      discard staleStream.writeChunk("STALE_CHUNK")
      staleStream.finish()
      dispatchedStaleAttempted.store(true, moRelease)
    request.respond(200, body = "second")
  of "/after-stream":
    # Live stream starts first; stale Request copy must not clobber it.
    var live = request.startStream(200)
    {.cast(gcsafe).}:
      var staleStreamCopy = retainedDispatched
      var staleStream = startStream(addr staleStreamCopy, 200)
      doAssert staleStream.impl.closed,
        "stale dispatched startStream must not overwrite live stream"
      doAssert not staleStream.writeChunk("STALE_LIVE_CHUNK")
      staleStream.finish()
    doAssert live.writeChunk("live-chunk")
    live.finish()
  of "/after-stream-before":
    # Stale Request copy calls startStream before the live handler starts its
    # stream; the newer generation must replace it and stale buffers must drop.
    {.cast(gcsafe).}:
      var staleStreamCopy = retainedDispatched
      var staleStream = startStream(addr staleStreamCopy, 200)
      discard staleStream.writeChunk("STALE_EARLY_CHUNK")
      staleStream.finish()
    var live = request.startStream(200)
    doAssert live.writeChunk("early-ok")
    live.finish()
  else:
    request.respond(404)

proc testMode(port: Port, mode: string) =
  let sock = openTcpSocket(port)
  try:
    sendAll(sock, "GET /capture HTTP/1.1\r\nHost: localhost\r\n\r\n")
    let first = recvFor(sock, 1000)
    doAssert first.startsWith("HTTP/1.1 200") and "first" in first,
      mode & ": bad first response: " & repr(first)

    sendAll(sock,
      "GET /after HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    let second = recvUntilClose(sock)
    doAssert "STALE" notin second,
      mode & ": stale Request delivered response bytes: " & repr(second)
    doAssert second.startsWith("HTTP/1.1 200") and "second" in second,
      mode & ": second response broken: " & repr(second)
  finally:
    sock.close()

let dispatchedServer = newServer(dispatchedHandler, config = serverConfig(
  ioThreads = 1, workerThreads = 1
))
let inlineServer = newServer(inlineHandler, config = serverConfig(
  ioThreads = 1, inlineHandler = true, workerThreads = 0
))

var
  inlineServeThread: Thread[void]
  driverThread: Thread[void]

proc inlineServeProc() {.thread.} =
  inlineServer.serve(inlinePort)

proc driverProc() =
  inlineServer.waitUntilReady()
  testMode(inlinePort, "inline")
  doAssert inlineStaleAttempted.load(moAcquire)
  {.cast(gcsafe).}:
    doAssert not canaryNeedsClose,
      "inline: stale dispatchEncoded mutated inlineNeedsClose[]"
  echo "  inline: stale Request copy inert; inlineNeedsClose untouched"

  # After the connection closed and handler returned, calling dispatchEncoded
  # on the retained copy while idle must also be inert and leave canary untouched.
  {.cast(gcsafe).}:
    var idleBuf = OutgoingBuffer(
      clientSocket: (addr retainedInline).impl.clientSocket,
      clientId: (addr retainedInline).impl.clientId,
      closeConnection: true,
      buffer1: "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nIDLE"
    )
    dispatchEncoded(addr retainedInline, move idleBuf)
    doAssert not canaryNeedsClose,
      "inline idle: stale dispatchEncoded mutated inlineNeedsClose[]"
  echo "  inline idle: stale dispatchEncoded inert after handler return"

  dispatchedServer.waitUntilReady()
  testMode(dispatchedPort, "dispatched")
  doAssert dispatchedStaleAttempted.load(moAcquire)
  echo "  dispatched: stale Request respond + stream dropped on keep-alive connection"

  block dispatchedLiveStream:
    for (path, expected) in [
      ("/after-stream", "live-chunk"),
      ("/after-stream-before", "early-ok")
    ]:
      let sock = openTcpSocket(dispatchedPort)
      try:
        sendAll(sock, "GET /capture HTTP/1.1\r\nHost: localhost\r\n\r\n")
        let first = recvFor(sock, 1000)
        doAssert first.startsWith("HTTP/1.1 200") and "first" in first, repr(first)
        sendAll(sock,
          "GET " & path & " HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
        let second = recvUntilClose(sock)
        doAssert "STALE" notin second, path & ": stale bytes leaked: " & repr(second)
        doAssert expected in second and "\r\n0\r\n\r\n" in second,
          path & ": live stream broken: " & repr(second)
      finally:
        sock.close()
  echo "  dispatched: stale startStream cannot clobber live keep-alive stream"

  inlineServer.close()
  dispatchedServer.close()

createThread(inlineServeThread, inlineServeProc)
createThread(driverThread, driverProc)
dispatchedServer.serve(dispatchedPort)
joinThread(driverThread)
joinThread(inlineServeThread)
echo "Done"
