## RFC 6455 5.2 & 5.5 (AUD-SEC-10): reserved/unknown WebSocket opcodes are
## rejected immediately at frame header parse (even without FIN), and outbound
## Ping/Pong control frames larger than 125 bytes are dropped with ErrorLevel.

import qummy, ./raw_ws
import std/atomics, std/monotimes, std/nativesockets, std/os

const port = Port(8146)

var
  messageEvents: Atomic[int]
  errorLogs: Atomic[int]

proc handler(request: Request) =
  if request.path == "/ws":
    discard request.upgradeToWebSocket()
    return
  request.respond(200)

proc logHandler(level: LogLevel, args: varargs[string]) {.gcsafe.} =
  if level == ErrorLevel:
    for arg in args:
      if "125 bytes" in arg:
        discard errorLogs.fetchAdd(1, moRelaxed)

proc websocketHandler(
  websocket: qummy.WebSocket,
  event: WebSocketEvent,
  message: qummy.Message
) =
  if event != MessageEvent:
    return
  discard messageEvents.fetchAdd(1, moRelaxed)
  if message.data == "test-outbound":
    # Oversized Ping & Pong must be dropped (not emitted on wire).
    websocket.send(repeat('p', 126), qummy.Ping)
    websocket.send(repeat('q', 126), qummy.Pong)
    # Legal 125-byte Ping and text message must still arrive intact.
    websocket.send(repeat('k', 125), qummy.Ping)
    websocket.send("ok")

let server = newServer(handler, websocketHandler, logHandler = logHandler)

var requesterThread: Thread[void]

proc closedWithin(socket: SocketHandle, ms: int): bool =
  let deadline = getMonoTime().ticks + int64(ms) * 1_000_000
  var buffer = newString(64)
  while getMonoTime().ticks < deadline:
    var readable = @[socket]
    if selectRead(readable, 50) > 0:
      if socket.recv(buffer[0].addr, buffer.len.cint, 0) <= 0:
        return true

proc requesterProc() =
  server.waitUntilReady()

  # Reserved non-control opcodes (0x3..0x7) without FIN must close immediately.
  for opcode in [0x3'u8, 0x4, 0x5, 0x6, 0x7]:
    let before = messageEvents.load(moRelaxed)
    let socket = openTcpSocket(port)
    try:
      doAssert socket.handshake().startsWith("HTTP/1.1 101")
      socket.sendAll(clientFrame(opcode, "abc", fin = false))
      doAssert socket.closedWithin(2000),
        "reserved opcode 0x" & toHex(opcode) & " (fin=false) stayed open"
      sleep(20)
      doAssert messageEvents.load(moRelaxed) == before
      echo "  reserved opcode 0x", toHex(opcode), " (fin=false): closed immediately"
    finally:
      socket.close()

  # Reserved control opcodes (0xB..0xF) must close immediately.
  for opcode in [0xB'u8, 0xC, 0xD, 0xE, 0xF]:
    let before = messageEvents.load(moRelaxed)
    let socket = openTcpSocket(port)
    try:
      doAssert socket.handshake().startsWith("HTTP/1.1 101")
      socket.sendAll(clientFrame(opcode, "", fin = true))
      doAssert socket.closedWithin(2000),
        "reserved control opcode 0x" & toHex(opcode) & " stayed open"
      sleep(20)
      doAssert messageEvents.load(moRelaxed) == before
      echo "  reserved control opcode 0x", toHex(opcode), ": closed immediately"
    finally:
      socket.close()

  # Outbound Ping/Pong > 125 bytes are dropped and logged, 125-byte Ping + text work.
  block:
    let errorsBefore = errorLogs.load(moRelaxed)
    let socket = openTcpSocket(port)
    try:
      doAssert socket.handshake().startsWith("HTTP/1.1 101")
      socket.sendAll(clientFrame(0x1, "test-outbound"))
      let bytes = socket.readFor(500)
      let parsed = frames(bytes)
      doAssert parsed.len == 2, "expected 2 valid frames, got " & $parsed.len & " (" & repr(parsed) & ")"
      doAssert parsed[0].opcode == 0x9 and parsed[0].payload.len == 125, repr(parsed[0])
      doAssert parsed[1].opcode == 0x1 and parsed[1].payload == "ok", repr(parsed[1])
      doAssert errorLogs.load(moRelaxed) == errorsBefore + 2,
        "expected 2 ErrorLevel logs for oversized Ping/Pong"
      echo "  outbound Ping/Pong > 125B: dropped with ErrorLevel, 125B Ping + text intact"
    finally:
      socket.close()

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
