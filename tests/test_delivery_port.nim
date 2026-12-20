## Socket-free unit tests exercising `respond`, response helpers,
## duplicate-respond suppression, compression, routers, and built-in middlewares
## through the internal `RequestInternalObj.deliverResponse` delivery port.
## Zero sockets, zero listening ports, zero worker or reactor threads.

import qummy/private/common, qummy/helpers, qummy/middlewares, qummy/private/response_io,
  qummy/routers, qummy/private/server_types, qummy/trusted_proxy, std/strutils,
  webby/httpheaders, qippy

type
  CapturedResponse = object
    wire: string
    closeConnection: bool

var captured {.global.}: seq[CapturedResponse]

proc captureDelivery(
  request: Request,
  encodedResponse: sink OutgoingBuffer
) {.raises: [], gcsafe.} =
  {.gcsafe.}:
    captured.add(CapturedResponse(
      wire: encodedResponse.buffer1 & encodedResponse.buffer2,
      closeConnection: encodedResponse.closeConnection
    ))

proc newTestRequest(
  httpMethod = "GET",
  path = "/",
  body = "",
  headers: HttpHeaders = emptyHttpHeaders()
): Request =
  result = cast[Request](allocShared0(sizeof(RequestObj)))
  result.httpVersion = Http11
  result.httpMethod = httpMethod
  result.uri = path
  result.path = path
  result.headers = headers
  result.body = body
  result.impl.deliverResponse = captureDelivery

proc freeTestRequest(req: Request) =
  `=destroy`(req[])
  deallocShared(req)

proc splitWire(raw: string): tuple[head, body: string] =
  let idx = raw.find("\r\n\r\n")
  doAssert idx >= 0, "malformed HTTP response: " & repr(raw)
  (raw[0 ..< idx], raw[idx + 4 .. ^1])

# 1. respond, helpers, isResponded, responseHeaders merge, and duplicate respond no-op.
block respondAndDuplicateSuppression:
  captured.setLen(0)
  let req = newTestRequest(path = "/hello")
  defer: freeTestRequest(req)

  doAssert not req.isResponded
  req.responseHeaders["X-Middleware"] = "applied"
  req.respondText(200, "hello world")
  doAssert req.isResponded
  doAssert req.responseStatus == 200
  # Second respond must be suppressed without calling deliverResponse again.
  req.respondJson(500, """{"error":"dup"}""")
  doAssert req.responseStatus == 200
  doAssert captured.len == 1

  let (head, body) = splitWire(captured[0].wire)
  doAssert head.startsWith("HTTP/1.1 200"), head
  doAssert "Content-Type: text/plain; charset=utf-8" in head, head
  doAssert "X-Middleware: applied" in head, head
  doAssert "Content-Length: 11" in head, head
  doAssert body == "hello world", body

  # Direct respond() call with custom headers and body.
  captured.setLen(0)
  let r0 = newTestRequest(path = "/direct")
  defer: freeTestRequest(r0)
  var customHeaders: HttpHeaders
  customHeaders["X-Direct"] = "yes"
  r0.respond(202, customHeaders, "accepted")
  doAssert captured.len == 1
  let (h0, b0) = splitWire(captured[0].wire)
  doAssert h0.startsWith("HTTP/1.1 202"), h0
  doAssert "X-Direct: yes" in h0, h0
  doAssert b0 == "accepted", b0
  echo "  respond + respondText + responseHeaders + duplicate suppression: ok"

# 2. respondJson and respondNoContent without sockets.
block jsonAndNoContent:
  captured.setLen(0)
  let r1 = newTestRequest(path = "/json")
  defer: freeTestRequest(r1)
  r1.respondJson(201, """{"ok":true}""")
  doAssert captured.len == 1
  let (h1, b1) = splitWire(captured[0].wire)
  doAssert h1.startsWith("HTTP/1.1 201"), h1
  doAssert "Content-Type: application/json; charset=utf-8" in h1, h1
  doAssert b1 == """{"ok":true}"""

  captured.setLen(0)
  let r2 = newTestRequest(httpMethod = "DELETE", path = "/item")
  defer: freeTestRequest(r2)
  r2.respondNoContent()
  doAssert captured.len == 1
  let (h2, b2) = splitWire(captured[0].wire)
  doAssert h2.startsWith("HTTP/1.1 204"), h2
  doAssert "Content-Length:" notin h2, h2
  doAssert b2 == ""
  echo "  respondJson + respondNoContent: ok"

# 3. Automatic gzip compression path works without a live server.
block compressionWithoutSockets:
  captured.setLen(0)
  var hdrs: HttpHeaders
  hdrs["Accept-Encoding"] = "gzip"
  let req = newTestRequest(path = "/big", headers = hdrs)
  defer: freeTestRequest(req)

  let payload = repeat("Q", 4096)
  req.respondText(200, payload)
  doAssert captured.len == 1
  let (head, body) = splitWire(captured[0].wire)
  doAssert "Content-Encoding: gzip" in head, head
  doAssert "Vary: Accept-Encoding" in head, head
  doAssert uncompress(body) == payload
  echo "  auto-compression via delivery port: ok"

# 4. Built-in middlewares (CORS, bodyLimit, recovery, securityHeaders) + Router socket-free.
block middlewaresAndRouterSocketFree:
  var router: Router
  router.use(recoveryMiddleware())
  router.use(securityHeadersMiddleware())
  router.use(corsMiddleware(CorsConfig(
    allowOrigins: @["https://app.example"],
    allowMethods: @["GET", "POST"],
    allowHeaders: @["Content-Type"],
    maxAge: 600
  )))
  router.use(bodyLimitMiddleware(16))
  router.post("/echo", proc(request: Request) {.gcsafe.} =
    request.respondText(200, "got:" & request.body)
  )
  router.get("/boom", proc(request: Request) {.gcsafe.} =
    raise newException(ValueError, "boom")
  )
  let app = router.toHandler()

  # Preflight OPTIONS short-circuit
  block:
    captured.setLen(0)
    var hdrs: HttpHeaders
    hdrs["Origin"] = "https://app.example"
    hdrs["Access-Control-Request-Method"] = "POST"
    let req = newTestRequest(httpMethod = "OPTIONS", path = "/echo", headers = hdrs)
    defer: freeTestRequest(req)
    app(req)
    doAssert captured.len == 1
    let (head, _) = splitWire(captured[0].wire)
    doAssert head.startsWith("HTTP/1.1 204"), head
    doAssert "Access-Control-Allow-Origin: https://app.example" in head, head
    doAssert "X-Content-Type-Options: nosniff" in head, head

  # POST within bodyLimit
  block:
    captured.setLen(0)
    var hdrs: HttpHeaders
    hdrs["Origin"] = "https://app.example"
    let req = newTestRequest(httpMethod = "POST", path = "/echo", body = "short", headers = hdrs)
    defer: freeTestRequest(req)
    app(req)
    doAssert captured.len == 1
    let (head, body) = splitWire(captured[0].wire)
    doAssert head.startsWith("HTTP/1.1 200"), head
    doAssert "Access-Control-Allow-Origin: https://app.example" in head, head
    doAssert body == "got:short", body

  # POST exceeding bodyLimit -> 413
  block:
    captured.setLen(0)
    let req = newTestRequest(httpMethod = "POST", path = "/echo", body = repeat("X", 32))
    defer: freeTestRequest(req)
    app(req)
    doAssert captured.len == 1
    let (head, _) = splitWire(captured[0].wire)
    doAssert head.startsWith("HTTP/1.1 413"), head

  # Unhandled exception -> recoveryMiddleware answers 500
  block:
    captured.setLen(0)
    let req = newTestRequest(httpMethod = "GET", path = "/boom")
    defer: freeTestRequest(req)
    app(req)
    doAssert captured.len == 1
    let (head, _) = splitWire(captured[0].wire)
    doAssert head.startsWith("HTTP/1.1 500"), head

  echo "  CORS + bodyLimit + recovery + securityHeaders + Router: ok"

# 5. Nil-server safety for startStream, upgradeToWebSocket, clientIp, and respondFileFd.
block nilServerSafety:
  captured.setLen(0)
  let bare = newTestRequest(path = "/nil-server")
  bare.impl.deliverResponse = nil
  defer: freeTestRequest(bare)
  bare.remoteAddress = "198.51.100.7"
  doAssert bare.clientIp() == "198.51.100.7"

  var stream = bare.startStream(200)
  doAssert not stream.isOpen()
  doAssert not stream.writeChunk("ignored")
  stream.finish()

  doAssertRaises QummyError:
    discard bare.upgradeToWebSocket()

  # respondFileFd with invalid fd (-1) and zero length must not deref nil server.
  let req = newTestRequest(path = "/nil-server-file")
  defer: freeTestRequest(req)
  var h: HttpHeaders
  req.respondFileFd(200, h, -1, 0, 0)
  doAssert captured.len == 1
  let (head, _) = splitWire(captured[0].wire)
  doAssert head.startsWith("HTTP/1.1 200"), head
  echo "  nil-server startStream/upgradeToWebSocket/clientIp/respondFileFd: ok"

# 6. Streamed response driven through the request delivery port, with no sockets.
block streamedResponseThroughPort:
  captured.setLen(0)
  let req = newTestRequest(path = "/stream")
  defer: freeTestRequest(req)

  var stream = req.startStream(200)
  doAssert stream.isOpen()
  doAssert captured.len == 1
  let (head, _) = splitWire(captured[0].wire)
  doAssert head.startsWith("HTTP/1.1 200"), head
  doAssert "Transfer-Encoding: chunked" in head, head
  doAssert req.isResponded

  doAssert stream.writeChunk("first")
  doAssert stream.writeChunk("second-chunk")
  doAssert stream.isOpen()
  doAssert captured.len == 3
  doAssert captured[1].wire == "5\r\nfirst\r\n", repr(captured[1].wire)
  doAssert captured[2].wire == "C\r\nsecond-chunk\r\n", repr(captured[2].wire)

  stream.finish()
  doAssert not stream.isOpen()
  doAssert captured.len == 4
  doAssert captured[3].wire == "0\r\n\r\n", repr(captured[3].wire)
  doAssert not stream.writeChunk("late")
  echo "  streamed response through delivery port: ok"

echo "test_delivery_port: OK"
