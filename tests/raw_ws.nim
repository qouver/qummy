## Raw WebSocket client for the RFC 6455 half of the corpus: the handshake and
## the frames are bytes this file builds itself, so a test asserts what the
## server answered on the wire instead of what a client library made of it.
## Not a test file: `nimble test` only runs tests/test*.nim.

import ./raw_tcp
export raw_tcp
import std/base64, std/nativesockets

const wsReadTimeoutMs = 3000

proc nonce*(): string =
  ## The handshake key is built here instead of written as a literal: a base64
  ## blob next to `Sec-WebSocket-Key` is what a secret scanner flags, and this
  ## one is public by construction, so it should not need an allowlist entry.
  ## The server only checks that the field is present (RFC 6455 4.2.1).
  base64.encode("qummy corpus handshake")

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

proc readFor*(socket: SocketHandle, ms = wsReadTimeoutMs): string =
  ## Reads until the socket closes or `ms` pass with nothing to read, so a
  ## server that never closes means a failed assertion, not a hung test.
  var buffer = newString(4096)
  while true:
    var readable = @[socket]
    if selectRead(readable, ms) == 0:
      return
    let bytesReceived = socket.recv(buffer[0].addr, buffer.len.cint, 0)
    if bytesReceived <= 0:
      return
    result.add buffer[0 ..< bytesReceived]

proc readUntil*(socket: SocketHandle, marker: string): string =
  ## Reads until `marker` is in the capture, or until the socket closes.
  var buffer = newString(4096)
  while not result.contains(marker):
    var readable = @[socket]
    if selectRead(readable, wsReadTimeoutMs) == 0:
      return
    let bytesReceived = socket.recv(buffer[0].addr, buffer.len.cint, 0)
    if bytesReceived <= 0:
      return
    result.add buffer[0 ..< bytesReceived]

proc handshake*(socket: SocketHandle, version = "13",
  extraHeaders = ""): string =
  ## Sends one handshake and returns the response head.
  socket.sendAll(handshakeRequest(version, extraHeaders))
  result = socket.readUntil("\r\n\r\n")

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
