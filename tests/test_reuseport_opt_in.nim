## Issue #54: `ServerConfig.reusePort` with `ioThreads = 1` lets a second
## listener bind the same port for overlapping restarts (Linux).

import qummy
import std/nativesockets
when defined(linux) and not defined(nimdoc):
  import qummy/private/listener

const port = Port(8330)

proc handler(request: Request) {.gcsafe.} =
  request.respond(200, body = "ok")

proc serveProc(server: Server) {.thread.} =
  server.serve(port, "127.0.0.1")

block:
  var cfg = defaultServerConfig()
  cfg.ioThreads = 1
  cfg.workerThreads = 1
  cfg.reusePort = true
  cfg.shutdownDrainTimeout = 1.0
  let server = newServer(handler, config = cfg)
  var thread: Thread[Server]
  createThread(thread, serveProc, server)
  server.waitUntilReady()
  try:
    when defined(linux) and not defined(nimdoc):
      let second = createListenerSocket("127.0.0.1", port, reusePort = true)
      second.close()
      echo "  reusePort opt-in second listener binds: ok"
    else:
      echo "  reusePort opt-in second listener: skipped (SO_REUSEPORT is Linux only)"
  finally:
    server.close()
    joinThread(thread)
