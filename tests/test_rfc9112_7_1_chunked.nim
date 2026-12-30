## RFC 9112 7.1 / 7.1.1: chunk-size, chunk-ext and trailer-section are parsed as part of the request,
## and an invalid chunk-size line or truncated chunk is refused with no response.

import qummy, qummy/private/server_types, ./raw_tcp
import std/[nativesockets, os, strutils]

const port = Port(8105)

proc handler(request: Request) =
  request.respond(200, body = request.body)

let server = newServer(handler)

var requesterThread: Thread[void]

proc post(body: string): string =
  exchange(port,
    "POST /x HTTP/1.1\r\n" &
    "Host: l\r\n" &
    "Transfer-Encoding: chunked\r\n" &
    "Connection: close\r\n" &
    "\r\n" &
    body
  )

proc hexChunkSizeIsAccepted() =
  let response = post("0A\r\n0123456789\r\n0\r\n\r\n")
  doAssert response.startsWith("HTTP/1.1 200"), repr(response)
  doAssert bodyOf(response) == "0123456789", repr(response)
  echo "  0A as a chunk size: 200, body intact"

proc leadingZerosInChunkSizeAccepted() =
  let response = post("0005\r\nhello\r\n0\r\n\r\n")
  doAssert response.startsWith("HTTP/1.1 200"), repr(response)
  doAssert bodyOf(response) == "hello", repr(response)
  echo "  0005 as a chunk size: 200, body intact"

proc chunkExtensionOnDataChunkIsIgnored() =
  # A chunk-ext is padding an intermediary may add, not a malformed size.
  let response = post("5;a=b\r\nhello\r\n0\r\n\r\n")
  doAssert response.startsWith("HTTP/1.1 200"), repr(response)
  doAssert bodyOf(response) == "hello", repr(response)
  echo "  chunk-ext on a data chunk: 200, body intact"

proc chunkExtensionOnLastChunkIsIgnored() =
  let response = post("5\r\nhello\r\n0;last\r\n\r\n")
  doAssert response.startsWith("HTTP/1.1 200"), repr(response)
  doAssert bodyOf(response) == "hello", repr(response)
  echo "  chunk-ext on the last-chunk: 200, body intact"

proc trailerIsPartOfTheRequest() =
  # The trailer is a field of this request. Parsed as the next request line
  # instead, it would drop the response: a truncated read, not a slow answer.
  let response = post("5\r\nhello\r\n0\r\nX-T: 1\r\n\r\n")
  doAssert response.startsWith("HTTP/1.1 200"), repr(response)
  doAssert bodyOf(response) == "hello", repr(response)
  doAssert responseCount(response) == 1, repr(response)
  echo "  trailer field: 200, one response, trailer not a request"

proc htabInTrailerValueIsLegal() =
  # Legal: HTAB is allowed inside a trailer field value.
  let response = post("5\r\nhello\r\n0\r\nX-T: a\tb\r\n\r\n")
  doAssert response.startsWith("HTTP/1.1 200"), repr(response)
  doAssert bodyOf(response) == "hello", repr(response)
  echo "  trailer field with HTAB: 200, body intact"

proc oversizedTrailerSectionCloses() =
  # Guard: cumulative trailer section past maxHeadersLen (8 KB) must close
  # even when each individual trailer line is tiny.
  var trailers = ""
  for i in 0 ..< 500:
    trailers.add("X-T: 0123456789abcdef\r\n")
  let response = post("5\r\nhello\r\n0\r\n" & trailers & "\r\n")
  doAssert response.len == 0, repr(response)
  echo "  cumulative trailer section past maxHeadersLen: closed (guard)"

proc bareCrLfAndControlCharsInTrailerClose() =
  # Guard: bare CR/LF and control characters in trailer lines must close.
  for (label, trailerLine) in [
    ("bare LF", "X-T: a\nb"),
    ("bare CR", "X-T: a\rb"),
    ("NUL", "X-T: a\0b"),
    ("SOH", "X-T: a\x01b"),
    ("DEL", "X-T: a\x7Fb"),
  ]:
    let response = post("5\r\nhello\r\n0\r\n" & trailerLine & "\r\n\r\n")
    doAssert response.len == 0, label & ": " & repr(response)
    echo "  ", label, " in trailer line: closed with no response (guard)"

proc hugeChunkSizeRejected() =
  # Guard: a chunk size that does not fit in an int, 17 hex digits.
  let response = post("FFFFFFFFFFFFFFFFF\r\n")
  doAssert response.len == 0, repr(response)
  echo "  17-digit chunk size: closed with no response (guard)"

proc sixteenFsChunkSizeRejected() =
  # Guard: 16 F's is 2^64-1, which fits the field but not an int.
  let response = post("FFFFFFFFFFFFFFFF\r\n")
  doAssert response.len == 0, repr(response)
  echo "  2^64-1 chunk size: closed with no response (guard)"

proc chunkSizeOverflowAfterDataRejected() =
  # Guard: int.high (2^63-1) after a prior non-empty chunk must not overflow
  # contentLength + chunkLen; it exceeds maxBodyLen, so the server answers
  # 413 and stays up.
  let response = post("1\r\na\r\n7FFFFFFFFFFFFFFF\r\n")
  doAssert response.startsWith("HTTP/1.1 413"), repr(response)
  let followUp = post("2\r\nok\r\n0\r\n\r\n")
  doAssert followUp.startsWith("HTTP/1.1 200"), repr(followUp)
  doAssert bodyOf(followUp) == "ok", repr(followUp)
  echo "  int.high second chunk size: 413 without overflow, server stays up"

proc spaceInChunkSizeLineRejected() =
  # Guard: a space inside the chunk-size line is not a size.
  let response = post("5 \r\nhello\r\n0\r\n\r\n")
  doAssert response.len == 0, repr(response)
  echo "  space in the chunk-size line: closed with no response (guard)"

proc missingCrlfAfterChunkDataRejected() =
  # Guard: RFC 9112 7.1 requires CRLF immediately after chunk-data.
  for (label, wire) in [
    ("non-CRLF delimiter", "5\r\nhelloXX0\r\n\r\n"),
    ("bare LF delimiter", "5\r\nhello\n\n0\r\n\r\n"),
    ("CR without LF delimiter", "5\r\nhello\rX0\r\n\r\n"),
  ]:
    let response = post(wire)
    doAssert response.len == 0, label & ": " & repr(response)
    echo "  ", label, " after chunk-data: closed with no response (guard)"

proc truncatedChunkIsNotAResponse() =
  # Guard: a truncated chunk is not a complete request. The server waits for
  # the rest instead of answering, and nothing is served from the partial body.
  let socket = openTcpSocket(port)
  try:
    socket.sendAll(
      "POST /x HTTP/1.1\r\n" &
      "Host: l\r\n" &
      "Transfer-Encoding: chunked\r\n" &
      "Connection: close\r\n" &
      "\r\n" &
      "5\r\nhel"
    )
    let response = socket.recvFor(500)
    doAssert response.len == 0, repr(response)
    echo "  truncated chunk: no response while it waits (guard)"
  finally:
    socket.close()

proc bwsBeforeSemicolonInChunkExtAccepted() =
  # RFC 9112 7.1.1 permits BWS strictly before `;`, while bare
  # trailing whitespace without `;` remains rejected above.
  for lastChunk in ["0\t;last", "0\t ;last"]:
    let response = post("5 ;ext=1\r\nhello\r\n" & lastChunk & "\r\n\r\n")
    doAssert response.startsWith("HTTP/1.1 200"), repr(response)
    doAssert bodyOf(response) == "hello", repr(response)
  echo "  BWS before ';' in chunk-ext: 200, body intact"

proc bwsWithoutChunkSizeRejected() =
  # Guard: BWS with no chunk-size before `;` is still rejected.
  let response = post(" ;ext=1\r\n0\r\n\r\n")
  doAssert response.len == 0, repr(response)
  echo "  BWS without chunk-size before ';': closed with no response (guard)"

proc contentLengthLeadingZerosAccepted() =
  # RFC 9110 8.6 Content-Length accepts leading zeros (1*DIGIT),
  # and rejects negative or signed values.
  let ok05 = exchange(port,
    "POST /x HTTP/1.1\r\nHost: l\r\nContent-Length: 05\r\nConnection: close\r\n\r\nhello"
  )
  doAssert ok05.startsWith("HTTP/1.1 200"), repr(ok05)
  doAssert bodyOf(ok05) == "hello", repr(ok05)

  let ok00 = exchange(port,
    "POST /x HTTP/1.1\r\nHost: l\r\nContent-Length: 00\r\nConnection: close\r\n\r\n"
  )
  doAssert ok00.startsWith("HTTP/1.1 200"), repr(ok00)
  doAssert bodyOf(ok00) == "", repr(ok00)

  for badCl in ["-5", "0-5", "+5", "05a"]:
    let bad = exchange(port,
      "POST /x HTTP/1.1\r\nHost: l\r\nContent-Length: " & badCl &
      "\r\nConnection: close\r\n\r\n"
    )
    doAssert bad.len == 0, badCl & ": " & repr(bad)
  echo "  Content-Length leading zeros accepted; signed/non-digit rejected"

proc chunkOfInitialRecvBufLenBytes() =
  # A data chunk of exactly initialRecvBufLen bytes leaves bytesRemaining == 0
  # right at recvBuf.len; shift must not index recvBuf[initialRecvBufLen].
  let socket = openTcpSocket(port)
  try:
    socket.sendAll(
      "POST /x HTTP/1.1\r\nHost: l\r\nTransfer-Encoding: chunked\r\n" &
      "Connection: close\r\n\r\n"
    )
    sleep(20) # separates the TCP segments, so each lands in its own recv
    let payload = repeat('A', initialRecvBufLen - 8) # 4 hex digits + 2 CRLF
    let size = toHex(payload.len, 4).toLowerAscii
    socket.sendAll(size & "\r\n" & payload & "\r\n")
    sleep(20) # separates the TCP segments, so each lands in its own recv
    socket.sendAll("0\r\n\r\n")
    let response = socket.recvUntilClose()
    doAssert response.startsWith("HTTP/1.1 200"), repr(response)
    doAssert bodyOf(response) == payload, "len=" & $bodyOf(response).len
    echo "  exact ", initialRecvBufLen, "-byte data chunk: 200, body intact"
  finally:
    socket.close()

proc zeroChunkLineFromInitialBufAlone() =
  # A 4087-byte 0-chunk line (the earlier 4 KiB initialRecvBufLen) that
  # arrives alone; the 8 KiB maxHeadersLen keeps it below today's buffer.
  let socket = openTcpSocket(port)
  try:
    socket.sendAll(
      "POST /x HTTP/1.1\r\nHost: l\r\nTransfer-Encoding: chunked\r\n" &
      "Connection: close\r\n\r\n"
    )
    sleep(20) # separates the TCP segments, so each lands in its own recv
    socket.sendAll("0;" & repeat('x', 4083) & "\r\n")
    sleep(20) # separates the TCP segments, so each lands in its own recv
    socket.sendAll("\r\n")
    let response = socket.recvUntilClose()
    doAssert response.startsWith("HTTP/1.1 200"), repr(response)
    doAssert bodyOf(response) == "", repr(response)
    echo "  exact 4087-byte 0-chunk: 200, empty body"
  finally:
    socket.close()

proc trailerIsNotServedAsRequest() =
  # The trailer field must not be served as a request of its own.
  let response = exchange(port,
    "POST / HTTP/1.1\r\n" &
    "Host: localhost\r\n" &
    "Transfer-Encoding: chunked\r\n" &
    "Connection: close\r\n" &
    "\r\n" &
    "5\r\nhello\r\n0\r\nX-Trailer: 1\r\n\r\n"
  )
  doAssert response.startsWith("HTTP/1.1 200"), response.splitLines()[0]
  doAssert bodyOf(response) == "hello", bodyOf(response)
  doAssert responseCount(response) == 1, response
  echo "  trailer field: 200, one response"

proc requesterProc() =
  server.waitUntilReady()


  hexChunkSizeIsAccepted()

  leadingZerosInChunkSizeAccepted()

  chunkExtensionOnDataChunkIsIgnored()

  chunkExtensionOnLastChunkIsIgnored()

  trailerIsPartOfTheRequest()

  htabInTrailerValueIsLegal()

  oversizedTrailerSectionCloses()

  bareCrLfAndControlCharsInTrailerClose()

  hugeChunkSizeRejected()

  sixteenFsChunkSizeRejected()

  chunkSizeOverflowAfterDataRejected()

  spaceInChunkSizeLineRejected()

  missingCrlfAfterChunkDataRejected()

  truncatedChunkIsNotAResponse()

  bwsBeforeSemicolonInChunkExtAccepted()

  bwsWithoutChunkSizeRejected()

  contentLengthLeadingZerosAccepted()

  chunkOfInitialRecvBufLenBytes()

  zeroChunkLineFromInitialBufAlone()

  trailerIsNotServedAsRequest()

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
