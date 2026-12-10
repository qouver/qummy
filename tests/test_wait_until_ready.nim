## AUD-STB-10: `waitUntilReady()` measures timeout with monotonic wall-clock
## time, not `cpuTime()` (which barely advances during `sleep(100)`).

import qummy, std/monotimes, std/times

proc handler(request: Request) =
  request.respond(200)

block:
  var cfg = defaultServerConfig()
  cfg.workerThreads = 1
  let server = newServer(handler, config = cfg)
  try:
    let started = getMonoTime()
    doAssertRaises QummyError:
      server.waitUntilReady(timeout = 0.25)
    let elapsedMs = (getMonoTime() - started).inMilliseconds
    doAssert elapsedMs >= 200 and elapsedMs < 2000,
      "unexpected waitUntilReady duration: " & $elapsedMs & "ms"
    echo "  unserved waitUntilReady(0.25): timed out in ", elapsedMs, "ms"
  finally:
    server.close()

echo "Done"
