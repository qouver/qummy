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
  bStarted, finishDone: Atomic[bool]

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

let dispatchedServer = newServer(handler, config = serverConfig(
  ioThreads = 1, workerThreads = 1
))
let inlineServer = newServer(handler, config = serverConfig(
  ioThreads = 1, inlineHandler = true, workerThreads = 0
))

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
