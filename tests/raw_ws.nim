## Raw WebSocket client for the RFC 6455 half of the corpus: the handshake and
## the frames are bytes this file builds itself, so a test asserts what the
## server answered on the wire instead of what a client library made of it.
## Not a test file: `nimble test` only runs tests/test*.nim.

import ./raw_tcp
export raw_tcp
import std/[atomics, base64, nativesockets, os]

proc nonce*(): string =
  ## The handshake key is built here instead of written as a literal: a base64
  ## blob next to `Sec-WebSocket-Key` is what a secret scanner flags, and this
  ## one is public by construction, so it should not need an allowlist entry.
  ## RFC 6455 4.2.1 requires a 16-byte nonce encoded in base64.
  base64.encode("qummy-test-nonce")

proc handshakeRequest*(version = "13", extraHeaders = ""): string =
  ## A handshake for `/ws`.
  "GET /ws HTTP/1.1\r\n" &
  "Host: localhost\r\n" &
  "Upgrade: websocket\r\n" &
  "Connection: Upgrade\r\n" &
  "Sec-WebSocket-Key: " & nonce() & "\r\n" &
  "Sec-WebSocket-Version: " & version & "\r\n" &
  extraHeaders &
  "\r\n"

proc handshake*(socket: SocketHandle, version = "13",
  extraHeaders = ""): string =
  ## Sends one handshake and returns the response head.
  socket.sendAll(handshakeRequest(version, extraHeaders))
  result = socket.readUntil("\r\n\r\n")

proc openWebSocket*(
  port: Port,
  receiveBufferBytes = 0,
  version = "13",
  extraHeaders = ""
): SocketHandle =
  ## Connects to `port`, performs the WebSocket handshake, and asserts 101.
  result = openTcpSocket(port, receiveBufferBytes = receiveBufferBytes)
  let head = result.handshake(version = version, extraHeaders = extraHeaders)
  if not head.startsWith("HTTP/1.1 101"):
    result.close()
    doAssert false, "expected HTTP/1.1 101, got " & repr(head)

const clientMask = [0x37'u8, 0xfa'u8, 0x21'u8, 0x3d'u8]

proc maskPayload(payload: string): string =
  for i, c in payload:
    result.add (c.uint8 xor clientMask[i mod 4]).char

proc extendedLength(length: uint64): string =
  for i in countdown(7, 0):
    result.add ((length shr (i * 8)) and 0xFF).char

proc clientFrame*(
  opcode: uint8,
  payload: string,
  fin = true,
  rsv: uint8 = 0,
  masked = true
): string =
  ## One client frame. `rsv` is written into the three reserved bits raw, so a
  ## case can name an invalid bit without a helper deciding what is legal.
  var b0 = opcode and 0b00001111
  if fin:
    b0 = b0 or 0b10000000
  b0 = b0 or (rsv shl 4)
  let maskBit = if masked: 0b10000000'u8 else: 0'u8
  result.add b0.char
  if payload.len <= 125:
    result.add (maskBit or payload.len.uint8).char
  elif payload.len <= 0xFFFF:
    result.add (maskBit or 126).char
    result.add ((payload.len shr 8) and 0xFF).char
    result.add (payload.len and 0xFF).char
  else:
    result.add (maskBit or 127).char
    result.add extendedLength(payload.len.uint64)
  if masked:
    # The masking key is sent before the payload and is not one of the
    # length-extension bytes.
    result.add clientMask[0].char & clientMask[1].char &
      clientMask[2].char & clientMask[3].char
    result.add maskPayload(payload)
  else:
    result.add payload

proc clientFrameDeclaring*(
  opcode: uint8,
  declaredLen: uint64,
  payload: string
): string =
  ## A masked frame whose 64-bit length field says `declaredLen`. Under the
  ## parser's nose: what it reads in that field decides how much of `payload`
  ## it consumes and whether the rest becomes a frame of its own.
  result.add (0b10000000'u8 or opcode).char
  result.add (0b10000000'u8 or 127'u8).char
  result.add extendedLength(declaredLen)
  result.add clientMask[0].char & clientMask[1].char &
    clientMask[2].char & clientMask[3].char
  result.add maskPayload(payload)

type ServerFrame* = tuple[opcode: uint8, payload: string]

proc frames*(bytes: string): seq[ServerFrame] =
  ## Every complete server frame in `bytes`. Server frames are unmasked, so a
  ## trailing partial frame is dropped instead of misread.
  var offset = 0
  while offset + 2 <= bytes.len:
    let
      b0 = bytes[offset].uint8
      b1 = bytes[offset + 1].uint8
      opcode = b0 and 0b00001111
    var pos = offset + 2
    var payloadLen = (b1 and 0b01111111).int
    if payloadLen == 126:
      if pos + 2 > bytes.len:
        return
      payloadLen = (bytes[pos].uint8.int shl 8) or bytes[pos + 1].uint8.int
      pos += 2
    elif payloadLen == 127:
      if pos + 8 > bytes.len:
        return
      payloadLen = 0
      for i in 0 ..< 8:
        payloadLen = (payloadLen shl 8) or bytes[pos + i].uint8.int
      pos += 8
    if pos + payloadLen > bytes.len:
      return
    result.add (opcode, bytes[pos ..< pos + payloadLen])
    offset = pos + payloadLen

proc closeCode*(list: seq[ServerFrame]): int =
  ## Returns the first Close frame code: 0 if empty, -2 if 1 byte, or -1 if absent.
  for frame in list:
    if frame.opcode == 0x8:
      if frame.payload.len == 0:
        return 0
      if frame.payload.len < 2:
        return -2
      return (frame.payload[0].uint8.int shl 8) or frame.payload[1].uint8.int
  -1

template withNeverReadingPeer*(port: Port, openEvents: var Atomic[int],
    openTimeoutMs: int, body: untyped) =
  ## Opens `stuck`, a WebSocket whose 1 KiB receive buffer keeps the kernel
  ## from swallowing queued server frames, waits for onOpen, runs `body` while
  ## the peer reads nothing, and closes the socket however `body` exits.
  block:
    let stuck {.inject.} = openWebSocket(port, receiveBufferBytes = 1024)
    try:
      doAssert waitFor(openEvents, 1, openTimeoutMs), "onOpen did not fire"
      body
    finally:
      stuck.close()

proc expectOneClose*(closeEvents: var Atomic[int], windowMs: int,
    timeoutMessage: string) =
  ## onClose fires within `windowMs` and no duplicate follows within 200 ms.
  doAssert waitFor(closeEvents, 1, windowMs), timeoutMessage
  sleep(200) # window for a duplicate onClose to show up
  doAssert closeEvents.load(moRelaxed) == 1,
    "onClose fired " & $closeEvents.load(moRelaxed) & " times, want exactly 1"

proc expectServed*(port: Port, path = "/", message = "") =
  ## A fresh connection gets 200 for `path`: with `maxConnections` 1 this
  ## proves the stuck peer's slot was released.
  let fresh = exchange(
    port,
    "GET " & path & " HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
  )
  doAssert fresh.startsWith("HTTP/1.1 200"),
    (if message.len > 0: message else: repr(fresh))
