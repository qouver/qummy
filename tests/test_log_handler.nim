## A raising log handler writes one stderr line on its first failure and stays quiet after;
## a normal handler exception still logs "Handler exception" and answers 500.

import qummy, ./raw_tcp
import std/nativesockets, std/os, std/sequtils, std/strutils
when defined(posix):
  import std/posix

when defined(posix):
  const port = Port(8128)

  var collecting: seq[string]
  var activeServer: Server

  proc raisingLogger(level: LogLevel, args: varargs[string]) {.gcsafe.} =
    raise newException(ValueError, "logger is broken")

  proc collectingLogger(level: LogLevel, args: varargs[string]) {.gcsafe.} =
    # Written from a worker thread and read by the test after the server stops;
    # a plain append is enough here and the cast only satisfies the compiler.
    {.cast(gcsafe).}:
      collecting.add args.join("")

  proc handler(request: Request) =
    if request.path == "/boom":
      raise newException(ValueError, "handler blew up")
    request.respond(200, body = "[" & request.path & "]")

  proc requesterProc() {.thread.} =
    let server = activeServer
    server.waitUntilReady()
    let first = exchange(port, "GET /ok HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert "HTTP/1.1 200" in first, repr(first)
    let boom = exchange(port, "GET /boom HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert "HTTP/1.1 500" in boom, repr(boom)
    let third = exchange(port, "GET /still-ok HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert "HTTP/1.1 200" in third, repr(third)
    server.close()

  proc runWith(logHandler: LogHandler): string =
    ## Serves one connection's worth of requests with stderr redirected to a
    ## file, and returns what was written there.
    let path = getTempDir() / "qummy-log-handler-" & $getCurrentProcessId() & ".txt"
    removeFile(path)
    let saved = dup(STDERR_FILENO)
    doAssert saved >= 0, "dup(stderr) failed"
    let fd = open(path.cstring, O_WRONLY or O_CREAT or O_TRUNC, 0o600)
    doAssert fd >= 0, "open failed"
    doAssert dup2(fd, STDERR_FILENO) >= 0, "dup2 failed"
    discard close(fd)
    flushFile(stderr)

    activeServer = newServer(handler, logHandler = logHandler)
    var requesterThread: Thread[void]
    createThread(requesterThread, requesterProc)
    activeServer.serve(port)
    joinThread(requesterThread)

    flushFile(stderr)
    discard dup2(saved, STDERR_FILENO)
    discard close(saved)
    result = readFile(path)
    removeFile(path)

  block:
    let lines = runWith(raisingLogger).splitLines().filterIt(it.len > 0)
    doAssert lines.len == 1, "expected exactly one stderr line, got " &
      $lines.len & ":\n" & lines.join("\n")
    doAssert "ValueError" in lines[0],
      "the line must name the exception: " & lines[0]
    doAssert "logger is broken" in lines[0],
      "the line must name the cause: " & lines[0]
    echo "  raising log handler: one stderr line, requests still answered"

  block:
    collecting = @[]
    discard runWith(collectingLogger)
    doAssert collecting.len == 1, "a working handler still gets its lines: " &
      $collecting.len & " " & repr(collecting)
    doAssert "Handler exception" in collecting[0], repr(collecting)
    echo "  working log handler: still receives its lines"

  block: # The default echoLogger drops peer-driven DebugLevel lines.
    let path = getTempDir() / "qummy-echo-logger-" & $getCurrentProcessId() & ".txt"
    let saved = dup(STDOUT_FILENO)
    let fd = open(path.cstring, O_WRONLY or O_CREAT or O_TRUNC, 0o600)
    doAssert saved >= 0 and fd >= 0
    flushFile(stdout)
    doAssert dup2(fd, STDOUT_FILENO) >= 0, "dup2 failed"
    discard close(fd)
    echoLogger(DebugLevel, "debug-line")
    echoLogger(InfoLevel, "info-line")
    flushFile(stdout)
    discard dup2(saved, STDOUT_FILENO)
    discard close(saved)
    let written = readFile(path)
    removeFile(path)
    doAssert "debug-line" notin written, "default logger wrote a debug line: " & written
    doAssert "info-line" in written, "default logger dropped an info line: " & written
    echo "  default echoLogger: debug lines dropped, info kept"

  echo "Done"
else:
  echo "test_log_handler: skipped, needs POSIX"
