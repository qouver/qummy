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
  let fromDefault = defaultServerConfig()
  let fromCtor = serverConfig()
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
  let cfg = serverConfig(
    workerThreads = 0,
    inlineHandler = true,
    maxHeadersLen = 16 * 1024,
    overloadRetryAfter = 3
  )
  cfg.validate()
  let s = newServer(noopHandler, config = cfg)
  doAssert s.config == cfg
  s.close()
  echo "  workerThreads=0 with inlineHandler=true + server.config nesting: ok"

# 5. Non-ambiguous newServer call shapes.
block:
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
    serverConfig(workerThreads = 1)
  )
  s4.close()
  let s5 = newServer(noopHandler, config = serverConfig(workerThreads = 1))
  s5.close()
  let s6 = newInlineServer(noopHandler)
  doAssert s6.config.inlineHandler
  doAssert s6.config.workerThreads == 0
  s6.close()
  let s7 = newInlineServer(noopHandler, noopWsHandler)
  doAssert s7.config.inlineHandler
  doAssert s7.config.workerThreads >= 1
  s7.close()
  let s8 = newInlineServer(noopHandler, config = serverConfig(workerThreads = 2))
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

  template expectInvalid(expr: untyped) =
    doAssertRaises QummyError:
      let cfg = expr
      cfg.validate()
    doAssertRaises QummyError:
      let s = newServer(noopHandler, config = expr)
      s.close()

  expectInvalid serverConfig(maxHeadersLen = 0)
  expectInvalid serverConfig(maxHeadersLen = -1)
  expectInvalid serverConfig(maxBodyLen = -1)
  expectInvalid serverConfig(maxMessageLen = 0)
  expectInvalid serverConfig(maxMessageLen = -1)
  expectInvalid serverConfig(ioThreads = 0)
  expectInvalid serverConfig(ioThreads = -2)
  expectInvalid serverConfig(ioThreads = int(high(uint16)) + 1)
  expectInvalid serverConfig(workerThreads = -1)
  when not defined(qummyNoWorkers):
    expectInvalid serverConfig(workerThreads = 0, inlineHandler = false)
  expectInvalid serverConfig(maxConnections = -1)
  expectInvalid serverConfig(maxQueuedTasks = -1)
  expectInvalid serverConfig(maxQueuedBytes = -1)
  expectInvalid serverConfig(maxQueuedEventBytes = -1)
  expectInvalid serverConfig(maxAwaitingDispatch = -1)
  expectInvalid serverConfig(headerTimeout = -0.1)
  expectInvalid serverConfig(bodyTimeout = -1.0)
  expectInvalid serverConfig(idleTimeout = -0.001)
  expectInvalid serverConfig(writeTimeout = -5.0)
  expectInvalid serverConfig(websocketIdleTimeout = -0.1)
  expectInvalid serverConfig(shutdownDrainTimeout = -1.0)
  expectInvalid serverConfig(headerTimeout = NaN)
  expectInvalid serverConfig(bodyTimeout = NaN)
  expectInvalid serverConfig(idleTimeout = NaN)
  expectInvalid serverConfig(writeTimeout = NaN)
  expectInvalid serverConfig(websocketIdleTimeout = NaN)
  expectInvalid serverConfig(shutdownDrainTimeout = NaN)
  expectInvalid serverConfig(headerTimeout = Inf)
  expectInvalid serverConfig(bodyTimeout = Inf)
  expectInvalid serverConfig(idleTimeout = Inf)
  expectInvalid serverConfig(writeTimeout = Inf)
  expectInvalid serverConfig(websocketIdleTimeout = Inf)
  expectInvalid serverConfig(shutdownDrainTimeout = Inf)
  expectInvalid serverConfig(headerTimeout = NegInf)
  block:
    var cfg = defaultServerConfig()
    cfg.compressionThreshold = 0
    cfg.validate()
    cfg.compressionThreshold = -1
    expectInvalid cfg
  when not defined(qummyNoWorkers):
    doAssertRaises QummyError:
      let s = newServer(
        noopHandler,
        noopWsHandler,
        config = serverConfig(workerThreads = 0, inlineHandler = true)
      )
      s.close()
  echo "  fail-closed validate() & newServer() rejections: ok"

echo "test_server_config: OK"
