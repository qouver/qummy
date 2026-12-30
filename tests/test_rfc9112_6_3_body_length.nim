## RFC 9112 6.3: an undecodable framing is refused rather than read as identity framing;
## each case yields exactly one answer and a closed connection.

import qummy, ./raw_tcp
import std/nativesockets

const port = Port(8101)

proc handler(request: Request) =
  request.respond(200, body = request.path)

let server = newServer(handler)

var requesterThread: Thread[void]

proc clteFramingRefused() =
  # CL.TE: Content-Length and Transfer-Encoding in one message. qummy's
  # answer is close with no response; the point is that nothing behind the
  # declared body is parsed.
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

proc teclFramingRefused() =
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

proc unknownCodingWithContentLengthRefused() =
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

proc secondContentLengthRefused() =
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

proc legalFramingStillWorks() =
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
  echo "  Transfer-Encoding: chunked -> 200, /a served"

proc gzipTransferCodingRefused() =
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

proc chunkedNotFinalCodingRefused() =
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

proc undecodableCodingListRefused() =
  # A list we cannot decode, written with casing and padding.
  let response = exchange(port,
    "POST /a HTTP/1.1\r\nHost: localhost\r\n" &
    "Transfer-Encoding:  GZip \r\nConnection: close\r\n\r\n"
  )
  doAssert response.startsWith("HTTP/1.1 400"), response.splitLines()[0]
  echo "  Transfer-Encoding: GZip with padding: 400"

proc paddedChunkedCodingDecodes() =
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

proc clteSmugglingCloses() =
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

proc teclSmugglingCloses() =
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

proc contentLengthLeadingZeroAccepted() =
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

proc requesterProc() =
  server.waitUntilReady()

  clteFramingRefused()

  teclFramingRefused()

  for coding in ["gzip", "chunked, gzip", "chunked, identity", ""]:
    block:
      # A coding list we do not decode is not identity framing. Read as
      # identity, gzip alone would answer 200 and serve the bytes behind it.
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

  unknownCodingWithContentLengthRefused()

  secondContentLengthRefused()

  legalFramingStillWorks()

  gzipTransferCodingRefused()

  chunkedNotFinalCodingRefused()

  undecodableCodingListRefused()

  paddedChunkedCodingDecodes()

  clteSmugglingCloses()

  teclSmugglingCloses()

  contentLengthLeadingZeroAccepted()

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
