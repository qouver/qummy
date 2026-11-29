## RFC 9112 3.2: an HTTP/1.1 request carries exactly one Host. Zero and two are
## both refused with 400, because a front-end that picks the first and one that
## picks the last route the request to different vhosts, which is the routing
## half of the request-smuggling class (CVE-2021-22960).

import qummy, ./raw_tcp, ./corpus

const port = Port(8104)

proc handler(request: Request) =
  request.respond(200, body = request.headers["Host"])

let server = newServer(handler)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  block:
    let response = exchange(port,
      "GET /x HTTP/1.1\r\nConnection: close\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 400"), repr(response)
    echo "  no Host on HTTP/1.1: 400"

  block:
    # The duplicate that differs only in case is the one a `cmpIgnoreCase`
    # count catches and a case-sensitive one would not.
    let response = exchange(port,
      "GET /x HTTP/1.1\r\nHost: a\r\nhost: b\r\nConnection: close\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 400"), repr(response)
    echo "  two Hosts differing in case: 400"

  block:
    # An empty value is a field the client sent and the router has nothing to
    # route on, so it is not "one Host" either.
    let response = exchange(port,
      "GET /x HTTP/1.1\r\nHost: \r\nConnection: close\r\n\r\n"
    )
    echo "  empty Host: ", response.splitLines()[0],
      ", body ", repr(bodyOf(response))
    xfail("an empty Host value is accepted",
      "correctness 7",
      not response.startsWith("HTTP/1.1 400"))

  block:
    # Host is not a list-valued field (RFC 9112 3.2, not 5.3).
    let response = exchange(port,
      "GET /x HTTP/1.1\r\nHost: a, b\r\nConnection: close\r\n\r\n"
    )
    echo "  comma-joined Host: ", response.splitLines()[0],
      ", body ", repr(bodyOf(response))
    xfail("a comma-separated Host is accepted as one host",
      "correctness 7",
      not response.startsWith("HTTP/1.1 400"))

  block:
    # HTTP/1.0 has no Host requirement and no virtual hosting.
    let response = exchange(port,
      "GET /x HTTP/1.0\r\nConnection: close\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 200"), repr(response)
    echo "  no Host on HTTP/1.0: 200"

  block:
    let response = exchange(port,
      "GET /x HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 200"), repr(response)
    doAssert bodyOf(response) == "localhost", repr(response)
    echo "  one Host on HTTP/1.1: 200, value intact"

  summarize()
  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
