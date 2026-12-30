## BK-01 / ARCH-5: verifies ServerConfig defaults, field overrides on
## defaultServerConfig(), fail-closed validate() bounds, and non-ambiguous newServer().

import qummy, qummy/fileloggers, qummy/middlewares, qummy/static_files,
  std/cpuinfo

proc noopHandler(request: Request) {.gcsafe.} =
  request.respond(200, body = "ok")

proc noopWsHandler(
  websocket: WebSocket,
  event: WebSocketEvent,
  message: Message
) {.gcsafe.} =
  discard

proc noopLogHandler(level: LogLevel, args: varargs[string]) {.gcsafe.} =
  discard

# Defaults match documented production settings.
block:
  let cfg = defaultServerConfig()
  doAssert cfg.workerThreads == max(countProcessors() * 10, 1)
  doAssert cfg.ioThreads == max(countProcessors(), 1)
  doAssert not cfg.inlineHandler
  doAssert cfg.tcpNoDelay
  doAssert cfg.maxHeadersLen == 8 * 1024
  doAssert cfg.maxBodyLen == 1024 * 1024
  doAssert cfg.maxMessageLen == 64 * 1024
  doAssert cfg.maxConnections == 4096
  doAssert cfg.maxQueuedTasks == 4096
  doAssert cfg.maxQueuedBytes == 4 * 1024 * 1024
  doAssert cfg.maxQueuedEventBytes == 1024 * 1024
  doAssert cfg.maxAwaitingDispatch == 1024
  doAssert cfg.headerTimeout == 10.0
  doAssert cfg.bodyTimeout == 60.0
  doAssert cfg.idleTimeout == 10.0
  doAssert cfg.writeTimeout == 30.0
  doAssert cfg.websocketIdleTimeout == 0.0
  doAssert cfg.shutdownDrainTimeout == 10.0
  doAssert cfg.compressionThreshold == 2048
  cfg.validate()
  echo "  defaultServerConfig(): ok"

# The zero value carries the declared defaults. Only the two
# CPU-dependent thread counts stay 0 (Nim evaluates field defaults at compile
# time), so ServerConfig() alone fails validate on ioThreads.
block:
  var zero = ServerConfig()
  doAssert zero.workerThreads == 0 and zero.ioThreads == 0
  doAssertRaises(QummyError): zero.validate()
  let cfg = defaultServerConfig()
  zero.workerThreads = cfg.workerThreads
  zero.ioThreads = cfg.ioThreads
  doAssert zero == cfg
  zero.validate()
  doAssert StaticDirConfig() == defaultStaticDirConfig()
  doAssert AccessLogConfig() == defaultAccessLogConfig()
  doAssert CorsConfig() == defaultCorsConfig()
  doAssert SecurityHeadersConfig() == defaultSecurityHeadersConfig()
  doAssert RateLimitConfig() == defaultRateLimitConfig()
  echo "  T() == defaultT() for every config type: ok"

# Field overrides on defaultServerConfig(), the only constructor left.
block:
  var cfg = defaultServerConfig()
  cfg.workerThreads = 2
  cfg.ioThreads = 2
  cfg.inlineHandler = true
  cfg.tcpNoDelay = false
  cfg.maxHeadersLen = 16 * 1024
  cfg.maxBodyLen = 0
  cfg.maxMessageLen = 1024
  cfg.maxConnections = 0
  cfg.maxQueuedTasks = 0
  cfg.maxQueuedBytes = 0
  cfg.maxQueuedEventBytes = 0
  cfg.maxAwaitingDispatch = 0
  cfg.headerTimeout = 0.0
  cfg.bodyTimeout = 0.0
  cfg.idleTimeout = 0.0
  cfg.writeTimeout = 0.0
  cfg.websocketIdleTimeout = 0.0
  cfg.shutdownDrainTimeout = 0.0
  doAssert cfg.workerThreads == 2
  doAssert cfg.ioThreads == 2
  doAssert cfg.inlineHandler
  doAssert not cfg.tcpNoDelay
  doAssert cfg.maxHeadersLen == 16 * 1024
  doAssert cfg.maxBodyLen == 0
  doAssert cfg.maxMessageLen == 1024
  cfg.validate()
  echo "  field overrides on defaultServerConfig() + 0-disabled timeouts/bounds: ok"

# workerThreads = 0 is valid when inlineHandler = true, and ServerObj nests config.
block:
  var cfg = defaultServerConfig()
  cfg.workerThreads = 0
  cfg.inlineHandler = true
  cfg.maxHeadersLen = 16 * 1024
  cfg.overloadRetryAfter = 3
  cfg.validate()
  let s = newServer(noopHandler, config = cfg)
  doAssert s.config == cfg
  s.close()
  echo "  workerThreads=0 with inlineHandler=true + server.config nesting: ok"

# Non-ambiguous newServer call shapes.
block:
  var oneWorker = defaultServerConfig()
  oneWorker.workerThreads = 1
  var twoWorkers = defaultServerConfig()
  twoWorkers.workerThreads = 2
  let s1 = newServer(noopHandler)
  s1.close()
  let s2 = newServer(noopHandler, noopWsHandler)
  s2.close()
  let s3 = newServer(noopHandler, logHandler = noopLogHandler)
  s3.close()
  let s4 = newServer(
    noopHandler,
    noopWsHandler,
    noopLogHandler,
    oneWorker
  )
  s4.close()
  let s5 = newServer(noopHandler, config = oneWorker)
  s5.close()
  let s6 = newInlineServer(noopHandler)
  doAssert s6.config.inlineHandler
  doAssert s6.config.workerThreads == 0
  s6.close()
  let s7 = newInlineServer(noopHandler, noopWsHandler)
  doAssert s7.config.inlineHandler
  doAssert s7.config.workerThreads >= 1
  s7.close()
  let s8 = newInlineServer(noopHandler, config = twoWorkers)
  doAssert s8.config.inlineHandler
  doAssert s8.config.workerThreads == 2
  s8.close()
  let s9 = newServer(noopHandler, logHandler = FileLogger(nil).logHandler(InfoLevel))
  s9.close()
  echo "  newServer() & newInlineServer() call shapes: ok"

# Fail-closed validation rejects every invalid bound and negative/NaN timeout.
block:
  doAssertRaises QummyError:
    discard newServer(nil)

  template expectInvalidConfig(bad: ServerConfig) =
    doAssertRaises QummyError:
      bad.validate()
    doAssertRaises QummyError:
      let s = newServer(noopHandler, config = bad)
      s.close()

  template expectInvalid(field: untyped, value: untyped) =
    block:
      var bad = defaultServerConfig()
      bad.field = value
      expectInvalidConfig(bad)

  expectInvalid(maxHeadersLen, 0)
  expectInvalid(maxHeadersLen, -1)
  expectInvalid(maxBodyLen, -1)
  expectInvalid(maxMessageLen, 0)
  expectInvalid(maxMessageLen, -1)
  expectInvalid(ioThreads, 0)
  expectInvalid(ioThreads, -2)
  expectInvalid(ioThreads, int(high(uint16)) + 1)
  expectInvalid(workerThreads, -1)
  expectInvalid(workerThreads, 0)
  block:
    # validate() decides this alone, whatever test defines are set.
    var cfg = defaultServerConfig()
    cfg.workerThreads = 0
    doAssertRaises QummyError:
      cfg.validate()
    cfg.inlineHandler = true
    cfg.validate()
  expectInvalid(maxConnections, -1)
  expectInvalid(maxQueuedTasks, -1)
  expectInvalid(maxQueuedBytes, -1)
  expectInvalid(maxQueuedEventBytes, -1)
  expectInvalid(maxAwaitingDispatch, -1)
  expectInvalid(headerTimeout, -0.1)
  expectInvalid(bodyTimeout, -1.0)
  expectInvalid(idleTimeout, -0.001)
  expectInvalid(writeTimeout, -5.0)
  expectInvalid(websocketIdleTimeout, -0.1)
  expectInvalid(shutdownDrainTimeout, -1.0)
  expectInvalid(headerTimeout, NaN)
  expectInvalid(bodyTimeout, NaN)
  expectInvalid(idleTimeout, NaN)
  expectInvalid(writeTimeout, NaN)
  expectInvalid(websocketIdleTimeout, NaN)
  expectInvalid(shutdownDrainTimeout, NaN)
  expectInvalid(headerTimeout, Inf)
  expectInvalid(bodyTimeout, Inf)
  expectInvalid(idleTimeout, Inf)
  expectInvalid(writeTimeout, Inf)
  expectInvalid(websocketIdleTimeout, Inf)
  expectInvalid(shutdownDrainTimeout, Inf)
  expectInvalid(headerTimeout, NegInf)
  block:
    var cfg = defaultServerConfig()
    cfg.compressionThreshold = 0
    cfg.validate()
    cfg.compressionThreshold = -1
    expectInvalidConfig(cfg)
  doAssertRaises QummyError:
    var cfg = defaultServerConfig()
    cfg.workerThreads = 0
    cfg.inlineHandler = true
    let s = newServer(noopHandler, noopWsHandler, config = cfg)
    s.close()
  echo "  fail-closed validate() & newServer() rejections: ok"

echo "test_server_config: OK"
