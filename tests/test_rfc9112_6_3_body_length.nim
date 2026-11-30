## RFC 9112 6.3: the message body length is decided by the framing the message
## declares, and a framing we cannot decode must be refused rather than read as
## identity framing. That is the request-splitting class of CVE-2019-20372
## (nginx error_page), CVE-2021-22960 (Node.js llhttp), CVE-2023-4527 (Envoy)
## and CVE-2025-22871 (Go net/http). Every case sends the second request that
## would be served if the bytes behind the body were read as a request of their
## own, and asserts exactly one answer and a closed connection.

import qummy, ./raw_tcp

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

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
