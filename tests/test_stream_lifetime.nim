## A ResponseStream is valid only until its handler returns; the server
## terminates any stream still open at that point. A copy retained past the
## return must be inert -- writeChunk false, finish a no-op -- in both the
## worker (dispatched) and inline modes. Before this was enforced, the
## retained copy's finish() read responseState out of the pooled Request
## slot: with the slot already serving request B (whose handler is mid-stream,
## so the slot reads rsStreaming), A's stale finish stamped B's request
## rsResponded and B's own finish() then never sent its terminating chunk.
## The /b assertions below fail on the old code every run.

import qummy, ./raw_tcp
import std/[atomics, nativesockets, os]

var
  retained: ResponseStream
  retainedKA: ResponseStream
  bStarted, finishDone: Atomic[bool]
  kaStarted, kaDone: Atomic[bool]

proc handler(request: Request) {.gcsafe.} =
  case request.path
  of "/a":
    {.cast(gcsafe).}:
      retained = request.startStream(200)
      discard retained.writeChunk("a")
    # Returns without finish(): the server terminates the stream here.
  of "/b":
    var stream = request.startStream(200)
    bStarted.store(true)
    while not finishDone.load():
      sleep(5)
    doAssert stream.writeChunk("b")
    stream.finish()
  of "/kn":
    # Keep-alive: the stream is finished properly, but a copy is retained.
    var stream = request.startStream(200)
    {.cast(gcsafe).}: retainedKA = stream
    doAssert stream.writeChunk("n")
    stream.finish()
  of "/kn1":
    var stream = request.startStream(200)
    kaStarted.store(true)
    while not kaDone.load():
      sleep(5)
    doAssert stream.writeChunk("m")
    stream.finish()
  else:
    request.respond(404)

proc exercise(port: Port, mode: string) =
  block:
    let response = exchange(port,
      "GET /a HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert response.startsWith("HTTP/1.1 200"), repr(response)
    doAssert "\r\n1\r\na\r\n" in response, repr(response)
    doAssert "\r\n0\r\n\r\n" in response,
      mode & ": A's own stream was not terminated: " & repr(response)
    echo "  ", mode, ": handler-returned stream terminated by the server"

  block:
    let socketB = openTcpSocket(port)
    sendAll(socketB,
      "GET /b HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    while not bStarted.load():
      sleep(5)
    # A's request slot has been pooled and reused by B, whose handler is
    # mid-stream: the stale copy must not read or stamp it.
    {.cast(gcsafe).}:
      doAssert not retained.writeChunk("zz"),
        mode & ": writeChunk on a retained stream must return false"
      retained.finish()
      retained.finish() # idempotent
    finishDone.store(true)
    let captureB = recvUntilClose(socketB)
    socketB.close()
    doAssert "\r\n1\r\nb\r\n" in captureB, mode & ": " & repr(captureB)
    doAssert "\r\n0\r\n\r\n" in captureB,
      mode & ": stale finish() on A's stream broke B's stream: " & repr(captureB)
    echo "  ", mode, ": retained stream is inert; B's stream is intact"

  block keepAliveReuse:
    # The registry key is the connection: on a keep-alive connection a stream
    # from request N must not validate once request N+1 has started its own
    # stream. The per-stream serial is what tells them apart.
    kaStarted.store(false)
    kaDone.store(false)
    let socket = openTcpSocket(port)
    sendAll(socket, "GET /kn HTTP/1.1\r\nHost: localhost\r\n\r\n")
    let first = recvFor(socket, 1000)
    doAssert "\r\n1\r\nn\r\n" in first and "\r\n0\r\n\r\n" in first,
      mode & ": " & repr(first)
    sendAll(socket,
      "GET /kn1 HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    while not kaStarted.load():
      sleep(5)
    {.cast(gcsafe).}:
      doAssert not retainedKA.writeChunk("zz"),
        mode & ": retained stream accepted a chunk beside a live stream"
      retainedKA.finish()
    kaDone.store(true)
    let second = recvUntilClose(socket)
    socket.close()
    doAssert "zz" notin second,
      mode & ": retained stream injected into the next stream: " & repr(second)
    doAssert "\r\n1\r\nm\r\n" in second, mode & ": " & repr(second)
    doAssert "\r\n0\r\n\r\n" in second,
      mode & ": retained finish() broke the next stream: " & repr(second)
    echo "  ", mode, ": a finished request's retained stream cannot touch the next stream"

var cfg = defaultServerConfig()
cfg.ioThreads = 1
cfg.workerThreads = 1
let dispatchedServer = newServer(handler, config = cfg)
cfg.inlineHandler = true
cfg.workerThreads = 0
let inlineServer = newServer(handler, config = cfg)

var requesterThread: Thread[void]

proc requesterProc() =
  dispatchedServer.waitUntilReady()
  bStarted.store(false)
  finishDone.store(false)
  exercise(Port(8193), "dispatched")

  inlineServer.waitUntilReady()
  bStarted.store(false)
  finishDone.store(false)
  exercise(Port(8194), "inline")

  echo "Done, shut down the servers"
  inlineServer.close()
  dispatchedServer.close()

var inlineServeThread: Thread[void]
proc inlineServeProc() {.thread.} =
  inlineServer.serve(Port(8194))

createThread(inlineServeThread, inlineServeProc)
createThread(requesterThread, requesterProc)
dispatchedServer.serve(Port(8193))
joinThread(requesterThread)
joinThread(inlineServeThread)
