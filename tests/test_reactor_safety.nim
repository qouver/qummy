## Regression tests for reactor safety:
## - `afterSend` empty-queue guard & `{Read, Write}` co-occurrence under `inlineHandler = true`
## - `reactorFailed` aborts secondary reactor drain immediately instead of waiting for `shutdownDrainTimeout`
## - a failed `serve` releases the server object

import qummy {.all.}, qummy/private/[listener, reactor, server_types], ./raw_tcp
import std/[atomics, monotimes, nativesockets, os, strutils]

const
  inlinePort = Port(8315)
  abortPort = Port(8316)
  releasePort = Port(8334)

# 1. Direct unit test: `afterSend` on an empty outgoingBuffers returns false (no IndexDefect).
block:
  proc noop(request: Request) {.gcsafe.} =
    request.respond(200)
  var cfg = defaultServerConfig()
  cfg.workerThreads = 1
  let s = newServer(noop, config = cfg)
  let entry = DataEntry(kind: ClientSocketEntry)
  doAssert not s.impl.reactors[0].afterSend(SocketHandle(1), entry)
  s.close()
  echo "  afterSend empty outgoingBuffers guard: ok"

# 2. Live `{Read, Write}` co-occurrence stress under `inlineHandler = true`.
block:
  const bigSize = 512 * 1024
  let bigBody = repeat('X', bigSize)
  var srv: Server
  var th: Thread[void]

  proc inlineH(request: Request) {.gcsafe.} =
    case request.path
    of "/big":
      {.gcsafe.}:
        request.respond(200, body = bigBody)
    of "/small":
      request.respond(200, body = "[SMALL-OK]")
    else:
      request.respond(404)

  proc runSrv() {.thread.} =
    {.gcsafe.}:
      srv.serve(inlinePort)

  var cfg = defaultServerConfig()
  cfg.workerThreads = 0
  cfg.inlineHandler = true
  cfg.shutdownDrainTimeout = 1.5
  srv = newServer(inlineH, config = cfg)
  createThread(th, runSrv)
  srv.waitUntilReady()

  try:
    for iter in 0 ..< 15:
      let sock = openTcpSocket(inlinePort, receiveBufferBytes = 4096)
      defer: sock.close()
      # Trigger srWouldBlock on a large response so Write is armed alongside Read.
      sock.sendAll("GET /big HTTP/1.1\r\nHost: localhost\r\n\r\n")
      sleep(10) # puts Request 2 in a later TCP segment than Request 1
      # Send Request 2 while Response 1 is still pending in kernel/outgoingBuffers,
      # then drain both responses so Write and Read fire together on the reactor.
      sock.sendAll("GET /small HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      let raw = sock.recvUntilClose()
      doAssert responseCount(raw) == 2, "iter " & $iter & " count=" & $responseCount(raw)
      doAssert raw.endsWith("[SMALL-OK]"), "iter " & $iter & " missing tail"
      doAssert raw.len > bigSize + 20, "iter " & $iter & " truncated len=" & $raw.len
    echo "  inline {Read, Write} co-occurrence x15: ok"
  finally:
    srv.close()
    joinThread(th)

# 3. `reactorFailed` aborts secondary reactor drain immediately even when
#    `shutdownDrainTimeout` is long (10s) and a client holds a socket open.
block:
  var srv: Server
  var th: Thread[void]
  var failedMsg = ""

  proc slowH(request: Request) {.gcsafe.} =
    sleep(300) # keeps both requests in flight when the reactor fails
    request.respond(200, body = "ok")

  proc runSrv() {.thread.} =
    try:
      {.gcsafe.}:
        srv.serve(abortPort)
    except QummyError as e:
      {.gcsafe.}:
        failedMsg = e.msg

  var cfg = defaultServerConfig()
  cfg.workerThreads = 2
  cfg.ioThreads = 2
  cfg.shutdownDrainTimeout = 10.0
  srv = newServer(slowH, config = cfg)
  createThread(th, runSrv)
  srv.waitUntilReady()

  let sock1 = openTcpSocket(abortPort)
  let sock2 = openTcpSocket(abortPort)
  try:
    sock1.sendAll("GET /a HTTP/1.1\r\nHost: localhost\r\n\r\n")
    sock2.sendAll("GET /b HTTP/1.1\r\nHost: localhost\r\n\r\n")
    # Both requests are inside the handler, so the clients hold open sockets.
    for _ in 0 ..< 300:
      if srv.metrics().busyWorkers >= 2: break
      sleep(10)
    doAssert srv.metrics().busyWorkers >= 2, "the requests never reached a worker"
    let t0 = getMonoTime().ticks
    # Simulate another reactor failing: secondary reactors must exit immediately
    # instead of entering a 10s shutdown drain.
    srv.impl.reactorFailed.store(true, moRelease)
    for r in srv.impl.reactors:
      if r != nil and hasSelectEvent(r.shutdown):
        srv.trigger(r.shutdown)
    joinThread(th)
    let elapsedMs = (getMonoTime().ticks - t0) div 1_000_000
    doAssert elapsedMs < 2000, "reactorFailed stalled in drain: " & $elapsedMs & "ms"
    doAssert "Reactor loop failed" in failedMsg, repr(failedMsg)
    echo "  reactorFailed immediate shutdown abort (" & $elapsedMs & "ms): ok"
    # Every reactor exited, so the failure path must close the client
    # sockets and release the port instead of leaking them.
    doAssert sock1.closedWithin(2000), "client socket left open after reactor failure"
    try:
      createListenerSocket("localhost", abortPort, reusePort = false).close()
    except OSError as e:
      doAssert false, "port still bound after reactor failure: " & e.msg
    echo "  reactorFailed closes listener and client sockets: ok"
  finally:
    sock1.close()
    sock2.close()

# 4. A failed `serve` releases the server object. The log handler's environment
#    holds the only reference to a probe, so the probe's destructor runs when
#    the server's fields are destroyed.
var
  probesFreed: Atomic[int]
  releaseSrv: Server

type
  ReleaseProbeObj = object
    marker: int
  ReleaseProbe = ref ReleaseProbeObj

proc `=destroy`(probe: var ReleaseProbeObj) =
  discard probesFreed.fetchAdd(1, moRelaxed)

proc probedLogger(): LogHandler =
  let probe = ReleaseProbe(marker: 1)
  result = proc (level: LogLevel, args: varargs[string]) {.gcsafe.} =
    inc probe.marker

proc failReactors() {.thread.} =
  # Runs beside `serve` on the main thread: the server and its closure are
  # created and freed on one thread, so ORC never frees across threads.
  releaseSrv.waitUntilReady()
  releaseSrv.impl.reactorFailed.store(true, moRelease)
  for r in releaseSrv.impl.reactors:
    if r != nil and hasSelectEvent(r.shutdown):
      releaseSrv.trigger(r.shutdown)

proc releaseAnswer(request: Request) {.gcsafe.} =
  request.respond(200, body = "ok")

proc makeReleaseServer(): Server =
  # The helper keeps the caller from holding a temporary copy of the log handler.
  var cfg = defaultServerConfig()
  cfg.workerThreads = 2
  cfg.ioThreads = 2
  result = newServer(releaseAnswer, nil, probedLogger(), cfg)

block:
  releaseSrv = makeReleaseServer()
  doAssert probesFreed.load(moAcquire) == 0, "probe freed at server creation"
  var helper: Thread[void]
  createThread(helper, failReactors)
  var raised = false
  try:
    releaseSrv.serve(releasePort)
  except QummyError:
    raised = true
  joinThread(helper)
  doAssert raised, "serve returned instead of raising"
  doAssert probesFreed.load(moAcquire) == 1,
    "server object not released after reactor failure: " & $probesFreed.load(moAcquire)
  echo "  reactor failure releases the server object: ok"

echo "Done"
