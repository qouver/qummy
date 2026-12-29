## When the SIGTERM/SIGHUP watch cannot start, `serve` logs one error line
## that says SIGTERM will not drain, and keeps serving until `close()`.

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

  block:
    var cfg = defaultServerConfig()
    cfg.workerThreads = 2
    cfg.ioThreads = 1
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

    var found = false
    withLock logLock:
      for line in errorLines:
        if "SIGTERM" in line:
          found = true
    doAssert found,
      "no error log line when the signal watch cannot start: " & $errorLines
    echo "test_signal_watch_failure: OK"
