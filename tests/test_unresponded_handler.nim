## A request handler that returns without calling `request.respond()` must not
## leak `requestCounter`, bypass `idleTimeout`, or stall `close()` until
## `shutdownDrainTimeout`. `workerProc` logs an error and answers 500 with
## `Connection: close`, while WebSocket upgrades (101) stay unaffected.

import qummy, ./raw_tcp
import std/atomics, std/monotimes, std/nativesockets, std/strutils

const port = Port(8135)

var
  server: Server
  serveThread: Thread[void]
  unrespondedErrorLogs: Atomic[int]

proc logHandler(level: LogLevel, args: varargs[string]) {.gcsafe.} =
  if level == ErrorLevel:
    for arg in args:
      if "Handler returned without responding" in arg:
        discard unrespondedErrorLogs.fetchAdd(1, moRelaxed)

proc handler(request: Request) {.gcsafe.} =
  case request.path
  of "/norespond":
    return
  of "/ws":
    discard request.upgradeToWebSocket()
  else:
    request.respond(200, body = "ok")

proc wsHandler(
  websocket: WebSocket,
  event: WebSocketEvent,
  message: Message
) {.gcsafe.} =
  discard

proc serveProc() {.thread.} =
  try:
    server.serve(port)
  except Exception as e:
    stderr.writeLine("serveProc failed: ", e.msg)

server = newServer(
  handler,
  websocketHandler = wsHandler,
  logHandler = logHandler,
  config = serverConfig(
    idleTimeout = 1.0,
    shutdownDrainTimeout = 5.0
  )
)

createThread(serveThread, serveProc)
server.waitUntilReady()

block:
  # Keep-alive request whose handler forgets to respond: must receive 500 with
  # Connection: close and close immediately, logging an ErrorLevel entry.
  let response = exchange(port,
    "GET /norespond HTTP/1.1\r\n" &
    "Host: localhost\r\n" &
    "Connection: keep-alive\r\n" &
    "\r\n"
  )
  doAssert response.startsWith("HTTP/1.1 500"), repr(response)
  doAssert "Connection: close" in response, repr(response)
  doAssert unrespondedErrorLogs.load(moRelaxed) == 1,
    "expected 1 ErrorLevel log, got " & $unrespondedErrorLogs.load(moRelaxed)
  echo "  unresponded handler: 500 with Connection: close and ErrorLevel log"

block:
  # WebSocket upgrade (101) must NOT trigger the forgotten-response 500 path.
  let socket = openTcpSocket(port)
  try:
    socket.sendAll(
      "GET /ws HTTP/1.1\r\n" &
      "Host: localhost\r\n" &
      "Upgrade: websocket\r\n" &
      "Connection: Upgrade\r\n" &
      "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" &
      "Sec-WebSocket-Version: 13\r\n" &
      "\r\n"
    )
    let response = socket.recvFor(200)
    doAssert response.startsWith("HTTP/1.1 101"), repr(response)
    doAssert "HTTP/1.1 500" notin response, repr(response)
    doAssert unrespondedErrorLogs.load(moRelaxed) == 1,
      "101 upgrade unexpectedly logged an unresponded-handler error"
    echo "  WebSocket 101 upgrade: no spurious 500 or error log"
  finally:
    socket.close()

block:
  # Graceful close must finish quickly rather than waiting the full 5s drain
  # deadline because requestCounter was properly decremented.
  let closedAt = getMonoTime().ticks
  server.close()
  joinThread(serveThread)
  let elapsed = float64(getMonoTime().ticks - closedAt) / 1e9
  doAssert elapsed < 2.0,
    "close() stalled for " & $elapsed & "s (leaked requestCounter?)"
  echo "  close() completed promptly in " & formatFloat(elapsed, ffDecimal, 2) & "s"
