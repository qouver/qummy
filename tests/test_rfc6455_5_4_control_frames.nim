## RFC 6455 5.4: control frames (Close 0x8, Ping 0x9, Pong 0xA) are never
## fragmented and may arrive between the fragments of a data message without
## ending it. Ping is answered with a Pong carrying the same data, an unsolicited
## Pong is ignored (RFC 6455 5.5.2, 5.5.3), and Close is answered with Close.

import qummy, ./raw_ws
import std/nativesockets

const port = Port(8108)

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
  if event != MessageEvent:
    return
  # The handler never answers a Ping: the library must send the Pong itself.
  case message.kind:
  of qummy.TextMessage:
    websocket.send(message.data)
  else:
    discard

let server = newServer(handler, websocketHandler)

var requesterThread: Thread[void]

proc countFrames(bytes: string, opcode: uint8): int =
  for frame in frames(bytes):
    if frame.opcode == opcode:
      inc result

proc requesterProc() =
  server.waitUntilReady()

  block:
    # Guard: a message in two fragments is still one message.
    let socket = openWebSocket(port)
    try:
      socket.sendAll(
        clientFrame(0x1, "Hel", fin = false) &
        clientFrame(0x0, "lo", fin = true)
      )
      let bytes = socket.recvFor()
      doAssert frames(bytes).len == 1, repr(bytes)
      doAssert frames(bytes)[0].payload == "Hello", repr(bytes)
      echo "  two fragments: one message, one echo"
    finally:
      socket.close()

  block:
    # RFC 6455 5.5.2: a Ping between fragments gets its Pong and the message
    # still completes.
    let socket = openWebSocket(port)
    try:
      socket.sendAll(
        clientFrame(0x1, "Hel", fin = false) &
        clientFrame(0x9, "ping") &
        clientFrame(0x0, "lo", fin = true)
      )
      let bytes = socket.recvFor()
      doAssert countFrames(bytes, 0xA) == 1, repr(bytes)
      doAssert countFrames(bytes, 0x1) == 1, repr(bytes)
      doAssert frames(bytes)[^1].payload == "Hello", repr(bytes)
      doAssert frames(bytes)[0].payload == "ping", repr(bytes)
      echo "  Ping between fragments: one Pong, message still completes"
    finally:
      socket.close()

  block:
    # A Pong between fragments is unsolicited but must not end the message.
    let socket = openWebSocket(port)
    try:
      socket.sendAll(
        clientFrame(0x1, "Hel", fin = false) &
        clientFrame(0xA, "pong") &
        clientFrame(0x0, "lo", fin = true)
      )
      let bytes = socket.recvFor()
      doAssert countFrames(bytes, 0x1) == 1, repr(bytes)
      doAssert frames(bytes)[^1].payload == "Hello", repr(bytes)
      echo "  Pong between fragments: message still completes"
    finally:
      socket.close()

  block:
    # RFC 6455 5.5.2: a Ping on an idle connection is answered with one Pong
    # that carries the Ping payload.
    let socket = openWebSocket(port)
    try:
      socket.sendAll(clientFrame(0x9, "hi"))
      let bytes = socket.recvFor()
      doAssert countFrames(bytes, 0xA) == 1, repr(bytes)
      doAssert frames(bytes)[0].payload == "hi", repr(bytes)
      echo "  Ping on an idle connection: one Pong, payload intact"
    finally:
      socket.close()

  block:
    # Guard: a Close is answered with a Close.
    let socket = openWebSocket(port)
    try:
      socket.sendAll(clientFrame(0x8, ""))
      let bytes = socket.recvFor()
      doAssert countFrames(bytes, 0x8) == 1, repr(bytes)
      echo "  Close: answered with one Close"
    finally:
      socket.close()

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
