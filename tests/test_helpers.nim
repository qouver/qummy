## Response helpers and SSE framing. The SSE bytes are asserted literally:
## EventSource parses `data:` per line and a frame that is not separated by a
## blank line is silently dropped by the browser.

import qummy, qummy/helpers, qummy/routers, jsony, ./raw_tcp
import std/[atomics, nativesockets, os, strutils]

const port = Port(8145)

var
  sseSent {.global.}: Atomic[bool]
  disconnectDetected {.global.}: Atomic[bool]

proc handler(request: Request) =
  case request.uri:
  of "/text":
    request.respondText(200, "plain")
  of "/html":
    request.respondHtml(200, "<b>bold</b>")
  of "/json":
    request.respondJson(201, """{"ok":true}""")
  of "/redirect":
    request.redirect("/target")
  of "/redirect301":
    request.redirect("/target", 301)
  of "/redirect-crlf":
    request.redirect("/ok\r\nX-Injected: 1")
  of "/redirect-tab":
    request.redirect("/ok\tbad")
  of "/redirect-nonascii":
    request.redirect("/ok/\x80")
  of "/sse-nul-id":
    var stream = request.startSse()
    doAssert stream.sendEvent("payload", id = "1\x00" & "2")
    stream.finish()
  of "/sse":
    var stream = request.startSse()
    doAssert stream.isOpen()
    doAssert stream.sendEvent("line one\nline two", event = "update", id = "7", retryMs = 1500)
    doAssert stream.sendComment()
    doAssert stream.sendComment("first\nsecond\r\nthird\rfourth")
    doAssert stream.sendEvent("bye")
    stream.finish()
    doAssert not stream.isOpen()
    # A closed stream refuses further events: the broadcaster stops.
    doAssert not stream.sendEvent("ignored")
    doAssert not stream.sendComment("ignored")
    sseSent.store(true)
  of "/sse-disconnect":
    var stream = request.startSse()
    doAssert stream.sendEvent("hello")
    for _ in 0 ..< 100:
      sleep(20)
      if not stream.sendEvent("tick"):
        doAssert not stream.isOpen()
        doAssert not stream.sendComment("after-disconnect")
        doAssert not stream.writeChunk("after-disconnect")
        disconnectDetected.store(true, moRelease)
        break
    stream.finish()
  of "/sse-id":
    request.respond(200, body = request.lastEventId())
  else:
    request.respond(404)

let server = newServer(handler)

proc clientProc() {.thread.} =
  server.waitUntilReady()

  block textHtmlJsonAndRedirect:
    let text = exchange(port,
      "GET /text HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert text.contains("Content-Type: text/plain; charset=utf-8"), text
    doAssert bodyOf(text) == "plain"
    let html = exchange(port,
      "GET /html HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert html.contains("Content-Type: text/html; charset=utf-8"), html
    doAssert bodyOf(html) == "<b>bold</b>"
    let json = exchange(port,
      "GET /json HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert json.startsWith("HTTP/1.1 201"), json
    doAssert json.contains("Content-Type: application/json; charset=utf-8")
    doAssert bodyOf(json) == """{"ok":true}"""
    let moved = exchange(port,
      "GET /redirect HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert moved.startsWith("HTTP/1.1 302"), moved
    doAssert moved.contains("Location: /target"), moved
    let moved301 = exchange(port,
      "GET /redirect301 HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert moved301.startsWith("HTTP/1.1 301"), moved301

    # P2-12: invalid redirect Location (CR/LF/HTAB/non-ASCII) fails safe to 500
    # without emitting a Location header.
    for badPath in ["/redirect-crlf", "/redirect-tab", "/redirect-nonascii"]:
      let bad = exchange(port,
        "GET " & badPath & " HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      doAssert bad.startsWith("HTTP/1.1 500"), badPath & ": " & bad
      doAssert not bad.toLowerAscii().contains("\r\nlocation:"), badPath & ": " & bad

  block sseDropsIdContainingNul:
    # P2-12: SSE id containing NUL must drop the id: field per HTML EventSource spec.
    let raw = exchange(port,
      "GET /sse-nul-id HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert raw.startsWith("HTTP/1.1 200"), raw
    doAssert not raw.contains("id: "), raw
    doAssert raw.contains("data: payload\n\n"), raw

  block sseFramesAreExact:
    let raw = exchange(port,
      "GET /sse HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert raw.contains("Content-Type: text/event-stream"), raw
    doAssert raw.contains("Transfer-Encoding: chunked"), raw
    # The chunked body, decoded by eye: each chunk is its own id/event/data
    # block, every data line prefixed, and the frame ends with a blank line.
    doAssert raw.contains(
      "id: 7\nevent: update\nretry: 1500\ndata: line one\ndata: line two\n\n"), raw
    doAssert raw.contains(": keep-alive\n\n"), raw
    doAssert raw.contains(": first\n: second\n: third\n: fourth\n\n"), raw
    doAssert raw.contains("data: bye\n\n"), raw

  block sseDetectsPeerDisconnect:
    let sock = openTcpSocket(port)
    sendAll(sock,
      "GET /sse-disconnect HTTP/1.1\r\nHost: localhost\r\n\r\n")
    var firstChunk = ""
    var buf = newString(4096)
    while not firstChunk.contains("data: hello\n\n"):
      var readable = @[sock]
      doAssert selectRead(readable, 2000) > 0, "timed out waiting for SSE hello"
      let n = sock.recv(buf[0].addr, buf.len.cint, 0)
      doAssert n > 0, "unexpected EOF before SSE hello"
      firstChunk.add buf[0 ..< n]
    sock.close()
    for _ in 0 ..< 100:
      if disconnectDetected.load(moAcquire):
        break
      sleep(20)
    doAssert disconnectDetected.load(moAcquire),
      "SSE broadcaster did not detect client disconnect"

  block lastEventIdIsRead:
    let raw = exchange(port,
      "GET /sse-id HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n" &
      "Last-Event-ID: 42\r\n\r\n")
    doAssert bodyOf(raw) == "42", raw

  doAssert sseSent.load()
  echo "test_helpers: PASS"
  server.close()

var clientThread: Thread[void]
createThread(clientThread, clientProc)
server.serve(port)
joinThread(clientThread)

# 0.10.0 typed request/response helpers: param/paramInt/tryParamInt,
# query/queryInt/tryQueryInt, bearerToken, respondNoContent, respondProblem.
const helpersPort = Port(8146)

var helpersRouter: Router

helpersRouter.get("/users/@id", proc(request: Request) =
  var v = -999'i64
  let ok = request.tryParamInt("id", v)
  request.respond(200, body =
    request.param("id") & "|" & request.param("missing", "dflt") & "|" &
    $request.paramInt("id", -1) & "|" & $ok & "|" & $v)
)

helpersRouter.get("/search", proc(request: Request) =
  var v = -999'i64
  let ok = request.tryQueryInt("n", v)
  request.respond(200, body =
    request.query("q", "none") & "|" & $request.queryInt("n", -1) & "|" &
    $ok & "|" & $v)
)

helpersRouter.get("/auth", proc(request: Request) =
  request.respond(200, body = "tok=" & request.bearerToken())
)

helpersRouter.get("/nocontent", proc(request: Request) =
  request.respondNoContent()
)

helpersRouter.get("/problem", proc(request: Request) =
  request.respondProblem(403, "Forbidden",
    detail = "No access to widget 7", instance = "/widgets/7")
)

helpersRouter.get("/problem-min", proc(request: Request) =
  request.respondProblem(404, "Not Found")
)

helpersRouter.get("/problem-escape", proc(request: Request) =
  request.respondProblem(400, "Bad \"quoted\" title",
    detail = "line one\nline two \xC3\xA9 \xFF\xFE end")
)

let helpersServer = newServer(helpersRouter)

type ProblemDoc = object
  `type`: string
  title: string
  status: int
  detail: string
  instance: string

proc helpersClientProc() {.thread.} =
  helpersServer.waitUntilReady()

  block paramAndParamInt:
    template getUsers(id: string): string =
      bodyOf(exchange(helpersPort,
        "GET /users/" & id & " HTTP/1.1\r\nHost: localhost\r\n" &
        "Connection: close\r\n\r\n"))
    doAssert getUsers("42") == "42|dflt|42|true|42"
    doAssert getUsers("007") == "007|dflt|7|true|7"
    doAssert getUsers("-13") == "-13|dflt|-13|true|-13"
    doAssert getUsers("9223372036854775807") ==
      "9223372036854775807|dflt|9223372036854775807|true|9223372036854775807"
    doAssert getUsers("-9223372036854775808") ==
      "-9223372036854775808|dflt|-9223372036854775808|true|-9223372036854775808"
    # Overflow, garbage, spaces, plus sign, and bare minus all fail cleanly
    # and leave the out value untouched.
    doAssert getUsers("9223372036854775808") ==
      "9223372036854775808|dflt|-1|false|-999"
    doAssert getUsers("-9223372036854775809") ==
      "-9223372036854775809|dflt|-1|false|-999"
    doAssert getUsers("12x") == "12x|dflt|-1|false|-999"
    doAssert getUsers("%205") == " 5|dflt|-1|false|-999"
    doAssert getUsers("+5") == "+5|dflt|-1|false|-999"
    doAssert getUsers("-") == "-|dflt|-1|false|-999"

  block queryAndQueryInt:
    template getSearch(qs: string): string =
      bodyOf(exchange(helpersPort,
        "GET /search" & qs & " HTTP/1.1\r\nHost: localhost\r\n" &
        "Connection: close\r\n\r\n"))
    doAssert getSearch("?q=hello&n=42") == "hello|42|true|42"
    doAssert getSearch("") == "none|-1|false|-999"
    doAssert getSearch("?n=abc") == "none|-1|false|-999"
    doAssert getSearch("?n=12x") == "none|-1|false|-999"
    doAssert getSearch("?n=") == "none|-1|false|-999"
    doAssert getSearch("?n=%20") == "none|-1|false|-999"
    doAssert getSearch("?n=1e3") == "none|-1|false|-999"
    doAssert getSearch("?n=%2B1") == "none|-1|false|-999" # literal +1
    doAssert getSearch("?n=-9223372036854775808") ==
      "none|-9223372036854775808|true|-9223372036854775808"
    doAssert getSearch("?n=99999999999999999999") == "none|-1|false|-999"

  block bearerTokenParsing:
    template getAuth(headerLine: string): string =
      bodyOf(exchange(helpersPort,
        "GET /auth HTTP/1.1\r\nHost: localhost\r\n" & headerLine &
        "Connection: close\r\n\r\n"))
    doAssert getAuth("Authorization: Bearer abc.def-ghi_jkl~1+/=\r\n") ==
      "tok=abc.def-ghi_jkl~1+/="
    doAssert getAuth("Authorization: bearer tok123\r\n") == "tok=tok123"
    doAssert getAuth("Authorization: BEARER \t tok123 \t\r\n") == "tok=tok123"
    doAssert getAuth("Authorization: Basic dXNlcjpwYXNz\r\n") == "tok="
    doAssert getAuth("Authorization: Bearer\r\n") == "tok="
    doAssert getAuth("Authorization: Bearer \r\n") == "tok="
    doAssert getAuth("Authorization: Bearer a b\r\n") == "tok="
    doAssert getAuth("Authorization: Bearer abc,def\r\n") == "tok="
    doAssert getAuth("Authorization: Bearertok x\r\n") == "tok="
    doAssert getAuth("") == "tok="

  block noContent:
    let raw = exchange(helpersPort,
      "GET /nocontent HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert raw.startsWith("HTTP/1.1 204"), raw
    doAssert bodyOf(raw) == "", raw

  block problemDetails:
    let raw = exchange(helpersPort,
      "GET /problem HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert raw.startsWith("HTTP/1.1 403"), raw
    doAssert raw.contains("Content-Type: application/problem+json"), raw
    let doc = bodyOf(raw).fromJson(ProblemDoc)
    doAssert doc.`type` == "about:blank"
    doAssert doc.title == "Forbidden"
    doAssert doc.status == 403
    doAssert doc.detail == "No access to widget 7"
    doAssert doc.instance == "/widgets/7"

    let minimal = exchange(helpersPort,
      "GET /problem-min HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert minimal.startsWith("HTTP/1.1 404"), minimal
    let minBody = bodyOf(minimal)
    let minDoc = minBody.fromJson(ProblemDoc)
    doAssert minDoc.`type` == "about:blank" and minDoc.status == 404
    doAssert not minBody.contains("\"detail\""), minBody
    doAssert not minBody.contains("\"instance\""), minBody

  block problemEscaping:
    let raw = exchange(helpersPort,
      "GET /problem-escape HTTP/1.1\r\nHost: localhost\r\n" &
      "Connection: close\r\n\r\n")
    doAssert raw.startsWith("HTTP/1.1 400"), raw
    # Quotes, newlines, valid UTF-8 and invalid bytes must still parse as
    # RFC 8259; the invalid bytes arrive as U+FFFD.
    let doc = bodyOf(raw).fromJson(ProblemDoc)
    doAssert doc.title == "Bad \"quoted\" title"
    doAssert doc.status == 400
    doAssert doc.detail == "line one\nline two \xC3\xA9 \xEF\xBF\xBD\xEF\xBF\xBD end"

  echo "  typed helpers, bearerToken, respondProblem: ok"
  helpersServer.close()

var helpersClientThread: Thread[void]
createThread(helpersClientThread, helpersClientProc)
helpersServer.serve(helpersPort)
joinThread(helpersClientThread)
