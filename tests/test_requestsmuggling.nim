import qummy, ./raw_tcp
import std/nativesockets, std/os

const port = Port(8081)

proc handler(request: Request) =
  request.respond(404)

let server = newServer(handler)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  block:
    let socket = openTcpSocket(port)

    let clte = "POST /search HTTP/1.1\r\nHost: vulnerable-website.com\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 49\r\nTransfer-Encoding: chunked\r\n\r\ne\r\nq=smuggling&x=\r\n0\r\n\r\nGET /404 HTTP/1.1\r\nFoo: x\r\n"

    sendAll(socket, clte)

    # The server must close without answering; the timeout turns a server
    # that holds the connection open into a failed assertion, not a hung run.
    var readable = @[socket]
    doAssert selectRead(readable, readTimeoutMs) == 1,
      "server did not close the connection within " & $readTimeoutMs & "ms"
    var recvBuf = newString(4096)
    let bytesReceived = socket.recv(
      recvBuf[0].addr,
      recvBuf.len.cint,
      0
    )

    doAssert bytesReceived == 0

    socket.close()

  block:
    let socket = openTcpSocket(port)

    let tecl = "POST /search HTTP/1.1\r\nHost: vulnerable-website.com\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n7c\r\nGET /404 HTTP/1.1\r\nHost: vulnerable-website.com\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 144\r\n\r\nx=\r\n0\r\n"
    sendAll(socket, tecl)

    var readable = @[socket]
    doAssert selectRead(readable, readTimeoutMs) == 1,
      "server did not close the connection within " & $readTimeoutMs & "ms"
    var recvBuf = newString(4096)
    let bytesReceived = socket.recv(
      recvBuf[0].addr,
      recvBuf.len.cint,
      0
    )

    doAssert bytesReceived == 0

    socket.close()

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
