## For the same bytes, the pure parser verdict matches the existing path.

import qummy {.all.},
  qummy/private/[http_conn, http_request_parse, server_types, workers],
  std/[nativesockets, strutils]

const
  maxHeadersLen = 256
  maxBodyLen = 64

proc handler(request: Request) {.gcsafe.} =
  request.respond(200)

var cfg = defaultServerConfig()
cfg.workerThreads = 1
cfg.ioThreads = 1
cfg.maxHeadersLen = maxHeadersLen
cfg.maxBodyLen = maxBodyLen
let server = newServer(handler, config = cfg)
let reactor = server.impl.reactors[0]

proc headerPairs(headers: HttpHeaders): seq[(string, string)] =
  for (k, v) in headers:
    result.add (k, v)

proc pureBody(
  wire: string, verdict: ParseVerdict, state: IncomingRequestState
): string =
  ## Fixed bodies stay in the input buffer; chunked bodies are in state.
  if verdict.bodyLen > 0:
    wire[verdict.bodyStart ..< verdict.bodyStart + verdict.bodyLen]
  else:
    state.body

proc checkParity(label, wire: string) =
  var state = IncomingRequestState()
  let pure = parseRequest(wire, wire.len, state, maxHeadersLen, maxBodyLen)

  let dataEntry = DataEntry(kind: ClientSocketEntry)
  dataEntry.recvBuf = newString(wire.len)
  copyMem(dataEntry.recvBuf[0].addr, wire[0].unsafeAddr, wire.len)
  dataEntry.bytesReceived = wire.len
  var parsed: Request
  let got = reactor.parseRequests(SocketHandle(1), dataEntry, parsed)

  case pure.kind
  of pvComplete:
    doAssert got == prDispatched, label & ": " & $got
    doAssert parsed != nil, label
    doAssert parsed.httpMethod == state.httpMethod, label
    doAssert parsed.uri == state.uri, label
    doAssert parsed.path == state.path, label
    doAssert parsed.httpVersion == state.httpVersion, label
    doAssert parsed.body == pureBody(wire, pure, state), label
    doAssert headerPairs(parsed.headers) == headerPairs(state.headers), label
    doAssert dataEntry.bytesReceived == wire.len - pure.consumed,
      label & ": remaining " & $dataEntry.bytesReceived
    reactor.releaseRequest(parsed)
    dataEntry.requestCounter = 0
  of pvNeedMoreData:
    doAssert got == prWaitForData, label & ": " & $got
    doAssert parsed == nil, label
    doAssert dataEntry.requestState.headersParsed == state.headersParsed, label
    doAssert dataEntry.requestState.headerScanFrom == state.headerScanFrom, label
    doAssert dataEntry.bytesReceived == wire.len - pure.consumed,
      label & ": remaining " & $dataEntry.bytesReceived
    if pure.sendContinue:
      doAssert reactor.responseQueue.len == 1, label
      doAssert reactor.responseQueue[0].buffer1 ==
        "HTTP/1.1 100 Continue\r\n\r\n", label
      reactor.responseQueue.setLen(0)
    else:
      doAssert reactor.responseQueue.len == 0, label
  of pvReject:
    if pure.status > 0:
      doAssert got == prRejected, label & ": " & $got
      doAssert dataEntry.httpRejected, label
      doAssert reactor.responseQueue.len == 1,
        label & ": queued " & $reactor.responseQueue.len
      let head = reactor.responseQueue[0].buffer1
      doAssert head.startsWith("HTTP/1.1 " & $pure.status & " "),
        label & ": " & head
      reactor.responseQueue.setLen(0)
    else:
      doAssert got == prClose, label & ": " & $got
      doAssert not dataEntry.httpRejected, label
      doAssert reactor.responseQueue.len == 0, label

block:
  let chunked =
    "POST /c HTTP/1.1\r\n" &
    "Host: l\r\n" &
    "Transfer-Encoding: chunked\r\n\r\n" &
    "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n"
  let trailers =
    "POST /x HTTP/1.1\r\n" &
    "Host: l\r\n" &
    "Transfer-Encoding: chunked\r\n\r\n" &
    "5\r\nhello\r\n0\r\nX-T: ok\r\n\r\n"
  var longTrailers = ""
  for _ in 0 ..< 20:
    longTrailers.add "X-T: aaaaaaaaaa\r\n"
  let trailerOverBudget =
    "POST /x HTTP/1.1\r\nHost: l\r\nTransfer-Encoding: chunked\r\n\r\n" &
    "0\r\n" & longTrailers & "\r\n"

  let cases = [
    ("valid request",
      "GET /hello?x=1 HTTP/1.1\r\nHost: example.com\r\nX-A: b\r\n\r\n"),
    ("bad request line", "GET  HTTP/1.1\r\nHost: l\r\n\r\n"),
    ("request line close", "GET\r\nHost: l\r\n\r\n"),
    ("bad header", "GET / HTTP/1.1\r\nHost: l\r\nBadHeader\r\n\r\n"),
    ("header limit",
      "GET / HTTP/1.1\r\nHost: " & repeat('a', 300) & "\r\n\r\n"),
    ("body limit",
      "POST / HTTP/1.1\r\nHost: l\r\nContent-Length: 65\r\n\r\n"),
    ("unknown expect",
      "POST / HTTP/1.1\r\nHost: l\r\nExpect: 200-continue\r\n\r\n"),
    ("unsupported te",
      "POST / HTTP/1.1\r\nHost: l\r\nTransfer-Encoding: gzip\r\n\r\n"),
    ("duplicate cl",
      "POST / HTTP/1.1\r\nHost: l\r\nContent-Length: 0\r\n" &
      "Content-Length: 5\r\n\r\n"),
    ("chunked body", chunked),
    ("chunked over limit",
      "POST / HTTP/1.1\r\nHost: l\r\nTransfer-Encoding: chunked\r\n\r\n" &
      "41\r\n" & repeat('a', 65) & "\r\n0\r\n\r\n"),
    ("trailers", trailers),
    ("invalid trailer",
      "POST /x HTTP/1.1\r\nHost: l\r\nTransfer-Encoding: chunked\r\n\r\n" &
      "5\r\nhello\r\n0\r\nbad-trailer\r\n\r\n"),
    ("trailer over budget", trailerOverBudget),
    ("partial header", "GET / HTTP/1.1\r\nHost: l\r\n"),
    ("partial chunked body",
      "POST / HTTP/1.1\r\nHost: l\r\nTransfer-Encoding: chunked\r\n\r\n" &
      "5\r\nhel"),
    ("expect continue partial",
      "POST / HTTP/1.1\r\nHost: l\r\nExpect: 100-continue\r\n" &
      "Content-Length: 5\r\n\r\nhel"),
  ]
  for (label, wire) in cases:
    checkParity(label, wire)
  echo "  ", cases.len, " single-request cases match the existing path"

block: # pipelined requests
  let
    first = "GET /a HTTP/1.1\r\nHost: l\r\n\r\n"
    second =
      "POST /b HTTP/1.1\r\nHost: l\r\nContent-Length: 3\r\n\r\nxyz"
    wire = first & second

  var firstState = IncomingRequestState()
  let firstPure = parseRequest(
    wire, wire.len, firstState, maxHeadersLen, maxBodyLen
  )
  doAssert firstPure.kind == pvComplete
  doAssert firstPure.consumed == first.len

  let dataEntry = DataEntry(kind: ClientSocketEntry)
  dataEntry.recvBuf = newString(wire.len)
  copyMem(dataEntry.recvBuf[0].addr, wire[0].unsafeAddr, wire.len)
  dataEntry.bytesReceived = wire.len
  var parsed: Request
  doAssert reactor.parseRequests(SocketHandle(1), dataEntry, parsed) ==
    prDispatched
  doAssert parsed.path == firstState.path
  doAssert dataEntry.bytesReceived == wire.len - firstPure.consumed
  reactor.releaseRequest(parsed)
  dataEntry.requestCounter = 0

  var secondState = IncomingRequestState()
  let rest = wire[firstPure.consumed .. ^1]
  let secondPure = parseRequest(
    rest, rest.len, secondState, maxHeadersLen, maxBodyLen
  )
  doAssert secondPure.kind == pvComplete
  doAssert secondPure.consumed == rest.len

  var parsedSecond: Request
  doAssert reactor.parseRequests(SocketHandle(1), dataEntry, parsedSecond) ==
    prDispatched
  doAssert parsedSecond.path == secondState.path
  doAssert parsedSecond.body == pureBody(rest, secondPure, secondState)
  doAssert dataEntry.bytesReceived == rest.len - secondPure.consumed
  doAssert dataEntry.recvBuf.len == 0,
    "a full fixed body must move the receive buffer"
  reactor.releaseRequest(parsedSecond)
  echo "  pipelined requests match the existing path"

block: # a full fixed body moves the receive buffer instead of copying
  let wire =
    "POST /move HTTP/1.1\r\nHost: l\r\nContent-Length: 5\r\n\r\nhello"
  let dataEntry = DataEntry(kind: ClientSocketEntry)
  dataEntry.recvBuf = newString(wire.len)
  copyMem(dataEntry.recvBuf[0].addr, wire[0].unsafeAddr, wire.len)
  dataEntry.bytesReceived = wire.len
  var parsed: Request
  doAssert reactor.parseRequests(SocketHandle(1), dataEntry, parsed) ==
    prDispatched
  doAssert parsed.body == "hello"
  doAssert dataEntry.bytesReceived == 0
  doAssert dataEntry.recvBuf.len == 0,
    "a full fixed body must move the receive buffer"
  reactor.releaseRequest(parsed)
  echo "  full fixed body moves recvBuf into the request body"

server.close()
echo "test_http_request_parse_parity: PASS"
