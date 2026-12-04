## Pipelined fairness across connections: when more connections hold buffered
## pipelined requests than one pass may parse (`maxRequestsPerRecvEvent` = 16),
## every connection must still be answered. `drainPipelinedParse` used to pop
## newest-first, so with 17 backlogged connections the oldest queue entry was
## never reached: that connection starved until the header timeout closed it
## with legal requests unanswered. The assertion below is on arrival order, so
## it fails under the newest-first pop without waiting for any timeout: the
## starved connection is still at its arrival head start when the other
## sixteen have all finished.
##
## Inline mode makes the re-queue synchronous with the parse, which is what
## keeps the pending queue at full depth on every drain pass; on the worker
## path a drained entry can be popped again during a quiet pass before its
## response comes back, which masks the ordering defect behind timing.
##
## The pipeline is deeper than one drain budget so no connection can finish
## on its arrival head start alone: a fair queue has every connection most of
## the way done when the sixteenth completes, while the newest-first pop has
## served the front of the queue not at all.

import qummy, ./raw_tcp
import std/nativesockets

const
  port = Port(8190)
  connCount = 17 # one more than maxRequestsPerRecvEvent
  requestsPerConn = 40

proc handler(request: Request) =
  request.respond(200, body = "[" & request.path & "]")

let server = newServer(handler, config = serverConfig(
  ioThreads = 1, # one reactor, so all connections share one pending queue
  inlineHandler = true,
  workerThreads = 0,
  headerTimeout = 30.0 # must not fire: the assertion is on order, not on time
))

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  var
    sockets: seq[SocketHandle]
    captures: seq[string]
  # Connect them all before any request goes out: resolving and connecting
  # takes long enough that a server could drain one connection's whole
  # pipeline while later connections are still being opened, which is a
  # client artefact, not the starvation this test looks for.
  for i in 0 ..< connCount:
    sockets.add openTcpSocket(port)
    captures.add ""
  var requests: string
  for j in 0 ..< requestsPerConn:
    requests &= "GET /p" & $j & " HTTP/1.1\r\nHost: localhost\r\n"
    requests &=
      (if j == requestsPerConn - 1: "Connection: close\r\n" else: "") & "\r\n"
  for socket in sockets:
    sendAll(socket, requests)

  var
    live = newSeq[bool](connCount)
    done = newSeq[bool](connCount)
    completed = 0
  for i in 0 ..< connCount:
    live[i] = true

  while completed < connCount:
    var ready: seq[SocketHandle]
    for i in 0 ..< connCount:
      if live[i]:
        ready.add sockets[i]
    if selectRead(ready, 10000) == 0:
      doAssert false, "timed out waiting for pipelined responses"
    for socket in ready:
      var i = 0
      while sockets[i] != socket:
        inc i
      var buffer = newString(65536)
      let bytesReceived = socket.recv(buffer[0].addr, buffer.len.cint, 0)
      if bytesReceived <= 0:
        live[i] = false
        continue
      captures[i].add buffer[0 ..< bytesReceived]
      if not done[i] and responseCount(captures[i]) == requestsPerConn:
        done[i] = true
        inc completed
    # Evaluate only after the whole ready batch is drained: mid-batch, a
    # connection later in `ready` has unread bytes in this batch and would
    # read low on a loaded runner.
    if completed == connCount - 1:
      # Sixteen connections have every response. Under a newest-first
      # pop the connection whose entry sat at the front of the pending
      # queue was never parsed past its arrival head start; a fair queue
      # has every connection within one drain budget of the rest.
      for j in 0 ..< connCount:
        if not done[j]:
          doAssert responseCount(captures[j]) >= requestsPerConn - 8,
            "16 connections finished while connection " & $j & " had " &
              $responseCount(captures[j]) & " of " & $requestsPerConn &
              " responses"

  for i in 0 ..< connCount:
    doAssert responseCount(captures[i]) == requestsPerConn, repr(captures[i])
    doAssert "[/p" & $(requestsPerConn - 1) & "]" in captures[i], repr(captures[i])
    sockets[i].close()

  echo "  ", connCount, " backlogged pipelined connections: all answered, none starved"
  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
