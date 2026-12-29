## A request body over `maxBodyLen` is answered with 413, not a silent close,
## so a client can tell "body too large" apart from a network failure.

import qummy, ./raw_tcp
import std/strutils

const
  port = Port(8175)
  bodyLimit = 64

proc handler(request: Request) =
  # The body's capacity is the memory the server committed for it (SEC-002).
  request.respond(200, body = $request.body.capacity)

var cfg = defaultServerConfig()
cfg.maxBodyLen = bodyLimit
cfg.rejectHeaders = @[("X-Content-Type-Options", "nosniff")]
let server = newServer(handler, config = cfg)

proc clientProc() {.thread.} =
  server.waitUntilReady()

  block contentLengthOverLimit:
    let response = exchange(
      port,
      "POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: " &
        $(bodyLimit + 1) & "\r\nConnection: close\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 413"),
      "oversized Content-Length must get 413, got: " & response

  block rejectionCarriesRejectHeaders:
    let response = exchange(
      port,
      "POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: " &
        $(bodyLimit + 1) & "\r\nConnection: close\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 413"), response
    doAssert "\r\nX-Content-Type-Options: nosniff\r\n" in response,
      "413 must carry the rejectHeaders entry, got: " & response
    doAssert "\r\nConnection: close\r\n" in response,
      "413 must keep Connection: close, got: " & response

  block chunkedBodyOverLimit:
    # One chunk that fits, then one that would grow the body past the limit.
    let response = exchange(
      port,
      "POST / HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n" &
        "20\r\n" & repeat('a', 32) & "\r\n" &
        "21\r\n" & repeat('b', 33) & "\r\n" &
        "0\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 413"),
      "oversized chunked body must get 413, got: " & response

  block chunkedBodyAtLimitStaysUnderCap:
    # Chunks [limit-1, 1]: doubling the buffer used to commit 2x the limit.
    let response = exchange(
      port,
      "POST / HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n" &
        "Connection: close\r\n\r\n" &
        toHex(bodyLimit - 1, 2) & "\r\n" & repeat('a', bodyLimit - 1) & "\r\n" &
        "1\r\nb\r\n0\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 200"),
      "chunked body at the limit must be accepted, got: " & response
    doAssert parseInt(bodyOf(response)) <= bodyLimit,
      "body buffer capacity past maxBodyLen: " & bodyOf(response)

  block bodyAtLimitIsAccepted:
    let response = exchange(
      port,
      "POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: " & $bodyLimit &
        "\r\nConnection: close\r\n\r\n" & repeat('a', bodyLimit)
    )
    doAssert response.startsWith("HTTP/1.1 200"),
      "body at the limit must be accepted, got: " & response

  echo "test_body_too_large: PASS"
  server.close()

var clientThread: Thread[void]
createThread(clientThread, clientProc)
server.serve(port)
joinThread(clientThread)
