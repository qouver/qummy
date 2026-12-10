## RFC 6455 5.2: the payload length is a 7-bit field, 7+16 bits when it is 126,
## and 7+64 bits when it is 127. Bit 63 of the 64-bit field MUST be 0, and the
## length must not exceed what the server accepts. A parser that reads only the
## low 32 bits consumes the wrong number of bytes and serves the rest of the
## declared payload as frames of its own: CVE-2026-27889 (NATS),
## CVE-2026-43678 (swift-nio).
##
## The 7-bit, 16-bit, 64-bit and over-the-cap cases are guards; the two bad
## lengths are rejected before any buffer growth.

import qummy, ./raw_ws
import std/atomics, std/monotimes, std/nativesockets, std/os

const
  port = Port(8107)
  maxMessageLen = 64 * 1024

var messageEvents: Atomic[int]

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
    discard messageEvents.fetchAdd(1, moRelaxed)
    # Echo the decoded length, so a case asserts what the server actually
    # decoded instead of only that the connection is still open.
    websocket.send($message.data.len)

let server = newServer(handler, websocketHandler, config = serverConfig(maxMessageLen = maxMessageLen))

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

proc closedWithin(socket: SocketHandle, ms: int): bool =
  ## True when the server closes the connection within `ms`.
  let deadline = getMonoTime().ticks + int64(ms) * 1_000_000
  var buffer = newString(64)
  while getMonoTime().ticks < deadline:
    var readable = @[socket]
    if selectRead(readable, 50) > 0:
      let bytesReceived = socket.recv(buffer[0].addr, buffer.len.cint, 0)
      if bytesReceived <= 0:
        return true

proc requesterProc() =
  server.waitUntilReady()

  block:
    # Guard: the 7-bit length.
    let socket = openWebSocket()
    try:
      socket.sendAll(clientFrame(0x1, "hello"))
      let got = socket.decodedLength()
      doAssert got == "5", repr(got)
      echo "  7-bit length 5: decoded 5"
    finally:
      socket.close()

  block:
    # Guard: the 16-bit length.
    let socket = openWebSocket()
    try:
      socket.sendAll(clientFrame(0x1, newString(300)))
      let got = socket.decodedLength()
      doAssert got == "300", repr(got)
      echo "  16-bit length 300: decoded 300"
    finally:
      socket.close()

  block:
    # Guard: the 64-bit field with a legal value, the normal large frame.
    let socket = openWebSocket()
    try:
      socket.sendAll(clientFrame(0x2, newString(maxMessageLen)))
      let got = socket.decodedLength()
      doAssert got == $maxMessageLen, repr(got)
      echo "  64-bit length ", maxMessageLen, ": decoded ", maxMessageLen
    finally:
      socket.close()

  block:
    # Guard: past the cap the connection closes before the payload is read.
    let socket = openWebSocket()
    try:
      socket.sendAll(clientFrameDeclaring(0x2,
        0x0000_0000_0001_0001'u64, newString(maxMessageLen + 1)))
      let got = socket.decodedLength()
      doAssert got == "", repr(got)
      doAssert socket.closedWithin(3000), "connection stayed open past the cap"
      echo "  length past the cap: no message, connection closed"
    finally:
      socket.close()

  block:
    # Bit 63 set is illegal whatever the low bits say: a length is a 63-bit
    # unsigned, and reading it as one is what stops the low bits from deciding.
    let before = messageEvents.load(moRelaxed)
    let socket = openWebSocket()
    try:
      socket.sendAll(clientFrameDeclaring(0x1,
        0x8000_0000_0000_0005'u64, "hello"))
      doAssert socket.decodedLength() == "", "bit 63 was decoded as a length"
      doAssert socket.closedWithin(3000), "connection stayed open after bit 63"
      sleep(50)
      doAssert messageEvents.load(moRelaxed) == before,
        "a message with bit 63 set reached the handler"
      echo "  length with bit 63 set: connection closed, no handler event"
    finally:
      socket.close()

  block:
    # 2^32 + 5: the low 32 bits say 5, so a 32-bit read consumes the rest of
    # the declared payload as frames of its own. The whole 64 bits is the
    # length, and it is past the cap.
    let before = messageEvents.load(moRelaxed)
    let socket = openWebSocket()
    try:
      socket.sendAll(clientFrameDeclaring(0x1,
        0x0000_0001_0000_0005'u64, "hello"))
      doAssert socket.decodedLength() == "", "a 64-bit length was read as 5"
      doAssert socket.closedWithin(3000),
        "connection stayed open after a 64-bit length"
      sleep(50)
      doAssert messageEvents.load(moRelaxed) == before,
        "a message declaring 2^32+5 reached the handler"
      echo "  length 2^32+5: connection closed, no handler event"
    finally:
      socket.close()

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
