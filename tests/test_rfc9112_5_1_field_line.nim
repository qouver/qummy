## RFC 9112 5.1: a field line is `field-name ":" OWS field-value OWS`, the name
## is a token and there is no whitespace between the name and the colon. A
## parser that trims the name disagrees with a front-end that rejects the line,
## and the two disagree about where the next field, and the body, begins. Same
## class as CVE-2021-22960 and CVE-2023-4527.
##
## RFC 9112 5.2: obs-fold is obsolete and a server must reject it with 400 or
## replace it with SP. Making it a field of its own is neither, and it is the
## third shape a front-end can count differently.
##
## The handler echoes the fields the deviations would create, so a case can say
## which field the parser made instead of only which status came back.

import qummy, ./raw_tcp, ./corpus

const port = Port(8102)

proc handler(request: Request) =
  request.respond(200,
    body = request.path & "|" & request.headers["X Test"] &
      "|" & request.headers["X-B"] & "|" & request.headers["X-A"]
  )

let server = newServer(handler)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  block:
    # The line a front-end reads as `Content-Length` and qummy reads as the
    # same field, but only after trimming: with a body behind it, the two
    # disagree about where the body starts.
    let response = exchange(port,
      "POST /x HTTP/1.1\r\n" &
      "Host: l\r\n" &
      "Content-Length : 5\r\n" &
      "\r\n" &
      "helloGET /smuggled HTTP/1.1\r\nHost: l\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 400"), repr(response)
    doAssert responseCount(response) == 1, repr(response)
    doAssert "/smuggled" notin response, repr(response)
    echo "  space before the colon on Content-Length: 400, one response"

  block:
    # The same deviation on Transfer-Encoding: a front-end that rejects the
    # line and one that trims it disagree about the framing itself.
    let response = exchange(port,
      "POST /x HTTP/1.1\r\n" &
      "Host: l\r\n" &
      "Transfer-Encoding : chunked\r\n" &
      "\r\n" &
      "5\r\nhello\r\n0\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 400"), repr(response)
    echo "  space before the colon on Transfer-Encoding: 400"

  block:
    # A tab is the other whitespace the trim accepts.
    let response = exchange(port,
      "POST /x HTTP/1.1\r\n" &
      "Host: l\r\n" &
      "Content-Length\t: 5\r\n" &
      "\r\n" &
      "hello"
    )
    doAssert response.startsWith("HTTP/1.1 400"), repr(response)
    echo "  tab before the colon: 400"

  block:
    # Legal: whitespace after the colon is OWS and stays part of the syntax.
    let response = exchange(port,
      "POST /x HTTP/1.1\r\n" &
      "Host: l\r\n" &
      "Content-Length:\t5\r\n" &
      "Connection: close\r\n" &
      "\r\n" &
      "hello"
    )
    doAssert response.startsWith("HTTP/1.1 200"), repr(response)
    echo "  tab after the colon: 200, still a legal field line"

  block:
    let response = exchange(port,
      "GET /x HTTP/1.1\r\nHost: l\r\nX Test: 1\r\nConnection: close\r\n\r\n"
    )
    # RFC 9112 5.1: field-name = token; a space is not in tchar.
    echo "  space inside a field name: ", response.splitLines()[0],
      ", body ", repr(bodyOf(response))
    xfail("space inside a field name is accepted as a field",
      "correctness 7",
      not response.startsWith("HTTP/1.1 400"))

  block:
    # RFC 9112 5.2: this line is a continuation of X-A, not a field of its own.
    let response = exchange(port,
      "GET /x HTTP/1.1\r\n" &
      "Host: l\r\n" &
      "X-A: 1\r\n" &
      " X-B: 2\r\n" &
      "Connection: close\r\n" &
      "\r\n"
    )
    echo "  obs-fold continuation: ", response.splitLines()[0],
      ", body ", repr(bodyOf(response))
    xfail("an obs-fold line becomes a field of its own",
      "correctness 7",
      not response.startsWith("HTTP/1.1 400"))

  summarize()
  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
