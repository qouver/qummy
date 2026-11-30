## A caller's Content-Length is a promise about the bytes that follow it. The
## compression block used to run before the Content-Length block, so a caller
## who set the header got a gzipped body under a stale length: the client reads
## the wrong number of bytes and the connection desynchronises. Compression
## must skip a response whose length the caller already stated, and must still
## add the header when the caller did not.

import qummy, ./raw_tcp
import std/nativesockets, std/os

const port = Port(8126)

# Above `responseCompressionThreshold` (2,048 bytes), so the gzip path runs and
# this test still exercises what it was written for.
const body = repeat("A", 4096)

proc handler(request: Request) =
  var headers: HttpHeaders
  headers["Content-Type"] = "text/plain"
  if request.path == "/caller":
    headers["Content-Length"] = $body.len
  if request.path == "/small":
    request.respond(200, headers, repeat("A", 1024))
    return
  request.respond(200, headers, body)

let server = newServer(handler)

var requesterThread: Thread[void]

proc headerOf(response, name: string): string =
  for line in response.split("\r\n"):
    if line.startsWith(name & ":"):
      return line[name.len + 1 .. ^1].strip
  ""

proc requesterProc() =
  server.waitUntilReady()

  block:
    # The caller stated the length, so the body goes out as written.
    let response = exchange(port,
      "GET /caller HTTP/1.1\r\nHost: localhost\r\n" &
        "Accept-Encoding: gzip\r\nConnection: close\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 200"), repr(response)
    doAssert headerOf(response, "Content-Encoding") == "", repr(response)
    doAssert headerOf(response, "Content-Length") == $body.len, repr(response)
    doAssert bodyOf(response) == body, repr(response)
    echo "  caller-set Content-Length: body uncompressed, length intact"

  block:
    # No caller length: compression and the length are the server's to set.
    let response = exchange(port,
      "GET /server HTTP/1.1\r\nHost: localhost\r\n" &
        "Accept-Encoding: gzip\r\nConnection: close\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 200"), repr(response)
    doAssert headerOf(response, "Content-Encoding") == "gzip", repr(response)
    let declared = headerOf(response, "Content-Length")
    doAssert declared != $body.len, repr(response)
    let received = bodyOf(response)
    doAssert received.len == parseInt(declared),
      "received " & $received.len & " bytes, header said " & declared
    echo "  no caller Content-Length: gzipped, length matches the wire"

  block:
    # Below `responseCompressionThreshold`: the cost of compressing is not worth
    # the saving, so the body goes out whole even though the client accepts
    # gzip. This is the number docs/benchmarks.md measured; changing it without
    # a run is what this case stops.
    let small = repeat("A", 1024)
    let socket = openTcpSocket(port)
    defer: socket.close()
    sendAll(socket,
      "GET /small HTTP/1.1\r\nHost: localhost\r\n" &
        "Accept-Encoding: gzip\r\nConnection: close\r\n\r\n"
    )
    let response = recvUntilClose(socket)
    doAssert response.startsWith("HTTP/1.1 200"), repr(response)
    doAssert headerOf(response, "Content-Encoding") == "", repr(response)
    doAssert headerOf(response, "Content-Length") == "1024", repr(response)
    doAssert bodyOf(response) == small, repr(response)
    echo "  below the threshold: whole body, no Content-Encoding"

  block:
    # HEAD keeps the GET's headers and sends no body.
    let response = exchange(port,
      "HEAD /server HTTP/1.1\r\nHost: localhost\r\n" &
        "Accept-Encoding: gzip\r\nConnection: close\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 200"), repr(response)
    doAssert bodyOf(response) == "", repr(response)
    echo "  HEAD: headers only, no body"

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
