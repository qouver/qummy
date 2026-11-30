## RFC 6455 5.4: a control frame (Close 0x8, Ping 0x9, Pong 0xA) MUST NOT be
## fragmented and may arrive between the fragments of a data message; it is
## processed where it lands and does not end the message. Ping is answered with
## a Pong carrying the same application data, and a Pong with no outstanding
## Ping is ignored (RFC 6455 5.5.2, 5.5.3).
##
## Every case here is asserted: on an idle connection Ping and Pong already
## work, in-fragment control frames land as their own message, and Close is
## answered. Each case asserts what came back on the wire, so a broken one is a
## clean failure on the frame count, never a hang.

import qummy, ./raw_ws, ./corpus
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
  case message.kind:
  of qummy.TextMessage:
    websocket.send(message.data)
  of qummy.Ping:
    websocket.send(message.data, qummy.Pong)
  else:
    discard

let server = newServer(handler, websocketHandler)

var requesterThread: Thread[void]

proc openWebSocket(): SocketHandle =
  result = openTcpSocket(port)
  discard result.handshake()

proc countFrames(bytes: string, opcode: uint8): int =
  for frame in frames(bytes):
    if frame.opcode == opcode:
      inc result

proc requesterProc() =
  server.waitUntilReady()

  block:
    # Guard: a message in two fragments is still one message.
    let socket = openWebSocket()
    try:
      socket.sendAll(
        clientFrame(0x1, "Hel", fin = false) &
        clientFrame(0x0, "lo", fin = true)
      )
      let bytes = socket.readFor()
      doAssert frames(bytes).len == 1, repr(bytes)
      doAssert frames(bytes)[0].payload == "Hello", repr(bytes)
      echo "  two fragments: one message, one echo"
    finally:
      socket.close()

  block:
    # RFC 6455 5.5.2: a Ping between fragments gets its Pong and the message
    # still completes.
    let socket = openWebSocket()
    try:
      socket.sendAll(
        clientFrame(0x1, "Hel", fin = false) &
        clientFrame(0x9, "ping") &
        clientFrame(0x0, "lo", fin = true)
      )
      let bytes = socket.readFor()
      doAssert countFrames(bytes, 0xA) == 1, repr(bytes)
      doAssert countFrames(bytes, 0x1) == 1, repr(bytes)
      doAssert frames(bytes)[^1].payload == "Hello", repr(bytes)
      doAssert frames(bytes)[0].payload == "ping", repr(bytes)
      echo "  Ping between fragments: one Pong, message still completes"
    finally:
      socket.close()

  block:
    # A Pong between fragments is unsolicited but must not end the message.
    let socket = openWebSocket()
    try:
      socket.sendAll(
        clientFrame(0x1, "Hel", fin = false) &
        clientFrame(0xA, "pong") &
        clientFrame(0x0, "lo", fin = true)
      )
      let bytes = socket.readFor()
      doAssert countFrames(bytes, 0x1) == 1, repr(bytes)
      doAssert frames(bytes)[^1].payload == "Hello", repr(bytes)
      echo "  Pong between fragments: message still completes"
    finally:
      socket.close()

  block:
    # Guard: a Ping on an idle connection is answered with one Pong.
    let socket = openWebSocket()
    try:
      socket.sendAll(clientFrame(0x9, "hi"))
      let bytes = socket.readFor()
      doAssert countFrames(bytes, 0xA) == 1, repr(bytes)
      doAssert frames(bytes)[0].payload == "hi", repr(bytes)
      echo "  Ping on an idle connection: one Pong, payload intact"
    finally:
      socket.close()

  block:
    # Guard: a Close is answered with a Close.
    let socket = openWebSocket()
    try:
      socket.sendAll(clientFrame(0x8, ""))
      let bytes = socket.readFor()
      doAssert countFrames(bytes, 0x8) == 1, repr(bytes)
      echo "  Close: answered with one Close"
    finally:
      socket.close()

  summarize()
  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
