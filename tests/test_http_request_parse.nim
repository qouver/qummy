## Pure HTTP request parsing verdicts from bytes and parser state.

import qummy/private/[common, http_request_parse, server_types],
  std/strutils, webby/httpheaders

const
  defaultHeadersLen = 1024
  defaultBodyLen = 64

proc parseOnce(
  wire: string,
  maxHeadersLen = defaultHeadersLen,
  maxBodyLen = defaultBodyLen
): tuple[verdict: ParseVerdict, state: IncomingRequestState] =
  var state = IncomingRequestState()
  let verdict = parseRequest(
    wire, wire.len, state, maxHeadersLen, maxBodyLen
  )
  (verdict, state)

proc feedBytes(
  wire: string,
  chunk = 1,
  maxHeadersLen = defaultHeadersLen,
  maxBodyLen = defaultBodyLen
): tuple[verdict: ParseVerdict, state: IncomingRequestState, consumed: int] =
  ## Feeds `wire` in chunks, dropping consumed bytes like the recv buffer does.
  var
    buf = ""
    state = IncomingRequestState()
    consumed = 0
    verdict = ParseVerdict(kind: pvNeedMoreData)
    pos = 0
  while pos < wire.len:
    let n = min(chunk, wire.len - pos)
    buf.add wire[pos ..< pos + n]
    pos += n
    verdict = parseRequest(buf, buf.len, state, maxHeadersLen, maxBodyLen)
    if verdict.consumed > 0:
      consumed += verdict.consumed
      buf = if verdict.consumed == buf.len: ""
            else: buf[verdict.consumed .. ^1]
    if verdict.kind != pvNeedMoreData:
      break
  (verdict, state, consumed)

block: # valid request
  let wire =
    "GET /hello?x=1 HTTP/1.1\r\n" &
    "Host: example.com\r\n" &
    "X-A: b\r\n\r\n"
  let (verdict, state) = parseOnce(wire)
  doAssert verdict.kind == pvComplete
  doAssert verdict.consumed == wire.len
  doAssert state.httpMethod == "GET"
  doAssert state.uri == "/hello?x=1"
  doAssert state.path == "/hello"
  doAssert state.httpVersion == Http11
  doAssert state.headers.len == 2
  doAssert state.headers["Host"] == "example.com"
  doAssert state.headers["X-A"] == "b"
  doAssert state.body == ""
  doAssert state.headersParsed
  echo "  valid request: complete"

block: # fixed body returns offset and length
  let
    head = "POST /echo HTTP/1.1\r\nHost: l\r\nContent-Length: 5\r\n\r\n"
    wire = head & "hello"
  let (verdict, state) = parseOnce(wire)
  doAssert verdict.kind == pvComplete
  doAssert verdict.consumed == wire.len
  doAssert verdict.bodyStart == head.len
  doAssert verdict.bodyLen == 5
  doAssert state.body == ""
  doAssert wire[verdict.bodyStart ..< verdict.bodyStart + verdict.bodyLen] ==
    "hello"
  echo "  fixed body: offset and length returned, bytes left in input"

block: # bad request line
  for (label, wire, status, reasonPart) in [
    ("leading space", " GET / HTTP/1.1\r\nHost: l\r\n\r\n", 400,
      "invalid request line whitespace"),
    ("empty target", "GET  HTTP/1.1\r\nHost: l\r\n\r\n", 400,
      "empty request target"),
    ("invalid method", "G(T) / HTTP/1.1\r\nHost: l\r\n\r\n", 400,
      "invalid request method"),
    ("control in URI", "GET /\x01 HTTP/1.1\r\nHost: l\r\n\r\n", 400,
      "control character in request URI"),
  ]:
    let (verdict, _) = parseOnce(wire)
    doAssert verdict.kind == pvReject, label
    doAssert verdict.status == status, label & ": " & $verdict.status
    doAssert reasonPart in verdict.reason, label & ": " & verdict.reason

  block:
    let (verdict, _) = parseOnce("GET\r\nHost: l\r\n\r\n")
    doAssert verdict.kind == pvReject and verdict.status == 0
    doAssert verdict.reason.len == 0
  block:
    let (verdict, _) = parseOnce("\r\n\r\n")
    doAssert verdict.kind == pvReject and verdict.status == 0
  echo "  bad request line: rejected with status and reason"

block: # header limit
  let wire = "GET / HTTP/1.1\r\nHost: " & repeat('a', 80) & "\r\n\r\n"
  let (verdict, _) = parseOnce(wire, maxHeadersLen = 40)
  doAssert verdict.kind == pvReject
  doAssert verdict.status == 0
  doAssert "headers too long" in verdict.reason, verdict.reason
  echo "  header limit: closed"

block: # body limit
  let fixedWire =
    "POST / HTTP/1.1\r\nHost: l\r\nContent-Length: 11\r\n\r\n" &
    repeat('a', 11)
  let fixed = parseOnce(fixedWire, maxBodyLen = 10)
  doAssert fixed.verdict.kind == pvReject
  doAssert fixed.verdict.status == 413
  doAssert "body too long" in fixed.verdict.reason, fixed.verdict.reason

  let chunkedWire =
    "POST / HTTP/1.1\r\nHost: l\r\nTransfer-Encoding: chunked\r\n\r\n" &
    "b\r\n" & repeat('a', 11) & "\r\n0\r\n\r\n"
  let chunked = parseOnce(chunkedWire, maxBodyLen = 10)
  doAssert chunked.verdict.kind == pvReject
  doAssert chunked.verdict.status == 413
  echo "  body limit: 413 for Content-Length and chunked bodies"

block: # chunked body
  let wire =
    "POST /x HTTP/1.1\r\n" &
    "Host: l\r\n" &
    "Transfer-Encoding: chunked\r\n\r\n" &
    "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n"
  let (verdict, state) = parseOnce(wire)
  doAssert verdict.kind == pvComplete
  doAssert verdict.consumed == wire.len
  doAssert state.body == "hello world"

  let fed = feedBytes(wire)
  doAssert fed.verdict.kind == pvComplete
  doAssert fed.state.body == "hello world"
  doAssert fed.consumed == wire.len
  echo "  chunked body: complete, one byte at a time"

block: # trailers
  let validWire =
    "POST /x HTTP/1.1\r\n" &
    "Host: l\r\n" &
    "Transfer-Encoding: chunked\r\n\r\n" &
    "5\r\nhello\r\n0\r\nX-T: ok\r\n\r\n"
  let valid = parseOnce(validWire)
  doAssert valid.verdict.kind == pvComplete
  doAssert valid.verdict.consumed == validWire.len
  doAssert valid.state.body == "hello"

  let badWire =
    "POST /x HTTP/1.1\r\n" &
    "Host: l\r\n" &
    "Transfer-Encoding: chunked\r\n\r\n" &
    "5\r\nhello\r\n0\r\nbad-trailer\r\n\r\n"
  let bad = parseOnce(badWire)
  doAssert bad.verdict.kind == pvReject
  doAssert bad.verdict.status == 0
  doAssert "invalid trailer field line" in bad.verdict.reason, bad.verdict.reason

  var longTrailers = ""
  for _ in 0 ..< 10:
    longTrailers.add "X-T: 0123456789\r\n"
  let longWire =
    "POST /x HTTP/1.1\r\n" &
    "Host: l\r\n" &
    "Transfer-Encoding: chunked\r\n\r\n" &
    "0\r\n" & longTrailers & "\r\n"
  let long = parseOnce(longWire, maxHeadersLen = 128)
  doAssert long.verdict.kind == pvReject
  doAssert long.verdict.status == 0
  doAssert "trailer too long" in long.verdict.reason, long.verdict.reason
  echo "  trailers: valid complete, bad and oversized rejected"

block: # pipelined requests
  let
    first = "GET /a HTTP/1.1\r\nHost: l\r\n\r\n"
    second =
      "POST /b HTTP/1.1\r\nHost: l\r\nContent-Length: 3\r\n\r\nxyz"
    wire = first & second
  let (firstVerdict, firstState) = parseOnce(wire)
  doAssert firstVerdict.kind == pvComplete
  doAssert firstVerdict.consumed == first.len
  doAssert firstState.path == "/a"

  let rest = wire[firstVerdict.consumed .. ^1]
  doAssert rest == second
  let (secondVerdict, secondState) = parseOnce(rest)
  doAssert secondVerdict.kind == pvComplete
  doAssert secondVerdict.consumed == second.len
  doAssert secondVerdict.bodyStart == second.len - 3
  doAssert secondVerdict.bodyLen == 3
  doAssert secondState.path == "/b"
  doAssert secondState.body == ""
  doAssert rest[secondVerdict.bodyStart ..< secondVerdict.bodyStart +
    secondVerdict.bodyLen] == "xyz"
  echo "  pipelined requests: first consumed, second complete"

block: # incremental header arrival
  let wire = "GET / HTTP/1.1\r\nHost: l\r\nX-A: b\r\n\r\n"
  var
    buf = ""
    state = IncomingRequestState()
    verdict = ParseVerdict(kind: pvNeedMoreData)
  for i in 0 ..< wire.len:
    buf.add wire[i]
    verdict = parseRequest(buf, buf.len, state, defaultHeadersLen, defaultBodyLen)
    if verdict.consumed > 0:
      doAssert verdict.consumed == buf.len
      buf = ""
    if i + 1 < wire.len:
      doAssert verdict.kind == pvNeedMoreData, $i
  doAssert verdict.kind == pvComplete
  doAssert state.path == "/"
  echo "  incremental headers: one byte at a time"

block: # client text in reject reasons is escaped for the log
  for (label, wire, reasonPart) in [
    ("C1 byte in Host", "GET / HTTP/1.1\r\nHost: a\xC2\x9Bb\r\n\r\n",
      "malformed Host: a\\xc2\\x9bb"),
    ("tab in Host", "GET / HTTP/1.1\r\nHost: a\tb\r\n\r\n",
      "malformed Host: a\\x09b"),
    ("C1 byte in Transfer-Encoding",
      "POST / HTTP/1.1\r\nHost: l\r\nTransfer-Encoding: gzip\xC2\x9B\r\n\r\n",
      "unsupported Transfer-Encoding: gzip\\xc2\\x9b"),
    ("C1 byte in URI", "GET /\xC2\x9B%zz HTTP/1.1\r\nHost: l\r\n\r\n",
      "invalid request URI: /\\xc2\\x9b%zz"),
  ]:
    let (verdict, _) = parseOnce(wire)
    doAssert verdict.kind == pvReject, label
    doAssert reasonPart in verdict.reason, label & ": " & verdict.reason
    doAssert "\xC2\x9B" notin verdict.reason, label
    doAssert "\t" notin verdict.reason, label
  echo "  reject reasons: C1 and control bytes escaped"

echo "test_http_request_parse: PASS"
