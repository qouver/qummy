## AUD-STB-08 & AUD-STB-09: concurrent `close()` is idempotent and TSan-clean,
## and `destroy(true)` returns after its worker join grace window when a worker
## is stuck.

import qummy, qummy/private/server_types {.all.}, ./raw_tcp
import std/[atomics, monotimes, nativesockets, os]

const port = Port(8143)

var
  activeServer: Server
  serveFinished: Atomic[bool]
  serveFailed: Atomic[bool]
  inStuckHandler: Atomic[bool]
  releaseStuck: Atomic[bool]
  loggedStuck: Atomic[bool]
  startClosers: Atomic[bool]
  serveThread: Thread[void]
  closeThreads: array[4, Thread[void]]

proc handler(request: Request) {.gcsafe.} =
  if request.path == "/stuck":
    inStuckHandler.store(true, moRelease)
    while not releaseStuck.load(moAcquire):
      sleep(10)
    request.respond(200, body = "released")
  else:
    request.respond(200, body = "ok")

proc logHandler(level: LogLevel, args: varargs[string]) {.gcsafe.} =
  if level == ErrorLevel:
    for arg in args:
      if arg.find("stuck worker") >= 0:
        loggedStuck.store(true, moRelease)

proc serveProc() {.thread.} =
  try:
    activeServer.serve(port)
  except Exception:
    serveFailed.store(true, moRelease)
  serveFinished.store(true, moRelease)

proc closerProc() {.thread.} =
  activeServer.close()

proc gatedCloserProc() {.thread.} =
  let server = activeServer
  while not startClosers.load(moAcquire):
    cpuRelax()
  server.close()

proc waitFlag(flag: var Atomic[bool], ms: int): bool =
  let deadline = getMonoTime().ticks + int64(ms) * 1_000_000
  while getMonoTime().ticks < deadline:
    if flag.load(moAcquire):
      return true
    sleep(5)

# 1. close() before serve() tears down cleanly.
block:
  var cfg = defaultServerConfig()
  cfg.workerThreads = 2
  let s = newServer(handler, config = cfg)
  s.close()
  echo "  close() before serve(): destroyed cleanly"

# 2. Concurrent close() from multiple threads while serving is idempotent.
block:
  serveFinished.store(false, moRelease)
  serveFailed.store(false, moRelease)
  var cfg = defaultServerConfig()
  cfg.workerThreads = 2
  cfg.shutdownDrainTimeout = 5.0
  activeServer = newServer(handler, config = cfg)
  createThread(serveThread, serveProc)
  activeServer.waitUntilReady()

  let sock = openTcpSocket(port)
  sock.sendAll("GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
  let resp = sock.recvUntilClose()
  sock.close()
  doAssert resp.startsWith("HTTP/1.1 200"), repr(resp)

  # Hold serve() in its drain with one in-flight request until every closer has
  # returned. Otherwise a closer can start after serve() has already drained and
  # freed the server, which is the documented invalid use of the handle.
  inStuckHandler.store(false, moRelease)
  releaseStuck.store(false, moRelease)
  let stuckSock = openTcpSocket(port)
  stuckSock.sendAll("GET /stuck HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
  doAssert waitFlag(inStuckHandler, 2000), "handler never entered /stuck"

  for i in 0 ..< closeThreads.len:
    createThread(closeThreads[i], closerProc)
  joinThreads(closeThreads)
  releaseStuck.store(true, moRelease)
  discard stuckSock.recvUntilClose()
  stuckSock.close()

  doAssert waitFlag(serveFinished, 3000), "serve did not finish after concurrent close()"
  joinThread(serveThread)
  doAssert not serveFailed.load(moAcquire), "serve raised during shutdown"
  echo "  concurrent close() from 4 threads: idempotent and clean"

# 3. Stuck worker does not hang destroy(true) past drain + 1s grace window.
block:
  serveFinished.store(false, moRelease)
  serveFailed.store(false, moRelease)
  inStuckHandler.store(false, moRelease)
  releaseStuck.store(false, moRelease)
  loggedStuck.store(false, moRelease)

  var cfg = defaultServerConfig()
  cfg.workerThreads = 1
  cfg.shutdownDrainTimeout = 0.2
  activeServer = newServer(
    handler,
    logHandler = logHandler,
    config = cfg
  )
  createThread(serveThread, serveProc)
  activeServer.waitUntilReady()

  let client = openTcpSocket(port)
  client.sendAll("GET /stuck HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
  doAssert waitFlag(inStuckHandler, 2000), "handler never entered /stuck"

  let closedAt = getMonoTime().ticks
  activeServer.close()

  # Must return within ~1.2 s (0.2 s drain + 1.0 s grace), well before 4 s,
  # while the worker is still blocked.
  doAssert waitFlag(serveFinished, 4000),
    "destroy(true) hung indefinitely on a stuck worker"
  let elapsed = float64(getMonoTime().ticks - closedAt) / 1e9
  doAssert loggedStuck.load(moAcquire), "stuck worker was not logged"
  joinThread(serveThread)
  doAssert not serveFailed.load(moAcquire), "serve raised during shutdown"
  client.close()

  # Release the stuck worker and join it cleanly so TSan reports 0 thread leaks.
  releaseStuck.store(true, moRelease)
  joinThread(activeServer.impl.workerThreads[0])
  echo "  stuck worker: serve returned in ", formatFloat(elapsed, ffDecimal, 2),
    "s with ErrorLevel warning"

# 4. Stress: serve must not free the server while a losing close() caller is
# still inside close(). Each round releases four closers at once; under TSan a
# loser touching freed memory reports a race against destroy's dealloc.
block:
  var cfg = defaultServerConfig()
  cfg.workerThreads = 1
  cfg.shutdownDrainTimeout = 5.0
  for round in 0 ..< 40:
    serveFinished.store(false, moRelease)
    serveFailed.store(false, moRelease)
    startClosers.store(false, moRelease)
    activeServer = newServer(handler, config = cfg)
    createThread(serveThread, serveProc)
    activeServer.waitUntilReady()
    # One in-flight request holds serve() in its drain until every closer has
    # returned, so no closer can start after serve() has freed the server.
    inStuckHandler.store(false, moRelease)
    releaseStuck.store(false, moRelease)
    let stuckSock = openTcpSocket(port)
    stuckSock.sendAll("GET /stuck HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
    doAssert waitFlag(inStuckHandler, 2000), "handler never entered /stuck in round " & $round
    for i in 0 ..< closeThreads.len:
      createThread(closeThreads[i], gatedCloserProc)
    startClosers.store(true, moRelease)
    joinThreads(closeThreads)
    releaseStuck.store(true, moRelease)
    discard stuckSock.recvUntilClose()
    stuckSock.close()
    doAssert waitFlag(serveFinished, 3000), "serve hung in round " & $round
    joinThread(serveThread)
    doAssert not serveFailed.load(moAcquire), "serve raised in round " & $round
  echo "  40 rounds of 4 concurrent close() callers: serve returned cleanly"

# 5. Shutdown with a per-peer connection limit frees the limiter and returns.
block:
  serveFinished.store(false, moRelease)
  serveFailed.store(false, moRelease)
  var cfg = defaultServerConfig()
  cfg.workerThreads = 2
  cfg.maxConnectionsPerPeer = 4
  cfg.shutdownDrainTimeout = 5.0
  activeServer = newServer(handler, config = cfg)
  createThread(serveThread, serveProc)
  activeServer.waitUntilReady()
  doAssert activeServer.impl.peerLimiter != nil, "maxConnectionsPerPeer did not enable the limiter"

  let sock = openTcpSocket(port)
  sock.sendAll("GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
  let resp = sock.recvUntilClose()
  sock.close()
  doAssert resp.startsWith("HTTP/1.1 200"), repr(resp)

  activeServer.close()
  doAssert waitFlag(serveFinished, 3000), "serve did not finish after close() with a peer limiter"
  joinThread(serveThread)
  doAssert not serveFailed.load(moAcquire), "serve raised during shutdown with a peer limiter"
  echo "  shutdown with maxConnectionsPerPeer: limiter freed, serve returned cleanly"

# 6. A reactor-0 loop failure stops the IO threads, and serve() raises.
block:
  serveFinished.store(false, moRelease)
  serveFailed.store(false, moRelease)
  var cfg = defaultServerConfig()
  cfg.workerThreads = 2
  cfg.ioThreads = 2
  cfg.shutdownDrainTimeout = 5.0
  activeServer = newServer(handler, config = cfg)
  injectReactorLoopFailure = true
  createThread(serveThread, serveProc)
  doAssert waitFlag(serveFinished, 5000), "serve did not return after a reactor-0 loop failure"
  joinThread(serveThread)
  doAssert serveFailed.load(moAcquire), "serve did not raise after a reactor-0 loop failure"
  doAssert not injectReactorLoopFailure, "the reactor loop failure seam was not consumed"
  echo "  reactor-0 loop failure: IO threads stopped and serve() raised"

echo "Done"
