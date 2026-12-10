## DX-2 / DX-4: `request.responseHeaders` merging and the opt-in middleware
## suite. The merge rules matter more than the middlewares themselves: a wrong
## `Set-Cookie` merge silently drops a session cookie, so both are pinned
## end-to-end over a real socket here. Every request closes its connection so a
## failing case reports the bytes it got instead of waiting out a read timeout.

import qummy, qummy/server_types, qummy/routers, qummy/middlewares, ./raw_tcp
import std/[atomics, json, locks, monotimes, os, sets, strutils, unicode]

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
    doAssert raw.contains("HTTP/1.1 204"), raw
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
    doAssert raw.contains("HTTP/1.1 403"), raw
    doAssert headerValues(raw, "Vary") == @["Origin"]
    doAssert headerValue(raw, "Access-Control-Allow-Origin") == ""

  block nonCorsOptionsPassesThrough:
    # Plain OPTIONS (no Origin) and OPTIONS with Origin but no
    # Access-Control-Request-Method are not CORS preflights.
    let plain = ask("OPTIONS /options-ok HTTP/1.1")
    doAssert plain.contains("HTTP/1.1 200"), plain
    doAssert bodyOf(plain) == "custom-options", plain

    let noAcrm = ask("OPTIONS /options-ok HTTP/1.1", "Origin: https://app.test\r\n")
    doAssert noAcrm.contains("HTTP/1.1 200"), noAcrm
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
    doAssert raw.contains("HTTP/1.1 500"), raw

  block recoveryPreservesProtocolErrors:
    let badReq = ask("GET /raise-bad-request HTTP/1.1")
    doAssert badReq.contains("HTTP/1.1 400"), badReq
    doAssert not badReq.contains("HTTP/1.1 500"), badReq

    let wsVer = ask("GET /raise-ws-version HTTP/1.1")
    doAssert wsVer.contains("HTTP/1.1 426"), wsVer
    doAssert headerValue(wsVer, "Sec-WebSocket-Version") == "13", wsVer

  block middlewaresReExportsRateLimit:
    let rl = newRateLimiter(defaultRateLimitConfig())
    doAssert rl != nil
    rl.destroy()

  block recoveryDoesNotRewriteACommittedResponse:
    let raw = ask("GET /raise-after HTTP/1.1")
    doAssert raw.contains("HTTP/1.1 200"), raw
    doAssert not raw.contains("HTTP/1.1 500"), raw
    doAssert raw.contains("committed")

  block wildcardWithCredentialsIsRejected:
    var bad = defaultCorsConfig()
    bad.allowOrigins = @["*"]
    bad.allowCredentials = true
    doAssertRaises QummyError:
      discard corsMiddleware(bad)

  block unusedMethodsAreStill405WithHeaders:
    let raw = ask("DELETE /multi HTTP/1.1")
    doAssert raw.contains("HTTP/1.1 405"), raw
    doAssert headerValue(raw, "Allow").contains("POST")
    doAssert headerValue(raw, "X-Content-Type-Options") == "nosniff"

  server.close()

var clientThread: Thread[void]
createThread(clientThread, clientProc)
server.serve(port)
joinThread(clientThread)

# Additional CORS & recovery edge-case regression tests (P1-13, P2-10).
const corsEdgePort = Port(8314)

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
    doAssert raw.contains("HTTP/1.1 200"), raw
    doAssert headerValue(raw, "Access-Control-Allow-Origin") == "*", raw
    doAssert headerValue(raw, "Access-Control-Expose-Headers") == "X-Exposed", raw
    doAssert headerValues(raw, "Vary").len == 0, raw

  # P2-10: Empty allowMethods, negative maxAge, and exposeHeaders on 204 preflight.
  block preflightOmitsEmptyMethodsNegativeMaxAgeAndExposeHeaders:
    let raw = askEdge(
      "OPTIONS /wild/item HTTP/1.1",
      "Origin: https://any.test\r\nAccess-Control-Request-Method: POST\r\n"
    )
    doAssert raw.contains("HTTP/1.1 204"), raw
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
    doAssert raw.contains("HTTP/1.1 200"), raw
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
  req.impl.server = nil
  req.impl.responseState = rsFresh
  mw(req, proc(r: Request) {.gcsafe.} =
    raise newException(ValueError, "boom before commit")
  )
  req.impl.responseState = rsResponded
  mw(req, proc(r: Request) {.gcsafe.} =
    raise newException(ValueError, "boom after commit")
  )

# QW-1: accessLogMiddleware. Lines are captured through the server's
# logHandler; the log runs in a `finally` after `next` returns, so a line can
# land after the response bytes — assertions poll for the line they need
# instead of assuming it is already there.

var
  capturedLock: Lock
  capturedLines: seq[string]

initLock(capturedLock)

proc captureLog(level: LogLevel, args: varargs[string]) {.gcsafe.} =
  # Appended from worker threads and read by the client thread; the lock keeps
  # the seq consistent and the cast only satisfies the compiler, as in
  # test_log_handler.nim.
  {.cast(gcsafe).}:
    withLock capturedLock:
      capturedLines.add args.join("")

proc capturedSnapshot(): seq[string] =
  {.cast(gcsafe).}: # See captureLog: the lock, not the compiler, guards this.
    withLock capturedLock:
      result = capturedLines

proc waitForLine(needle: string): string =
  ## The first captured line containing `needle`, or "" after 2 s.
  let deadline = getMonoTime().ticks + 2_000_000_000'i64
  while true:
    for line in capturedSnapshot():
      if line.contains(needle):
        return line
    if getMonoTime().ticks >= deadline:
      return ""
    sleep(5)

const accessLogPort = Port(8183)

proc askAccessLog(requestLine: string, extra = ""): string =
  exchange(
    accessLogPort,
    requestLine & "\r\nHost: localhost\r\nConnection: close\r\n" & extra & "\r\n"
  )

proc buildAccessLogRouter(): Router =
  var router: Router
  var cfg = defaultAccessLogConfig()
  cfg.skipPaths = @["/healthz"]
  cfg.includeUserAgent = true
  router.use(accessLogMiddleware(cfg))
  router.use(recoveryMiddleware())
  router.get("/", proc(request: Request) {.gcsafe.} =
    request.respond(200, body = "ok")
  )
  router.get("/healthz", proc(request: Request) {.gcsafe.} =
    request.respond(200, body = "ok")
  )
  router.get("/raise", proc(request: Request) {.gcsafe.} =
    raise newException(ValueError, "access log test boom")
  )
  router

let accessLogServer = newServer(buildAccessLogRouter(), logHandler = captureLog)

proc accessLogClientWorker() {.thread.} =
  for i in 0 ..< 10:
    let raw = askAccessLog("GET / HTTP/1.1")
    doAssert raw.contains("HTTP/1.1 200"), raw

proc accessLogClientProc() {.thread.} =
  accessLogServer.waitUntilReady()

  block textLineHasEveryField:
    let raw = askAccessLog(
      "GET / HTTP/1.1", "X-Request-Id: trace-1\r\nUser-Agent: test-agent\r\n"
    )
    doAssert raw.contains("HTTP/1.1 200"), raw
    let line = waitForLine("method=GET")
    doAssert line.contains("path=/ status=200"), line
    doAssert line.contains("latency_ms="), line
    let latency = line.split("latency_ms=")[1].split(' ')[0]
    doAssert latency.contains('.') and latency.parseFloat >= 0.0, line
    doAssert line.contains("client_ip="), line
    doAssert line.contains("request_id=trace-1"), line
    doAssert line.contains("user_agent=test-agent"), line

  block skipPathsBypass:
    let raw = askAccessLog("GET /healthz HTTP/1.1")
    doAssert raw.contains("HTTP/1.1 200"), raw
    sleep(200) # The line would have landed by now if one were written.
    for line in capturedSnapshot():
      doAssert not line.contains("path=/healthz"), line

  block exceptionPathIsLogged:
    let raw = askAccessLog("GET /raise HTTP/1.1")
    doAssert raw.contains("HTTP/1.1 500"), raw
    let line = waitForLine("path=/raise")
    doAssert line.contains("status=500"), line

  block queryStringIsOffByDefault:
    let raw = askAccessLog("GET /?token=secret123 HTTP/1.1")
    doAssert raw.contains("HTTP/1.1 200"), raw
    sleep(200)
    for line in capturedSnapshot():
      doAssert not line.contains("token"), line
      doAssert not line.contains("secret123"), line

  block logInjectionIsEscaped:
    let raw = askAccessLog("GET /inj%0d%0aX-Forged:%20yes HTTP/1.1")
    doAssert raw.contains("HTTP/1.1 404"), raw
    let line = waitForLine("X-Forged")
    doAssert line.len > 0, "no log line for the injection attempt"
    doAssert line.contains("\\x0d\\x0a"), line
    for captured in capturedSnapshot():
      doAssert '\r' notin captured and '\n' notin captured, repr(captured)

  block c1EscapesAndInvalidUtf8AreEscaped:
    # Percent-decoded C1 terminal escapes (CSI/OSC/ST) and overlong UTF-8
    # must not reach the text log raw; a valid UTF-8 path stays readable.
    for (payload, escaped) in [
      ("%c2%9b", "\\xc2\\x9b"),
      ("%c2%9d", "\\xc2\\x9d"),
      ("%c2%9c", "\\xc2\\x9c"),
      ("%c0%8a", "\\xc0\\x8a"),
    ]:
      let raw = askAccessLog("GET /inj" & payload & " HTTP/1.1")
      doAssert raw.contains("HTTP/1.1 404"), raw
      let line = waitForLine(escaped)
      doAssert line.len > 0, "no escaped log line for " & payload
    let raw = askAccessLog("GET /caf%C3%A9 HTTP/1.1")
    doAssert raw.contains("HTTP/1.1 404"), raw
    let cafe = waitForLine("path=/café")
    doAssert cafe.len > 0, "a valid UTF-8 path was not logged readably"
    for line in capturedSnapshot():
      doAssert validateUtf8(line) == -1, repr(line)
      for b in line:
        doAssert b.uint8 < 0x80 or b.uint8 > 0x9F, repr(line)

  block concurrentWorkersAllLog:
    const numClients = 4
    let before = capturedSnapshot().len
    var clients: array[numClients, Thread[void]]
    for i in 0 ..< numClients:
      createThread(clients[i], accessLogClientWorker)
    for i in 0 ..< numClients:
      joinThread(clients[i])
    let deadline = getMonoTime().ticks + 2_000_000_000'i64
    while capturedSnapshot().len < before + numClients * 10 and
      getMonoTime().ticks < deadline:
      sleep(5)
    doAssert capturedSnapshot().len >= before + numClients * 10,
      "missing access log lines: " & $capturedSnapshot().len

  accessLogServer.close()

var accessLogThread: Thread[void]
createThread(accessLogThread, accessLogClientProc)
accessLogServer.serve(accessLogPort)
joinThread(accessLogThread)

# QW-1: request.server == nil must be a safe no-op, and an exception from
# `next` must propagate after the (skipped) log attempt.
block accessLogWithNilServerDoesNotCrash:
  let mw = accessLogMiddleware()
  let req = cast[Request](allocShared0(sizeof(RequestObj)))
  defer: deallocShared(req)
  req.impl.server = nil
  mw(req, proc(r: Request) {.gcsafe.} = discard)
  doAssertRaises ValueError:
    mw(req, proc(r: Request) {.gcsafe.} =
      raise newException(ValueError, "boom through the log")
    )

# QW-1: alfJson. One RFC 8259 object per line, query string included because
# this config opts in, control chars and invalid UTF-8 escaped.
const accessLogJsonPort = Port(8184)

proc askAccessLogJson(requestLine: string, extra = ""): string =
  exchange(
    accessLogJsonPort,
    requestLine & "\r\nHost: localhost\r\nConnection: close\r\n" & extra & "\r\n"
  )

proc buildAccessLogJsonRouter(): Router =
  var router: Router
  var cfg = defaultAccessLogConfig()
  cfg.format = alfJson
  cfg.includeQuery = true
  router.use(accessLogMiddleware(cfg))
  # No recovery on purpose: the exception must propagate through the access
  # log's finally and still be logged before the worker answers 500.
  router.get("/", proc(request: Request) {.gcsafe.} =
    request.respond(200, body = "ok")
  )
  router.get("/raise", proc(request: Request) {.gcsafe.} =
    raise newException(ValueError, "unrecovered boom")
  )
  router

let accessLogJsonServer =
  newServer(buildAccessLogJsonRouter(), logHandler = captureLog)

proc accessLogJsonClientProc() {.thread.} =
  accessLogJsonServer.waitUntilReady()
  {.cast(gcsafe).}: # See captureLog.
    withLock capturedLock:
      capturedLines.setLen(0)

  block jsonLineIsValidAndIncludesQuery:
    let raw = askAccessLogJson(
      "GET /?token=abc&x=1 HTTP/1.1", "X-Request-Id: req-9\r\n"
    )
    doAssert raw.contains("HTTP/1.1 200"), raw
    let line = waitForLine("\"method\":\"GET\"")
    doAssert '\r' notin line and '\n' notin line, repr(line)
    let doc = parseJson(line) # Raises if the line is not valid JSON.
    doAssert doc["path"].getStr == "/?token=abc&x=1", line
    doAssert doc["status"].getInt == 200, line
    doAssert doc["latency_ms"].getFloat >= 0.0, line
    doAssert doc["client_ip"].getStr.len > 0, line
    doAssert doc["request_id"].getStr == "req-9", line

  block jsonEscapesControlCharsAndInvalidUtf8:
    let raw = askAccessLogJson("GET /inj%0d%0atab%09end HTTP/1.1")
    doAssert raw.contains("HTTP/1.1 404"), raw
    let line = waitForLine("\\u000d")
    doAssert '\r' notin line, repr(line)
    let doc = parseJson(line)
    doAssert doc["path"].getStr == "/inj\r\ntab\tend", repr(doc["path"].getStr)
    doAssert doc["status"].getInt == 404, line

    let raw2 = askAccessLogJson("GET /u%ffx HTTP/1.1")
    doAssert raw2.contains("HTTP/1.1 404"), raw2
    let line2 = waitForLine("\\ufffd")
    let doc2 = parseJson(line2)
    doAssert doc2["path"].getStr == "/u\u{FFFD}x", repr(doc2["path"].getStr)

  block jsonEscapesC1ControlsAndDel:
    # SEC03-1: percent-decoded C1 terminal escapes (CSI/OSC/ST) and DEL must
    # reach the JSON log as \u00XX, never raw for a tailing terminal to
    # execute; a valid UTF-8 path stays readable.
    for (payload, escaped) in [
      ("%c2%9b", "\\u009b"),
      ("%c2%9d", "\\u009d"),
      ("%c2%9c", "\\u009c"),
      ("%7f", "\\u007f"),
    ]:
      let raw = askAccessLogJson("GET /inj" & payload & " HTTP/1.1")
      doAssert raw.contains("HTTP/1.1 404"), raw
      let line = waitForLine(escaped)
      doAssert line.len > 0, "no escaped JSON log line for " & payload
      let doc = parseJson(line)
      doAssert doc["status"].getInt == 404, line
      for b in line:
        doAssert b.uint8 < 0x80 or b.uint8 > 0x9F, repr(line)
    let csi = waitForLine("\"path\":\"/inj\\u009b\"")
    doAssert parseJson(csi)["path"].getStr == "/inj\u{009B}", repr(csi)
    let raw = askAccessLogJson("GET /caf%C3%A9 HTTP/1.1")
    doAssert raw.contains("HTTP/1.1 404"), raw
    let cafe = waitForLine("path\":\"/café")
    doAssert cafe.len > 0, "a valid UTF-8 path was not logged readably"

  block jsonExceptionStillLogged:
    let raw = askAccessLogJson("GET /raise HTTP/1.1")
    doAssert raw.contains("HTTP/1.1 500"), raw
    let line = waitForLine("\"path\":\"/raise\"")
    doAssert line.len > 0, "the raised exception was not logged"
    doAssert parseJson(line)["status"].getInt == 500, line

  accessLogJsonServer.close()

var accessLogJsonThread: Thread[void]
createThread(accessLogJsonThread, accessLogJsonClientProc)
accessLogJsonServer.serve(accessLogJsonPort)
joinThread(accessLogJsonThread)

# QW-3: bodyLimitMiddleware. The parser-level maxBodyLen still bounds socket
# buffering; this is the tighter per-route ceiling on top of it.
const bodyLimitPort = Port(8185)

var bodyLimitHandlerCalls: Atomic[int]

proc askBodyLimit(requestLine: string, extra: string, body = ""): string =
  exchange(
    bodyLimitPort,
    requestLine & "\r\nHost: localhost\r\nConnection: close\r\n" & extra &
      "\r\n" & body
  )

proc buildBodyLimitRouter(): Router =
  var router: Router
  router.group("/api", proc(g: var RouteGroup) =
    g.use(bodyLimitMiddleware(8))
    g.post("/small", proc(request: Request) {.gcsafe.} =
      discard bodyLimitHandlerCalls.fetchAdd(1, moRelaxed) # handler-ran marker
      request.respond(200, body = "got:" & request.body)
    )
  )
  router.group("/zero", proc(g: var RouteGroup) =
    g.use(bodyLimitMiddleware(0))
    g.post("/z", proc(request: Request) {.gcsafe.} =
      request.respond(200, body = "zero-ok")
    )
  )
  router

let bodyLimitServer = newServer(buildBodyLimitRouter())

proc bodyLimitClientProc() {.thread.} =
  bodyLimitServer.waitUntilReady()

  block exactBoundaryIsAllowed:
    let raw = askBodyLimit(
      "POST /api/small HTTP/1.1", "Content-Length: 8\r\n", "12345678"
    )
    doAssert raw.contains("HTTP/1.1 200"), raw
    doAssert bodyOf(raw) == "got:12345678", raw

  block oneByteOverIs413AndHandlerNeverRuns:
    let callsBefore = bodyLimitHandlerCalls.load(moRelaxed)
    let raw = askBodyLimit(
      "POST /api/small HTTP/1.1", "Content-Length: 9\r\n", "123456789"
    )
    doAssert raw.contains("HTTP/1.1 413"), raw
    # Empty body, matching the parser-level maxBodyLen 413.
    doAssert bodyOf(raw) == "", raw
    doAssert bodyLimitHandlerCalls.load(moRelaxed) == callsBefore,
      "the handler ran for a body over the limit"

  block zeroLimitBlocksAnyNonEmptyBody:
    let raw = askBodyLimit("POST /zero/z HTTP/1.1", "Content-Length: 1\r\n", "x")
    doAssert raw.contains("HTTP/1.1 413"), raw
    let empty = askBodyLimit("POST /zero/z HTTP/1.1", "Content-Length: 0\r\n")
    doAssert empty.contains("HTTP/1.1 200"), empty
    doAssert bodyOf(empty) == "zero-ok", empty

  bodyLimitServer.close()

var bodyLimitThread: Thread[void]
createThread(bodyLimitThread, bodyLimitClientProc)
bodyLimitServer.serve(bodyLimitPort)
joinThread(bodyLimitThread)

block negativeMaxBytesIsRejectedAtConstruction:
  doAssertRaises QummyError:
    discard bodyLimitMiddleware(-1)

echo "test_middlewares: PASS"
