## DX-2 / DX-4: `request.responseHeaders` merging and the opt-in middleware
## suite. The merge rules matter more than the middlewares themselves: a wrong
## `Set-Cookie` merge silently drops a session cookie, so both are pinned
## end-to-end over a real socket here. Every request closes its connection so a
## failing case reports the bytes it got instead of waiting out a read timeout.

import qummy, qummy/routers, qummy/middlewares, ./raw_tcp
import std/strutils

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
  of "/raise-after":
    request.respond(200, body = "committed")
    raise newException(ValueError, "raised after commit")
  of "/echo-id":
    request.respond(200, body = request.locals["requestId"])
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
  router.get("/raise-after", handler)
  router.get("/echo-id", handler)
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
    let raw = ask("OPTIONS / HTTP/1.1", "Origin: https://app.test\r\n")
    doAssert raw.contains("204"), raw
    doAssert headerValue(raw, "Access-Control-Allow-Origin") == "https://app.test"
    doAssert headerValue(raw, "Access-Control-Allow-Methods").contains("GET")
    doAssert headerValue(raw, "Access-Control-Max-Age") == "600"
    doAssert headerValues(raw, "Vary") == @["Origin"]

  block rejectedOriginStillVaries:
    let raw = ask("OPTIONS / HTTP/1.1", "Origin: https://evil.test\r\n")
    doAssert raw.contains("403"), raw
    doAssert headerValues(raw, "Vary") == @["Origin"]
    doAssert headerValue(raw, "Access-Control-Allow-Origin") == ""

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
    let raw = ask("GET /echo-id HTTP/1.1", "X-Request-Id: trace-123\r\n")
    doAssert headerValue(raw, "X-Request-Id") == "trace-123", raw
    doAssert bodyOf(raw) == "trace-123", raw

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

  echo "test_middlewares: PASS"
  server.close()

var clientThread: Thread[void]
createThread(clientThread, clientProc)
server.serve(port)
joinThread(clientThread)
