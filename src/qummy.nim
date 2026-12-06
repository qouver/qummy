when not defined(nimdoc):
  when not defined(gcArc) and not defined(gcOrc) and not defined(gcAtomicArc):
    {.error: "Using --mm:arc, --mm:orc or --mm:atomicArc is required by Qummy.".}

when not compileOption("threads"):
  {.error: "Using --threads:on is required by Qummy.".}

import qummy/common, qummy/health, qummy/internal, qummy/ip_limits,
    qummy/listener, qummy/metrics, qummy/reactor, qummy/response_io,
    qummy/server_types, qummy/shutdown_signals, qummy/trusted_proxy,
    qummy/workers, std/[atomics, cpuinfo, locks, monotimes,
    nativesockets, os, selectors, times], webby/[httpheaders, queryparams]

when defined(posix) and not defined(nimdoc):
  import std/posix

export Port, common, httpheaders, queryparams, ip_limits.normalizePeerKey
export trusted_proxy.clientIp, trusted_proxy.validateOrigin,
  trusted_proxy.parseCidr, trusted_proxy.matchesCidr
when defined(posix) and not defined(nimdoc):
  export unlinkUnixSocketIfOwned
export server_types.WebSocketVersionError, server_types.BadRequestError,
  server_types.RequestObj, server_types.Request, server_types.ResponseStream,
  server_types.WebSocket, server_types.Message, server_types.WebSocketEvent,
  server_types.MessageKind, server_types.ServerConfig,
  server_types.RequestHandler, server_types.Middleware,
  server_types.RequestErrorHandler, server_types.WebSocketHandler,
  server_types.Server, server_types.ServerMetrics, server_types.metrics,
  server_types.`$`, server_types.hash, server_types.isResponded,
  server_types.allowedMethods
{.push warning[Deprecated]: off.}
export server_types.responded
{.pop.}
export response_io.send, response_io.close, response_io.respond,
  response_io.startStream, response_io.writeChunk, response_io.finish,
  response_io.upgradeToWebSocket, response_io.mergeResponseHeaders
export metrics.prometheusMetrics, metrics.formatPrometheus,
  metrics.metricsHandler
export health.ReadinessCheck, health.healthHandler, health.readinessHandler

proc destroy(server: Server, joinThreads: bool) {.raises: [].} =
  server.impl.lifecycleState.store(ssClosed.uint8, moRelease)
  if server.impl.unixSocketOwned:
    # PERF-7: remove the socket file only while it is still the one this
    # server bound; another server may have replaced it in the meantime.
    server.impl.unixSocketOwned = false
    unlinkUnixSocketIfOwned(
      server.impl.unixSocketPath, server.impl.unixSocketDev,
      server.impl.unixSocketIno
    )
  server.signalWorkerLanesShutdown()
  if joinThreads:
    server.closeReactorResources()
    if server.impl.peerLimiter != nil:
      destroy(server.impl.peerLimiter)
      server.impl.peerLimiter = nil
    var allWorkersExited = true
    if server.impl.threadsStarted > 0:
      let joinDeadline = getMonoTime().ticks + workerJoinGraceNs
      while server.impl.exitedWorkers.load(moAcquire) < server.impl.threadsStarted:
        if getMonoTime().ticks >= joinDeadline:
          allWorkersExited = false
          break
        sleep(5)
    if not allWorkersExited:
      let stuck = server.impl.threadsStarted - server.impl.exitedWorkers.load(moAcquire)
      server.log(
        ErrorLevel,
        "Shutdown timed out waiting for ", $stuck,
        " stuck worker thread(s); leaving server allocated to avoid use-after-free"
      )
      return
    for i in 0 ..< server.impl.threadsStarted:
      joinThread(server.impl.workerThreads[i])
    server.drainWorkerLanes()
    for i in 0 ..< server.impl.requestPoolLen:
      deallocShared(server.impl.requestPool[i])
    server.impl.requestPoolLen = 0
    for r in server.impl.reactors:
      if r == nil:
        continue
      destroyReactor(r)
    server.impl.reactors.setLen(0)
    if server.impl.laneLocksInitialized:
      server.deinitWorkerLanes()
    if server.impl.locksInitialized:
      deinitLock(server.impl.websocketQueuesLock)
      deinitLock(server.impl.requestPoolLock)
    {.gcsafe.}:
      # Nim 2.2.6 cannot prove synthesized `=destroy` on a `ptr` object is gcsafe.
      `=destroy`(server[])
    deallocShared(server)
  else:
    # This is not a clean exit, leak to avoid potential segfaults for now
    # The process is likely going to be exiting anyway
    discard


proc waitCloseSignaling(server: Server) {.raises: [].} =
  ## Ensures a concurrent `close()` that won `ssServing -> ssClosing` has
  ## finished iterating `server.reactors` before `destroy()` frees them.
  var expected = ssServing.uint8
  if not server.impl.lifecycleState.compareExchange(
    expected, ssClosed.uint8, moAcquireRelease, moAcquire
  ):
    if expected == ssClosing.uint8:
      while not server.impl.closeSignalingDone.load(moAcquire):
        sleep(1)

proc isDraining*(server: Server): bool {.raises: [], gcsafe.} =
  ## True once `close()` has begun shutting the server down: the flag is
  ## stored before the drain wait starts, so a readiness probe flips to 503
  ## while in-flight requests are still being answered. A nil server
  ## reports true (fail closed). Lock-free: one atomic load.
  server == nil or server.impl.drainingFlag.load(moAcquire)

proc close*(server: Server) {.raises: [], gcsafe.} =
  ## Cleanly stops and deallocates the server.
  ## In-flight request handler calls will be allowed to finish.
  ## No additional handler calls will be dispatched even if they are queued.
  ## Safe to call concurrently from multiple threads while the server is
  ## running. Once `close` or `serve` has returned the handle is invalid —
  ## do not call `close` again on it.
  # Before any state transition: a readiness probe must see the drain the
  # moment shutdown begins, not after the reactors wind down.
  server.impl.drainingFlag.store(true, moRelease)
  var state = server.impl.lifecycleState.load(moAcquire)
  while true:
    if state == ssInit.uint8:
      if server.impl.lifecycleState.compareExchange(
        state, ssClosing.uint8, moAcquireRelease, moAcquire
      ):
        server.destroy(true)
        return
    elif state == ssServing.uint8:
      if server.impl.lifecycleState.compareExchange(
        state, ssClosing.uint8, moAcquireRelease, moAcquire
      ):
        for r in server.impl.reactors:
          if r != nil and hasSelectEvent(r.shutdown):
            server.trigger(r.shutdown)
        server.impl.closeSignalingDone.store(true, moRelease)
        return
    else:
      return

proc stopStartedReactors(server: Server) {.raises: [].} =
  for i in 1 ..< server.impl.reactorThreadsStarted + 1:
    server.trigger(server.impl.reactors[i].shutdown)
  for i in 0 ..< server.impl.reactorThreadsStarted:
    joinThread(server.impl.reactorThreads[i])

proc runReactors(
  server: Server,
  signalWatch: var ShutdownSignalWatch
) {.raises: [QummyError].} =
  when defined(linux) and not defined(nimdoc):
    discard posix.signal(SIGPIPE, SIG_IGN)
  server.impl.serving.store(true, moRelease)

  var loopFailed = false
  try:
    server.impl.reactors[0].loopForever()
  except Exception as e:
    loopFailed = true
    server.log(ErrorLevel, e.msg & "\n" & e.getStackTrace())
    server.impl.reactorFailed.store(true, moRelease)
    for i in 1 ..< server.config.ioThreads:
      server.trigger(server.impl.reactors[i].shutdown)
    let joinDeadline = getMonoTime().ticks + workerJoinGraceNs
    while server.impl.exitedReactors.load(moAcquire) < server.impl.reactorThreadsStarted:
      if getMonoTime().ticks >= joinDeadline:
        break
      sleep(5)
    if server.impl.exitedReactors.load(moAcquire) == server.impl.reactorThreadsStarted:
      for i in 0 ..< server.impl.reactorThreadsStarted:
        joinThread(server.impl.reactorThreads[i])
    server.waitCloseSignaling()
    # Stop (and join) the watcher before destroying the server it would
    # close, or a signal landing in the gap calls into freed memory.
    stopShutdownSignalWatch(signalWatch)
    server.destroy(false)
    raise currentExceptionAsQummyError()

  if not loopFailed:
    for i in 0 ..< server.impl.reactorThreadsStarted:
      joinThread(server.impl.reactorThreads[i])
    server.waitCloseSignaling()
    stopShutdownSignalWatch(signalWatch)
    if server.impl.reactorFailed.load(moAcquire):
      server.destroy(false)
      raise newException(QummyError, "Reactor loop failed")
    server.destroy(true)

proc serve*(
  server: Server,
  port: Port,
  address = "localhost"
) {.raises: [QummyError].} =
  ## Serves on the address and port (default localhost; use "0.0.0.0" for
  ## IPv4 wildcard, "::" for IPv6/dual-stack wildcard with caution, or "::1"
  ## for IPv6 loopback). Does not return unless `close()` is called from
  ## another thread. On POSIX, SIGTERM and SIGHUP run the full
  ## `shutdownDrainTimeout` drain via `close()`; the previous handlers are
  ## restored when `serve` returns. There is no config reload.

  var expected = ssInit.uint8
  if not server.impl.lifecycleState.compareExchange(
    expected, ssServing.uint8, moAcquireRelease, moAcquire
  ):
    raise newException(QummyError, "Server already serving or closed")

  try:
    when defined(linux) and not defined(nimdoc):
      let
        reusePort = server.config.ioThreads > 1
        (_, listenerDomain) = listenerBindTarget(address)
      server.impl.reactors[0].socket = createListenerSocket(address, port, reusePort)
      let boundPort =
        if reusePort and port == Port(0):
          server.impl.reactors[0].socket.getLocalAddr(listenerDomain)[1]
        else:
          port
      server.impl.reactors[0].selector.registerHandle2(
        server.impl.reactors[0].socket, {Read}, DataEntry(kind: ServerSocketEntry)
      )
      for i in 1 ..< server.config.ioThreads:
        server.impl.reactors[i].socket =
          createListenerSocket(address, boundPort, reusePort = true)
        server.impl.reactors[i].selector.registerHandle2(
          server.impl.reactors[i].socket, {Read}, DataEntry(kind: ServerSocketEntry)
        )
    else:
      server.impl.reactors[0].socket =
        createListenerSocket(address, port, reusePort = false)
      server.impl.reactors[0].selector.registerHandle2(
        server.impl.reactors[0].socket, {Read}, DataEntry(kind: ServerSocketEntry)
      )

    for i in 1 ..< server.config.ioThreads:
      createThread(server.impl.reactorThreads[i - 1], reactorProc, server.impl.reactors[i])
      inc server.impl.reactorThreadsStarted
  except Exception:
    # Stop secondary reactors already spawned before destroying shared state.
    server.stopStartedReactors()
    server.waitCloseSignaling()
    server.destroy(true)
    raise currentExceptionAsQummyError()

  var signalWatch = installShutdownSignalWatch(server, close)
  defer: stopShutdownSignalWatch(signalWatch)
  server.runReactors(signalWatch)

proc serveUnix*(
  server: Server,
  socketPath: string,
  permissions: int = 0o660
) {.raises: [QummyError].} =
  ## Serves on an `AF_UNIX` stream socket at `socketPath`. POSIX only.
  ##
  ## The file is created with `permissions` (default `0o660`). An existing
  ## socket is replaced only when nothing is listening on it; a live socket,
  ## or any regular file at that path, raises `QummyError`. On `close()` the
  ## file is removed only if this server still owns it. Like `serve`, SIGTERM
  ## and SIGHUP run the full shutdown drain and the prior handlers are
  ## restored when `serveUnix` returns.
  when not defined(posix) or defined(nimdoc):
    raise newException(QummyError, "serveUnix requires a POSIX target")
  else:
    var expected = ssInit.uint8
    if not server.impl.lifecycleState.compareExchange(
      expected, ssServing.uint8, moAcquireRelease, moAcquire
    ):
      raise newException(QummyError, "Server already serving or closed")

    try:
      let socket = createUnixListenerSocket(socketPath, permissions)
      server.impl.reactors[0].socket = socket
      server.impl.unixListener = true
      var bound: Stat
      if lstat(socketPath.cstring, bound) == 0:
        server.impl.unixSocketPath = socketPath
        server.impl.unixSocketDev = bound.st_dev.uint64
        server.impl.unixSocketIno = bound.st_ino.uint64
        server.impl.unixSocketOwned = true
      try:
        server.impl.reactors[0].selector.registerHandle2(
          socket, {Read}, DataEntry(kind: ServerSocketEntry)
        )
      except IOSelectorsException:
        server.impl.reactors[0].socket = osInvalidSocket
        socket.close()
        if not server.impl.unixSocketOwned:
          discard unlink(socketPath.cstring)
        raise newException(QummyError, "Unable to register the Unix listener")
      for i in 1 ..< server.config.ioThreads:
        createThread(server.impl.reactorThreads[i - 1], reactorProc, server.impl.reactors[i])
        inc server.impl.reactorThreadsStarted
    except Exception:
      server.stopStartedReactors()
      server.waitCloseSignaling()
      server.destroy(true)
      raise currentExceptionAsQummyError()

    var signalWatch = installShutdownSignalWatch(server, close)
    defer: stopShutdownSignalWatch(signalWatch)
    server.runReactors(signalWatch)

proc defaultServerConfig*(): ServerConfig {.raises: [], gcsafe.} =
  ## Returns the default `ServerConfig` with production bounds and deadlines.
  ServerConfig(
    workerThreads: max(countProcessors() * 10, 1),
    ioThreads: max(countProcessors(), 1),
    inlineHandler: false,
    tcpNoDelay: true,
    maxHeadersLen: 8 * 1024,
    maxBodyLen: 1024 * 1024,
    maxMessageLen: 64 * 1024,
    maxConnections: 4096,
    maxQueuedTasks: 4096,
    maxQueuedBytes: 4 * 1024 * 1024,
    maxQueuedEventBytes: defaultMaxQueuedEventBytes,
    maxAwaitingDispatch: defaultMaxAwaitingDispatch,
    headerTimeout: 10.0,
    bodyTimeout: 60.0,
    idleTimeout: 10.0,
    writeTimeout: 30.0,
    websocketIdleTimeout: 0.0,
    shutdownDrainTimeout: 10.0,
    fileTransferTimeout: 300.0,
    trustedProxies: @[],
    maxConnectionsPerPeer: 0,
    overloadRetryAfter: 1,
    compressionThreshold: responseCompressionThreshold
  )

proc serverConfig*(
  workerThreads = max(countProcessors() * 10, 1),
  ioThreads = max(countProcessors(), 1),
  inlineHandler = false,
  tcpNoDelay = true,
  maxHeadersLen = 8 * 1024,
  maxBodyLen = 1024 * 1024,
  maxMessageLen = 64 * 1024,
  maxConnections = 4096,
  maxQueuedTasks = 4096,
  maxQueuedBytes = 4 * 1024 * 1024,
  maxQueuedEventBytes = defaultMaxQueuedEventBytes,
  maxAwaitingDispatch = defaultMaxAwaitingDispatch,
  headerTimeout = 10.0,
  bodyTimeout = 60.0,
  idleTimeout = 10.0,
  writeTimeout = 30.0,
  websocketIdleTimeout = 0.0,
  shutdownDrainTimeout = 10.0,
  fileTransferTimeout = 300.0,
  trustedProxies: seq[string] = @[],
  maxConnectionsPerPeer = 0,
  overloadRetryAfter = 1
): ServerConfig {.raises: [], gcsafe, deprecated: "Construct ServerConfig(...) directly; serverConfig() will be removed in 0.14.0".} =
  ## Convenience constructor: unset fields keep production defaults.
  ##
  ## `inlineHandler = true` runs handlers on the reactor threads: any
  ## blocking call inside an inline handler stalls every connection on that
  ## reactor until it returns. If a handler can block, keep the default.
  ServerConfig(
    workerThreads: workerThreads,
    ioThreads: ioThreads,
    inlineHandler: inlineHandler,
    tcpNoDelay: tcpNoDelay,
    maxHeadersLen: maxHeadersLen,
    maxBodyLen: maxBodyLen,
    maxMessageLen: maxMessageLen,
    maxConnections: maxConnections,
    maxQueuedTasks: maxQueuedTasks,
    maxQueuedBytes: maxQueuedBytes,
    maxQueuedEventBytes: maxQueuedEventBytes,
    maxAwaitingDispatch: maxAwaitingDispatch,
    headerTimeout: headerTimeout,
    bodyTimeout: bodyTimeout,
    idleTimeout: idleTimeout,
    writeTimeout: writeTimeout,
    websocketIdleTimeout: websocketIdleTimeout,
    shutdownDrainTimeout: shutdownDrainTimeout,
    fileTransferTimeout: fileTransferTimeout,
    trustedProxies: trustedProxies,
    maxConnectionsPerPeer: maxConnectionsPerPeer,
    overloadRetryAfter: overloadRetryAfter
  )

proc validateTimeout(name: string, value: float64) {.raises: [QummyError], gcsafe.} =
  if value < 0.0 or value != value or value == Inf:
    raise newException(QummyError, name & " must be finite and >= 0.0 (0.0 disables it)")

proc validate*(config: ServerConfig) {.raises: [QummyError], gcsafe.} =
  ## Strictly validates a `ServerConfig`, failing closed with `QummyError`
  ## on any negative timeout or invalid bound; `0.0` disables a timeout.
  if config.maxHeadersLen <= 0:
    raise newException(QummyError, "maxHeadersLen must be > 0")
  if config.maxBodyLen < 0:
    raise newException(QummyError, "maxBodyLen must be >= 0")
  if config.maxMessageLen <= 0:
    raise newException(QummyError, "maxMessageLen must be > 0")
  if config.ioThreads < 1 or config.ioThreads > int(high(uint16)):
    raise newException(QummyError, "ioThreads must be between 1 and 65535")
  if config.workerThreads < 0:
    raise newException(QummyError, "workerThreads must be >= 0")
  when not defined(qummyNoWorkers):
    if config.workerThreads == 0 and not config.inlineHandler:
      raise newException(
        QummyError,
        "workerThreads must be >= 1 unless inlineHandler is true"
      )
  if config.maxConnections < 0:
    raise newException(QummyError, "maxConnections must be >= 0")
  if config.maxQueuedTasks < 0:
    raise newException(QummyError, "maxQueuedTasks must be >= 0")
  if config.maxQueuedBytes < 0:
    raise newException(QummyError, "maxQueuedBytes must be >= 0")
  if config.maxQueuedEventBytes < 0:
    raise newException(QummyError, "maxQueuedEventBytes must be >= 0")
  if config.maxAwaitingDispatch < 0:
    raise newException(QummyError, "maxAwaitingDispatch must be >= 0")
  validateTimeout("headerTimeout", config.headerTimeout)
  validateTimeout("bodyTimeout", config.bodyTimeout)
  validateTimeout("idleTimeout", config.idleTimeout)
  validateTimeout("writeTimeout", config.writeTimeout)
  validateTimeout("websocketIdleTimeout", config.websocketIdleTimeout)
  validateTimeout("shutdownDrainTimeout", config.shutdownDrainTimeout)
  validateTimeout("fileTransferTimeout", config.fileTransferTimeout)
  if config.maxConnectionsPerPeer < 0:
    raise newException(QummyError, "maxConnectionsPerPeer must be >= 0")
  if config.overloadRetryAfter < 0:
    raise newException(QummyError, "overloadRetryAfter must be >= 0")
  if config.compressionThreshold < 0:
    raise newException(QummyError, "compressionThreshold must be >= 0")
  for proxy in config.trustedProxies:
    if proxy.len == 0:
      raise newException(QummyError, "trustedProxies entries must not be empty")
    if proxy != "unix":
      try:
        discard parseCidr(proxy)
      except ValueError:
        raise newException(
          QummyError, "Invalid trustedProxies CIDR: " & proxy
        )

proc newServer*(
  handler: RequestHandler,
  websocketHandler: WebSocketHandler = nil,
  logHandler: LogHandler = nil,
  config: ServerConfig = defaultServerConfig()
): Server {.raises: [QummyError].} =
  ## Creates a new HTTP/1.1 and WebSocket server.
  ##
  ## Pass `config = serverConfig(...)` to override bounds, thread counts, or
  ## deadlines from `defaultServerConfig()`; `validate(config)` runs strictly
  ## fail-closed on any invalid bound or negative timeout.
  ##
  ## Handlers execute on worker threads unless `config.inlineHandler` is
  ## `true` (opt-in for fast, non-blocking handlers only; blocking I/O in an
  ## inline handler stalls that reactor). WebSocket events always run
  ## serially per connection on worker threads.
  ## `config.ioThreads` configures independent IO reactors (`SO_REUSEPORT` on
  ## Linux, round-robin accept distribution elsewhere) sharing a global
  ## `maxConnections` cap.

  if handler == nil:
    raise newException(QummyError, "The request handler must not be nil")

  config.validate()

  when not defined(qummyNoWorkers):
    if websocketHandler != nil and config.workerThreads == 0:
      raise newException(
        QummyError,
        "workerThreads must be >= 1 when websocketHandler is provided"
      )

  var workerThreads = config.workerThreads
  when defined(qummyNoWorkers): # For testing, fuzzing etc
    workerThreads = 0

  let ioThreadCount = config.ioThreads

  result = cast[Server](allocShared0(sizeof(ServerObj)))
  result.config = config
  result.impl.handler = handler
  result.impl.websocketHandler = websocketHandler
  result.impl.logHandler = if logHandler != nil: logHandler else: echoLogger
  result.impl.peerLimiter = newPeerConnectionLimiter(config.maxConnectionsPerPeer)
  for proxy in config.trustedProxies:
    if proxy == "unix":
      result.impl.trustUnixPeer = true
    else:
      try:
        result.impl.trustedCidrs.add parseCidr(proxy)
      except ValueError:
        discard # Already rejected by validate()

  result.impl.workerThreads.setLen(workerThreads)
  result.impl.reactors.setLen(ioThreadCount)
  if ioThreadCount > 1:
    result.impl.reactorThreads.setLen(ioThreadCount - 1)

  try:
    initLock(result.impl.websocketQueuesLock)
    initLock(result.impl.requestPoolLock)
    result.impl.locksInitialized = true
    # One lane per reactor, capped by the worker count so no lane is left
    # without a worker to drain it. With no workers at all (inline-only or
    # qummyNoWorkers) a single lane keeps the queue indexable.
    initWorkerLanes(result, max(1, min(ioThreadCount, workerThreads)))

    for i in 0 ..< ioThreadCount:
      discard initReactor(result, i.uint16)

    for i in 0 ..< workerThreads:
      createThread(result.impl.workerThreads[i], workerProc, result)
      inc result.impl.threadsStarted
  except Exception:
    # Whatever was initialised is torn down before the failure is
    # reported: a half-built server is never handed back.
    result.destroy(true)
    raise currentExceptionAsQummyError()

proc newInlineServer*(
  handler: RequestHandler,
  websocketHandler: WebSocketHandler = nil,
  logHandler: LogHandler = nil,
  config: ServerConfig = defaultServerConfig()
): Server {.raises: [QummyError].} =
  ## Creates an inline-mode server (`config.inlineHandler = true`) where HTTP
  ## handlers run directly on the owning IO reactor threads. Any blocking call
  ## inside `handler` stalls every connection on that reactor until it returns;
  ## use `newServer` when a handler can block. Defaults `workerThreads` to `0`
  ## when `websocketHandler == nil` and `config.workerThreads` is unchanged.
  var cfg = config
  cfg.inlineHandler = true
  if websocketHandler == nil and
    cfg.workerThreads == max(countProcessors() * 10, 1):
    cfg.workerThreads = 0
  newServer(handler, websocketHandler, logHandler, cfg)

proc connectionsRejected*(server: Server): int {.raises: [], gcsafe.} =
  ## Connections answered 503 because `maxConnections` was already reached.
  server.impl.rejectedConnections.load(moRelaxed)

proc activeWebSocketCount*(server: Server): int {.raises: [], gcsafe.} =
  ## WebSocket connections currently tracked as active. One entry is added when
  ## an upgrade is answered and removed at teardown; a peer that closes before
  ## its handler upgrades leaves an entry behind, and the deadline sweep heals
  ## it, so this returns to the number of live connections.
  server.activeWebSocketsTotal()

proc perPeerConnectionsRejected*(server: Server): int {.raises: [], gcsafe.} =
  ## Connections answered 503 because one transport peer already held
  ## `maxConnectionsPerPeer` connections.
  server.impl.rejectedPerPeer.load(moRelaxed)

proc tasksRejected*(server: Server): int {.raises: [], gcsafe.} =
  ## Requests answered 503 and WebSockets closed because `maxQueuedTasks` was
  ## already reached.
  server.impl.rejectedTasks.load(moRelaxed)

proc acceptFailureCount*(server: Server): int {.raises: [], gcsafe.} =
  ## Calls to `accept` that failed, usually from fd exhaustion. There is no
  ## socket to answer on this path: the counter and one rate-limited log
  ## line are the whole record of it.
  server.impl.acceptFailures.load(moRelaxed)

proc slowConsumersClosed*(server: Server): int {.raises: [], gcsafe.} =
  ## WebSocket connections closed because they stopped consuming: past
  ## `maxQueuedBytes` queued, or sending past `maxQueuedEventBytes` with no
  ## worker free. Each one was sent close code 1013.
  server.impl.slowConsumerCloses.load(moRelaxed)

proc websocketsDropped*(server: Server): int {.raises: [], gcsafe.} =
  ## WebSocket connections whose queued events were dropped: the retry set
  ## was full, or the connection was gone and its events outlived the retry
  ## deadline. Bounded memory at the cost of an undelivered `onClose`.
  server.impl.websocketsDropped.load(moRelaxed)

proc retainedEventBytes*(server: Server): int {.raises: [], gcsafe.} =
  ## Payload bytes of incoming WebSocket events queued and not yet handed
  ## to the handler, bounded by `maxQueuedEventBytes` per connection. It
  ## returns to 0 once events are delivered or dropped; a high RSS after
  ## that is allocator high-water. Lock-free, so `metrics()` reads it too.
  server.impl.retainedEventBytes.load(moRelaxed)

proc eventBytesDropped*(server: Server): int {.raises: [], gcsafe.} =
  ## Payload bytes of incoming WebSocket events dropped instead of
  ## delivered: past `maxQueuedEventBytes`, past `maxAwaitingDispatch`, or
  ## for a connection gone past the retry deadline.
  server.impl.eventBytesDropped.load(moRelaxed)

proc activeConnections*(server: Server): int {.raises: [], gcsafe.} =
  ## Currently active client connections across all IO reactors.
  server.impl.activeConnections.load(moRelaxed)

proc queuedTaskCount*(server: Server): int {.raises: [], gcsafe.} =
  ## Tasks currently queued and waiting for a worker thread.
  server.impl.queuedTasks.load(moRelaxed)

proc busyWorkerCount*(server: Server): int {.raises: [], gcsafe.} =
  ## Worker threads currently executing a request or WebSocket task.
  server.impl.busyWorkers.load(moRelaxed)

proc requestsTotal*(server: Server): int {.raises: [], gcsafe.} =
  ## Total HTTP requests dispatched to handlers since the server started.
  server.impl.totalRequests.load(moRelaxed)

proc bytesRead*(server: Server): int {.raises: [], gcsafe.} =
  ## Total bytes read from client sockets across all IO reactors.
  server.impl.totalBytesRead.load(moRelaxed)

proc bytesWritten*(server: Server): int {.raises: [], gcsafe.} =
  ## Total bytes written to client sockets across all IO reactors.
  server.impl.totalBytesWritten.load(moRelaxed)

proc waitUntilReady*(server: Server, timeout: float = 10) {.raises: [QummyError].} =
  ## Blocks until the server is ready to receive requests or the timeout
  ## (in seconds) has passed — useful in tests that must know the server is
  ## ready before sending requests. Returns immediately if already ready.
  let start = getMonoTime()
  while true:
    if server.impl.serving.load(moAcquire):
      return
    let delta = float64((getMonoTime() - start).inMilliseconds) / 1000.0
    if delta > timeout:
      raise newException(QummyError, "Timeout while waiting for server")
    sleep(100)
