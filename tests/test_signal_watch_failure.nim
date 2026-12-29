## When the SIGTERM/SIGHUP watch cannot start, `serve` logs one error line
## that says SIGTERM will not drain, and keeps serving until `close()`.
## With `installSignalHandlers` off the watch is never attempted, so no line.

import qummy, ./raw_tcp
import std/[locks, strutils]

when not defined(posix):
  echo "test_signal_watch_failure: skipped (posix only)"
else:
  import qummy/private/shutdown_signals {.all.}

  const port = Port(8333)

  var
    logLock: Lock
    errorLines: seq[string]
  initLock(logLock)

  proc captureLog(level: LogLevel, args: varargs[string]) {.gcsafe.} =
    if level != ErrorLevel:
      return
    var line: string
    for part in args:
      line.add part
    {.gcsafe.}:
      withLock logLock:
        errorLines.add line

  proc handler(request: Request) {.gcsafe.} =
    request.respond(200, body = "ok")

  proc serveThread(server: Server) {.thread.} =
    server.serve(port)

  proc serveWithForcedFailure(installSignalHandlers: bool): seq[string] =
    ## Serves once with the watch install forced to fail; returns the error
    ## lines logged while serving.
    withLock logLock:
      errorLines.setLen(0)
    var cfg = defaultServerConfig()
    cfg.workerThreads = 2
    cfg.ioThreads = 1
    cfg.installSignalHandlers = installSignalHandlers
    let server = newServer(handler, nil, captureLog, cfg)
    # Set before the thread starts: serve installs the watch on its own thread.
    forceWatchInstallFailure = true
    var thread: Thread[Server]
    createThread(thread, serveThread, server)
    server.waitUntilReady()

    doAssert exchange(port, "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
      .startsWith("HTTP/1.1 200"), "serve stopped answering without a signal watch"
    server.close()
    joinThread(thread)
    forceWatchInstallFailure = false
    withLock logLock:
      result = errorLines

  let failed = serveWithForcedFailure(installSignalHandlers = true)
  doAssert failed.len == 1 and "SIGTERM" in failed[0],
    "expected one error line when the signal watch cannot start: " & $failed

  # The watch is never attempted here, so the forced failure is never reached.
  let skipped = serveWithForcedFailure(installSignalHandlers = false)
  doAssert skipped.len == 0,
    "a watch that was never attempted logged: " & $skipped
  echo "test_signal_watch_failure: OK"
