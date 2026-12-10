## Pipelined requests on a connection that half-closes: shutdown(SHUT_WR) ends
## the peer's requests, so every request sent before it is still answered.
## Leftover bytes that cannot complete a request close the connection at once.

import qummy, ./raw_tcp
import std/nativesockets
when defined(posix):
  import std/posix

when defined(posix):
  const
    port = Port(8127)
    closeWithinMs = 3000

  var server: Server

  proc handler(request: Request) {.gcsafe.} =
    request.respond(200, body = "[" & request.path & "]")

  proc serveProc() {.thread.} =
    server.serve(port)

  server = newServer(handler)
  var serveThread: Thread[void]
  createThread(serveThread, serveProc)
  server.waitUntilReady()

  block: # (a) two coalesced GETs, then half-close: both are answered.
    let client = openTcpSocket(port)
    try:
      client.sendAll(
        "GET /h1 HTTP/1.1\r\nHost: x\r\n\r\n" &
        "GET /h2 HTTP/1.1\r\nHost: x\r\n\r\n"
      )
      doAssert shutdown(client, SHUT_WR) == 0
      let (response, closed) = readUntilEof(client, closeWithinMs)
      doAssert responseCount(response) == 2,
        "two coalesced GETs followed by shutdown(SHUT_WR) got " &
        $responseCount(response) & " response(s): " & repr(response)
      doAssert "[/h1]" in response, repr(response)
      doAssert "[/h2]" in response, repr(response)
      doAssert closed,
        "the connection stayed open after both requests were answered"
      echo "  two coalesced GETs then shutdown(SHUT_WR): two 200s, then close"
    finally:
      client.close()

  block: # (b) one complete request plus a partial second, then half-close.
    let client = openTcpSocket(port)
    try:
      # The second request stops inside its headers and can never be completed:
      # the peer will not send another byte.
      client.sendAll(
        "GET /h3 HTTP/1.1\r\nHost: x\r\n\r\n" &
        "GET /h4 HTTP/1.1\r\nHost: x"
      )
      doAssert shutdown(client, SHUT_WR) == 0
      let (response, closed) = readUntilEof(client, closeWithinMs)
      doAssert closed,
        "a half-closed connection with a partial pipelined request was not closed"
      doAssert responseCount(response) == 1,
        "expected exactly one response, got " & repr(response)
      doAssert "[/h3]" in response, repr(response)
      echo "  complete request plus a partial one, then half-close: one 200, close"
    finally:
      client.close()

  server.close()
  joinThread(serveThread)
else:
  echo "test_pipelined_half_close: skipped, needs POSIX"
