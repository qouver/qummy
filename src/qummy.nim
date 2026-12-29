when not defined(nimdoc):
  when not defined(gcArc) and not defined(gcOrc) and not defined(gcAtomicArc):
    {.error: "Using --mm:arc, --mm:orc or --mm:atomicArc is required by Qummy.".}

when not compileOption("threads"):
  {.error: "Using --threads:on is required by Qummy.".}

import qummy/private/[common, http_parse, internal, ip_limits, lifecycle,
    listener, reactor, response_io, server_types, shutdown_signals, workers],
    qummy/health, qummy/metrics, qummy/trusted_proxy, std/[atomics, cpuinfo,
    locks, monotimes, nativesockets, os, selectors, times],
    webby/[httpheaders, queryparams]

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
export response_io.send, response_io.close, response_io.respond,
  response_io.startStream, response_io.writeChunk, response_io.finish,
  response_io.upgradeToWebSocket, response_io.mergeResponseHeaders
export metrics.prometheusMetrics, metrics.formatPrometheus,
  metrics.metricsHandler
export health.ReadinessCheck, health.healthHandler, health.readinessHandler

proc rawPath*(request: Request): string {.raises: [], gcsafe.} =
  ## The request path exactly as the client sent it: not percent-decoded and
  ## with no dot-segment removal, so `/a%2F..%2Fb` stays `/a%2F..%2Fb`.
  ## `request.path` decodes `%2F` to `/` and keeps `..` segments; a handler
  ## that builds a file path from either must use a safe join.
  let uri = request.uri
  var authorityStart, start: int
  if not targetAuthority(uri, authorityStart, start):
    start = 0
  var stop = start
  while stop < uri.len and uri[stop] notin {'?', '#'}:
    inc stop
  uri[start ..< stop]

proc log*(request: Request, level: LogLevel, args: varargs[string]) {.raises: [], gcsafe.} =
  ## Sends a line to the log handler of the server that owns `request`, so
  ## add-ons log the same way the bundled ones do. A nil handler drops it.
  request.impl.server.log(level, args)

proc config*(request: Request): lent ServerConfig {.inline, raises: [], gcsafe.} =
  ## Read-only view of the configuration the server that owns `request` runs with.
  request.impl.server.config

proc isDraining*(server: Server): bool {.raises: [], gcsafe.} =
  ## True once `close()` has begun shutting the server down: the flag is
  ## stored before the drain wait starts, so a readiness probe flips to 503
  ## while in-flight requests are still being answered. A nil server
  ## reports true (fail closed). Lock-free: one atomic load.
  server.serverDraining()

proc close*(server: Server) {.raises: [], gcsafe.} =
  ## Cleanly stops and deallocates the server.
  ## In-flight request handler calls will be allowed to finish.
  ## No additional handler calls will be dispatched even if they are queued.
  ## Safe to call concurrently from multiple threads while the server is
  ## running. After `close` or `serve` returns, the handle is invalid; do not
  ## call `close` on it again.
  # serve() does not free the server while this count is nonzero.
  server.impl.closesInFlight.atomicInc()
  # Before any state transition: a readiness probe must see the drain the
  # moment shutdown begins, not after the reactors wind down.
  server.impl.drainingFlag.store(true, moRelease)
  var state = server.impl.lifecycleState.load(moAcquire)
  while true:
    if state == ssInit.uint8:
      if server.impl.lifecycleState.compareExchange(
        state, ssClosing.uint8, moAcquireRelease, moAcquire
      ):
        server.impl.closesInFlight.atomicDec()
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
        break
    else:
      break
  # Last touch of server memory: once the count is 0, serve() may free it.
  server.impl.closesInFlight.atomicDec()

proc startSignalWatch(server: Server): ShutdownSignalWatch {.raises: [], gcsafe.} =
  ## Installs the SIGTERM/SIGHUP watch unless `installSignalHandlers` is false;
  ## a nil watch is a no-op for `stopShutdownSignalWatch`.
  if server.config.installSignalHandlers: installShutdownSignalWatch(server, close)
  else: nil

proc serve*(
  server: Server,
  port: Port,
  address = "localhost"
) {.raises: [QummyError].} =
  ## Serves on the address and port (default localhost; use "0.0.0.0" for
  ## IPv4 wildcard, "::" for IPv6/dual-stack wildcard with caution, or "::1"
  ## for IPv6 loopback). Does not return unless `close()` is called from
  ## another thread. On POSIX, SIGTERM and SIGHUP run the full
  ## `shutdownDrainTimeout` drain via `close()`, unless `installSignalHandlers`
  ## is false; the previous handlers are restored when `serve` returns.
  ## There is no config reload. A reactor failure makes `serve` raise
  ## `QummyError`; a failed `serve` must not be retried in the same process,
  ## because a worker still running a handler may keep the server allocated.

  server.beginServing()

  try:
    when defined(linux) and not defined(nimdoc):
      let
        reusePort = server.config.reusePort or server.config.ioThreads > 1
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

    server.startSecondaryReactors()
  except CatchableError:
    server.abortStartup()
    raise currentExceptionAsQummyError()

  var signalWatch = startSignalWatch(server)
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
    server.beginServing()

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
      server.startSecondaryReactors()
    except CatchableError:
      server.abortStartup()
      raise currentExceptionAsQummyError()

    var signalWatch = startSignalWatch(server)
    defer: stopShutdownSignalWatch(signalWatch)
    server.runReactors(signalWatch)

proc defaultServerConfig*(): ServerConfig {.raises: [], gcsafe.} =
  ## Returns the default `ServerConfig` with production bounds and deadlines.
  ## Only the two CPU-dependent thread counts are set here; every other
  ## field takes the default declared on `ServerConfig`.
  ServerConfig(
    workerThreads: max(countProcessors() * 10, 1),
    ioThreads: max(countProcessors(), 1)
  )

proc validateTimeout(name: string, value: float64) {.raises: [QummyError], gcsafe.} =
  if value < 0.0 or value != value or value == Inf:
    raise newException(QummyError, "ServerConfig." & name & " must be finite and >= 0.0 (0.0 disables it)")

proc validate*(config: ServerConfig) {.raises: [QummyError], gcsafe.} =
  ## Strictly validates a `ServerConfig`, failing closed with `QummyError`
  ## on any negative timeout or invalid bound; `0.0` disables a timeout.
  if config.maxHeadersLen <= 0:
    raise newException(QummyError, "ServerConfig.maxHeadersLen must be > 0")
  if config.maxBodyLen < 0:
    raise newException(QummyError, "ServerConfig.maxBodyLen must be >= 0")
  if config.maxMessageLen <= 0:
    raise newException(QummyError, "ServerConfig.maxMessageLen must be > 0")
  if config.ioThreads < 1 or config.ioThreads > int(high(uint16)):
    raise newException(QummyError, "ServerConfig.ioThreads must be between 1 and 65535")
  if config.workerThreads < 0:
    raise newException(QummyError, "ServerConfig.workerThreads must be >= 0")
  when not defined(qummyNoWorkers):
    if config.workerThreads == 0 and not config.inlineHandler:
      raise newException(
        QummyError,
        "ServerConfig.workerThreads must be >= 1 unless inlineHandler is true"
      )
  if config.maxConnections < 0:
    raise newException(QummyError, "ServerConfig.maxConnections must be >= 0")
  if config.maxQueuedTasks < 0:
    raise newException(QummyError, "ServerConfig.maxQueuedTasks must be >= 0")
  if config.maxQueuedBytes < 0:
    raise newException(QummyError, "ServerConfig.maxQueuedBytes must be >= 0")
  if config.maxQueuedEventBytes < 0:
    raise newException(QummyError, "ServerConfig.maxQueuedEventBytes must be >= 0")
  if config.maxAwaitingDispatch < 0:
    raise newException(QummyError, "ServerConfig.maxAwaitingDispatch must be >= 0")
  validateTimeout("headerTimeout", config.headerTimeout)
  validateTimeout("bodyTimeout", config.bodyTimeout)
  validateTimeout("idleTimeout", config.idleTimeout)
  validateTimeout("writeTimeout", config.writeTimeout)
  validateTimeout("websocketIdleTimeout", config.websocketIdleTimeout)
  validateTimeout("shutdownDrainTimeout", config.shutdownDrainTimeout)
  validateTimeout("fileTransferTimeout", config.fileTransferTimeout)
  if config.maxConnectionsPerPeer < 0:
    raise newException(QummyError, "ServerConfig.maxConnectionsPerPeer must be >= 0")
  if config.overloadRetryAfter < 0:
    raise newException(QummyError, "ServerConfig.overloadRetryAfter must be >= 0")
  if config.compressionThreshold < 0:
    raise newException(QummyError, "ServerConfig.compressionThreshold must be >= 0")
  for proxy in config.trustedProxies:
    if proxy.len == 0:
      raise newException(QummyError, "ServerConfig.trustedProxies entries must not be empty")
    if proxy != "unix":
      try:
        discard parseCidr(proxy)
      except ValueError:
        raise newException(
          QummyError, "ServerConfig.trustedProxies entry is not a valid CIDR: " & proxy
        )

proc newServer*(
  handler: RequestHandler,
  websocketHandler: WebSocketHandler = nil,
  logHandler: LogHandler = nil,
  config: ServerConfig = defaultServerConfig()
): Server {.raises: [QummyError].} =
  ## Creates a new HTTP/1.1 and WebSocket server.
  ##
  ## Start from `defaultServerConfig()` and override fields. `ServerConfig()`
  ## carries the same defaults except `workerThreads` and `ioThreads` (0),
  ## which `validate(config)` rejects along with invalid bounds and negative
  ## timeouts, raising `QummyError`.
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
  result.impl.workerCounters.setLen(workerThreads) # Before any worker claims a slot
  result.impl.reactors.setLen(ioThreadCount)
  if ioThreadCount > 1:
    result.impl.reactorThreads.setLen(ioThreadCount - 1)

  try:
    initLock(result.impl.websocketQueuesLock)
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
  except CatchableError:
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
    cfg.workerThreads == defaultServerConfig().workerThreads:
    cfg.workerThreads = 0
  newServer(handler, websocketHandler, logHandler, cfg)

proc waitUntilReady*(server: Server, timeout: float = 10) {.raises: [QummyError].} =
  ## Blocks until the server accepts requests or `timeout` seconds elapse.
  ## Use this in tests before sending requests. Returns immediately if the
  ## server is already ready.
  let start = getMonoTime()
  while true:
    if server.impl.serving.load(moAcquire):
      return
    let delta = float64((getMonoTime() - start).inMilliseconds) / 1000.0
    if delta > timeout:
      raise newException(QummyError, "Timeout while waiting for server")
    sleep(100)
