## RFC 9112 5.1 / 5.2: whitespace before the colon and obs-fold are rejected, so the parser never
## creates a field the front-end would count differently.

import qummy, ./raw_tcp
import std/atomics

const port = Port(8102)

var handlerCalls: Atomic[int]

proc handler(request: Request) =
  discard handlerCalls.fetchAdd(1, moRelaxed)
  request.respond(200,
    body = request.path & "|" & request.headers["X Test"] &
      "|" & request.headers["X-B"] & "|" & request.headers["X-A"]
  )

let server = newServer(handler)

var requesterThread: Thread[void]

proc spacedContentLengthRefused() =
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

proc spacedTransferEncodingRefused() =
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

proc tabWhitespaceIsTrimmed() =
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

proc owsAfterColonIsLegal() =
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

proc spaceInFieldNameRefused() =
  # RFC 9112 5.1: field-name = token; a space is not in tchar, so this is not
  # the field `X-Test` and not a field at all.
  let before = handlerCalls.load(moRelaxed)
  let response = exchange(port,
    "GET /x HTTP/1.1\r\nHost: l\r\nX Test: 1\r\nConnection: close\r\n\r\n"
  )
  doAssert response.startsWith("HTTP/1.1 400"), repr(response)
  doAssert "Content-Length: 0" in response, repr(response)
  doAssert "Connection: close" in response, repr(response)
  doAssert bodyOf(response) == "", repr(response)
  doAssert handlerCalls.load(moRelaxed) == before,
    "a request with a space in a field name reached the handler"
  echo "  space inside a field name: 400, handler not called"

proc obsFoldRefused() =
  # RFC 9112 5.2: obs-fold is obsolete, so this line is a 400. It is not a
  # continuation X-A can absorb and not the field X-B either.
  let before = handlerCalls.load(moRelaxed)
  let response = exchange(port,
    "GET /x HTTP/1.1\r\n" &
    "Host: l\r\n" &
    "X-A: 1\r\n" &
    " X-B: 2\r\n" &
    "Connection: close\r\n" &
    "\r\n"
  )
  doAssert response.startsWith("HTTP/1.1 400"), repr(response)
  doAssert "Content-Length: 0" in response, repr(response)
  doAssert "Connection: close" in response, repr(response)
  doAssert bodyOf(response) == "", repr(response)
  doAssert "X-B" notin response, repr(response)
  doAssert handlerCalls.load(moRelaxed) == before,
    "a request with an obs-fold line reached the handler"
  echo "  obs-fold header line: 400, handler not called"

proc fieldLineWithoutColonRefused() =
  # RFC 9112 5.1: a field line missing a colon is malformed and must not
  # bypass field-name or bare-LF/CTL validation.
  for (label, headerLine) in [
    ("missing colon", "MalformedNoColon"),
    ("missing colon with bare LF", "MalformedNoColon\nInjected"),
  ]:
    let before = handlerCalls.load(moRelaxed)
    let response = exchange(port,
      "GET /x HTTP/1.1\r\n" &
      "Host: l\r\n" &
      headerLine & "\r\n" &
      "Connection: close\r\n" &
      "\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 400"), label & ": " & repr(response)
    doAssert "Content-Length: 0" in response, label & ": " & repr(response)
    doAssert "Connection: close" in response, label & ": " & repr(response)
    doAssert bodyOf(response) == "", label & ": " & repr(response)
    doAssert handlerCalls.load(moRelaxed) == before,
      label & " reached the handler"
    echo "  ", label, ": 400, handler not called"

proc requesterProc() =
  server.waitUntilReady()

  spacedContentLengthRefused()

  spacedTransferEncodingRefused()

  tabWhitespaceIsTrimmed()

  owsAfterColonIsLegal()

  spaceInFieldNameRefused()

  obsFoldRefused()

  fieldLineWithoutColonRefused()

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
