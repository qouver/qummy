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
  case request.path:
  of "/caller":
    headers["Content-Length"] = $body.len
  of "/small":
    request.respond(200, headers, repeat("A", 1024))
    return
  of "/vary-origin":
    headers["Vary"] = "Origin"
  of "/vary-existing":
    headers["Vary"] = "Origin, Accept-Encoding"
  of "/vary-star":
    headers["Vary"] = "*"
  of "/svg":
    headers["Content-Type"] = "image/svg+xml; charset=utf-8"
  of "/png":
    headers["Content-Type"] = "image/png"
  of "/mp4":
    headers["Content-Type"] = "video/mp4"
  of "/mp3":
    headers["Content-Type"] = "audio/mpeg"
  of "/zip":
    headers["Content-Type"] = "application/zip"
  of "/gzip":
    headers["Content-Type"] = "application/gzip"
  of "/zstd":
    headers["Content-Type"] = "application/zstd"
  of "/br":
    headers["Content-Type"] = "application/br"
  of "/woff2":
    headers["Content-Type"] = "font/woff2"
  else:
    discard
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
    doAssert headerOf(response, "Vary") == "Accept-Encoding", repr(response)
    doAssert bodyOf(response) == "", repr(response)
    echo "  HEAD: headers only, no body"

  block:
    # AUD-SEC-12: q-value negotiation (RFC 9110 12.5.3).
    for (ae, expectEnc) in [
      ("gzip;q=0", ""),
      ("gzip;q=0.000", ""),
      ("gzip;q=1.5", ""),
      ("*;q=0", ""),
      ("gzip;q=0, deflate;q=0, *;q=1", ""),
      ("gzip;q=0, deflate;q=0.5", "deflate"),
      ("gzip;q=0.5, deflate;q=0.8", "deflate"),
      ("gzip;q=0.8, deflate;q=0.5", "gzip"),
      ("gzip;q=0.5, deflate;q=0.5", "gzip"),
      ("*", "gzip"),
      ("gzip;q=0, *;q=1", "deflate")
    ]:
      let response = exchange(port,
        "GET /server HTTP/1.1\r\nHost: localhost\r\n" &
          "Accept-Encoding: " & ae & "\r\nConnection: close\r\n\r\n"
      )
      doAssert response.startsWith("HTTP/1.1 200"), repr(response)
      doAssert headerOf(response, "Content-Encoding") == expectEnc,
        "Accept-Encoding: " & ae & " -> got " &
        repr(headerOf(response, "Content-Encoding")) & ", want " & repr(expectEnc)
      if expectEnc == "":
        doAssert headerOf(response, "Vary") == "", repr(response)
        doAssert bodyOf(response) == body
      else:
        doAssert headerOf(response, "Vary") == "Accept-Encoding", repr(response)
    echo "  q-values and wildcard negotiation: PASS"

  block:
    # AUD-SEC-12: Vary header merging rules.
    let rOrigin = exchange(port,
      "GET /vary-origin HTTP/1.1\r\nHost: localhost\r\n" &
        "Accept-Encoding: gzip\r\nConnection: close\r\n\r\n"
    )
    doAssert headerOf(rOrigin, "Content-Encoding") == "gzip", repr(rOrigin)
    doAssert headerOf(rOrigin, "Vary") == "Origin, Accept-Encoding", repr(rOrigin)

    let rExisting = exchange(port,
      "GET /vary-existing HTTP/1.1\r\nHost: localhost\r\n" &
        "Accept-Encoding: gzip\r\nConnection: close\r\n\r\n"
    )
    doAssert headerOf(rExisting, "Content-Encoding") == "gzip", repr(rExisting)
    doAssert headerOf(rExisting, "Vary") == "Origin, Accept-Encoding", repr(rExisting)

    let rStar = exchange(port,
      "GET /vary-star HTTP/1.1\r\nHost: localhost\r\n" &
        "Accept-Encoding: gzip\r\nConnection: close\r\n\r\n"
    )
    doAssert headerOf(rStar, "Content-Encoding") == "gzip", repr(rStar)
    doAssert headerOf(rStar, "Vary") == "*", repr(rStar)
    echo "  Vary header merge/dedup/wildcard: PASS"

  block:
    # AUD-SEC-12: skip already-compressed Content-Types, compress image/svg+xml.
    for path in ["/png", "/mp4", "/mp3", "/zip", "/gzip", "/zstd", "/br", "/woff2"]:
      let response = exchange(port,
        "GET " & path & " HTTP/1.1\r\nHost: localhost\r\n" &
          "Accept-Encoding: gzip, deflate\r\nConnection: close\r\n\r\n"
      )
      doAssert response.startsWith("HTTP/1.1 200"), repr(response)
      doAssert headerOf(response, "Content-Encoding") == "",
        path & " must not be compressed: " & repr(response)
      doAssert bodyOf(response) == body, path & " body changed"

    let rSvg = exchange(port,
      "GET /svg HTTP/1.1\r\nHost: localhost\r\n" &
        "Accept-Encoding: gzip\r\nConnection: close\r\n\r\n"
    )
    doAssert headerOf(rSvg, "Content-Encoding") == "gzip", repr(rSvg)
    doAssert headerOf(rSvg, "Vary") == "Accept-Encoding", repr(rSvg)
    echo "  already-compressed Content-Type skip + image/svg+xml compress: PASS"

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
