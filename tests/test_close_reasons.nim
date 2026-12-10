## With `QUMMY_CLOSE_REASONS=1` the select loop prints one counter line per
## close reason at exit, counting each connection once at the place that closed
## it. Counters only: a normal 200 still arrives and a refused request still
## closes. Without the variable, stderr stays silent.

import qummy, ./raw_tcp
import std/[nativesockets, os, sequtils, strutils]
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

  proc captureWithEnv(env: string): string =
    ## Stderr written while one server serves the requests above, with
    ## `QUMMY_CLOSE_REASONS` set to `env` (or unset when empty).
    captureStderr("close-reasons"):
      if env.len == 0:
        delEnv("QUMMY_CLOSE_REASONS")
      else:
        putEnv("QUMMY_CLOSE_REASONS", env)

      var cfg = defaultServerConfig()
      cfg.workerThreads = 2
      activeServer = newServer(handler, config = cfg)
      var requesterThread: Thread[void]
      createThread(requesterThread, requesterProc)
      activeServer.serve(port)
      joinThread(requesterThread)

  block:
    # Off by default: a library user's stderr stays what it was.
    let silent = captureWithEnv("").strip()
    doAssert silent.len == 0, "no histogram without QUMMY_CLOSE_REASONS: " & repr(silent)
    echo "  without the environment variable: nothing on stderr"

  block:
    let output = captureWithEnv("1")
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
    # The 200 and the 400 both carry Connection: close, so the response closes
    # them (after-send-close); the third (no HTTP version in the request line)
    # is closed by the parser. The total must cover all three plus anything the
    # server closes on its own, and nothing may be unnamed.
    doAssert "after-send-close" in found,
      "the clean request's close is not attributed: " & repr(found)
    doAssert "parser-close" in found,
      "the versionless request's close is not attributed: " & repr(found)
    doAssert total >= 3, "every closed connection must be counted, got " & $total &
      ": " & repr(found)
    for line in reasons:
      doAssert " none " notin line, "a close path did not name itself: " & line
    echo "  with QUMMY_CLOSE_REASONS=1: " & $total & " closed, " &
      $reasons.len & " reason(s): " & found.join(", ")

  echo "Done"
else:
  echo "test_close_reasons: skipped, needs POSIX"
