## AUD-PERF-07: verifies 64-bit word XOR WebSocket payload unmasking across
## all payload lengths 0..32 and 1024 (including unaligned buffer offsets) plus
## an end-to-end WebSocket echo check.

import qummy, qummy/private/internal, ./raw_ws
import std/nativesockets

const
  port = Port(8308)
  masks = [
    [0x00'u8, 0x00'u8, 0x00'u8, 0x00'u8],
    [0x37'u8, 0xFA'u8, 0x21'u8, 0x3D'u8],
    [0xFF'u8, 0x80'u8, 0x01'u8, 0x7F'u8],
    [0xDE'u8, 0xAD'u8, 0xBE'u8, 0xEF'u8]
  ]

proc makePayload(n: int): string =
  result = newString(n)
  for i in 0 ..< n:
    result[i] = char((i * 31 + 17) and 0xFF)

proc maskNaive(s: string, mask: array[4, uint8]): string =
  result = newString(s.len)
  for i in 0 ..< s.len:
    result[i] = (s[i].uint8 xor mask[i mod 4]).char

block:
  var lengths: seq[int]
  for n in 0 .. 32:
    lengths.add n
  lengths.add 1024

  for mask in masks:
    for n in lengths:
      let plain = makePayload(n)
      let masked = maskNaive(plain, mask)

      # Test direct buffer (offset 0) and unaligned offsets 1..7 inside a larger buffer.
      for offset in 0 .. 7:
        var buf = newString(offset + n + 3)
        for i in 0 ..< buf.len:
          buf[i] = '\xAA'
        for i in 0 ..< n:
          buf[offset + i] = masked[i]

        if n > 0:
          unmaskPayload(buf.toOpenArray(offset, offset + n - 1), mask)
        else:
          var empty = ""
          unmaskPayload(empty, mask)

        # Verify payload unmasked identically and surrounding sentinel bytes untouched.
        for i in 0 ..< offset:
          doAssert buf[i] == '\xAA'
        for i in 0 ..< n:
          doAssert buf[offset + i] == plain[i],
            "mismatch at len=" & $n & " offset=" & $offset & " i=" & $i
        for i in offset + n ..< buf.len:
          doAssert buf[i] == '\xAA'

  echo "  unmaskPayload unit check: lengths 0..32 and 1024 x 8 offsets x 4 masks PASS"

# End-to-end WebSocket echo across lengths 0..32 and 1024.
proc handler(request: Request) {.gcsafe.} =
  discard request.upgradeToWebSocket()

proc wsHandler(ws: WebSocket, event: WebSocketEvent, message: Message) {.gcsafe.} =
  if event == MessageEvent:
    ws.send(message.data, message.kind)

var cfg = defaultServerConfig()
cfg.workerThreads = 2
let server = newServer(handler, wsHandler, config = cfg)
var requesterThread: Thread[void]

proc requesterProc() {.thread.} =
  server.waitUntilReady()
  let sock = openTcpSocket(port)
  defer:
    sock.close()
    server.close()

  let head = sock.handshake()
  doAssert head.startsWith("HTTP/1.1 101"), repr(head)

  var lengths: seq[int]
  for n in 0 .. 32:
    lengths.add n
  lengths.add 1024

  var wire: string
  for n in lengths:
    let payload = makePayload(n)
    sock.sendAll(clientFrame(0x2, payload))
    var expected = frames(wire)
    while expected.len == 0:
      var buf = newString(4096)
      var readable = @[sock]
      doAssert selectRead(readable, 3000) > 0, "timeout waiting for echo len=" & $n
      let got = sock.recv(buf[0].addr, buf.len.cint, 0)
      doAssert got > 0, "socket closed waiting for echo len=" & $n
      wire.add buf[0 ..< got]
      expected = frames(wire)
    doAssert expected[0].opcode == 0x2, "unexpected opcode for len=" & $n
    doAssert expected[0].payload == payload, "echo mismatch for len=" & $n
    wire.setLen(0)

  echo "  end-to-end WebSocket echo: lengths 0..32 and 1024 PASS"

createThread(requesterThread, requesterProc)
server.serve(port)
joinThread(requesterThread)
echo "Done"
