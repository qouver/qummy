## AUD-STB-07: `websocketIdleTimeout` sweeps silent WebSockets while active
## peers stay open, and `beginShutdownDrain` sends an RFC 6455 `1001` (Going
## Away) Close frame to live WebSockets before closing them.

import qummy, ./raw_ws
import std/atomics, std/nativesockets, std/os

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
    let socket = openWebSocket(port)
    try:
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
    let socket = openWebSocket(port)
    try:
      for i in 0 ..< 5:
        sleep(300)
        socket.sendAll(clientFrame(0x1, "ping" & $i))
        let bytes = socket.recvFor(300)
        let parsed = frames(bytes)
        doAssert parsed.len == 1 and parsed[0].payload == "ping" & $i,
          "active WebSocket closed prematurely: " & repr(bytes)
      echo "  active WebSocket: survived past websocketIdleTimeout"
    finally:
      socket.close()

  block:
    # Live WebSocket receives RFC 6455 1001 Going Away during shutdown drain.
    let socket = openWebSocket(port)
    try:
      sleep(50)
      server.close()
      let bytes = socket.recvFor(3000)
      let code = closeCode(frames(bytes))
      doAssert code == 1001, "expected 1001 Going Away, got " & $code & " (" & repr(bytes) & ")"
      echo "  shutdown drain: live WebSocket received Close 1001 Going Away"
    finally:
      socket.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
