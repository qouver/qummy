## Shared harness for tests that run `Server.serve` on a worker thread while
## the test body runs on the main thread. Not a test file: `nimble test` only
## runs tests/test*.nim.

import qummy

type
  ServeThreadArgs* = tuple[server: Server, port: Port, address: string]

proc serveWorker(args: ServeThreadArgs) {.thread.} =
  args.server.serve(args.port, args.address)

proc serveInThread*(t: var Thread[ServeThreadArgs], server: Server, port: Port,
                    address = "localhost") =
  ## Starts serving on `t` and returns once the server is ready. The caller
  ## joins `t` when the test is done.
  createThread(t, serveWorker, (server: server, port: port, address: address))
  server.waitUntilReady()
