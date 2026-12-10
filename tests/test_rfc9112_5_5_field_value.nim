## RFC 9112 5.5: a field value carries no control character; a bare CR or LF
## inside one is a line break to whoever reads or writes it out next, which is
## header injection (CWE-113) and the reason the parser rejects the line and the
## encoder drops the field. The tab is the one control character a value may
## carry as field content.

import qummy, qummy/internal, ./raw_tcp

const port = Port(8103)

proc handler(request: Request) =
  if request.path == "/empty-check":
    if "X-T" in request.headers:
      request.respond(200, body = "present:" & request.headers["X-T"])
    else:
      request.respond(200, body = "missing")
  else:
    request.respond(200, body = request.headers["X-T"])

let server = newServer(handler)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  block:
    # Bare LF: the rest of the line is a second line to anything that reads the
    # value out again. This is the shape that reaches a log or a response header.
    let response = exchange(port,
      "GET /x HTTP/1.1\r\nHost: l\r\nX-T: a\nX-Injected: 1\r\nConnection: close\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 400"), repr(response)
    doAssert "X-Injected" notin response, repr(response)
    echo "  bare LF in a field value: 400, injected field not echoed"

  block:
    # Bare CR: the same line break with no LF after it.
    let response = exchange(port,
      "GET /x HTTP/1.1\r\nHost: l\r\nX-T: a\rX-Injected: 1\r\nConnection: close\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 400"), repr(response)
    echo "  bare CR in a field value: 400"

  for (name, byte) in [("NUL", '\0'), ("SOH", '\x01'), ("DEL", '\x7F')]:
    block:
      let response = exchange(port,
        "GET /x HTTP/1.1\r\nHost: l\r\nX-T: a" & byte &
        "b\r\nConnection: close\r\n\r\n"
      )
      doAssert response.startsWith("HTTP/1.1 400"), repr(response)
      echo "  ", name, " in a field value: 400"

  block:
    # Legal: a tab is field content, not a line break.
    let response = exchange(port,
      "GET /x HTTP/1.1\r\nHost: l\r\nX-T: a\tb\r\nConnection: close\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 200"), repr(response)
    doAssert bodyOf(response) == "a\tb", repr(response)
    echo "  tab in a field value: 200, value intact"

  block:
    # Empty and whitespace-only field values trim cleanly to "" without
    # underflowing rightLen backwards into the header name.
    for (label, headerLine, expected) in [
      ("empty field value", "X-T:", "present:"),
      ("all-space field value", "X-T:   ", "present:"),
      ("all-space-and-tab field value", "X-T: \t  \t ", "present:"),
      ("padded field value", "X-T:  hello \t ", "present:hello"),
    ]:
      let response = exchange(port,
        "GET /empty-check HTTP/1.1\r\nHost: l\r\n" & headerLine &
        "\r\nConnection: close\r\n\r\n"
      )
      doAssert response.startsWith("HTTP/1.1 200"), label & ": " & repr(response)
      doAssert bodyOf(response) == expected, label & ": " & repr(response)
      echo "  ", label, ": 200, ", expected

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
