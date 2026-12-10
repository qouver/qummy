## RFC 9112 6.3: the message body length is decided by the framing the message
## declares, and a framing we cannot decode must be refused rather than read as
## identity framing. That is the request-splitting class of CVE-2019-20372
## (nginx error_page), CVE-2021-22960 (Node.js llhttp), CVE-2023-4527 (Envoy)
## and CVE-2025-22871 (Go net/http). Every case sends the second request that
## would be served if the bytes behind the body were read as a request of their
## own, and asserts exactly one answer and a closed connection.

import qummy, ./raw_tcp
import std/nativesockets

const port = Port(8101)

proc handler(request: Request) =
  request.respond(200, body = request.path)

let server = newServer(handler)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  block:
    # CL.TE: Content-Length and Transfer-Encoding in one message. qummy's
    # answer is close with no response; the point is that nothing behind the
    # declared body is parsed. Guard: this holds at 97a3643 too.
    let response = exchange(port,
      "POST /a HTTP/1.1\r\n" &
      "Host: l\r\n" &
      "Content-Length: 6\r\n" &
      "Transfer-Encoding: chunked\r\n" &
      "\r\n" &
      "0\r\n\r\nGET /smuggled HTTP/1.1\r\nHost: l\r\nConnection: close\r\n\r\n"
    )
    doAssert response.len == 0, repr(response)
    echo "  CL.TE closes with no response, smuggled request not served"

  block:
    # TE.CL: the chunk size and the Content-Length disagree. Same answer.
    let response = exchange(port,
      "POST /a HTTP/1.1\r\n" &
      "Host: l\r\n" &
      "Transfer-Encoding: chunked\r\n" &
      "Content-Length: 4\r\n" &
      "\r\n" &
      "5c\r\nGET /smuggled HTTP/1.1\r\nHost: l\r\n\r\n0\r\n\r\n"
    )
    doAssert response.len == 0, repr(response)
    echo "  TE.CL closes with no response, smuggled request not served"

  for coding in ["gzip", "chunked, gzip", "chunked, identity", ""]:
    block:
      # A coding list we do not decode is not identity framing. gzip alone is
      # the shape Danu drove end to end: 200 and the bytes behind it served.
      let response = exchange(port,
        "POST /a HTTP/1.1\r\n" &
        "Host: l\r\n" &
        "Transfer-Encoding: " & coding & "\r\n" &
        "\r\n" &
        "GET /smuggled HTTP/1.1\r\nHost: l\r\nConnection: close\r\n\r\n"
      )
      doAssert response.startsWith("HTTP/1.1 400"), repr(response)
      doAssert responseCount(response) == 1, repr(response)
      doAssert "Connection: close" in response, repr(response)
      doAssert "/smuggled" notin response, repr(response)
      echo "  Transfer-Encoding: ", repr(coding), " -> 400, one response, closed"

  block:
    # TE as an unknown coding next to a Content-Length: still not identity
    # framing, and still not two answers.
    let response = exchange(port,
      "POST /a HTTP/1.1\r\n" &
      "Host: l\r\n" &
      "Content-Length: 0\r\n" &
      "Transfer-Encoding: gzip\r\n" &
      "\r\n" &
      "GET /smuggled HTTP/1.1\r\nHost: l\r\nConnection: close\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 400"), repr(response)
    doAssert responseCount(response) == 1, repr(response)
    doAssert "/smuggled" notin response, repr(response)
    echo "  Transfer-Encoding: gzip with Content-Length -> 400, one response"

  block:
    # A second Content-Length is an ambiguous framing, not the last one wins.
    let response = exchange(port,
      "POST /a HTTP/1.1\r\n" &
      "Host: l\r\n" &
      "Content-Length: 0\r\n" &
      "Content-Length: 5\r\n" &
      "\r\n" &
      "helloGET /smuggled HTTP/1.1\r\nHost: l\r\n\r\n"
    )
    doAssert response.len == 0, repr(response)
    echo "  duplicate Content-Length closes with no response"

  block:
    # The one legal framing still works, so the cases above reject the coding
    # list and not chunked itself.
    let response = exchange(port,
      "POST /a HTTP/1.1\r\n" &
      "Host: l\r\n" &
      "Transfer-Encoding: chunked\r\n" &
      "Connection: close\r\n" &
      "\r\n" &
      "5\r\nhello\r\n0\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 200"), repr(response)
    doAssert bodyOf(response) == "/a", repr(response)
    echo "  Transfer-Encoding: chunked -> 200, body intact"

  block:
    # The smuggling case: gzip is not a transfer coding we decode, so a body
    # framed as gzip cannot be followed by more bytes on this connection.
    let response = exchange(port,
      "POST /a HTTP/1.1\r\n" &
      "Host: localhost\r\n" &
      "Transfer-Encoding: gzip\r\n" &
      "\r\n" &
      "GET /smuggled HTTP/1.1\r\nHost: localhost\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 400"), response.splitLines()[0]
    doAssert responseCount(response) == 1, response
    echo "  Transfer-Encoding: gzip alone: 400, no second response"

  block:
    # chunked that is not the final coding is equally undecodable.
    let response = exchange(port,
      "POST /a HTTP/1.1\r\n" &
      "Host: localhost\r\n" &
      "Transfer-Encoding: chunked, gzip\r\n" &
      "\r\n" &
      "0\r\n\r\nGET /smuggled HTTP/1.1\r\nHost: localhost\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 400"), response.splitLines()[0]
    doAssert responseCount(response) == 1, response
    echo "  Transfer-Encoding: chunked, gzip: 400, no second response"

  block:
    # A list we cannot decode, written with casing and padding.
    let response = exchange(port,
      "POST /a HTTP/1.1\r\nHost: localhost\r\n" &
      "Transfer-Encoding:  GZip \r\nConnection: close\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 400"), response.splitLines()[0]
    echo "  Transfer-Encoding: GZip with padding: 400"

  block:
    # chunked, written with casing and padding, still decodes.
    let response = exchange(port,
      "POST /a HTTP/1.1\r\n" &
      "Host: localhost\r\n" &
      "Transfer-Encoding: Chunked \r\n" &
      "Connection: close\r\n" &
      "\r\n" &
      "5\r\nhello\r\n0\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 200"), response.splitLines()[0]
    doAssert responseCount(response) == 1, response
    echo "  Transfer-Encoding: Chunked with padding: 200, one response"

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

  block:
    let response = exchange(port,
      "POST / HTTP/1.1\r\n" &
      "Host: localhost\r\n" &
      "Content-Length: 05\r\n" &
      "Connection: close\r\n" &
      "\r\n" &
      "hello"
    )
    doAssert response.startsWith("HTTP/1.1 200"), response.splitLines()[0]
    doAssert responseCount(response) == 1, response
    echo "  Content-Length with leading zero (05): 200, one response"

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
