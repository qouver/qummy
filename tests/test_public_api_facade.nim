## X-6: Downstream public API facade compile gate.
## Imports ONLY `qummy` and verifies that every documented public symbol is
## accessible while internal runtime types/helpers never leak.

import qummy

proc sampleHttpHandler(request: Request) {.gcsafe.} =
  var locals: RequestLocals = request.locals
  locals["trace"] = "ok"
  discard locals.len
  discard "trace" in locals
  discard locals["trace"]
  discard locals.getOrDefault("trace", "")
  locals.del("trace")
  locals.clear()
  discard request.httpVersion
  discard request.httpMethod
  discard request.uri
  discard request.path
  discard request.queryParams
  discard request.pathParams
  discard request.headers
  discard request.body
  discard request.remoteAddress
  discard request.responseStatus
  discard request.responded
  discard request.allowedMethods()
  discard $request

  var h: HttpHeaders
  h["Content-Type"] = "text/plain"
  if request.path == "/stream":
    var s: ResponseStream = request.startStream(200, h)
    s.writeChunk("chunk")
    s.finish()
  elif request.path == "/ws":
    try:
      let ws: WebSocket = request.upgradeToWebSocket()
      discard $ws
      ws.send("hello", TextMessage)
      ws.close()
    except WebSocketVersionError:
      discard
    except BadRequestError:
      discard
    except QummyError:
      discard
  else:
    request.respond(200, h, "ok")

proc sampleWsHandler(
  websocket: WebSocket,
  event: WebSocketEvent,
  message: Message
) {.gcsafe.} =
  case event
  of OpenEvent, ErrorEvent, CloseEvent:
    discard
  of MessageEvent:
    case message.kind
    of TextMessage, BinaryMessage, Ping, Pong:
      websocket.send(message.data, message.kind)

proc sampleLogHandler(level: LogLevel, args: varargs[string]) {.gcsafe.} =
  case level
  of DebugLevel, InfoLevel, ErrorLevel:
    echoLogger(level, args)

block: # Public types, constructors, config validation, and server metrics
  let
    v10: HttpVersion = Http10
    v11: HttpVersion = Http11
    p: Port = Port(0)
  doAssert v10 != v11
  doAssert uint16(p) == 0'u16

  var cfg: ServerConfig = defaultServerConfig()
  cfg.validate()
  cfg = serverConfig(workerThreads = 1, ioThreads = 1)
  cfg.validate()

  let
    h: RequestHandler = sampleHttpHandler
    wsH: WebSocketHandler = sampleWsHandler
    logH: LogHandler = sampleLogHandler
    server: Server = newServer(h, wsH, logH, cfg)

  doAssert server.connectionsRejected() == 0
  doAssert server.activeWebSocketCount() == 0
  doAssert server.tasksRejected() == 0
  doAssert server.acceptFailureCount() == 0
  doAssert server.slowConsumersClosed() == 0
  doAssert server.websocketsDropped() == 0
  doAssert server.retainedEventBytes() == 0
  doAssert server.eventBytesDropped() == 0
  doAssert server.activeConnections() == 0
  doAssert server.queuedTaskCount() == 0
  doAssert server.busyWorkerCount() == 0
  doAssert server.requestsTotal() == 0
  doAssert server.bytesRead() == 0
  doAssert server.bytesWritten() == 0
  doAssert compiles(server.serve(Port(0), "127.0.0.1"))
  doAssert compiles(server.waitUntilReady(0.1))

  server.close()

block: # 0.10.0 facade additions: drain-aware health/readiness probes
  let alwaysReady: ReadinessCheck = proc(): bool {.gcsafe.} = true
  let
    live: RequestHandler = healthHandler()
    checks: array[1, ReadinessCheck] = [alwaysReady]
    ready: RequestHandler = readinessHandler(nil, checks)
    readyDefault: RequestHandler = readinessHandler(nil)
  doAssert live != nil
  doAssert ready != nil
  doAssert readyDefault != nil
  doAssert isDraining(nil) # fail closed: a nil server reports draining

block: # Internal runtime types and helpers must NOT leak through `import qummy`
  doAssert not compiles(block:
    var x: Reactor
    discard x
  )
  doAssert not compiles(block:
    var x: ReactorObj
    discard x
  )
  doAssert not compiles(block:
    var x: DataEntry
    discard x
  )
  doAssert not compiles(block:
    var x: OutgoingBuffer
    discard x
  )
  doAssert not compiles(block:
    var x: CloseReason
    discard x
  )
  doAssert not compiles(block:
    var x: WorkerTask
    discard x
  )
  doAssert not compiles(block:
    var x: PendingRequest
    discard x
  )
  doAssert not compiles(block:
    var x: ResponseState
    discard x
  )
  doAssert not compiles(block:
    var x: IncomingRequestState
    discard x
  )
  doAssert not compiles(block:
    var x: IncomingFrameState
    discard x
  )
  doAssert not compiles(block:
    var x: ServerLifecycleState
    discard x
  )
  doAssert not compiles(block:
    var x: WebSocketUpdate
    discard x
  )
  doAssert not compiles(block:
    discard listenerBindTarget("localhost")
  )
  doAssert not compiles(block:
    discard createListenerSocket("localhost", Port(0), false)
  )

echo "test_public_api_facade: OK"
