## RFC 9112 3 & RFC 9110 9.1 (AUD-SEC-03, AUD-SEC-04): request-line must not
## trim leading/trailing whitespace, method must be non-empty 1*tchar, and URI
## must contain no control characters (< 0x20 or 0x7F).

import qummy, ./raw_tcp
import std/atomics, std/os

const port = Port(8144)

var handlerCalls: Atomic[int]

proc handler(request: Request) =
  discard handlerCalls.fetchAdd(1, moRelaxed)
  request.respond(200, body = request.httpMethod & " " & request.uri)

let server = newServer(handler)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  for (label, wire) in [
    ("leading SP", "   GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"),
    ("leading HTAB", "\tGET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"),
    ("trailing SP", "GET / HTTP/1.1 \r\nHost: localhost\r\nConnection: close\r\n\r\n"),
    ("trailing HTAB", "GET / HTTP/1.1\t\r\nHost: localhost\r\nConnection: close\r\n\r\n"),
    ("CTL in method", "G\x01T / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"),
    ("bare LF in method", "G\nT / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"),
    ("NUL in method", "G\0T / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"),
    ("non-tchar in method", "GET(1) / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"),
    ("CTL in URI", "GET /\x01 HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"),
    ("HTAB in URI", "GET /\tfoo HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"),
    ("bare LF in URI", "GET /\nfoo HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"),
    ("DEL in URI", "GET /\x7F HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"),
    ("empty request target", "GET  HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"),
  ]:
    let before = handlerCalls.load(moRelaxed)
    let response = exchange(port, wire)
    doAssert response.startsWith("HTTP/1.1 400"), label & ": " & repr(response)
    doAssert "Connection: close" in response, label & ": " & repr(response)
    sleep(20)
    doAssert handlerCalls.load(moRelaxed) == before,
      label & ": malformed request-line reached handler"
    echo "  ", label, ": 400, handler not called"

  block:
    # Guard: valid custom token method still succeeds.
    let response = exchange(port,
      "PROPFIND /dav?a=1 HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 200"), repr(response)
    doAssert bodyOf(response) == "PROPFIND /dav?a=1", repr(response)
    echo "  valid token method PROPFIND: 200"

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
