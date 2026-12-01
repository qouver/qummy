## RFC 9112 5.5: a field value carries no control character, and a bare CR or
## bare LF in a value is a line break to whoever writes it out next. The request
## parser rejects it, and the response encoder refuses to write it.

import qummy, qummy/internal, ./raw_tcp

const port = Port(8087)

proc handler(request: Request) =
  request.respond(200)

let server = newServer(handler)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  block:
    # Bare LF in a value: the parser sees the field line continue.
    let response = exchange(port,
      "GET / HTTP/1.1\r\nHost: localhost\r\nX-Test: a\nb\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 400"), response.splitLines()[0]
    doAssert "X-Test" notin response, response
    echo "  bare LF in a field value: 400"

  block:
    # A raw NUL, a control character that is not a line break.
    let response = exchange(port,
      "GET / HTTP/1.1\r\nHost: localhost\r\nX-Test: a" & '\0' & "b\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 400"), response.splitLines()[0]
    echo "  NUL in a field value: 400"

  block:
    # A tab inside a value is legal field content and still parses.
    let response = exchange(port,
      "GET / HTTP/1.1\r\nHost: localhost\r\nX-Test: a\tb\r\n" &
      "Connection: close\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 200"), response.splitLines()[0]
    echo "  tab in a field value: 200"

  echo "Done, shut down the server"
  server.close()

block:
  var headers: HttpHeaders
  headers["X-Good"] = "value"
  headers["X-Bare-LF"] = "a\nX-Injected: 1"
  headers["X-Bare-CRLF"] = "a\r\nX-Injected: 1"
  headers["X-Nul"] = "a" & '\0' & "b"
  headers["Content-Length"] = "0"
  let encoded = encodeHeaders(200, headers)
  doAssert encoded ==
    "HTTP/1.1 200 \r\nX-Good: value\r\nContent-Length: 0\r\n\r\n",
    encoded
  echo "  response encoder drops any field carrying a control character"

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
