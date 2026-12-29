## Issue #54: with the default config (`reusePort = false`) and `ioThreads = 1`,
## a second bind on the same port still fails.

import qummy, qummy/private/listener, ./harness
import std/nativesockets

const port = Port(8331)

proc handler(request: Request) {.gcsafe.} =
  request.respond(200, body = "ok")

block:
  var cfg = defaultServerConfig()
  cfg.ioThreads = 1
  cfg.workerThreads = 1
  cfg.shutdownDrainTimeout = 1.0
  let server = newServer(handler, config = cfg)
  var thread: Thread[ServeThreadArgs]
  serveInThread(thread, server, port, "127.0.0.1")
  try:
    doAssertRaises OSError:
      let second = createListenerSocket("127.0.0.1", port, reusePort = true)
      second.close()
    echo "  default second listener bind fails: ok"
  finally:
    server.close()
    joinThread(thread)
