## A peer that aborts a connection (SO_LINGER {1, 0}, so close sends RST)
## mid-request must not vanish silently: the recv that meets the reset closes
## the connection as recv-error and the errno lands in the per-reactor errno
## table, which the QUMMY_CLOSE_REASONS report prints. Until this test the
## read path's error branch had no end-to-end coverage: the only reset
## injection in the suite targeted WebSocket teardown, never recv() returning
## ECONNRESET on an ordinary connection.

import qummy, ./raw_tcp
import std/[nativesockets, os, strutils]
when defined(posix):
  import std/posix

const port = Port(8195)

var activeServer: Server

proc handler(request: Request) =
  request.respond(200, body = "ok")

proc requesterProc() {.thread.} =
  let server = activeServer
  server.waitUntilReady()

  when defined(posix):
    # Each attempt parks a half-sent request in the reactor and then aborts,
    # so the next recv on that connection is the one that sees the reset. The
    # settle sleep keeps the reset off the same pass as the request bytes;
    # even when it is not enough, the drain hands the leftover to the next
    # pass, whose recv is still the one that errors.
    for i in 0 ..< 4:
      let peer = openTcpSocket(port)
      sendAll(
        peer,
        "POST /upload HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\n\r\npartial"
      )
      sleep(200)
      var linger = TLinger(l_onoff: 1, l_linger: 0)
      discard setsockopt(
        peer, SOL_SOCKET, SO_LINGER, addr linger, SockLen(sizeof(linger))
      )
      peer.close()

  # The server must be unharmed: a clean request still gets its 200.
  let ok = exchange(
    port, "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
  )
  doAssert "HTTP/1.1 200" in ok, repr(ok)

  server.close()

when defined(posix):
  block:
    let path =
      getTempDir() / "qummy-recv-reset-" & $getCurrentProcessId() & ".txt"
    removeFile(path)
    let saved = dup(STDERR_FILENO)
    doAssert saved >= 0, "dup(stderr) failed"
    let fd = open(path.cstring, O_WRONLY or O_CREAT or O_TRUNC, 0o600)
    doAssert fd >= 0, "open failed"
    doAssert dup2(fd, STDERR_FILENO) >= 0, "dup2 failed"
    discard close(fd)
    flushFile(stderr)
    putEnv("QUMMY_CLOSE_REASONS", "1")

    activeServer = newServer(handler, config = serverConfig(workerThreads = 2))
    var requesterThread: Thread[void]
    createThread(requesterThread, requesterProc)
    activeServer.serve(port)
    joinThread(requesterThread)

    flushFile(stderr)
    discard dup2(saved, STDERR_FILENO)
    discard close(saved)
    delEnv("QUMMY_CLOSE_REASONS")
    let output = readFile(path)
    removeFile(path)

    var resetCount = 0
    for line in output.splitLines():
      if "recv-error errno" in line:
        resetCount += parseInt(line.splitWhitespace()[^1])
    doAssert resetCount >= 1,
      "no recv() error was attributed to an errno; the error branch " &
        "never fired:\n" & output
    echo "  RST mid-request: ", resetCount, " reset(s) counted by errno"

echo "test_recv_reset: OK"
