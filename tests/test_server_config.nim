## BK-01 / ARCH-5: verifies ServerConfig defaults, serverConfig() convenience
## constructor, fail-closed validate() bounds, and non-ambiguous newServer().

import qummy, qummy/fileloggers, std/[cpuinfo, macros, strutils, typetraits]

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

# 1. Defaults match documented production settings.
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

# 2. The two public constructors must not drift: defaultServerConfig() and
# serverConfig() with no arguments keep independent copies of every default,
# so a default changed in one and forgotten in the other has to fail here.
macro dotByName(obj: typed, name: static string): untyped =
  newDotExpr(obj, ident(name))

block:
  {.push warning[Deprecated]: off.}
  let fromCtor = serverConfig()
  {.pop.}
  let fromDefault = defaultServerConfig()
  var mismatched: seq[string]
  for name, value in fieldPairs(fromDefault):
    if value != dotByName(fromCtor, name):
      mismatched.add name
  doAssert mismatched.len == 0,
    "defaultServerConfig() and serverConfig() disagree on: " &
      mismatched.join(", ")
  echo "  defaultServerConfig() == serverConfig() field for field: ok"

# 3. serverConfig(...) one-line override constructor.
block:
  {.push warning[Deprecated]: off.}
  let cfg = serverConfig(
    workerThreads = 2,
    ioThreads = 2,
    inlineHandler = true,
    tcpNoDelay = false,
    maxHeadersLen = 16 * 1024,
    maxBodyLen = 0,
    maxMessageLen = 1024,
    maxConnections = 0,
    maxQueuedTasks = 0,
    maxQueuedBytes = 0,
    maxQueuedEventBytes = 0,
    maxAwaitingDispatch = 0,
    headerTimeout = 0.0,
    bodyTimeout = 0.0,
    idleTimeout = 0.0,
    writeTimeout = 0.0,
    websocketIdleTimeout = 0.0,
    shutdownDrainTimeout = 0.0
  )
  {.pop.}
  doAssert cfg.workerThreads == 2
  doAssert cfg.ioThreads == 2
  doAssert cfg.inlineHandler
  doAssert not cfg.tcpNoDelay
  doAssert cfg.maxHeadersLen == 16 * 1024
  doAssert cfg.maxBodyLen == 0
  doAssert cfg.maxMessageLen == 1024
  cfg.validate()
  echo "  serverConfig() overrides + 0-disabled timeouts/bounds: ok"

# 4. workerThreads = 0 is valid when inlineHandler = true, and ServerObj nests config.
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

# 5. Non-ambiguous newServer call shapes.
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

# 6. Fail-closed validation rejects every invalid bound and negative/NaN timeout.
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
  when not defined(qummyNoWorkers):
    expectInvalid(workerThreads, 0)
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
  when not defined(qummyNoWorkers):
    doAssertRaises QummyError:
      var cfg = defaultServerConfig()
      cfg.workerThreads = 0
      cfg.inlineHandler = true
      let s = newServer(noopHandler, noopWsHandler, config = cfg)
      s.close()
  echo "  fail-closed validate() & newServer() rejections: ok"

echo "test_server_config: OK"
