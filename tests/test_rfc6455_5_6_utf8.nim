## RFC 6455 8.1: a Text message's payload must be valid UTF-8, or the server
## closes with status 1007 (5.5.1). The check runs on the assembled message, so
## a multi-byte character split across fragments is still accepted.

import qummy, ./raw_ws
import std/[atomics, nativesockets]

const port = Port(8122)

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
    if message.kind == qummy.TextMessage:
      websocket.send(message.data)

let server = newServer(handler, websocketHandler)

var requesterThread: Thread[void]

proc expectInvalid(payload: string, name: string) =
  ## One Text frame whose payload is not UTF-8: a Close with code 1007, no
  ## message handed to the handler, and the connection is closed.
  let before = messageEvents.load(moRelaxed)
  let socket = openWebSocket(port)
  try:
    socket.sendAll(clientFrame(0x1, payload))
    let bytes = socket.readFor()
    doAssert closeCode(frames(bytes)) == 1007, name & ": " & repr(bytes)
    doAssert socket.closedWithin(2000), name & ": connection stayed open"
    doAssert messageEvents.load(moRelaxed) == before,
      name & ": invalid Text reached the handler"
    echo "  ", name, ": Close 1007, no handler event, connection closed"
  finally:
    socket.close()

proc requesterProc() =
  server.waitUntilReady()

  block:
    # Guard: a valid 2-byte sequence ("é" is C3 A9) arrives as one message.
    let socket = openWebSocket(port)
    try:
      socket.sendAll(clientFrame(0x1, "\xC3\xA9"))
      let bytes = socket.readFor()
      doAssert frames(bytes).len == 1, repr(bytes)
      doAssert frames(bytes)[0].payload == "\xC3\xA9", repr(bytes)
      echo "  2-byte UTF-8 text: echoed intact"
    finally:
      socket.close()

  block:
    # Guard: a valid 3-byte sequence ("€" is E2 82 AC).
    let socket = openWebSocket(port)
    try:
      socket.sendAll(clientFrame(0x1, "\xE2\x82\xAC"))
      let bytes = socket.readFor()
      doAssert frames(bytes)[0].payload == "\xE2\x82\xAC", repr(bytes)
      echo "  3-byte UTF-8 text: echoed intact"
    finally:
      socket.close()

  block:
    # Guard: a character split across two fragments is valid once assembled.
    # Per-fragment validation would reject the first one on its own.
    let socket = openWebSocket(port)
    try:
      socket.sendAll(
        clientFrame(0x1, "\xE2\x82", fin = false) &
        clientFrame(0x0, "\xAC", fin = true)
      )
      let bytes = socket.readFor()
      doAssert frames(bytes).len == 1, repr(bytes)
      doAssert frames(bytes)[0].payload == "\xE2\x82\xAC", repr(bytes)
      echo "  a 3-byte character split across fragments: valid, echoed intact"
    finally:
      socket.close()

  expectInvalid("\xC3\x28", "C3 28 (invalid continuation byte)")
  expectInvalid("\x80", "80 (lone continuation byte)")
  expectInvalid("\xED\xA0\x80", "ED A0 80 (encoded surrogate)")
  expectInvalid("\xF4\x90\x80\x80", "F4 90 80 80 (U+110000, just past the last code point)")
  expectInvalid("\xF5\x80\x80\x80", "F5 80 80 80 (above U+10FFFF)")

  block:
    # A valid frame coalesced in the same recvBuf after an invalid UTF-8 text
    # frame must never reach the handler once Close 1007 is queued.
    let before = messageEvents.load(moRelaxed)
    let socket = openWebSocket(port)
    try:
      socket.sendAll(
        clientFrame(0x1, "\xFF\xFE") &
        clientFrame(0x1, "SHOULD_NEVER_ARRIVE")
      )
      let bytes = socket.readFor()
      doAssert closeCode(frames(bytes)) == 1007, repr(bytes)
      doAssert socket.closedWithin(2000), "coalesced invalid UTF-8 stayed open"
      doAssert messageEvents.load(moRelaxed) == before,
        "coalesced frame after invalid UTF-8 reached the handler"
      echo "  invalid UTF-8 + coalesced frame: Close 1007, no handler event"
    finally:
      socket.close()

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
