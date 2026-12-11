## P1-06, P1-07, P1-08, P1-16, P2-01: chunk extension and trailer validation, HTTP/1.0 Host and
## Transfer-Encoding rejection, absolute-form authority over Host, 101 exempt from
## Connection: close, and 304/204/1xx carry no body.

import qummy, ./raw_ws
import std/[nativesockets, strutils]

const port = Port(8317)

proc handler(request: Request) {.gcsafe.} =
  case request.path
  of "/echo":
    request.respond(200, body = request.body)
  of "/304-empty":
    request.respond(304)
  of "/304-body":
    request.respond(304, body = repeat('A', 4096))
  of "/304-explicit-cl":
    var h: HttpHeaders
    h["Content-Length"] = "42"
    request.respond(304, h)
  of "/204-body":
    request.respond(204, body = "must-not-appear")
  of "/ws":
    discard request.upgradeToWebSocket()
  of "/host":
    request.respond(200, body = request.headers["Host"])
  else:
    request.respond(200, body = "ok")

proc wsHandler(
  websocket: WebSocket,
  event: WebSocketEvent,
  message: Message
) {.gcsafe.} =
  if event == MessageEvent:
    websocket.send("echo:" & message.data)

let server = newServer(handler, wsHandler)
var serveThread: Thread[void]

proc serveProc() {.thread.} =
  server.serve(port)

createThread(serveThread, serveProc)
server.waitUntilReady()

try:
  proc postChunked(body: string): string =
    exchange(port,
      "POST /echo HTTP/1.1\r\n" &
      "Host: localhost\r\n" &
      "Transfer-Encoding: chunked\r\n" &
      "Connection: close\r\n\r\n" &
      body
    )

  # 1. P1-06: chunk extension CTL / bare LF / bare CR rejected.
  for (label, wire) in [
    ("bare LF in last-chunk ext", "0;a=\n\r\n\r\n"),
    ("bare CR in last-chunk ext", "0;a=\r\r\n\r\n"),
    ("NUL in chunk ext", "5;a=\0b\r\nhello\r\n0\r\n\r\n"),
    ("DEL in chunk ext", "5;a=\x7Fb\r\nhello\r\n0\r\n\r\n"),
    ("bare LF in data-chunk ext", "5;a=\nb\r\nhello\r\n0\r\n\r\n"),
  ]:
    let resp = postChunked(wire)
    doAssert resp.len == 0, label & ": " & repr(resp)
  # Legal HTAB in chunk extension still accepted.
  let okExt = postChunked("5;a=1\tb=2\r\nhello\r\n0\r\n\r\n")
  doAssert okExt.startsWith("HTTP/1.1 200") and bodyOf(okExt) == "hello", repr(okExt)
  echo "  chunk-ext bare LF/CR/CTL rejected, HTAB accepted: ok"

  # 2. P1-06: trailer lines must have valid tchar+ ':' field-name (no obs-fold / smuggled lines).
  for (label, trailer) in [
    ("colon-less line", "GET /smuggled HTTP/1.1"),
    ("obs-fold leading SP", " X-Fold: 1"),
    ("obs-fold leading HTAB", "\tX-Fold: 1"),
    ("space before colon", "X-Bad : 1"),
    ("empty field name", ": value"),
  ]:
    let resp = postChunked("5\r\nhello\r\n0\r\n" & trailer & "\r\n\r\n")
    doAssert resp.len == 0, label & ": " & repr(resp)
  let okTrailer = postChunked("5\r\nhello\r\n0\r\nX-Check: ok\r\n\r\n")
  doAssert okTrailer.startsWith("HTTP/1.1 200") and bodyOf(okTrailer) == "hello", repr(okTrailer)
  echo "  trailer syntax validation: ok"

  # 3. P1-07: HTTP/1.0 duplicate Host & malformed Host rejected; 0 or 1 valid Host allowed.
  block:
    let dup = exchange(port,
      "GET / HTTP/1.0\r\nHost: a\r\nHost: b\r\nConnection: close\r\n\r\n"
    )
    doAssert dup.startsWith("HTTP/1.1 400"), repr(dup)
    let bad = exchange(port,
      "GET / HTTP/1.0\r\nHost: bad host\r\nConnection: close\r\n\r\n"
    )
    doAssert bad.startsWith("HTTP/1.1 400"), repr(bad)
    let noHost = exchange(port, "GET / HTTP/1.0\r\nConnection: close\r\n\r\n")
    doAssert noHost.startsWith("HTTP/1.1 200"), repr(noHost)
    let oneHost = exchange(port, "GET / HTTP/1.0\r\nHost: example.com\r\nConnection: close\r\n\r\n")
    doAssert oneHost.startsWith("HTTP/1.1 200"), repr(oneHost)
  echo "  HTTP/1.0 Host validation: ok"

  # 3b. An absolute-form target's authority replaces Host.
  block:
    let absolute = exchange(port,
      "GET http://a.example/host HTTP/1.1\r\nHost: b.example\r\nConnection: close\r\n\r\n"
    )
    doAssert absolute.startsWith("HTTP/1.1 200") and bodyOf(absolute) == "a.example",
      repr(absolute)
    let userinfo = exchange(port,
      "GET http://u@a.example/host HTTP/1.1\r\nHost: a.example\r\nConnection: close\r\n\r\n"
    )
    doAssert userinfo.startsWith("HTTP/1.1 400"), repr(userinfo)
  echo "  absolute-form authority overrides Host: ok"

  # 4. P1-08: Transfer-Encoding on HTTP/1.0 rejected with 400.
  block:
    let te10 = exchange(port,
      "POST /echo HTTP/1.0\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"
    )
    doAssert te10.startsWith("HTTP/1.1 400"), repr(te10)
  echo "  HTTP/1.0 Transfer-Encoding rejected (400): ok"

  # 5. P2-01: 304 and 204 omit auto Content-Length and suppress body/compression.
  block:
    let r304 = exchange(port,
      "GET /304-empty HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
    )
    doAssert r304.startsWith("HTTP/1.1 304"), repr(r304)
    doAssert "Content-Length:" notin r304, repr(r304)
    doAssert bodyOf(r304) == "", repr(r304)

    let r304b = exchange(port,
      "GET /304-body HTTP/1.1\r\nHost: localhost\r\nAccept-Encoding: gzip\r\nConnection: close\r\n\r\n"
    )
    doAssert r304b.startsWith("HTTP/1.1 304"), repr(r304b)
    doAssert "Content-Length:" notin r304b, repr(r304b)
    doAssert "Content-Encoding:" notin r304b, repr(r304b)
    doAssert bodyOf(r304b) == "", repr(r304b)

    let r304cl = exchange(port,
      "GET /304-explicit-cl HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
    )
    doAssert r304cl.startsWith("HTTP/1.1 304"), repr(r304cl)
    doAssert "Content-Length: 42" in r304cl, repr(r304cl)
    doAssert bodyOf(r304cl) == "", repr(r304cl)

    let r204 = exchange(port,
      "GET /204-body HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
    )
    doAssert r204.startsWith("HTTP/1.1 204"), repr(r204)
    doAssert "Content-Length:" notin r204, repr(r204)
    doAssert bodyOf(r204) == "", repr(r204)
  echo "  304/204 no auto Content-Length & body suppressed: ok"

  # 6. P1-16: 101 Switching Protocols with `Connection: Upgrade, close` keeps Upgrade & stays open.
  block:
    let sock = openTcpSocket(port)
    defer: sock.close()
    sock.sendAll(
      "GET /ws HTTP/1.1\r\n" &
      "Host: localhost\r\n" &
      "Connection: Upgrade, close\r\n" &
      "Upgrade: websocket\r\n" &
      "Sec-WebSocket-Key: " & nonce() & "\r\n" &
      "Sec-WebSocket-Version: 13\r\n\r\n"
    )
    let head = sock.readUntil("\r\n\r\n")
    doAssert head.startsWith("HTTP/1.1 101"), repr(head)
    doAssert "Connection: Upgrade" in head, repr(head)
    doAssert "Connection: close" notin head, repr(head)
    sock.sendAll(clientFrame(0x1, "alive"))
    let raw = sock.recvFor(300)
    let got = frames(raw)
    doAssert got.len >= 1 and got[0].opcode == 0x1 and got[0].payload == "echo:alive",
      "WebSocket dropped after 101 with Connection: Upgrade, close: " & repr(got)
  echo "  101 with Connection: Upgrade, close stays upgraded: ok"
finally:
  server.close()
  joinThread(serveThread)
echo "Done"
