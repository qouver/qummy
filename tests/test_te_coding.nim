## Transfer-Encoding is a coding list, and the only coding Qummy decodes is
## `chunked` (RFC 9112 6.1). Any other list gets 400 and a close instead of
## being read as identity framing, because identity framing is what makes the
## bytes behind the body a request of their own.

import qummy, ./raw_tcp

const port = Port(8085)

proc handler(request: Request) =
  request.respond(200, body = request.body)

let server = newServer(handler)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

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
      "Transfer-Encoding:  GZip \r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 400"), response.splitLines()[0]
    echo "  Transfer-Encoding: GZip with padding: 400"

  block:
    # chunked alone still decodes.
    let response = exchange(port,
      "POST /a HTTP/1.1\r\n" &
      "Host: localhost\r\n" &
      "Transfer-Encoding: chunked\r\n" &
      "Connection: close\r\n" &
      "\r\n" &
      "5\r\nhello\r\n0\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 200"), response.splitLines()[0]
    doAssert bodyOf(response) == "hello", bodyOf(response)
    echo "  Transfer-Encoding: chunked: 200, body intact"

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
    doAssert bodyOf(response) == "hello", bodyOf(response)
    echo "  Transfer-Encoding: Chunked with padding: 200, body intact"

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
