## X-6: Downstream public API facade compile gate.
## Imports ONLY `qummy` and verifies that every documented public symbol is
## accessible while internal runtime types/helpers never leak.

import qummy

proc sampleHttpHandler(request: Request) {.gcsafe.} =
  var locals: RequestLocals = request.locals
  locals["trace"] = "ok"
  discard locals.len
  for (k, v) in locals:
    discard k & v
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
  discard request.pathParams.len
  for (pk, pv) in request.pathParams:
    discard pk & pv
  discard request.headers
  discard request.body
  discard request.responseHeaders
  discard request.remoteAddress
  discard request.responseStatus
  discard request.isResponded
  {.push warning[Deprecated]: off.}
  discard request.responded
  {.pop.}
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
      discard hash(ws)
      doAssert ws == ws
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
  {.push warning[Deprecated]: off.}
  cfg = serverConfig(workerThreads = 1, ioThreads = 1)
  {.pop.}
  cfg.validate()

  let
    h: RequestHandler = sampleHttpHandler
    mw: Middleware = proc(request: Request, next: RequestHandler) {.gcsafe.} =
      next(request)
    errH: RequestErrorHandler = proc(request: Request, e: ref Exception) {.gcsafe.} =
      discard
    wsH: WebSocketHandler = sampleWsHandler
    logH: LogHandler = sampleLogHandler
    server: Server = newServer(h, wsH, logH, cfg)
  doAssert mw != nil and errH != nil

  let inlineSrv: Server = newInlineServer(h, logHandler = logH)
  doAssert inlineSrv.config.inlineHandler
  doAssert inlineSrv.config.workerThreads == 0
  inlineSrv.close()

  doAssert server.config.workerThreads == 1
  doAssert server.config.ioThreads == 1
  # Every metric getter declares {.raises: [], gcsafe.}.
  type MetricGetter = proc(s: Server): int {.raises: [], gcsafe.}
  for getter in [
    MetricGetter(connectionsRejected),
    MetricGetter(activeWebSocketCount),
    MetricGetter(perPeerConnectionsRejected),
    MetricGetter(tasksRejected),
    MetricGetter(acceptFailureCount),
    MetricGetter(slowConsumersClosed),
    MetricGetter(websocketsDropped),
    MetricGetter(retainedEventBytes),
    MetricGetter(eventBytesDropped),
    MetricGetter(activeConnections),
    MetricGetter(queuedTaskCount),
    MetricGetter(busyWorkerCount),
    MetricGetter(requestsTotal),
    MetricGetter(bytesRead),
    MetricGetter(bytesWritten)
  ]:
    doAssert getter(server) == 0
  # RequestLocals and PathParams support items/len/clear without toBase.
  block:
    var loc: RequestLocals
    loc["a"] = "1"
    loc["b"] = "2"
    var pairs: seq[(string, string)]
    for pair in loc:
      pairs.add pair
    doAssert pairs == @[("a", "1"), ("b", "2")]

    var pp: PathParams
    pp["id"] = "42"
    pp["slug"] = "hello"
    doAssert pp.len == 2
    var ppPairs: seq[(string, string)]
    for pair in pp:
      ppPairs.add pair
    doAssert ppPairs == @[("id", "42"), ("slug", "hello")]
    pp.clear()
    doAssert pp.len == 0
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

block: # Internal handle types, accessors, and field paths must NOT leak through `import qummy`
  doAssert not compiles(block:
    var x: ServerInternalObj
    discard x
  )
  doAssert not compiles(block:
    var x: RequestInternalObj
    discard x
  )
  doAssert not compiles(block:
    var x: ResponseStreamInternalObj
    discard x
  )
  doAssert not compiles(block:
    var x: WebSocketInternalObj
    discard x
  )
  doAssert not compiles(initResponseStream)
  doAssert not compiles(initWebSocket)

  var
    s: Server
    req: Request
    stream: ResponseStream
    ws: WebSocket

  # ServerObj internals
  doAssert not compiles(s.impl)
  doAssert not compiles(s.priv)
  doAssert not compiles(s.reactors)
  doAssert not compiles(s.lanes)
  doAssert not compiles(s.handler)
  doAssert not compiles(s.websocketHandler)
  doAssert not compiles(s.logHandler)
  doAssert not compiles(s.drainingFlag)
  doAssert not compiles(s.lifecycleState)
  doAssert not compiles(s.queuedTasks)
  doAssert not compiles(s.requestPool)
  doAssert not compiles(s.websocketQueues)
  doAssert not compiles(s.websocketQueuesLock)
  doAssert not compiles(s.trustedCidrs)
  doAssert not compiles(s.peerLimiter)
  doAssert not compiles(s.destroy(true))
  doAssert not compiles(s.runReactors)

  # RequestObj internals (incl. DataEntry path leak)
  doAssert not compiles(req.impl)
  doAssert not compiles(req.priv)
  doAssert not compiles(req.inlineNeedsClose)
  doAssert not compiles(req.inlineDataEntry)
  doAssert not compiles(req.inlineDataEntry.recvBuf)
  doAssert not compiles(req.clientSocket)
  doAssert not compiles(req.clientId)
  doAssert not compiles(req.reactorIdx)
  doAssert not compiles(req.server)
  doAssert not compiles(req.reqClose)
  doAssert not compiles(req.reqKeepAlive)
  doAssert not compiles(req.responseState)
  doAssert not compiles(req.allowMethods)
  doAssert not compiles(req.streamSerial)
  doAssert not compiles(req.requestGeneration)
  doAssert not compiles(req.cookiesParsed)
  doAssert not compiles(req.parsedCookies)
  doAssert not compiles(req.clientIpCached)
  doAssert not compiles(req.cachedClientIp)
  doAssert not compiles(req.deliverResponse)
  doAssert not compiles(DeliverResponseProc)

  # ResponseStream internals
  doAssert not compiles(stream.impl)
  doAssert not compiles(stream.implMut)
  doAssert not compiles(stream.priv)
  doAssert not compiles(stream.closed)
  doAssert not compiles(stream.serial)
  doAssert not compiles(stream.server)
  doAssert not compiles(stream.clientSocket)
  doAssert not compiles(stream.clientId)
  doAssert not compiles(stream.reactorIdx)
  doAssert not compiles(stream.request)
  doAssert not compiles(stream.requestGeneration)
  doAssert not compiles(stream.inlineDataEntry)
  doAssert not compiles(stream.inlineNeedsClose)
  doAssert not compiles(stream.closeConnection)
  doAssert not compiles(stream.isHead)
  doAssert not compiles(ResponseStream(closed: false))

  # WebSocket internals
  doAssert not compiles(ws.impl)
  doAssert not compiles(ws.priv)
  doAssert not compiles(ws.server)
  doAssert not compiles(ws.clientSocket)
  doAssert not compiles(ws.clientId)
  doAssert not compiles(ws.reactorIdx)
  doAssert not compiles(WebSocket(clientId: 1'u64))

echo "test_public_api_facade: OK"
