## RFC 6455 5.2: the payload length is a 7-bit field, 7+16 bits when it is 126,
## and 7+64 bits when it is 127. Bit 63 of the 64-bit field MUST be 0, and the
## length must not exceed what the server accepts. A parser that reads only the
## low 32 bits consumes the wrong number of bytes and serves the rest of the
## declared payload as frames of its own: CVE-2026-27889 (NATS),
## CVE-2026-43678 (swift-nio).
##
## The two bad-length cases are a known red owned by security 2 (segment 5). The
## 7-bit, 16-bit, 64-bit and over-the-cap cases are guards.

import qummy, ./raw_ws, ./corpus
import std/nativesockets

const
  port = Port(8107)
  maxMessageLen = 64 * 1024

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
  if event == MessageEvent:
    # Echo the decoded length, so a case asserts what the server actually
    # decoded instead of only that the connection is still open.
    websocket.send($message.data.len)

let server = newServer(handler, websocketHandler, maxMessageLen = maxMessageLen)

var requesterThread: Thread[void]

proc openWebSocket(): SocketHandle =
  result = openTcpSocket(port)
  discard result.handshake()

proc decodedLength(socket: SocketHandle): string =
  ## The payload of the first server frame after the handshake.
  let bytes = socket.readFor()
  let parsed = frames(bytes)
  if parsed.len == 0:
    return ""
  parsed[0].payload

proc requesterProc() =
  server.waitUntilReady()

  block:
    # Guard: the 7-bit length.
    let socket = openWebSocket()
    try:
      socket.sendAll(clientFrame(0x1, "hello"))
      doAssert socket.decodedLength() == "5", repr(socket.decodedLength())
      echo "  7-bit length 5: decoded 5"
    finally:
      socket.close()

  block:
    # Guard: the 16-bit length.
    let socket = openWebSocket()
    try:
      socket.sendAll(clientFrame(0x1, newString(300)))
      doAssert socket.decodedLength() == "300", repr(socket.decodedLength())
      echo "  16-bit length 300: decoded 300"
    finally:
      socket.close()

  block:
    # Guard: the 64-bit field with a legal value, the normal large frame.
    let socket = openWebSocket()
    try:
      socket.sendAll(clientFrame(0x2, newString(maxMessageLen)))
      doAssert socket.decodedLength() == $maxMessageLen,
        repr(socket.decodedLength())
      echo "  64-bit length ", maxMessageLen, ": decoded ", maxMessageLen
    finally:
      socket.close()

  block:
    # Guard: past the cap the connection closes before the payload is read.
    let socket = openWebSocket()
    try:
      socket.sendAll(clientFrameDeclaring(0x2,
        0x0000_0000_0001_0001'u64, newString(maxMessageLen + 1)))
      doAssert socket.decodedLength() == "", repr(socket.decodedLength())
      echo "  length past the cap: no message, connection closed"
    finally:
      socket.close()

  block:
    # Bit 63 set is illegal whatever the low bits say.
    let socket = openWebSocket()
    try:
      socket.sendAll(clientFrameDeclaring(0x1,
        0x8000_0000_0000_0005'u64, "hello"))
      let answered = socket.decodedLength()
      xfail("a frame with bit 63 set is decoded as length 5",
        "security 2 (segment 5)",
        answered.len > 0)
    finally:
      socket.close()

  block:
    # 2^32 + 5: the low 32 bits say 5, so the declared payload is re-read.
    let socket = openWebSocket()
    try:
      socket.sendAll(clientFrameDeclaring(0x1,
        0x0000_0001_0000_0005'u64, "hello"))
      let answered = socket.decodedLength()
      xfail("a frame declaring 2^32+5 is decoded as length 5",
        "security 2 (segment 5)",
        answered.len > 0)
    finally:
      socket.close()

  summarize()
  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
