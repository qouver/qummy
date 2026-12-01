## RFC 6455 5.5.1, 7.4.1, 8.1 (AUD-SEC-08): validate incoming WebSocket Close
## frame payload length, status code, and UTF-8 reason text.

import qummy, ./raw_ws
import std/nativesockets

const port = Port(8145)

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
  discard

let server = newServer(handler, websocketHandler)

var requesterThread: Thread[void]

proc encodeClose(code: int, reason = ""): string =
  result = newString(2 + reason.len)
  result[0] = char((code shr 8) and 0xFF)
  result[1] = char(code and 0xFF)
  for i, c in reason:
    result[2 + i] = c

proc closeCode(list: seq[ServerFrame]): int =
  for frame in list:
    if frame.opcode == 0x8:
      if frame.payload.len == 0:
        return 0
      if frame.payload.len < 2:
        return -2
      return (frame.payload[0].uint8.int shl 8) or frame.payload[1].uint8.int
  -1

proc sendCloseAndExpect(payload: string, expectedCode: int, label: string) =
  let socket = openTcpSocket(port)
  try:
    doAssert socket.handshake().startsWith("HTTP/1.1 101")
    socket.sendAll(clientFrame(0x8, payload))
    let bytes = socket.readFor(2000)
    let got = closeCode(frames(bytes))
    doAssert got == expectedCode,
      label & ": expected Close " & $expectedCode & ", got " & $got & " (" & repr(bytes) & ")"
    echo "  ", label, ": Close ", got
  finally:
    socket.close()

proc requesterProc() =
  server.waitUntilReady()

  sendCloseAndExpect("", 0, "empty Close")
  sendCloseAndExpect(encodeClose(1000, "bye"), 1000, "valid Close 1000 + UTF-8")
  sendCloseAndExpect(encodeClose(3000), 3000, "valid Close 3000")
  sendCloseAndExpect("x", 1002, "1-byte Close payload")

  for badCode in [0, 999, 1004, 1005, 1006, 1015, 1016, 2999, 5000]:
    sendCloseAndExpect(encodeClose(badCode), 1002, "invalid Close code " & $badCode)

  sendCloseAndExpect(encodeClose(1000, "\xFF\xFE"), 1007, "Close 1000 + invalid UTF-8")
  sendCloseAndExpect(encodeClose(1000, "\xED\xA0\x80"), 1007, "Close 1000 + UTF-16 surrogate")

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
