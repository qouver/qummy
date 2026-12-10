## Out of file descriptors is the server's condition, not the client's: a
## static file whose open() fails EMFILE must answer 503 with Retry-After,
## never 404 (which claims the file is missing) and never 500. The rlimit is
## lowered in-process after the keep-alive connection is established - a
## fresh connect would die in accept() first, a different failure branch -
## and restored before the same route re-proves the file serves. The test
## binary is its own process, so nothing outside it ever sees the low limit.

import qummy, qummy/static_files, ./raw_tcp
import std/[nativesockets, os]
when defined(posix):
  import std/posix

const
  port = Port(8196)

proc servedFile(): string = "/tmp/qummy_static_fd_exhausted_" & $getCurrentProcessId() & ".txt"

var activeServer: Server

proc handler(request: Request) {.gcsafe.} =
  if request.path == "/file":
    request.respondFile(servedFile())
  else:
    request.respond(200, body = "ok")

when defined(posix):
  proc requesterProc() {.thread.} =
    let server = activeServer
    server.waitUntilReady()

    let socket = openTcpSocket(port)
    defer: socket.close()

    # Establish and accept the keep-alive connection while descriptors are
    # still plentiful; every request below rides this one socket, so the
    # starved open() is the only call that can fail.
    sendAll(socket, "GET / HTTP/1.1\r\nHost: x\r\n\r\n")
    let warm = recvFor(socket, 500)
    doAssert "HTTP/1.1 200" in warm, repr(warm)

    var savedLimit: RLimit
    doAssert getrlimit(RLIMIT_NOFILE, savedLimit) == 0
    var starved = savedLimit
    starved.rlim_cur = 8
    doAssert setrlimit(RLIMIT_NOFILE, starved) == 0

    sendAll(socket, "GET /file HTTP/1.1\r\nHost: x\r\n\r\n")
    let refused = recvFor(socket, 500)

    doAssert setrlimit(RLIMIT_NOFILE, savedLimit) == 0

    doAssert "HTTP/1.1 503" in refused,
      "an fd-starved open() must answer 503, not " & repr(refused)
    doAssert "Retry-After: 1" in refused, repr(refused)
    echo "  open() EMFILE: 503 with Retry-After"

    # The same route serves once descriptors are back: the 503 above was the
    # rlimit, not a broken handler.
    let served = exchange(
      port,
      "GET /file HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
    )
    doAssert "HTTP/1.1 200" in served, repr(served)
    doAssert "qummy-fd-exhausted-body" in served, repr(served)
    echo "  after restoring the limit: 200 with the file body"

    server.close()

  block:
    writeFile(servedFile(), "qummy-fd-exhausted-body")
    var cfg = defaultServerConfig()
    cfg.workerThreads = 2
    activeServer = newServer(handler, config = cfg)
    var requesterThread: Thread[void]
    createThread(requesterThread, requesterProc)
    activeServer.serve(port)
    joinThread(requesterThread)
    removeFile(servedFile())

echo "test_static_fd_exhausted: OK"
