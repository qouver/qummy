## Pipelined parse budget is per connection and per pass: a connection with a
## deep pipeline parses at most `maxRequestsPerRecvEvent` buffered requests in
## one pass, so another connection whose request is ready is answered before
## the deep pipeline finishes. An uncapped drain would parse all 64 first.

import qummy, ./raw_tcp
import std/[atomics, monotimes, nativesockets, times]

const
  port = Port(8372)
  depth = 64

var
  handled: Atomic[int]
  secondAt: Atomic[int]
  deepLastAt: Atomic[int]
  secondSent: Atomic[bool]

proc handler(request: Request) =
  let n = handled.fetchAdd(1)
  if request.path == "/a0":
    # Hold the first deep request until the second connection's bytes are in
    # the kernel, so they are ready while the deep pipeline is still queued.
    let deadline = getMonoTime() + initDuration(seconds = 5)
    while not secondSent.load() and getMonoTime() < deadline:
      discard
  elif request.path == "/b":
    secondAt.store(n)
  elif request.path == "/a" & $(depth - 1):
    deepLastAt.store(n)
  request.respond(200, body = "[" & request.path & "]")

var cfg = defaultServerConfig()
cfg.ioThreads = 1 # one reactor, so both connections share one pending queue
cfg.inlineHandler = true
cfg.workerThreads = 0
let server = newServer(handler, config = cfg)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()
  secondAt.store(-1)
  deepLastAt.store(-1)
  let
    deep = openTcpSocket(port)
    second = openTcpSocket(port)
  var requests: string
  for j in 0 ..< depth:
    requests &= "GET /a" & $j & " HTTP/1.1\r\nHost: localhost\r\n"
    requests &= (if j == depth - 1: "Connection: close\r\n" else: "") & "\r\n"
  sendAll(deep, requests)
  sendAll(second, "GET /b HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
  secondSent.store(true)

  let
    deepReplies = recvUntilClose(deep)
    secondReply = recvUntilClose(second)
  doAssert responseCount(deepReplies) == depth, repr(deepReplies)
  doAssert "[/b]" in secondReply, repr(secondReply)
  doAssert secondAt.load() >= 0 and secondAt.load() < deepLastAt.load(),
    "second connection handled at " & $secondAt.load() &
      ", deep pipeline finished at " & $deepLastAt.load()
  deep.close()
  second.close()

  echo "  ready request answered at ", secondAt.load(), " of ", depth + 1,
    " while a ", depth, "-deep pipeline was queued"
  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
