## RFC 9110 9.3.2: the response to a HEAD carries the headers the GET would
## have sent, and no body. The damage of a body here is on the wire: the bytes
## arrive where the next response on the same connection is supposed to start,
## so the connection desyncs after any HEAD.

import qummy, ./raw_tcp, std/nativesockets

const
  port = Port(8096)
  payload = "Hello, World!"

proc handler(request: Request) =
  request.respond(200, body = payload)

proc recvHeaders(socket: SocketHandle): (string, string) =
  ## Reads until the end of one response's header block. Returns the header
  ## block and any bytes that arrived after it, which for a HEAD must be none.
  var buffer = newString(4096)
  while true:
    var readable = @[socket]
    if selectRead(readable, 3000) == 0:
      doAssert false, "no response headers within 3000ms"
    let bytesReceived = socket.recv(buffer[0].addr, buffer.len.cint, 0)
    if bytesReceived <= 0:
      doAssert false, "connection closed before the header block ended"
    result[0].add buffer[0 ..< bytesReceived]
    let splitAt = result[0].find("\r\n\r\n")
    if splitAt >= 0:
      result[1] = result[0][splitAt + 4 .. ^1]
      result[0].setLen(splitAt + 4)
      return

let server = newServer(handler)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  block:
    let socket = openTcpSocket(port)
    try:
      sendAll(socket,
        "HEAD / HTTP/1.1\r\n" &
        "Host: localhost\r\n" &
        "\r\n"
      )
      let (head, extra) = recvHeaders(socket)
      doAssert extra == "", "the HEAD response carried a body: " & repr(extra)
      doAssert head.startsWith("HTTP/1.1 200 "), head.splitLines()[0]
      doAssert head.contains("Content-Length: " & $payload.len), head
      echo "  HEAD: 200, Content-Length: " & $payload.len & ", no body"

      sendAll(socket,
        "GET / HTTP/1.1\r\n" &
        "Host: localhost\r\n" &
        "Connection: close\r\n" &
        "\r\n"
      )
      let get = recvUntilClose(socket)
      doAssert get.startsWith("HTTP/1.1 200 "), repr(get)
      doAssert bodyOf(get) == payload, bodyOf(get)
      echo "  the GET after it on the same connection: 200 with the body"
    finally:
      socket.close()

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
