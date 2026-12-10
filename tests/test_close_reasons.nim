## Plan-performance row 4: nothing in the process counted why a connection was
## closed, so the 100k+ read errors wrk reports at -c4000 could not be
## attributed to this server or to the client. With `QUMMY_CLOSE_REASONS=1` the
## select loop prints one line per reason at exit, counting each connection
## once, at the place that closed it. Counters only: this test also pins that
## the close itself is unchanged, a normal 200 still arrives and a refused
## request still closes.

import qummy, ./raw_tcp
import std/[nativesockets, os, sequtils, strutils]
when defined(posix):
  import std/posix

when defined(posix):
  const port = Port(8129)

  var activeServer: Server

  proc handler(request: Request) =
    request.respond(200, body = "ok")

  proc requesterProc() {.thread.} =
    let server = activeServer
    server.waitUntilReady()

    # One clean request-close: the response sets Connection: close.
    let ok = exchange(
      port, "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
    )
    doAssert "HTTP/1.1 200" in ok, repr(ok)

    # One request the parser refuses: no Host on HTTP/1.1 is answered 400 and
    # then closed.
    let refused = exchange(port, "GET / HTTP/1.1\r\nConnection: close\r\n\r\n")
    doAssert "HTTP/1.1 400" in refused, repr(refused)

    # A GET that names no version at all is prClose, a connection closed by the
    # parser with nothing written.
    let garbage = exchange(port, "GET /\r\n\r\n")
    doAssert garbage.len == 0, repr(garbage)

    server.close()

  proc captureStderr(env: string): string =
    let path = getTempDir() / "qummy-close-reasons-" & $getCurrentProcessId() & ".txt"
    removeFile(path)
    let saved = dup(STDERR_FILENO)
    doAssert saved >= 0, "dup(stderr) failed"
    let fd = open(path.cstring, O_WRONLY or O_CREAT or O_TRUNC, 0o600)
    doAssert fd >= 0, "open failed"
    doAssert dup2(fd, STDERR_FILENO) >= 0, "dup2 failed"
    discard close(fd)
    flushFile(stderr)

    if env.len == 0:
      delEnv("QUMMY_CLOSE_REASONS")
    else:
      putEnv("QUMMY_CLOSE_REASONS", env)

    activeServer = newServer(handler, config = serverConfig(workerThreads = 2))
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
    # Off by default: a library user's stderr stays what it was.
    let silent = captureStderr("").strip()
    doAssert silent.len == 0, "no histogram without QUMMY_CLOSE_REASONS: " & repr(silent)
    echo "  without the environment variable: nothing on stderr"

  block:
    let output = captureStderr("1")
    let lines = output.splitLines().filterIt(it.len > 0)
    doAssert lines.len >= 3, "expected a header and a line per reason, got:\n" & output
    doAssert "connection close reasons" in lines[0], repr(lines[0])
    doAssert "accepted 3 connection(s)" in lines[1],
      "the accepted count belongs beside the histogram: " & repr(lines[1])
    let reasons = lines[2 .. ^1]
    var total = 0
    var found: seq[string]
    for line in reasons:
      let parts = line.splitWhitespace()
      doAssert parts.len == 3, "a histogram line is 'Qummy: <reason> <count>': " & repr(line)
      found.add parts[1]
      total += parseInt(parts[2])
    # Two of the three requests close through a named path; the third (no HTTP
    # version in the request line) is the parser. The total must cover all three
    # plus anything the server closes on its own, and nothing may be unnamed.
    doAssert "after-send-close" in found or "parser-close" in found,
      "the clean request's close is not attributed: " & repr(found)
    doAssert total >= 3, "every closed connection must be counted, got " & $total &
      ": " & repr(found)
    for line in reasons:
      doAssert " none " notin line, "a close path did not name itself: " & line
    echo "  with QUMMY_CLOSE_REASONS=1: " & $total & " closed, " &
      $reasons.len & " reason(s): " & found.join(", ")

  echo "Done"
else:
  echo "test_close_reasons: skipped, needs POSIX"
