## Issue #60: `request.config` gives a read-only view of the server's
## configuration through the public facade alone.

import qummy
import std/[net, strutils]

const port = Port(8332)

proc handler(request: Request) {.gcsafe.} =
  doAssert not compiles(request.config.overloadRetryAfter = 9)
  request.respond(200, body = $request.config.overloadRetryAfter)

proc serveProc(server: Server) {.thread.} =
  server.serve(port, "127.0.0.1")

block:
  var cfg = defaultServerConfig()
  cfg.workerThreads = 1
  cfg.ioThreads = 1
  cfg.overloadRetryAfter = 7
  cfg.shutdownDrainTimeout = 1.0
  let server = newServer(handler, config = cfg)
  var serverThread: Thread[Server]
  createThread(serverThread, serveProc, server)
  server.waitUntilReady()
  try:
    let client = newSocket()
    defer: client.close()
    client.connect("127.0.0.1", port)
    client.send("GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
    var response = ""
    while true:
      let chunk = client.recv(4096, timeout = 3000)
      if chunk.len == 0:
        break
      response.add chunk
    doAssert "HTTP/1.1 200" in response, response
    doAssert response.endsWith("7"), response
    echo "  request.config.overloadRetryAfter: ok"
  finally:
    server.close()
    joinThread(serverThread)

echo "test_request_config: OK"
