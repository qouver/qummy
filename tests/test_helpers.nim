## Response helpers and SSE framing. The SSE bytes are asserted literally:
## EventSource parses `data:` per line and a frame that is not separated by a
## blank line is silently dropped by the browser.

import qummy, qummy/helpers, ./raw_tcp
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
