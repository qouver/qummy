## Pipelined requests: every request in one Read is answered, including a GET
## behind a POST body and a pipeline longer than the per-event cap.

import qummy, ./raw_tcp
import std/nativesockets

const port = Port(8125)

proc handler(request: Request) =
  # Brackets so a marker for /p1 cannot match inside the body of /p19.
  request.respond(200, body = "[" & request.httpMethod & " " & request.path & "]")

let server = newServer(handler)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  block:
    let socket = openTcpSocket(port)
    defer: socket.close()
    sendAll(socket,
      "GET /a HTTP/1.1\r\nHost: localhost\r\n\r\n" &
      "GET /b HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
    )
    let responses = recvUntilClose(socket)
    doAssert responseCount(responses) == 2, repr(responses)
    doAssert "[GET /a]" in responses, repr(responses)
    doAssert "[GET /b]" in responses, repr(responses)
    echo "  two coalesced GETs: two responses"

  block:
    let body = "0123456789"
    let socket = openTcpSocket(port)
    defer: socket.close()
    sendAll(socket,
      "POST /p HTTP/1.1\r\nHost: localhost\r\nContent-Length: " &
        $body.len & "\r\n\r\n" & body &
      "GET /after HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
    )
    let responses = recvUntilClose(socket)
    doAssert responseCount(responses) == 2, repr(responses)
    doAssert "[POST /p]" in responses, repr(responses)
    doAssert "[GET /after]" in responses, repr(responses)
    echo "  POST with a Content-Length body plus a pipelined GET: two responses"

  block:
    var requests: string
    for i in 0 ..< 20:
      requests &= "GET /p" & $i & " HTTP/1.1\r\nHost: localhost\r\n"
      requests &= (if i == 19: "Connection: close\r\n" else: "") & "\r\n"
    let socket = openTcpSocket(port)
    defer: socket.close()
    sendAll(socket, requests)
    let responses = recvUntilClose(socket)
    doAssert responseCount(responses) == 20, repr(responses)
    for i in 0 ..< 20:
      doAssert ("[GET /p" & $i & "]") in responses, repr(responses)
    echo "  20 pipelined GETs, past the per-event cap: 20 responses"

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
