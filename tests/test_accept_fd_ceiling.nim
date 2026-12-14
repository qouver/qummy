## An accepted socket whose descriptor number is at or above the selector's
## ceiling (RLIMIT_NOFILE soft limit minus one) cannot be registered. The
## server must refuse it as an accept failure and log it at ErrorLevel, not
## drop it silently, and it must keep serving once descriptors come back.

import qummy, ./raw_tcp
import std/[locks, net, nativesockets]
when defined(posix):
  import std/posix

const
  port = Port(8401)
  softLimit = 64
  # The selector refuses descriptors >= softLimit - 1, so the first one it
  # refuses is 63. Kernel still allows 63 because it is below softLimit.
  refusedFd = softLimit - 1

var
  logLock: Lock
  errorLines: seq[string]
  activeServer: Server

proc captureLog(level: LogLevel, args: varargs[string]) {.gcsafe.} =
  if level == ErrorLevel:
    var line = ""
    for a in args: line.add a
    {.cast(gcsafe).}:
      withLock logLock:
        errorLines.add line

proc handler(request: Request) {.gcsafe.} =
  request.respond(200, body = "ok")

when not defined(posix):
  echo "test_accept_fd_ceiling: skipped (posix only)"
else:
  proc openDevNull(): cint =
    open("/dev/null", O_RDONLY)

  proc requesterProc() {.thread.} =
    let server = activeServer
    server.waitUntilReady()

    var savedLimit: RLimit
    doAssert getrlimit(RLIMIT_NOFILE, savedLimit) == 0

    # The client socket is created first, while low descriptors are free, and
    # connected only after the gap is filled, so the server's accept() is the
    # call that receives refusedFd.
    let client = newSocket()
    var held: seq[cint]
    while true:
      let fd = openDevNull()
      doAssert fd >= 0
      if fd >= refusedFd:
        discard close(fd)
        break
      held.add fd
    client.connect("127.0.0.1", port)

    let refusedRead = recvFor(client.getFd, 2000)
    doAssert refusedRead.len == 0,
      "the refused connection must be closed, not answered: " & repr(refusedRead)
    client.close()

    var seen = false
    var snapshot: seq[string]
    {.cast(gcsafe).}:
      withLock logLock:
        snapshot = errorLines
    for line in snapshot:
      if "Error accepting client connection" in line:
        seen = true
    doAssert seen,
      "a socket the selector cannot register must be logged at ErrorLevel as " &
      "an accept failure; ErrorLevel lines were: " & $snapshot
    echo "  refused socket at fd " & $refusedFd & ": logged as an accept failure"

    for fd in held: discard close(fd)
    doAssert setrlimit(RLIMIT_NOFILE, savedLimit) == 0

    let served = exchange(
      port, "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
    doAssert "HTTP/1.1 200" in served,
      "the server must keep serving after descriptors return: " & repr(served)
    echo "  after restoring the limit: 200"
    server.close()

  block:
    var savedLimit: RLimit
    doAssert getrlimit(RLIMIT_NOFILE, savedLimit) == 0
    initLock(logLock)
    var starved = savedLimit
    starved.rlim_cur = softLimit
    doAssert setrlimit(RLIMIT_NOFILE, starved) == 0

    var cfg = defaultServerConfig()
    cfg.workerThreads = 2
    # One reactor: the default is one per core, and each reactor takes about
    # nine descriptors, which exceeds the 64 limit before the server starts.
    cfg.ioThreads = 1
    activeServer = newServer(handler, config = cfg, logHandler = captureLog)
    var requester: Thread[void]
    createThread(requester, requesterProc)
    activeServer.serve(port)
    joinThread(requester)
    doAssert setrlimit(RLIMIT_NOFILE, savedLimit) == 0

  echo "test_accept_fd_ceiling: OK"
