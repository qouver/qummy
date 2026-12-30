## RFC 6455 4.2.2: the handshake names version 13 and nothing else. A server
## that does not support the offered version answers 426 with
## `Sec-WebSocket-Version: 13`, never 500. Version 13 still upgrades, and
## malformed handshakes answer 400.

import qummy, ./raw_ws
import std/base64, std/nativesockets

const port = Port(8106)

proc handler(request: Request) =
  if request.path == "/ws":
    # The test names the subprotocol the handler selects in X-Select.
    let selected = request.headers["X-Select"]
    if selected.len > 0:
      request.responseHeaders["Sec-WebSocket-Protocol"] = selected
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

proc version13UpgradeAcceptValueShape() =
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

proc noSelectedSubprotocolLeavesHandshake() =
  # RFC 6455 4.2.2 step 4: the handler selects a subprotocol through
  # request.responseHeaders; it must be one the client offered.
  # Guard: no selection leaves the 101 byte-identical, offered or not.
  var plainHead: string
  let socket = openTcpSocket(port)
  try:
    plainHead = socket.handshake()
    doAssert "Sec-WebSocket-Protocol" notin plainHead, repr(plainHead)
  finally:
    socket.close()
  let offered = openTcpSocket(port)
  try:
    let head = offered.handshake(
      extraHeaders = "Sec-WebSocket-Protocol: chat, superchat\r\n")
    doAssert head == plainHead, repr(head) & " != " & repr(plainHead)
    echo "  no selection: 101 unchanged"
  finally:
    offered.close()

proc offeredSubprotocolEchoedOn101() =
  let socket = openTcpSocket(port)
  try:
    let head = socket.handshake(extraHeaders =
      "Sec-WebSocket-Protocol: chat, superchat\r\nX-Select: superchat\r\n")
    doAssert head.startsWith("HTTP/1.1 101"), repr(head)
    doAssert "Sec-WebSocket-Protocol: superchat\r\n" in head, repr(head)
    echo "  offered subprotocol: echoed on the 101"
  finally:
    socket.close()

proc unofferedSubprotocolRefused() =
  let socket = openTcpSocket(port)
  try:
    let head = socket.handshake(extraHeaders =
      "Sec-WebSocket-Protocol: chat\r\nX-Select: mqtt\r\n")
    doAssert head.startsWith("HTTP/1.1 400"), repr(head)
    echo "  unoffered subprotocol: 400, no upgrade"
  finally:
    socket.close()

proc unsupportedVersionGets426() =
  let socket = openTcpSocket(port)
  try:
    let head = socket.handshake(version = "8")
    # RFC 6455 4.2.2: 426 Upgrade Required plus the version we do speak.
    doAssert head.startsWith("HTTP/1.1 426"), repr(head)
    doAssert "Sec-WebSocket-Version: 13" in head, repr(head)
    doAssert "Connection: close" in head, repr(head)
    echo "  version 8: 426 with Sec-WebSocket-Version: 13"
  finally:
    socket.close()

proc requesterProc() =
  server.waitUntilReady()

  version13UpgradeAcceptValueShape()

  noSelectedSubprotocolLeavesHandshake()

  offeredSubprotocolEchoedOn101()

  unofferedSubprotocolRefused()

  unsupportedVersionGets426()

  # AUD-SEC-09: non-GET method, HTTP/1.0, and non-16-byte Sec-WebSocket-Key
  # must answer 400 cleanly (never 101 or 500).
  for (label, wire) in [
    (
      "POST method",
      "POST /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n" &
      "Connection: Upgrade\r\nSec-WebSocket-Key: " & nonce() & "\r\n" &
      "Sec-WebSocket-Version: 13\r\n\r\n"
    ),
    (
      "HTTP/1.0 version",
      "GET /ws HTTP/1.0\r\nHost: localhost\r\nUpgrade: websocket\r\n" &
      "Connection: Upgrade\r\nSec-WebSocket-Key: " & nonce() & "\r\n" &
      "Sec-WebSocket-Version: 13\r\n\r\n"
    ),
    (
      "non-base64 key",
      "GET /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n" &
      "Connection: Upgrade\r\nSec-WebSocket-Key: notbase64\r\n" &
      "Sec-WebSocket-Version: 13\r\n\r\n"
    ),
    (
      "short base64 key (9 bytes)",
      "GET /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n" &
      "Connection: Upgrade\r\nSec-WebSocket-Key: " & base64.encode("too-short") & "\r\n" &
      "Sec-WebSocket-Version: 13\r\n\r\n"
    ),
    (
      "long base64 key (22 bytes)",
      "GET /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n" &
      "Connection: Upgrade\r\nSec-WebSocket-Key: " & base64.encode("qummy corpus handshake") & "\r\n" &
      "Sec-WebSocket-Version: 13\r\n\r\n"
    ),
    (
      "invalid base64 24-char key",
      "GET /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n" &
      "Connection: Upgrade\r\nSec-WebSocket-Key: !!!!!!!!!!!!!!!!!!!!!!!!\r\n" &
      "Sec-WebSocket-Version: 13\r\n\r\n"
    ),
  ]:
    let socket = openTcpSocket(port)
    try:
      socket.sendAll(wire)
      let head = socket.readUntil("\r\n\r\n")
      doAssert head.startsWith("HTTP/1.1 400"), label & ": " & repr(head)
      doAssert "Connection: close" in head, label & ": " & repr(head)
      echo "  ", label, ": 400, closed"
    finally:
      socket.close()

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
