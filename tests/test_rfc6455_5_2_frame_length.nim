## RFC 6455 5.2: 7-bit, 7+16 and 7+64 bit payload lengths parse correctly; a set bit 63
## or a length over the cap is rejected before any buffer growth, and a
## fragmented message never grows its buffer past the cap.

import qummy, ./raw_ws
import std/atomics, std/nativesockets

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
    # decoded instead of only that the connection is still open. A buffer
    # whose capacity passed the cap is reported instead.
    if message.data.capacity > maxMessageLen:
      websocket.send("capacity " & $message.data.capacity)
    else:
      websocket.send($message.data.len)

var cfg = defaultServerConfig()
cfg.maxMessageLen = maxMessageLen
let server = newServer(handler, websocketHandler, config = cfg)

var requesterThread: Thread[void]

proc decodedLength(socket: SocketHandle): string =
  ## The payload of the first server frame after the handshake.
  let bytes = socket.recvFor()
  let parsed = frames(bytes)
  if parsed.len == 0:
    return ""
  parsed[0].payload

proc sevenBitLengthGuard() =
  # Guard: the 7-bit length.
  let socket = openWebSocket(port)
  try:
    socket.sendAll(clientFrame(0x1, "hello"))
    let got = socket.decodedLength()
    doAssert got == "5", repr(got)
    echo "  7-bit length 5: decoded 5"
  finally:
    socket.close()

proc sixteenBitLengthGuard() =
  # Guard: the 16-bit length.
  let socket = openWebSocket(port)
  try:
    socket.sendAll(clientFrame(0x1, newString(300)))
    let got = socket.decodedLength()
    doAssert got == "300", repr(got)
    echo "  16-bit length 300: decoded 300"
  finally:
    socket.close()

proc sixtyFourBitLegalLengthAccepted() =
  # Guard: the 64-bit field with a legal value, the normal large frame.
  let socket = openWebSocket(port)
  try:
    socket.sendAll(clientFrame(0x2, newString(maxMessageLen)))
    let got = socket.decodedLength()
    doAssert got == $maxMessageLen, repr(got)
    echo "  64-bit length ", maxMessageLen, ": decoded ", maxMessageLen
  finally:
    socket.close()

proc fragmentsAtCapBoundary() =
  # Fragments [cap-1, 1]: doubling the buffer used to commit 2x the cap.
  let socket = openWebSocket(port)
  try:
    socket.sendAll(clientFrame(0x2, newString(maxMessageLen - 1), fin = false))
    socket.sendAll(clientFrame(0x0, "x"))
    let got = socket.decodedLength()
    doAssert got == $maxMessageLen, repr(got)
    echo "  fragments [cap-1, 1]: decoded ", maxMessageLen, " within the cap"
  finally:
    socket.close()

proc pastCapClosesBeforePayload() =
  # Guard: past the cap the connection closes before the payload is read.
  let socket = openWebSocket(port)
  try:
    socket.sendAll(clientFrameDeclaring(0x2,
      0x0000_0000_0001_0001'u64, newString(maxMessageLen + 1)))
    let got = socket.decodedLength()
    doAssert got == "", repr(got)
    doAssert socket.closedWithin(3000), "connection stayed open past the cap"
    echo "  length past the cap: no message, connection closed"
  finally:
    socket.close()

proc bit63LengthRefused() =
  # Bit 63 set is illegal whatever the low bits say: a length is a 63-bit
  # unsigned, and reading it as one is what stops the low bits from deciding.
  let before = messageEvents.load(moRelaxed)
  let socket = openWebSocket(port)
  try:
    socket.sendAll(clientFrameDeclaring(0x1,
      0x8000_0000_0000_0005'u64, "hello"))
    doAssert socket.decodedLength() == "", "bit 63 was decoded as a length"
    doAssert socket.closedWithin(3000), "connection stayed open after bit 63"
    doAssert messageEvents.load(moRelaxed) == before,
      "a message with bit 63 set reached the handler"
    echo "  length with bit 63 set: connection closed, no handler event"
  finally:
    socket.close()

proc lengthAboveThirtyTwoBitsRefused() =
  # 2^32 + 5: the low 32 bits say 5, so a 32-bit read consumes the rest of
  # the declared payload as frames of its own. The whole 64 bits is the
  # length, and it is past the cap.
  let before = messageEvents.load(moRelaxed)
  let socket = openWebSocket(port)
  try:
    socket.sendAll(clientFrameDeclaring(0x1,
      0x0000_0001_0000_0005'u64, "hello"))
    doAssert socket.decodedLength() == "", "a 64-bit length was read as 5"
    doAssert socket.closedWithin(3000),
      "connection stayed open after a 64-bit length"
    doAssert messageEvents.load(moRelaxed) == before,
      "a message declaring 2^32+5 reached the handler"
    echo "  length 2^32+5: connection closed, no handler event"
  finally:
    socket.close()

proc requesterProc() =
  server.waitUntilReady()

  sevenBitLengthGuard()

  sixteenBitLengthGuard()

  sixtyFourBitLegalLengthAccepted()

  fragmentsAtCapBoundary()

  pastCapClosesBeforePayload()

  bit63LengthRefused()

  lengthAboveThirtyTwoBitsRefused()

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
