## Minimal Qummy WebSocket echo server for Autobahn|Testsuite conformance runs
## (`tests/run_autobahn.sh`). Not a standalone unit test: `nimble test` only
## discovers `tests/test_*.nim`, so CI will not execute this file directly.
##
## Usage:
##   autobahn_echo [port] [bind_address]
## Defaults: port=8300, bind_address="0.0.0.0"

import qummy, std/[os, strutils]

proc handler(request: Request) {.gcsafe.} =
  if request.path == "/health":
    request.respond(200, body = "ok")
    return
  discard request.upgradeToWebSocket()

proc websocketHandler(
  websocket: WebSocket,
  event: WebSocketEvent,
  message: Message
) {.gcsafe.} =
  if event != MessageEvent:
    return
  case message.kind:
  of TextMessage:
    websocket.send(message.data, TextMessage)
  of BinaryMessage:
    websocket.send(message.data, BinaryMessage)
  of Ping, Pong:
    # The library answers a Ping (RFC 6455 5.5.2). An unsolicited Pong needs
    # no reply (5.5.3).
    discard

when isMainModule:
  let
    port = if paramCount() >= 1: parseInt(paramStr(1)) else: 8300
    bindAddress = if paramCount() >= 2: paramStr(2) else: "0.0.0.0"
  var cfg = defaultServerConfig()
  cfg.maxMessageLen = 16 * 1024 * 1024
  cfg.maxQueuedBytes = 32 * 1024 * 1024
  cfg.maxQueuedEventBytes = 32 * 1024 * 1024
  let server = newServer(handler, websocketHandler, config = cfg)
  server.serve(Port(port), bindAddress)
