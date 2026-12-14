## Socket-free checks on what `respond` puts on the wire, through the internal
## `deliverResponse` delivery port: framing headers (RFC 9112 6.1) and
## field-name / status-code validity (RFC 9110 5.1, 15), and the WebSocket
## switch (RFC 6455 4.2.2), and 1xx to HTTP/1.0 (RFC 9110 15.2).

import qummy/private/common, qummy/private/response_io,
  qummy/private/server_types, std/strutils, webby/httpheaders

var captured {.global.}: seq[OutgoingBuffer]

proc captureDelivery(
  request: Request,
  encodedResponse: sink OutgoingBuffer
) {.raises: [], gcsafe.} =
  {.gcsafe.}:
    captured.add(move encodedResponse)

proc newTestRequest(version = Http11): Request =
  result = cast[Request](allocShared0(sizeof(RequestObj)))
  result.httpVersion = version
  result.httpMethod = "GET"
  result.uri = "/"
  result.path = "/"
  result.impl.deliverResponse = captureDelivery

proc freeTestRequest(req: Request) =
  `=destroy`(req[])
  deallocShared(req)

proc wire(i: int): string =
  captured[i].buffer1 & captured[i].buffer2

block callerTransferEncodingIsStripped:
  # RFC 9112 6.1: Content-Length never travels with Transfer-Encoding.
  captured.setLen(0)
  let req = newTestRequest()
  defer: freeTestRequest(req)
  var headers: HttpHeaders
  headers["Transfer-Encoding"] = "chunked"
  req.respond(200, headers, "hello")
  doAssert captured.len == 1
  let w = wire(0)
  doAssert "transfer-encoding" notin w.toLowerAscii, w
  doAssert "Content-Length: 5\r\n" in w, w
  doAssert w.endsWith("\r\n\r\nhello"), w

block invalidResponsesFailClosed:
  # RFC 9110 5.1 / 15: a field name is a token and a status code is 3DIGIT; a
  # response that breaks either is replaced by a 500, not written as asked.
  var badName, badValue, middlewareBad: HttpHeaders
  badName["X Bad"] = "v"
  badValue["X-Ok"] = "a\r\nX-Injected: 1"
  middlewareBad["X:Split"] = "v"
  for (status, headers, fromMiddleware) in [
    (200, badName, false), (200, badValue, false), (200, middlewareBad, true),
    (0, emptyHttpHeaders(), false), (1000, emptyHttpHeaders(), false)
  ]:
    captured.setLen(0)
    let req = newTestRequest()
    defer: freeTestRequest(req)
    if fromMiddleware:
      req.responseHeaders = headers
      req.respond(status, body = "x")
    else:
      req.respond(status, headers, "x")
    doAssert captured.len == 1, $status
    let w = wire(0)
    doAssert w.startsWith("HTTP/1.1 500 \r\n"), w
    doAssert "Connection: close\r\n" in w, w
    doAssert "Bad" notin w and "Split" notin w and "Injected" notin w, w
    doAssert req.responseStatus == 500
    doAssert captured[0].closeConnection

block upgradeHeaderDoesNotSwitchProtocols:
  # RFC 6455 4.2.2: only upgradeToWebSocket, after its handshake checks, may
  # move a connection to frames. Anything else stays plain HTTP.
  var headers: HttpHeaders
  headers["Upgrade"] = "websocket"
  headers["Connection"] = "Upgrade"
  captured.setLen(0)
  let ok = newTestRequest()
  defer: freeTestRequest(ok)
  ok.respond(200, headers, "plain")
  doAssert captured.len == 1
  doAssert not captured[0].isWebSocketUpgrade
  doAssert wire(0).startsWith("HTTP/1.1 200 \r\n"), wire(0)

  captured.setLen(0)
  let handBuilt = newTestRequest()
  defer: freeTestRequest(handBuilt)
  handBuilt.respond(101, headers)
  doAssert captured.len == 1
  doAssert not captured[0].isWebSocketUpgrade
  doAssert wire(0).startsWith("HTTP/1.1 500 \r\n"), wire(0)

block earlyHintsSkipHttp10:
  # RFC 9110 15.2: no 1xx to an HTTP/1.0 client; HTTP/1.1 gets the interim.
  var hints: HttpHeaders
  hints["Link"] = "</app.css>; rel=preload; as=style"
  for (version, expected) in [(Http11, 2), (Http10, 1)]:
    captured.setLen(0)
    let req = newTestRequest(version)
    defer: freeTestRequest(req)
    req.respond(103, hints)
    req.respond(200, body = "final")
    doAssert captured.len == expected, $version & " " & $captured.len
    if expected == 2:
      doAssert wire(0).startsWith("HTTP/1.1 103 \r\n"), wire(0)
    doAssert wire(captured.len - 1).startsWith("HTTP/1.1 200 \r\n")
    doAssert req.responseStatus == 200

echo "test_response_framing: OK"
