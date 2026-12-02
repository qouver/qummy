## DX-2 / DX-4: `request.responseHeaders` merging and the opt-in middleware
## suite. The merge rules matter more than the middlewares themselves: a wrong
## `Set-Cookie` merge silently drops a session cookie, so both are pinned
## end-to-end over a real socket here. Every request closes its connection so a
## failing case reports the bytes it got instead of waiting out a read timeout.

import qummy, qummy/server_types, qummy/routers, qummy/middlewares, ./raw_tcp
import std/[sets, strutils]

const port = Port(8141)

proc handler(request: Request) =
  case request.uri:
  of "/multi":
    var headers: HttpHeaders
    headers["Vary"] = "Accept-Encoding"
    headers["Content-Type"] = "text/plain"
    headers["X-Caller"] = "caller-wins"
    request.respond(200, headers, "multi")
  of "/stream":
    var headers: HttpHeaders
    headers["Content-Type"] = "text/plain"
    var stream = request.startStream(200, headers)
    stream.writeChunk("streamed")
    stream.finish()
  of "/raise":
    raise newException(ValueError, "handler blew up")
  of "/raise-bad-request":
    raise newException(BadRequestError, "malformed body")
  of "/raise-ws-version":
    raise newException(WebSocketVersionError, "unsupported ws version")
  of "/raise-after":
    request.respond(200, body = "committed")
    raise newException(ValueError, "raised after commit")
  of "/echo-id":
    request.respond(200, body = request.locals["requestId"])
  of "/options-ok":
    request.respond(200, body = "custom-options")
  else:
    request.respond(200, body = "ok")

proc scopedMiddleware(request: Request, next: RequestHandler) {.gcsafe.} =
  var cookies: HttpHeaders
  cookies.add(("Set-Cookie", "a=1"))
  cookies.add(("Set-Cookie", "b=2"))
  mergeResponseHeaders(request.responseHeaders, cookies)
  next(request)

proc buildRouter(): Router =
  var router: Router
  var cors = defaultCorsConfig()
  cors.allowOrigins = @["https://app.test"]
  router.use(corsMiddleware(cors))
  router.use(securityHeadersMiddleware())
  router.use(requestIdMiddleware())
  router.use(recoveryMiddleware())
  router.get("/", handler)
  router.post("/multi", handler)
  router.put("/multi", handler)
  router.get("/stream", handler)
  router.get("/raise", handler)
  router.get("/raise-bad-request", handler)
  router.get("/raise-ws-version", handler)
  router.get("/raise-after", handler)
  router.get("/echo-id", handler)
  router.options("/options-ok", handler)
  router.group("/scoped", proc(g: var RouteGroup) =
    g.use(scopedMiddleware)
    g.get("/x", proc(request: Request) {.gcsafe.} =
      request.respond(200, body = "scoped")
    )
  )
  router

proc headerValues(raw: string, name: string): seq[string] =
  ## Every header line with this name, in wire order, values trimmed.
  for line in raw.split("\r\n"):
    let idx = line.find(':')
    if idx > 0 and cmpIgnoreCase(line[0 ..< idx], name) == 0:
      result.add line[idx + 1 .. ^1].strip()

proc headerValue(raw: string, name: string): string =
  let values = headerValues(raw, name)
  if values.len > 0: values[0] else: ""

proc ask(requestLine: string, extra = ""): string =
  exchange(
    port,
    requestLine & "\r\nHost: localhost\r\nConnection: close\r\n" & extra & "\r\n"
  )

let server = newServer(buildRouter())

proc clientProc() {.thread.} =
  server.waitUntilReady()

  block corsPreflightIsAnswered:
    let raw = ask(
      "OPTIONS / HTTP/1.1",
      "Origin: https://app.test\r\nAccess-Control-Request-Method: POST\r\n"
    )
    doAssert raw.contains("204"), raw
    doAssert headerValue(raw, "Access-Control-Allow-Origin") == "https://app.test"
    doAssert headerValue(raw, "Access-Control-Allow-Methods").contains("GET")
    doAssert headerValue(raw, "Access-Control-Max-Age") == "600"
    doAssert headerValues(raw, "Vary") == @["Origin"]
    # RFC 9110 §8.6: 204 No Content must not carry Content-Length.
    doAssert headerValues(raw, "Content-Length").len == 0, raw

  block rejectedOriginStillVaries:
    let raw = ask(
      "OPTIONS / HTTP/1.1",
      "Origin: https://evil.test\r\nAccess-Control-Request-Method: POST\r\n"
    )
    doAssert raw.contains("403"), raw
    doAssert headerValues(raw, "Vary") == @["Origin"]
    doAssert headerValue(raw, "Access-Control-Allow-Origin") == ""

  block nonCorsOptionsPassesThrough:
    # Plain OPTIONS (no Origin) and OPTIONS with Origin but no
    # Access-Control-Request-Method are not CORS preflights.
    let plain = ask("OPTIONS /options-ok HTTP/1.1")
    doAssert plain.contains("200"), plain
    doAssert bodyOf(plain) == "custom-options", plain

    let noAcrm = ask("OPTIONS /options-ok HTTP/1.1", "Origin: https://app.test\r\n")
    doAssert noAcrm.contains("200"), noAcrm
    doAssert bodyOf(noAcrm) == "custom-options", noAcrm

  block multiValueMergeKeepsEveryVaryToken:
    let raw = ask(
      "POST /multi HTTP/1.1",
      "Origin: https://app.test\r\nContent-Length: 0\r\n"
    )
    # DX-2: one Vary line holding both tokens, deduplicated, never two lines.
    let vary = headerValues(raw, "Vary")
    doAssert vary.len == 1, raw
    doAssert vary[0].contains("Accept-Encoding"), raw
    doAssert vary[0].contains("Origin"), raw
    doAssert headerValues(raw, "X-Caller") == @["caller-wins"]

  block securityHeadersAndRequestIdAreOnEveryResponse:
    let raw = ask("GET / HTTP/1.1")
    doAssert headerValue(raw, "X-Content-Type-Options") == "nosniff"
    doAssert headerValue(raw, "X-Frame-Options") == "DENY"
    doAssert headerValue(raw, "Referrer-Policy") ==
      "strict-origin-when-cross-origin"
    doAssert headerValue(raw, "X-Request-Id").len > 0

  block callerRequestIdIsEchoedBack:
    let raw = ask("GET /echo-id HTTP/1.1", "X-Request-Id: trace_123.abc-Z\r\n")
    doAssert headerValue(raw, "X-Request-Id") == "trace_123.abc-Z", raw
    doAssert bodyOf(raw) == "trace_123.abc-Z", raw

  block invalidRequestIdsAreReplaced:
    for bad in ["has space", "semi;colon", "slash/path", "quote\"id",
                repeat("a", 129)]:
      let raw = ask("GET /echo-id HTTP/1.1", "X-Request-Id: " & bad & "\r\n")
      let echoed = headerValue(raw, "X-Request-Id")
      doAssert echoed.len > 0 and echoed != bad, raw
      doAssert bodyOf(raw) == echoed, raw
      for c in echoed:
        doAssert c in {'0'..'9', 'a'..'z', 'A'..'Z', '-', '_', '.'}, echoed

  block concurrentGeneratedRequestIdsAreUnique:
    const
      numClients = 4
      perClient = 15
    var results: array[numClients, array[perClient, string]]

    proc idClient(dst: ptr array[perClient, string]) {.thread.} =
      for i in 0 ..< perClient:
        let raw = ask("GET /echo-id HTTP/1.1")
        let id = headerValue(raw, "X-Request-Id")
        doAssert id.len > 0, raw
        dst[][i] = id

    var clients: array[numClients, Thread[ptr array[perClient, string]]]
    for i in 0 ..< numClients:
      createThread(clients[i], idClient, addr results[i])
    for i in 0 ..< numClients:
      joinThread(clients[i])

    var seenIds: HashSet[string]
    for i in 0 ..< numClients:
      for id in results[i]:
        doAssert id notin seenIds, "duplicate request ID: " & id
        seenIds.incl(id)
    doAssert seenIds.len == numClients * perClient, $seenIds.len

  block setCookieIsNeverCommaJoined:
    let raw = ask("GET /scoped/x HTTP/1.1")
    doAssert headerValues(raw, "Set-Cookie") == @["a=1", "b=2"], raw

  block streamedResponseCarriesMiddlewareHeaders:
    let raw = ask("GET /stream HTTP/1.1", "Origin: https://app.test\r\n")
    doAssert headerValue(raw, "Transfer-Encoding") == "chunked"
    doAssert headerValue(raw, "X-Content-Type-Options") == "nosniff"
    doAssert headerValue(raw, "Access-Control-Allow-Origin") == "https://app.test"
    doAssert raw.contains("streamed")

  block recoveryAnswers500BeforeCommit:
    let raw = ask("GET /raise HTTP/1.1")
    doAssert raw.contains("500"), raw

  block recoveryPreservesProtocolErrors:
    let badReq = ask("GET /raise-bad-request HTTP/1.1")
    doAssert badReq.contains("400"), badReq
    doAssert not badReq.contains("500"), badReq

    let wsVer = ask("GET /raise-ws-version HTTP/1.1")
    doAssert wsVer.contains("426"), wsVer
    doAssert headerValue(wsVer, "Sec-WebSocket-Version") == "13", wsVer

  block middlewaresReExportsRateLimit:
    let rl = newRateLimiter(defaultRateLimitConfig())
    doAssert rl != nil
    rl.destroy()

  block recoveryDoesNotRewriteACommittedResponse:
    let raw = ask("GET /raise-after HTTP/1.1")
    doAssert raw.contains("200"), raw
    doAssert not raw.contains("500"), raw
    doAssert raw.contains("committed")

  block wildcardWithCredentialsIsRejected:
    var bad = defaultCorsConfig()
    bad.allowOrigins = @["*"]
    bad.allowCredentials = true
    doAssertRaises QummyError:
      discard corsMiddleware(bad)

  block unusedMethodsAreStill405WithHeaders:
    let raw = ask("DELETE /multi HTTP/1.1")
    doAssert raw.contains("405"), raw
    doAssert headerValue(raw, "Allow").contains("POST")
    doAssert headerValue(raw, "X-Content-Type-Options") == "nosniff"

  server.close()

var clientThread: Thread[void]
createThread(clientThread, clientProc)
server.serve(port)
joinThread(clientThread)

# Additional CORS & recovery edge-case regression tests (P1-13, P2-10).
const corsEdgePort = Port(8171)

proc buildCorsEdgeRouter(): Router =
  var router: Router
  router.group("/wild", proc(g: var RouteGroup) =
    var cfg = defaultCorsConfig()
    cfg.allowOrigins = @["*"]
    cfg.allowMethods = @[]
    cfg.exposeHeaders = @["X-Exposed"]
    cfg.maxAge = -1
    g.use(corsMiddleware(cfg))
    g.get("/item", proc(request: Request) {.gcsafe.} =
      request.respond(200, body = "wild-ok")
    )
    g.options("/item", proc(request: Request) {.gcsafe.} =
      request.respond(200, body = "wild-options")
    )
  )
  router.group("/default", proc(g: var RouteGroup) =
    g.use(corsMiddleware(defaultCorsConfig()))
    g.options("/item", proc(request: Request) {.gcsafe.} =
      request.respond(200, body = "default-options")
    )
  )
  router

let corsEdgeServer = newServer(buildCorsEdgeRouter())

proc corsEdgeClientProc() {.thread.} =
  corsEdgeServer.waitUntilReady()

  proc askEdge(requestLine: string, extra = ""): string =
    exchange(
      corsEdgePort,
      requestLine & "\r\nHost: localhost\r\nConnection: close\r\n" & extra & "\r\n"
    )

  # P1-13: Wildcard CORS without Origin still emits Access-Control-Allow-Origin: *
  # and does not emit Vary: Origin (prevents CDN cache poisoning).
  block wildcardWithoutOriginEmitsStar:
    let raw = askEdge("GET /wild/item HTTP/1.1")
    doAssert raw.contains("200"), raw
    doAssert headerValue(raw, "Access-Control-Allow-Origin") == "*", raw
    doAssert headerValue(raw, "Access-Control-Expose-Headers") == "X-Exposed", raw
    doAssert headerValues(raw, "Vary").len == 0, raw

  # P2-10: Empty allowMethods, negative maxAge, and exposeHeaders on 204 preflight.
  block preflightOmitsEmptyMethodsNegativeMaxAgeAndExposeHeaders:
    let raw = askEdge(
      "OPTIONS /wild/item HTTP/1.1",
      "Origin: https://any.test\r\nAccess-Control-Request-Method: POST\r\n"
    )
    doAssert raw.contains("204"), raw
    doAssert headerValue(raw, "Access-Control-Allow-Origin") == "*", raw
    doAssert headerValues(raw, "Access-Control-Allow-Methods").len == 0, raw
    doAssert headerValues(raw, "Access-Control-Max-Age").len == 0, raw
    doAssert headerValues(raw, "Access-Control-Expose-Headers").len == 0, raw

  # P2-10: defaultCorsConfig() (empty allowOrigins) passes OPTIONS through.
  block defaultCorsConfigPassesOptionsThrough:
    let raw = askEdge(
      "OPTIONS /default/item HTTP/1.1",
      "Origin: https://any.test\r\nAccess-Control-Request-Method: POST\r\n"
    )
    doAssert raw.contains("200"), raw
    doAssert bodyOf(raw) == "default-options", raw
    doAssert headerValues(raw, "Access-Control-Allow-Origin").len == 0, raw
    doAssert headerValues(raw, "Vary").len == 0, raw

  corsEdgeServer.close()

var corsEdgeThread: Thread[void]
createThread(corsEdgeThread, corsEdgeClientProc)
corsEdgeServer.serve(corsEdgePort)
joinThread(corsEdgeThread)

# P2-10: recoveryMiddleware with request.server == nil must not crash.
block recoveryWithNilServerDoesNotCrash:
  let mw = recoveryMiddleware()
  let req = cast[Request](allocShared0(sizeof(RequestObj)))
  defer: deallocShared(req)
  req.server = nil
  req.responseState = rsFresh
  mw(req, proc(r: Request) {.gcsafe.} =
    raise newException(ValueError, "boom before commit")
  )
  req.responseState = rsResponded
  mw(req, proc(r: Request) {.gcsafe.} =
    raise newException(ValueError, "boom after commit")
  )

echo "test_middlewares: PASS"
