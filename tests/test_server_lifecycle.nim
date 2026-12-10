## AUD-STB-08 & AUD-STB-09: atomic server lifecycle makes concurrent `close()`
## idempotent and TSan-clean, and `destroy(true)` returns after its worker join
## grace window instead of hanging forever on a stuck worker thread.

include qummy
from std/strutils import startsWith, formatFloat, ffDecimal, find

const port = Port(8143)

var
  activeServer: Server
  serveFinished: Atomic[bool]
  inStuckHandler: Atomic[bool]
  releaseStuck: Atomic[bool]
  loggedStuck: Atomic[bool]
  serveThread: Thread[void]
  closeThreads: array[4, Thread[void]]

proc openLocal(p: Port): SocketHandle =
  result = createNativeSocket(
    Domain.AF_INET, SockType.SOCK_STREAM, Protocol.IPPROTO_TCP, false
  )
  doAssert result != osInvalidSocket
  let ai = getAddrInfo(
    "localhost", p, Domain.AF_INET, SockType.SOCK_STREAM, Protocol.IPPROTO_TCP
  )
  try:
    doAssert result.connect(ai.ai_addr, ai.ai_addrlen.SockLen) == 0
  finally:
    freeAddrInfo(ai)

proc sendStr(sock: SocketHandle, data: string) =
  doAssert sock.send(data.cstring, data.len.cint, 0) == data.len

proc recvAll(sock: SocketHandle): string =
  var buf = newString(1024)
  while true:
    var readable = @[sock]
    if selectRead(readable, 3000) == 0:
      break
    let n = sock.recv(buf[0].addr, buf.len.cint, 0)
    if n <= 0:
      break
    result.add buf[0 ..< n]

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
    discard
  serveFinished.store(true, moRelease)

proc closerProc() {.thread.} =
  activeServer.close()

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
  var cfg = defaultServerConfig()
  cfg.workerThreads = 2
  cfg.shutdownDrainTimeout = 0.2
  activeServer = newServer(handler, config = cfg)
  createThread(serveThread, serveProc)
  activeServer.waitUntilReady()

  let sock = openLocal(port)
  sock.sendStr("GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
  let resp = sock.recvAll()
  sock.close()
  doAssert resp.startsWith("HTTP/1.1 200"), repr(resp)

  for i in 0 ..< closeThreads.len:
    createThread(closeThreads[i], closerProc)
  joinThreads(closeThreads)

  doAssert waitFlag(serveFinished, 3000), "serve did not finish after concurrent close()"
  joinThread(serveThread)
  echo "  concurrent close() from 4 threads: idempotent and clean"

# 3. Stuck worker does not hang destroy(true) past drain + 1s grace window.
block:
  serveFinished.store(false, moRelease)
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

  let client = openLocal(port)
  client.sendStr("GET /stuck HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
  doAssert waitFlag(inStuckHandler, 2000), "handler never entered /stuck"

  let closedAt = getMonoTime().ticks
  activeServer.close()

  # Must return within ~1.2 s (0.2 s drain + 1.0 s grace), well before 4 s,
  # while the worker is still blocked (releaseStuck == false).
  doAssert waitFlag(serveFinished, 4000),
    "destroy(true) hung indefinitely on a stuck worker"
  let elapsed = float64(getMonoTime().ticks - closedAt) / 1e9
  doAssert not releaseStuck.load(moAcquire)
  doAssert loggedStuck.load(moAcquire), "stuck worker was not logged"
  joinThread(serveThread)
  client.close()

  # Release the stuck worker and join it cleanly so TSan reports 0 thread leaks.
  releaseStuck.store(true, moRelease)
  joinThread(activeServer.impl.workerThreads[0])
  echo "  stuck worker: serve returned in ", formatFloat(elapsed, ffDecimal, 2),
    "s with ErrorLevel warning"

echo "Done"
