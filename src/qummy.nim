when not defined(nimdoc):
  when not defined(gcArc) and not defined(gcOrc) and not defined(gcAtomicArc):
    {.error: "Using --mm:arc, --mm:orc or --mm:atomicArc is required by Qummy.".}

when not compileOption("threads"):
  {.error: "Using --threads:on is required by Qummy.".}

import qummy/common, qummy/health, qummy/internal, qummy/ip_limits,
    qummy/listener, qummy/metrics, qummy/reactor, qummy/response_io,
    qummy/server_types, qummy/trusted_proxy, qummy/workers,
    std/[atomics, cpuinfo, deques, locks, monotimes, nativesockets, os,
    selectors, times], webby/[httpheaders, queryparams]

when defined(posix) and not defined(nimdoc):
  import qummy/shutdown_signals, std/posix

export Port, common, httpheaders, queryparams, ip_limits.normalizePeerKey
export trusted_proxy.clientIp, trusted_proxy.validateOrigin,
  trusted_proxy.parseCidr, trusted_proxy.matchesCidr
when defined(posix) and not defined(nimdoc):
  export unlinkUnixSocketIfOwned
export server_types.WebSocketVersionError, server_types.BadRequestError,
  server_types.RequestObj, server_types.Request, server_types.ResponseStream,
  server_types.WebSocket, server_types.Message, server_types.WebSocketEvent,
  server_types.MessageKind, server_types.ServerConfig,
  server_types.RequestHandler, server_types.WebSocketHandler,
  server_types.Server, server_types.ServerMetrics, server_types.metrics,
  server_types.`$`, server_types.responded, server_types.allowedMethods
export response_io.send, response_io.close, response_io.respond,
  response_io.startStream, response_io.writeChunk, response_io.finish,
  response_io.upgradeToWebSocket, response_io.mergeResponseHeaders
export metrics.prometheusMetrics, metrics.formatPrometheus,
  metrics.metricsHandler
export health.ReadinessCheck, health.healthHandler, health.readinessHandler

proc destroy(server: Server, joinThreads: bool) {.raises: [].} =
  server.lifecycleState.store(ssClosed.uint8, moRelease)
  if server.unixSocketOwned:
    # PERF-7: remove the socket file only while it is still the one this
    # server bound; another server may have replaced it in the meantime.
    server.unixSocketOwned = false
    unlinkUnixSocketIfOwned(
      server.unixSocketPath, server.unixSocketDev, server.unixSocketIno
    )
  if server.locksInitialized:
    withLock server.taskQueueLock:
      server.destroyCalled = true
    broadcast(server.taskQueueCond)
  else:
    server.destroyCalled = true
  server.signalWorkerLanesShutdown()
  if joinThreads:
    server.closeReactorResources()
    if server.peerLimiter != nil:
      destroy(server.peerLimiter)
      server.peerLimiter = nil
    var allWorkersExited = true
    if server.threadsStarted > 0:
      let joinDeadline = getMonoTime().ticks + workerJoinGraceNs
      while server.exitedWorkers.load(moAcquire) < server.threadsStarted:
        if getMonoTime().ticks >= joinDeadline:
          allWorkersExited = false
          break
        sleep(5)
    if not allWorkersExited:
      let stuck = server.threadsStarted - server.exitedWorkers.load(moAcquire)
      server.log(
        ErrorLevel,
        "Shutdown timed out waiting for ", $stuck,
        " stuck worker thread(s); leaving server allocated to avoid use-after-free"
      )
      return
    for i in 0 ..< server.threadsStarted:
      joinThread(server.workerThreads[i])
    while server.taskQueue.len > 0:
      let task = server.taskQueue.popFirst()
      if task.request != nil:
        {.gcsafe.}:
          `=destroy`(task.request[])
        deallocShared(task.request)
    server.drainWorkerLanes()
    for i in 0 ..< server.requestPoolLen:
      deallocShared(server.requestPool[i])
    server.requestPoolLen = 0
    for r in server.reactors:
      if r == nil:
        continue
      destroyReactor(r)
    server.reactors.setLen(0)
    if server.laneLocksInitialized:
      server.deinitWorkerLanes()
    if server.locksInitialized:
      deinitLock(server.taskQueueLock)
      deinitCond(server.taskQueueCond)
      deinitLock(server.websocketQueuesLock)
      deinitLock(server.requestPoolLock)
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
  if not server.lifecycleState.compareExchange(
    expected, ssClosed.uint8, moAcquireRelease, moAcquire
  ):
    if expected == ssClosing.uint8:
      while not server.closeSignalingDone.load(moAcquire):
        sleep(1)

proc isDraining*(server: Server): bool {.raises: [], gcsafe.} =
  ## True once `close()` has begun shutting the server down: the flag is
  ## stored before the drain wait starts, so a readiness probe flips to 503
  ## while in-flight requests are still being answered. A nil server reports
  ## true (fail closed). Lock-free: one atomic load.
  server == nil or server.drainingFlag.load(moAcquire)

proc close*(server: Server) {.raises: [], gcsafe.} =
  ## Cleanly stops and deallocates the server.
  ## In-flight request handler calls will be allowed to finish.
  ## No additional handler calls will be dispatched even if they are queued.
  ## Safe to call concurrently from multiple threads while the server is running.
  # Before any state transition: a readiness probe must see the drain the
  # moment shutdown begins, not after the reactors wind down.
  server.drainingFlag.store(true, moRelease)
  var state = server.lifecycleState.load(moAcquire)
  while true:
    if state == ssInit.uint8:
      if server.lifecycleState.compareExchange(
        state, ssClosing.uint8, moAcquireRelease, moAcquire
      ):
        server.destroy(true)
        return
    elif state == ssServing.uint8:
      if server.lifecycleState.compareExchange(
        state, ssClosing.uint8, moAcquireRelease, moAcquire
      ):
        for r in server.reactors:
          if r != nil and hasSelectEvent(r.shutdown):
            server.trigger(r.shutdown)
        server.closeSignalingDone.store(true, moRelease)
        return
    else:
      return

proc stopStartedReactors(server: Server) {.raises: [].} =
  for i in 1 ..< server.reactorThreadsStarted + 1:
    server.trigger(server.reactors[i].shutdown)
  for i in 0 ..< server.reactorThreadsStarted:
    joinThread(server.reactorThreads[i])

proc runReactors(server: Server) {.raises: [QummyError].} =
  when defined(linux) and not defined(nimdoc):
    discard posix.signal(SIGPIPE, SIG_IGN)
  server.serving.store(true, moRelease)

  var loopFailed = false
  try:
    server.reactors[0].loopForever()
  except Exception as e:
    loopFailed = true
    server.log(ErrorLevel, e.msg & "\n" & e.getStackTrace())
    server.reactorFailed.store(true, moRelease)
    for i in 1 ..< server.ioThreads:
      server.trigger(server.reactors[i].shutdown)
    let joinDeadline = getMonoTime().ticks + workerJoinGraceNs
    while server.exitedReactors.load(moAcquire) < server.reactorThreadsStarted:
      if getMonoTime().ticks >= joinDeadline:
        break
      sleep(5)
    if server.exitedReactors.load(moAcquire) == server.reactorThreadsStarted:
      for i in 0 ..< server.reactorThreadsStarted:
        joinThread(server.reactorThreads[i])
    server.waitCloseSignaling()
    server.destroy(false)
    raise currentExceptionAsQummyError()

  if not loopFailed:
    for i in 0 ..< server.reactorThreadsStarted:
      joinThread(server.reactorThreads[i])
    server.waitCloseSignaling()
    if server.reactorFailed.load(moAcquire):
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
  if not server.lifecycleState.compareExchange(
    expected, ssServing.uint8, moAcquireRelease, moAcquire
  ):
    raise newException(QummyError, "Server already serving or closed")

  try:
    when defined(linux) and not defined(nimdoc):
      let
        reusePort = server.ioThreads > 1
        (_, listenerDomain) = listenerBindTarget(address)
      server.reactors[0].socket = createListenerSocket(address, port, reusePort)
      let boundPort =
        if reusePort and port == Port(0):
          server.reactors[0].socket.getLocalAddr(listenerDomain)[1]
        else:
          port
      server.reactors[0].selector.registerHandle2(
        server.reactors[0].socket, {Read}, DataEntry(kind: ServerSocketEntry)
      )
      for i in 1 ..< server.ioThreads:
        server.reactors[i].socket =
          createListenerSocket(address, boundPort, reusePort = true)
        server.reactors[i].selector.registerHandle2(
          server.reactors[i].socket, {Read}, DataEntry(kind: ServerSocketEntry)
        )
    else:
      server.reactors[0].socket =
        createListenerSocket(address, port, reusePort = false)
      server.reactors[0].selector.registerHandle2(
        server.reactors[0].socket, {Read}, DataEntry(kind: ServerSocketEntry)
      )

    for i in 1 ..< server.ioThreads:
      createThread(server.reactorThreads[i - 1], reactorProc, server.reactors[i])
      inc server.reactorThreadsStarted
  except Exception:
    # Stop secondary reactors already spawned before destroying shared state.
    server.stopStartedReactors()
    server.waitCloseSignaling()
    server.destroy(true)
    raise currentExceptionAsQummyError()

  when defined(posix) and not defined(nimdoc):
    let signalWatch = installShutdownSignalWatch(server, close)
    defer: stopShutdownSignalWatch(signalWatch)
  server.runReactors()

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
    if not server.lifecycleState.compareExchange(
      expected, ssServing.uint8, moAcquireRelease, moAcquire
    ):
      raise newException(QummyError, "Server already serving or closed")

    try:
      let socket = createUnixListenerSocket(socketPath, permissions)
      server.reactors[0].socket = socket
      server.unixListener = true
      var bound: Stat
      if lstat(socketPath.cstring, bound) == 0:
        server.unixSocketPath = socketPath
        server.unixSocketDev = bound.st_dev.uint64
        server.unixSocketIno = bound.st_ino.uint64
        server.unixSocketOwned = true
      try:
        server.reactors[0].selector.registerHandle2(
          socket, {Read}, DataEntry(kind: ServerSocketEntry)
        )
      except IOSelectorsException:
        server.reactors[0].socket = osInvalidSocket
        socket.close()
        if not server.unixSocketOwned:
          discard unlink(socketPath.cstring)
        raise newException(QummyError, "Unable to register the Unix listener")
      for i in 1 ..< server.ioThreads:
        createThread(server.reactorThreads[i - 1], reactorProc, server.reactors[i])
        inc server.reactorThreadsStarted
    except Exception:
      server.stopStartedReactors()
      server.waitCloseSignaling()
      server.destroy(true)
      raise currentExceptionAsQummyError()

    when defined(posix) and not defined(nimdoc):
      let signalWatch = installShutdownSignalWatch(server, close)
      defer: stopShutdownSignalWatch(signalWatch)
    server.runReactors()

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
    overloadRetryAfter: 1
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
): ServerConfig {.raises: [], gcsafe.} =
  ## Convenience constructor for `ServerConfig` allowing callers to override
  ## only the fields they need while keeping production defaults for the rest.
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
  ## Strictly validates a `ServerConfig`, failing closed with `QummyError` on
  ## any negative timeout or invalid bound. `0.0` explicitly disables a timeout;
  ## negative timeouts are always rejected rather than silently clamped to 0.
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
  ## Handlers execute on worker threads unless `config.inlineHandler` is `true`
  ## (strictly opt-in for fast, non-blocking HTTP handlers only; blocking I/O
  ## inside an inline handler stalls all connections on that reactor).
  ## WebSocket events always run serially per connection on worker threads.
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
  result.handler = handler
  result.websocketHandler = websocketHandler
  result.logHandler = if logHandler != nil: logHandler else: echoLogger
  result.maxHeadersLen = config.maxHeadersLen
  result.maxBodyLen = config.maxBodyLen
  result.maxMessageLen = config.maxMessageLen
  result.maxConnections = config.maxConnections
  result.maxQueuedTasks = config.maxQueuedTasks
  result.maxQueuedBytes = config.maxQueuedBytes
  result.maxQueuedEventBytes = config.maxQueuedEventBytes
  result.maxAwaitingDispatch = config.maxAwaitingDispatch
  result.tcpNoDelay = config.tcpNoDelay
  result.inlineHandler = config.inlineHandler
  result.ioThreads = ioThreadCount
  result.headerTimeout = config.headerTimeout
  result.bodyTimeout = config.bodyTimeout
  result.idleTimeout = config.idleTimeout
  result.writeTimeout = config.writeTimeout
  result.websocketIdleTimeout = config.websocketIdleTimeout
  result.shutdownDrainTimeout = config.shutdownDrainTimeout
  result.fileTransferTimeout = config.fileTransferTimeout
  result.maxConnectionsPerPeer = config.maxConnectionsPerPeer
  result.overloadRetryAfter = config.overloadRetryAfter
  result.peerLimiter = newPeerConnectionLimiter(config.maxConnectionsPerPeer)
  for proxy in config.trustedProxies:
    if proxy == "unix":
      result.trustUnixPeer = true
    else:
      try:
        result.trustedCidrs.add parseCidr(proxy)
      except ValueError:
        discard # Already rejected by validate()

  result.workerThreads.setLen(workerThreads)
  result.reactors.setLen(ioThreadCount)
  if ioThreadCount > 1:
    result.reactorThreads.setLen(ioThreadCount - 1)

  try:
    initLock(result.taskQueueLock)
    initCond(result.taskQueueCond)
    initLock(result.websocketQueuesLock)
    initLock(result.requestPoolLock)
    result.locksInitialized = true
    # One lane per reactor, capped by the worker count so no lane is left
    # without a worker to drain it. With no workers at all (inline-only or
    # qummyNoWorkers) a single lane keeps the queue indexable.
    initWorkerLanes(result, max(1, min(ioThreadCount, workerThreads)))

    for i in 0 ..< ioThreadCount:
      discard initReactor(result, i.uint16)

    for i in 0 ..< workerThreads:
      createThread(result.workerThreads[i], workerProc, result)
      inc result.threadsStarted
  except Exception:
    # Whatever was initialised is torn down before the failure is
    # reported: a half-built server is never handed back.
    result.destroy(true)
    raise currentExceptionAsQummyError()

proc connectionsRejected*(server: Server): int =
  ## Connections answered 503 because `maxConnections` was already reached.
  server.rejectedConnections.load(moRelaxed)

proc activeWebSocketCount*(server: Server): int =
  ## WebSocket connections currently tracked as active. One entry is added when
  ## an upgrade is answered and removed at teardown; a peer that closes before
  ## its handler upgrades leaves an entry behind, and the deadline sweep heals
  ## it, so this returns to the number of live connections.
  server.activeWebSocketsTotal()

proc perPeerConnectionsRejected*(server: Server): int =
  ## Connections answered 503 because one transport peer already held
  ## `maxConnectionsPerPeer` connections.
  server.rejectedPerPeer.load(moRelaxed)

proc tasksRejected*(server: Server): int =
  ## Requests answered 503 and WebSockets closed because `maxQueuedTasks` was
  ## already reached.
  server.rejectedTasks.load(moRelaxed)

proc acceptFailureCount*(server: Server): int =
  ## Calls to `accept` that failed, usually because the process was out of file
  ## descriptors. There is no socket to answer on this path, so the counter and
  ## one rate-limited log line are the whole record of it.
  server.acceptFailures.load(moRelaxed)

proc slowConsumersClosed*(server: Server): int =
  ## WebSocket connections closed because they stopped consuming: their peer
  ## left more than `maxQueuedBytes` queued for it, or kept sending past
  ## `maxQueuedEventBytes` while no worker could take the events. Each one was
  ## sent close code 1013.
  server.slowConsumerCloses.load(moRelaxed)

proc websocketsDropped*(server: Server): int =
  ## WebSocket connections whose queued events were dropped instead of being
  ## delivered: the retry set was full, or the connection was gone and its
  ## events outlived the retry deadline. Bounded memory at the cost of an
  ## `onClose` that no worker could deliver.
  server.websocketsDropped.load(moRelaxed)

proc retainedEventBytes*(server: Server): int =
  ## Payload bytes of incoming WebSocket events that are queued and not yet
  ## handed to the handler. Bounded by `maxQueuedEventBytes` per connection.
  ## This reaches 0 once every connection's events have been delivered or
  ## dropped; a high RSS after that is allocator high-water, not retained state.
  ## Lock-free: the counter is atomic, so `metrics()` can read it too.
  server.retainedEventBytes.load(moRelaxed)

proc eventBytesDropped*(server: Server): int =
  ## Payload bytes of incoming WebSocket events dropped instead of delivered:
  ## past `maxQueuedEventBytes`, past `maxAwaitingDispatch`, or for a connection
  ## that was gone past the retry deadline.
  server.eventBytesDropped.load(moRelaxed)

proc activeConnections*(server: Server): int {.raises: [], gcsafe.} =
  ## Currently active client connections across all IO reactors.
  server.activeConnections.load(moRelaxed)

proc queuedTaskCount*(server: Server): int {.raises: [], gcsafe.} =
  ## Tasks currently queued and waiting for a worker thread.
  server.queuedTasks.load(moRelaxed)

proc busyWorkerCount*(server: Server): int {.raises: [], gcsafe.} =
  ## Worker threads currently executing a request or WebSocket task.
  server.busyWorkers.load(moRelaxed)

proc requestsTotal*(server: Server): int {.raises: [], gcsafe.} =
  ## Total HTTP requests dispatched to handlers since the server started.
  server.totalRequests.load(moRelaxed)

proc bytesRead*(server: Server): int {.raises: [], gcsafe.} =
  ## Total bytes read from client sockets across all IO reactors.
  server.totalBytesRead.load(moRelaxed)

proc bytesWritten*(server: Server): int {.raises: [], gcsafe.} =
  ## Total bytes written to client sockets across all IO reactors.
  server.totalBytesWritten.load(moRelaxed)

proc waitUntilReady*(server: Server, timeout: float = 10) =
  ## This proc blocks until the server is ready to receive requests or
  ## the timeout has passed. The timeout is in floating point seconds.
  ## This is useful when writing tests, where you need to know
  ## the server is ready before you begin sending requests.
  ## If the server is already ready this returns immediately.
  let start = getMonoTime()
  while true:
    if server.serving.load(moAcquire):
      return
    let delta = float64((getMonoTime() - start).inMilliseconds) / 1000.0
    if delta > timeout:
      raise newException(QummyError, "Timeout while waiting for server")
    sleep(100)
