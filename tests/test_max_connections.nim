## A connection past `maxConnections` is answered 503 and closed instead of
## being read and served, it is counted, and the slot frees again once a
## connection closes. The handler call count proves the refused connection
## never reached it.

import qummy, ./raw_tcp, std/atomics, std/nativesockets, std/os, std/strutils

const
  port = Port(8110)
  maxConnections = 4

var handled: Atomic[int]

proc handler(request: Request) {.gcsafe.} =
  discard handled.fetchAdd(1, moRelaxed)
  request.respond(200, body = "ok")

var cfg = defaultServerConfig()
cfg.maxConnections = maxConnections
let server = newServer(handler, config = cfg)

var requesterThread: Thread[void]

proc requesterProc() {.thread.} =
  server.waitUntilReady()

  var held: seq[SocketHandle]
  try:
    # Fill every slot with a connection that stays open and sends nothing.
    for i in 0 ..< maxConnections:
      held.add openTcpSocket(port)
    # The cap is checked when a connection is accepted, so wait until the
    # select loop has accepted all of them before testing the one past the cap.
    var waitedMs = 0
    while server.metrics().activeConnections < maxConnections and waitedMs < 5000:
      sleep(10)
      inc waitedMs, 10
    doAssert server.metrics().activeConnections == maxConnections,
      "the held connections were not all accepted"

    block:
      # One past the cap. It is answered before it ever sends a request.
      let over = openTcpSocket(port)
      try:
        let response = recvUntilClose(over)
        doAssert response.startsWith("HTTP/1.1 503"),
          "expected 503 past maxConnections, got " & repr(response.splitLines()[0])
        doAssert "Connection: close" in response,
          "503 did not close the connection: " & repr(response)
        echo "  past the cap: " & response.splitLines()[0]
      finally:
        over.close()

    doAssert handled.load(moRelaxed) == 0,
      "handler ran for a refused connection"
    doAssert server.metrics().connectionsRejectedTotal == 1,
      "rejected connection not counted: " & $server.metrics().connectionsRejectedTotal

    # Free one slot: the next connection is served normally, which proves the
    # cap is a live count and not a one-way latch.
    held[0].close()
    held.delete(0)
    sleep(150)

    block:
      let response = exchange(
        port,
        "GET /fast HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
      )
      doAssert response.startsWith("HTTP/1.1 200"),
        "slot did not free after a close, got " & repr(response.splitLines()[0])
      doAssert handled.load(moRelaxed) == 1,
        "handler did not run after the slot freed"
      echo "  after one close: " & response.splitLines()[0]
  finally:
    for socket in held:
      socket.close()

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
