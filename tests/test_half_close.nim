## Stability row 5: a complete request followed by shutdown(SHUT_WR) is the end
## of the peer's requests, not an abort. Before this, recv == 0 closed the
## connection on the spot, so the response was written to a socket the server
## had already reset: 0/20 in the soak. Here a half-closed peer must read 200
## and the server must close the connection afterwards, 20 times out of 20.
##
## The second case is the other half of the rule: a connection that half-closes
## with an incomplete request has nothing to wait for and must close promptly
## instead of being pinned by the idle deadline.

import qummy, ./raw_tcp
import std/monotimes, std/nativesockets
when defined(posix):
  import std/posix

when defined(posix):
  const
    port = Port(8121)
    runs = 20
    closeWithinMs = 2000

  var server: Server

  proc handler(request: Request) {.gcsafe.} =
    if request.path == "/fast":
      request.respond(200, body = "fast")
    else:
      request.respond(200, body = "ok")

  proc serveProc() {.thread.} =
    server.serve(port)

  proc readUntilEof(socket: SocketHandle, ms: int): (string, bool) =
    ## Everything the server sends until it closes, with whether that close was
    ## seen inside the window. A timeout returns false rather than hanging.
    var buffer = newString(4096)
    var received = ""
    let deadline = getMonoTime().ticks + int64(ms) * 1_000_000
    while true:
      let remaining = int((deadline - getMonoTime().ticks) div 1_000_000)
      if remaining <= 0:
        return (received, false)
      var readable = @[socket]
      if selectRead(readable, remaining) == 0:
        return (received, false)
      let bytesReceived = socket.recv(buffer[0].addr, buffer.len.cint, 0)
      if bytesReceived <= 0:
        return (received, true)
      received.add buffer[0 ..< bytesReceived]

  server = newServer(handler)
  var serveThread: Thread[void]
  createThread(serveThread, serveProc)
  server.waitUntilReady()

  block: # (a) complete request, then half-close: 20/20 get 200 and a close.
    var answered = 0
    for i in 0 ..< runs:
      let client = openTcpSocket(port)
      try:
        client.sendAll(
          "GET /fast HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
        )
        doAssert shutdown(client, SHUT_WR) == 0
        let (response, closed) = readUntilEof(client, closeWithinMs)
        if closed and response.startsWith("HTTP/1.1 200") and
          bodyOf(response) == "fast":
          inc answered
      finally:
        client.close()
    doAssert answered == runs,
      $answered & "/" & $runs &
      " half-closed peers read 200 'fast' and saw the server close"
    echo "  " & $answered & "/" & $runs &
      " complete requests followed by shutdown(SHUT_WR) got 200 and a close"

  block: # (b) half-close with an incomplete request closes promptly.
    let client = openTcpSocket(port)
    try:
      # No terminating blank line: the request can never be complete.
      client.sendAll("GET /fast HTTP/1.1\r\nHost: x\r\n")
      doAssert shutdown(client, SHUT_WR) == 0
      let (response, closed) = readUntilEof(client, closeWithinMs)
      doAssert closed,
        "a half-closed connection with an incomplete request was not closed"
      doAssert response.len == 0,
        "an incomplete request was answered with " & repr(response)
      echo "  a half-closed incomplete request was closed without an answer"
    finally:
      client.close()

  server.close()
  joinThread(serveThread)
else:
  echo "test_half_close: skipped, needs POSIX"
