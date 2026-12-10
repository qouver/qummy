## AUD-STB-07: `websocketIdleTimeout` sweeps silent WebSockets while active
## peers stay open, and `beginShutdownDrain` sends an RFC 6455 `1001` (Going
## Away) Close frame to live WebSockets before closing them.

import qummy, ./raw_ws
import std/atomics, std/monotimes, std/nativesockets, std/os

const port = Port(8142)

var closeEvents: Atomic[int]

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
  case event
  of MessageEvent:
    if message.kind == qummy.TextMessage:
      websocket.send(message.data)
  of CloseEvent:
    discard closeEvents.fetchAdd(1, moRelaxed)
  else:
    discard

proc closedWithin(socket: SocketHandle, ms: int): bool =
  let deadline = getMonoTime().ticks + int64(ms) * 1_000_000
  var buffer = newString(64)
  while getMonoTime().ticks < deadline:
    var readable = @[socket]
    if selectRead(readable, 50) > 0:
      if socket.recv(buffer[0].addr, buffer.len.cint, 0) <= 0:
        return true

proc closeCode(list: seq[ServerFrame]): int =
  for frame in list:
    if frame.opcode == 0x8:
      if frame.payload.len < 2:
        return 0
      return (frame.payload[0].uint8.int shl 8) or frame.payload[1].uint8.int
  -1

var cfg = defaultServerConfig()
cfg.websocketIdleTimeout = 1.0
let server = newServer(
  handler,
  websocketHandler,
  config = cfg
)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  block:
    # Silent WebSocket is closed past websocketIdleTimeout (1.0 s) + sweep.
    let before = closeEvents.load(moRelaxed)
    let socket = openTcpSocket(port)
    try:
      doAssert socket.handshake().startsWith("HTTP/1.1 101")
      doAssert closedWithin(socket, 3000),
        "silent WebSocket not closed by websocketIdleTimeout"
      sleep(50)
      doAssert closeEvents.load(moRelaxed) > before,
        "CloseEvent did not fire after websocketIdleTimeout"
      echo "  silent WebSocket: closed by websocketIdleTimeout"
    finally:
      socket.close()

  block:
    # Active WebSocket sending messages every 300 ms survives past 1.0 s.
    let socket = openTcpSocket(port)
    try:
      doAssert socket.handshake().startsWith("HTTP/1.1 101")
      for i in 0 ..< 5:
        sleep(300)
        socket.sendAll(clientFrame(0x1, "ping" & $i))
        let bytes = socket.readFor(300)
        let parsed = frames(bytes)
        doAssert parsed.len == 1 and parsed[0].payload == "ping" & $i,
          "active WebSocket closed prematurely: " & repr(bytes)
      echo "  active WebSocket: survived past websocketIdleTimeout"
    finally:
      socket.close()

  block:
    # Live WebSocket receives RFC 6455 1001 Going Away during shutdown drain.
    let socket = openTcpSocket(port)
    try:
      doAssert socket.handshake().startsWith("HTTP/1.1 101")
      sleep(50)
      server.close()
      let bytes = socket.readFor(3000)
      let code = closeCode(frames(bytes))
      doAssert code == 1001, "expected 1001 Going Away, got " & $code & " (" & repr(bytes) & ")"
      echo "  shutdown drain: live WebSocket received Close 1001 Going Away"
    finally:
      socket.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
