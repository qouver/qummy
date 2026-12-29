## RFC 9112 3.2: an HTTP/1.1 request carries exactly one Host. Zero and two are
## both refused with 400, because a front-end that picks the first and one that
## picks the last route the request to different vhosts, which is the routing
## half of the request-smuggling class (CVE-2021-22960).

import qummy, ./raw_tcp
import std/atomics

const port = Port(8104)

var handlerCalls: Atomic[int]

proc handler(request: Request) =
  discard handlerCalls.fetchAdd(1, moRelaxed)
  request.respond(200, body = request.headers["Host"])

let server = newServer(handler)

var requesterThread: Thread[void]

proc missingHostRefused() =
  let response = exchange(port,
    "GET /x HTTP/1.1\r\nConnection: close\r\n\r\n"
  )
  doAssert response.startsWith("HTTP/1.1 400"), repr(response)
  echo "  no Host on HTTP/1.1: 400"

proc duplicateHostInDifferentCaseRefused() =
  # The duplicate that differs only in case is the one a `cmpIgnoreCase`
  # count catches and a case-sensitive one would not.
  let response = exchange(port,
    "GET /x HTTP/1.1\r\nHost: a\r\nhost: b\r\nConnection: close\r\n\r\n"
  )
  doAssert response.startsWith("HTTP/1.1 400"), repr(response)
  echo "  two Hosts differing in case: 400"

proc emptyHostValueRefused() =
  # An empty value is a field the client sent and the router has nothing to
  # route on, so it is not "one Host" either. RFC 9110 4.2.3 permits an empty
  # reg-name in uri-host; refusing it is our policy choice, stated on purpose.
  let before = handlerCalls.load(moRelaxed)
  let response = exchange(port,
    "GET /x HTTP/1.1\r\nHost: \r\nConnection: close\r\n\r\n"
  )
  doAssert response.startsWith("HTTP/1.1 400"), repr(response)
  doAssert "Content-Length: 0" in response, repr(response)
  doAssert "Connection: close" in response, repr(response)
  doAssert bodyOf(response) == "", repr(response)
  doAssert handlerCalls.load(moRelaxed) == before,
    "a request with an empty Host reached the handler"
  echo "  empty Host: 400, handler not called"

proc hostIsNotListValued() =
  # Host is not a list-valued field (RFC 9112 3.2, not 5.3): the SP is what
  # makes this two values, and a space is not in a reg-name.
  let before = handlerCalls.load(moRelaxed)
  let response = exchange(port,
    "GET /x HTTP/1.1\r\nHost: a, b\r\nConnection: close\r\n\r\n"
  )
  doAssert response.startsWith("HTTP/1.1 400"), repr(response)
  doAssert "Content-Length: 0" in response, repr(response)
  doAssert "Connection: close" in response, repr(response)
  doAssert bodyOf(response) == "", repr(response)
  doAssert handlerCalls.load(moRelaxed) == before,
    "a comma-joined Host reached the handler"
  echo "  comma-joined Host \"a, b\": 400, handler not called"

proc commaIsLegalInRegName() =
  # The comma alone is a legal sub-delim inside a reg-name (RFC 3986 3.2.2),
  # so this must keep working: the reject above is about the SP, not commas.
  let before = handlerCalls.load(moRelaxed)
  let response = exchange(port,
    "GET /x HTTP/1.1\r\nHost: a,b\r\nConnection: close\r\n\r\n"
  )
  doAssert response.startsWith("HTTP/1.1 200"), repr(response)
  doAssert bodyOf(response) == "a,b", repr(response)
  doAssert handlerCalls.load(moRelaxed) == before + 1,
    "a Host whose comma is part of the reg-name did not reach the handler"
  echo "  Host: a,b (one reg-name): 200, value intact"

proc http10NeedsNoHost() =
  # HTTP/1.0 has no Host requirement and no virtual hosting.
  let response = exchange(port,
    "GET /x HTTP/1.0\r\nConnection: close\r\n\r\n"
  )
  doAssert response.startsWith("HTTP/1.1 200"), repr(response)
  echo "  no Host on HTTP/1.0: 200"

proc hostEchoedAsBody() =
  let response = exchange(port,
    "GET /x HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
  )
  doAssert response.startsWith("HTTP/1.1 200"), repr(response)
  doAssert bodyOf(response) == "localhost", repr(response)
  echo "  one Host on HTTP/1.1: 200, value intact"

proc requesterProc() =
  server.waitUntilReady()

  missingHostRefused()

  duplicateHostInDifferentCaseRefused()

  emptyHostValueRefused()

  hostIsNotListValued()

  commaIsLegalInRegName()

  http10NeedsNoHost()

  hostEchoedAsBody()

  # AUD-SEC-05: invalid ports and malformed IPv6 literals must return 400.
  for badHost in [
    "localhost:",
    "localhost:65536",
    "localhost:9999999",
    "localhost:000080",
    "[]",
    "[:]",
    "[::::]",
    "[::1::2]",
    "[1.2.3.4]",
    "[12345::1]",
    "[::1]:",
    "[::1]:99999",
    "[::1]foo",
  ]:
    let before = handlerCalls.load(moRelaxed)
    let response = exchange(port,
      "GET /x HTTP/1.1\r\nHost: " & badHost & "\r\nConnection: close\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 400"), badHost & ": " & repr(response)
    doAssert handlerCalls.load(moRelaxed) == before,
      "malformed Host " & badHost & " reached handler"
    echo "  malformed Host ", repr(badHost), ": 400"

  for goodHost in [
    "localhost:0",
    "localhost:8080",
    "localhost:65535",
    "[::]",
    "[::1]",
    "[::1]:8080",
    "[2001:db8::1]",
    "[::ffff:127.0.0.1]",
  ]:
    let response = exchange(port,
      "GET /x HTTP/1.1\r\nHost: " & goodHost & "\r\nConnection: close\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 200"), goodHost & ": " & repr(response)
    doAssert bodyOf(response) == goodHost, goodHost & ": " & repr(response)
    echo "  valid Host ", repr(goodHost), ": 200"

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
