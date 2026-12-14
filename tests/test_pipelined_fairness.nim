## Pipelined fairness across connections: with more backlogged connections than
## one parse pass handles (`maxRequestsPerRecvEvent` = 16), every connection is
## still answered in arrival order and none starves until the header timeout.
## Inline mode keeps the pending queue at full depth on every drain pass.

import qummy, ./raw_tcp
import std/nativesockets

const
  port = Port(8190)
  connCount = 17 # one more than maxRequestsPerRecvEvent
  requestsPerConn = 40

proc handler(request: Request) =
  request.respond(200, body = "[" & request.path & "]")

var cfg = defaultServerConfig()
cfg.ioThreads = 1 # one reactor, so all connections share one pending queue
cfg.inlineHandler = true
cfg.workerThreads = 0
cfg.headerTimeout = 30.0 # must not fire: the assertion is on order, not on time
let server = newServer(handler, config = cfg)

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
