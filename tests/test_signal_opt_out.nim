## With installSignalHandlers = false, serve leaves the process's SIGHUP
## handler alone: a SIGHUP runs the application's handler, does not close the
## server, and the server keeps answering requests until close() is called.

import qummy, ./raw_tcp
import std/[atomics, os]
when defined(posix):
  import std/posix

const
  port = Port(8402)

var
  activeServer: Server
  hupCount: Atomic[int]

proc handler(request: Request) {.gcsafe.} =
  request.respond(200, body = "ok")

when not defined(posix):
  echo "test_signal_opt_out: skipped (posix only)"
else:
  proc onHup(sig: cint) {.noconv.} =
    discard hupCount.fetchAdd(1, moRelaxed)

  proc requesterProc() {.thread.} =
    let server = activeServer
    server.waitUntilReady()

    doAssert exchange(port, "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
      .contains("HTTP/1.1 200")

    doAssert posix.kill(posix.getpid(), SIGHUP) == 0
    var waited = 0
    while hupCount.load(moRelaxed) == 0 and waited < 2000:
      sleep(10)
      inc waited, 10
    doAssert hupCount.load(moRelaxed) == 1,
      "the application's SIGHUP handler must run exactly once"
    echo "  application SIGHUP handler ran"

    let served = exchange(port, "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
    doAssert served.contains("HTTP/1.1 200"),
      "a SIGHUP must not close the server: " & repr(served)
    echo "  server still answers after SIGHUP"

    server.close()

  block:
    var sa: Sigaction
    sa.sa_handler = onHup
    doAssert sigemptyset(sa.sa_mask) == 0
    sa.sa_flags = 0
    doAssert sigaction(SIGHUP, sa, nil) == 0

    var cfg = defaultServerConfig()
    cfg.workerThreads = 2
    cfg.installSignalHandlers = false
    activeServer = newServer(handler, config = cfg)
    var requester: Thread[void]
    createThread(requester, requesterProc)
    activeServer.serve(port)
    joinThread(requester)

  echo "test_signal_opt_out: OK"
