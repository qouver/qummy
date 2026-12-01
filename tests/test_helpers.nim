## Response helpers and SSE framing. The SSE bytes are asserted literally:
## EventSource parses `data:` per line and a frame that is not separated by a
## blank line is silently dropped by the browser.

import qummy, qummy/helpers, ./raw_tcp
import std/[atomics, strutils]

const port = Port(8145)

var sseSent {.global.}: Atomic[bool]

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
  of "/sse":
    var stream = request.startSse()
    doAssert stream.isOpen()
    doAssert stream.sendEvent("line one\nline two", event = "update", id = "7", retryMs = 1500)
    doAssert stream.sendComment()
    doAssert stream.sendEvent("bye")
    stream.finish()
    doAssert not stream.isOpen()
    # A closed stream refuses further events: the broadcaster stops.
    doAssert not stream.sendEvent("ignored")
    doAssert not stream.sendComment("ignored")
    sseSent.store(true)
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
    doAssert raw.contains("data: bye\n\n"), raw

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
