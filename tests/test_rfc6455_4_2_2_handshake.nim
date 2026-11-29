## RFC 6455 4.2.2: the handshake names version 13 and nothing else. A server
## that does not support the offered version answers 426 with
## `Sec-WebSocket-Version: 13`; a version 8 handshake is the shape every
## pre-2012 client and some scanners still send.
##
## The reject half is a known red: row correctness 6 (segment 5) owns the 426,
## today the raise from upgradeToWebSocket becomes a 500. The accept half is a
## guard that the upgrade itself keeps working.

import qummy, ./raw_ws, ./corpus
import std/nativesockets

const port = Port(8106)

proc handler(request: Request) =
  if request.path == "/ws":
    discard request.upgradeToWebSocket()
    return
  request.respond(200)

proc websocketHandler(
  websocket: qummy.WebSocket,
  event: WebSocketEvent,
  message: qummy.Message
) =
  discard

let server = newServer(handler, websocketHandler)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  block:
    # Guard: version 13 upgrades and gets the RFC 6455 accept value shape.
    let socket = openTcpSocket(port)
    try:
      let head = socket.handshake()
      doAssert head.startsWith("HTTP/1.1 101"), repr(head)
      doAssert "Upgrade: websocket" in head, repr(head)
      doAssert "Sec-WebSocket-Accept: " in head, repr(head)
      echo "  version 13: 101 with Upgrade and Sec-WebSocket-Accept"
    finally:
      socket.close()

  block:
    let socket = openTcpSocket(port)
    try:
      let head = socket.handshake(version = "8")
      # RFC 6455 4.2.2: 426 Upgrade Required plus the version we do speak.
      xfail("a version 8 handshake is answered 500 instead of 426",
        "correctness 6 (segment 5)",
        not (head.startsWith("HTTP/1.1 426") and
          "Sec-WebSocket-Version: 13" in head))
      if head.startsWith("HTTP/1.1 500"):
        echo "    version 8 answered ", repr(head.splitLines()[0])
    finally:
      socket.close()

  summarize()
  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
