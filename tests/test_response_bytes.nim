## Pins the full response bytes, status line to body, for a fixed set of
## requests: hello, a query string, HEAD, HTTP/1.0 keep-alive, a caller
## header with Connection: close, a 404 and a 204. Only the Date value moves,
## so it is read from the response, checked for IMF-fixdate shape, and put
## back into the expected bytes. A guard for internal changes to how the
## response is assembled: header order and framing must not move.

import qummy, ./raw_tcp, std/nativesockets

const
  port = Port(8361)
  payload = "Hello, World!"

proc handler(request: Request) =
  case request.path
  of "/":
    request.respond(200, body = payload)
  of "/q":
    request.respond(
      200,
      body = request.path & "|" & request.uri & "|" & request.queryParams["a"]
    )
  of "/typed":
    request.respond(200, @[("Content-Type", "text/plain")].HttpHeaders, "typed")
  of "/empty":
    request.respond(204)
  else:
    request.respond(404)

proc readResponse(socket: SocketHandle, bodyLen: int): string =
  ## One response: the header block plus `bodyLen` body bytes.
  result = readUntil(socket, "\r\n\r\n")
  let headEnd = result.find("\r\n\r\n")
  doAssert headEnd >= 0, "no header block: " & repr(result)
  var buffer = newString(4096)
  while result.len < headEnd + 4 + bodyLen:
    var readable = @[socket]
    doAssert selectRead(readable, readTimeoutMs) > 0, "body timeout"
    let bytesReceived = socket.recv(buffer[0].addr, buffer.len.cint, 0)
    doAssert bytesReceived > 0, "closed before the body ended"
    result.add buffer[0 ..< bytesReceived]

proc dateOf(response: string): string =
  result = headerValue(response, "Date")
  doAssert result.len == 29 and result[3] == ',' and result.endsWith(" GMT"),
    "Date is not an IMF-fixdate: " & repr(result)

proc check(socket: SocketHandle, request: string, bodyLen: int,
    expected: string) =
  ## `expected` carries `{D}` where the Date value goes.
  sendAll(socket, request)
  let response = readResponse(socket, bodyLen)
  let want = expected.replace("{D}", dateOf(response))
  doAssert response == want,
    "response bytes changed:\n got: " & repr(response) & "\nwant: " & repr(want)

let server = newServer(handler)
var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()
  let socket = openTcpSocket(port)
  try:
    check(socket, "GET / HTTP/1.1\r\nHost: x\r\n\r\n", payload.len,
      "HTTP/1.1 200 \r\nDate: {D}\r\nContent-Length: 13\r\n\r\n" & payload)
    check(socket, "GET /q?a=1&b=2 HTTP/1.1\r\nHost: x\r\n\r\n", 15,
      "HTTP/1.1 200 \r\nDate: {D}\r\nContent-Length: 15\r\n\r\n" &
        "/q|/q?a=1&b=2|1")
    check(socket, "HEAD / HTTP/1.1\r\nHost: x\r\n\r\n", 0,
      "HTTP/1.1 200 \r\nDate: {D}\r\nContent-Length: 13\r\n\r\n")
    check(socket, "GET /missing HTTP/1.1\r\nHost: x\r\n\r\n", 0,
      "HTTP/1.1 404 \r\nDate: {D}\r\nContent-Length: 0\r\n\r\n")
    check(socket, "GET /empty HTTP/1.1\r\nHost: x\r\n\r\n", 0,
      "HTTP/1.1 204 \r\nDate: {D}\r\n\r\n")
    check(socket,
      "GET / HTTP/1.0\r\nHost: x\r\nConnection: keep-alive\r\n\r\n", payload.len,
      "HTTP/1.1 200 \r\nConnection: keep-alive\r\nDate: {D}" &
        "\r\nContent-Length: 13\r\n\r\n" & payload)
    check(socket, "GET /typed HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 5,
      "HTTP/1.1 200 \r\nContent-Type: text/plain\r\nConnection: close\r\n" &
        "Date: {D}\r\nContent-Length: 5\r\n\r\ntyped")
  finally:
    socket.close()
  server.close()

createThread(requesterThread, requesterProc)
server.serve(port)
joinThread(requesterThread)
echo "PASS: response bytes pinned"
