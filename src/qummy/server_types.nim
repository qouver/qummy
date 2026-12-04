## Internal shared types, constants, and minimal inline helpers for Qummy's
## server core. Contains no operational I/O or protocol logic.

import common, std/[
  atomics, deques, hashes, locks, monotimes, nativesockets, os, selectors,
  sets, tables
], webby/[httpheaders, queryparams]

const
  maxEventsPerSelectLoop* = 256
  maxAcceptsPerPass* = 64
  initialRecvBufLen* = (4 * 1024) - 9 # 8 byte cap field + null terminator
  maxReadDrainPerEvent* = 1024 * 1024
    ## Fairness cap on bytes drained from one socket in one readiness event.
    ## A request at or under this size completes in a single event-loop pass;
    ## anything larger resumes on the next pass, which the level-triggered
    ## selector reports immediately while bytes remain.
  recvBufReclaimThreshold* = 64 * 1024
    ## Plan-performance row 5: a receive buffer is only allowed to stay this
    ## large once a request's bytes have been taken out of it. Below this size
    ## the buffer came from the connection's own traffic, not from one body.
  # How often the select loop closes connections past a deadline. The select
  # wait uses it as a timeout, and the deadline scan itself is gated on the same
  # clock: once sockets are ready the loop passes far faster than 500 ms, and a
  # full scan per pass cost most of the throughput at 20,000 idle connections.
  timeoutSweepIntervalMs* = 500
  # A rejected transfer (past `maxConnections` or past the task queue bound) is
  # counted every time and logged at most once per interval, so a client that
  # retries in a loop cannot fill the log.
  rejectionLogInterval* = 5.0 # Seconds
  # Smallest body worth compressing. Measured at BestSpeed on real project text
  # (docs/benchmarks.md, "Gzip threshold"): a 2 KB body costs about the same as
  # a 860 B one (2.9-3.3 us gzip, 2.6-3.1 us deflate) but shrinks to 58% instead
  # of 86%, while past 3 KB the cost jumps to 39-58 us for a 30-48% result.
  responseCompressionThreshold* = 2048
  # RFC 6455 7.4.1: 1001 Going Away, 1013 Try Again Later.
  webSocketGoingAwayCloseCode* = 1001
  webSocketOverloadedCloseCode* = 1013
  # How long the closing handshake may take before the connection is closed
  # anyway.
  webSocketCloseDeadline* = 10.0 # Seconds
  # Default cap for WebSockets waiting for a worker task while the task queue
  # is full.
  defaultMaxAwaitingDispatch* = 1024
  # How long a retained WebSocket whose connection has gone may keep waiting.
  webSocketDispatchRetryDeadline* = 30.0 # Seconds
  # How long queued events survive a connection that is gone.
  webSocketGoneEventRetention* = webSocketCloseDeadline # Seconds
  # Default cap for incoming WebSocket event payload bytes per connection.
  defaultMaxQueuedEventBytes* = 1024 * 1024
  # How long `destroy(true)` waits for workers to exit after signaling shutdown
  # before logging stuck workers and returning without hanging indefinitely.
  workerJoinGraceNs* = 1_000_000_000'i64 # 1 second
  requestPoolCap* = 256
  maxRecvBufPool* = 256
  maxRequestsPerRecvEvent* = 16
    ## Upper bound on pipelined requests parsed in one pass from buffered bytes.

let
  listenBacklogLen* =
    when defined(posix): 4096'i32
    else: min(SOMAXCONN.int32, 4096'i32)
  http10* = "HTTP/1.0"
  http11* = "HTTP/1.1"

const peerLimiterShards* = 64
  ## Shard count for the per-peer connection cap. More shards trade memory for
  ## less lock contention on the accept path; 64 is plenty.

type
  WebSocketVersionError* = object of QummyError
    ## A WebSocket handshake that offered a version other than 13 (RFC 6455
    ## 4.2.2). workerProc answers 426 with the version the server speaks, so
    ## this deliberate rejection never becomes a 500 with a stack trace. It is
    ## a QummyError, so a caller that catches QummyError keeps working.

  BadRequestError* = object of QummyError
    ## A request the library refuses as malformed before a handler can make
    ## sense of it (multipart bounds and structure, a bad upgrade request).
    ## workerProc answers 400, quietly:
    ## a client's broken request is not a server error.

  ResponseState* = enum
    rsFresh
    rsStreaming
    rsResponded
    rsUpgraded

  RequestObj* = object
    httpVersion*: HttpVersion ## HTTP version from the request line.
    httpMethod*: string ## HTTP method from the request line.
    uri*: string ## Raw URI from the HTTP request line.
    path*: string ## Decoded request URI path.
    queryParams*: QueryParams ## Decoded request query parameter key-value pairs.
    pathParams*: PathParams ## Router named path parameter key-value pairs.
    headers*: HttpHeaders ## HTTP headers key-value pairs.
    body*: string ## Request body.
    responseHeaders*: HttpHeaders ## Headers merged into the response on `respond`/`startStream`.
    cookiesParsed*: bool ## Per-request cookie parse cache, reset with the pool slot.
    parsedCookies*: seq[(string, string)] ## Cached result of `cookies()`.
    clientIpCached*: bool ## Per-request `clientIp()` cache, reset with the pool slot.
    cachedClientIp*: string ## Cached result of `clientIp()`.
    remoteAddress*: string ## Network address of the request sender.
    locals*: RequestLocals ## Per-request key-value storage reset on pool reuse.
    responseStatus*: int ## HTTP status code written for this request (0 if none yet).
    server*: Server
    clientSocket*: SocketHandle
    clientId*: uint64
    reactorIdx*: uint16
    reqClose*: bool
    reqKeepAlive*: bool
    responseState*: ResponseState
    allowMethods*: string
    inlineDataEntry*: DataEntry
    inlineNeedsClose*: ptr bool
    streamSerial*: uint64 ## Serial of the stream this request started (0 = none); copied by the termination fallback.

  Request* = ptr RequestObj

  ResponseStream* = object
    ## Handle for writing an HTTP/1.1 chunked response incrementally (e.g.
    ## Server-Sent Events) via `startStream`, `writeChunk`, and `finish`.
    ## Valid only until the handler returns: the server terminates any stream
    ## still open then, and a retained copy is inert.
    server*: Server
    clientSocket*: SocketHandle
    clientId*: uint64
    reactorIdx*: uint16
    serial*: uint64 ## Distinguishes this stream from a later one on the same connection.
    request*: Request
    inlineDataEntry*: DataEntry
    inlineNeedsClose*: ptr bool
    closeConnection*: bool
    isHead*: bool
    closed*: bool

  WebSocket* = object
    server*: Server
    clientSocket*: SocketHandle
    clientId*: uint64
    reactorIdx*: uint16

  Message* = object
    kind*: MessageKind
    data*: string

  WebSocketEvent* = enum
    OpenEvent, MessageEvent, ErrorEvent, CloseEvent

  MessageKind* = enum
    TextMessage, BinaryMessage, Ping, Pong

  PeerShard* = object
    counts*: Table[string, int]
    lock*: Lock

  PeerConnectionLimiterObj* = object
    maxPerPeer*: int
    shards*: array[64, PeerShard] # 64 shards: see `peerLimiterShards`

  PeerConnectionLimiter* = ptr PeerConnectionLimiterObj

  ServerMetrics* = object
    ## A weakly consistent point-in-time snapshot of the server's atomic
    ## counters: no lock is taken, so a value can be one response stale.
    activeConnections*: int
    activeWebSockets*: int
    queuedTasks*: int
    busyWorkers*: int
    requestsTotal*: int
    responses2xxTotal*: int
    responses3xxTotal*: int
    responses4xxTotal*: int
    responses5xxTotal*: int
    bytesReadTotal*: int
    bytesWrittenTotal*: int
    connectionsRejectedTotal*: int
    perPeerConnectionsRejectedTotal*: int
    tasksRejectedTotal*: int
    acceptFailuresTotal*: int
    slowConsumersClosedTotal*: int
    websocketsDroppedTotal*: int
    retainedEventBytes*: int
    eventBytesDroppedTotal*: int

  CidrBlock* = object
    ## One `trustedProxies` entry, parsed from `10.0.0.0/8` or `::1/128`.
    isIpv6*: bool
    v4Net*, v4Mask*: uint32
    v6Net*, v6Mask*: array[16, uint8]

  ServerConfig* = object
    ## Configuration options for `newServer`. Construct via
    ## `defaultServerConfig()` or `serverConfig(...)` and validate via
    ## `validate(config)`.
    workerThreads*: int
    ioThreads*: int
    inlineHandler*: bool
      ## Runs handlers on the reactor threads instead of the worker pool.
      ## Any blocking call inside an inline handler stalls every connection
      ## on that reactor until it returns; if a handler can block, keep the
      ## default (`false`).
    tcpNoDelay*: bool
    maxHeadersLen*: int
    maxBodyLen*: int
    maxMessageLen*: int
    maxConnections*: int
    maxQueuedTasks*: int
    maxQueuedBytes*: int
      ## Cap on one connection's queued send bytes (WS frames, stream chunks).
    maxQueuedEventBytes*: int
    maxAwaitingDispatch*: int
    headerTimeout*: float64
    bodyTimeout*: float64
    idleTimeout*: float64
    writeTimeout*: float64
    websocketIdleTimeout*: float64
    shutdownDrainTimeout*: float64
    fileTransferTimeout*: float64
    trustedProxies*: seq[string]
      ## CIDR blocks (or the literal `"unix"`) whose `X-Forwarded-For` is read.
    maxConnectionsPerPeer*: int
      ## Cap on simultaneous connections from one transport peer (0 = no cap).
    overloadRetryAfter*: int
      ## `Retry-After` delay-seconds on every 503 the server answers (0 omits it).

  CloseReason* = enum
    ## Why the select loop closed a client connection. Diagnostic counters only:
    ## no close decision reads them, and a connection is counted once on close.
    crNone ## Not closed through a counted path
    crRecvEof ## recv() == 0: the peer half-closed and the connection closed
    crRecvError ## recv() < 0: reset or another error
    crSendError ## send() returned <= 0 on the Write path
    crErrorEvent ## The selector reported Error, not a half-close
    crParserClose ## The HTTP parser refused the bytes (prClose)
    crAfterSendClose ## The response itself asked for the close
    crIdleTimeout
    crHeaderTimeout
    crBodyTimeout
    crWriteTimeout
    crFileTransferTimeout
    crHalfCloseSweep ## Read-closed with nothing in flight, closed by the sweep
    crWebSocketDeadline ## A WebSocket close dance ran past its deadline
    crWebSocketQueuedClose ## A queued WebSocket Close frame never left
    crWebSocketIdleTimeout ## A WebSocket was silent past websocketIdleTimeout
    crMaxConnections ## 503 past maxConnections
    crMaxConnectionsPerPeer ## 503 past maxConnectionsPerPeer
    crDraining ## Shutdown drain: nothing left to deliver
    crDrainDeadline ## Shutdown drain window ran out
    crSelectorError ## The selector refused an update on an open connection
    crShutdown ## Still open when the server was torn down

  ServerLifecycleState* = enum
    ssInit = 0'u8
    ssServing = 1'u8
    ssClosing = 2'u8
    ssClosed = 3'u8

  RequestHandler* = proc(request: Request) {.gcsafe.}
    ## The Request (and any ResponseStream started from it) is valid only
    ## until the handler returns; retaining either past that is inert by design.

  WebSocketHandler* = proc(
    websocket: WebSocket,
    event: WebSocketEvent,
    message: Message
  ) {.gcsafe.}

  DeliverInlineProc* = proc(
    reactor: Reactor,
    clientSocket: SocketHandle,
    clientDataEntry: DataEntry,
    encodedResponse: sink OutgoingBuffer
  ): bool {.raises: [IOSelectorsException], gcsafe.}

  IncomingConnection* = tuple[clientSocket: SocketHandle, remoteAddress: string]

  ReactorObj* = object
    ## Owns one independent IO event loop: selector, client socket table,
    ## response/send queues, Dekker wakeup flags, and per-reactor pools,
    ## with zero shared per-request locking on the IO hot path.
    server*: Server
    id*: uint16
    socket*: SocketHandle
    listenerClosed*: bool # The listening socket is already gone
    acceptRetryAt*: int64 # Monotonic ticks; nonzero while the accept backoff has the listener deregistered
    draining*: bool # Select loop only
    drainDeadlineAt*: float64 # Monotonic seconds, valid while draining
    pipelinedPending*: seq[tuple[clientSocket: SocketHandle, clientId: uint64]]
    closeReasons*: array[CloseReason, int]
    preDrainCloseReasons*: array[CloseReason, int]
    preDrainCaptured*: bool
    acceptedConnections*: int
    recvErrorErrnos*: Table[cint, int]
    nextClientId*: uint64
    passNow*: int64 # Cached monotonic ticks for the current selectInto pass
    recvBufPool*: seq[string] # IO-thread-local pool of initialRecvBufLen buffers
    ioRequestPool*: seq[Request] # IO-thread-local batch cache refilled from requestPool
    selector*: Selector[DataEntry]
    responseQueued*, sendQueued*, shutdown*: SelectEvent
    incomingEvent*: SelectEvent # Non-nil on secondary reactors (id > 0)
    clientSockets*: HashSet[SocketHandle]
    locksInitialized*: bool
    responseQueue*: seq[OutgoingBuffer]
    responseQueueLock*: Lock
    responseEventArmed*: bool # Protected by responseQueueLock
    sendQueue*: seq[OutgoingBuffer]
    sendQueueLock*: Lock
    sendEventArmed*: bool # Protected by sendQueueLock
    incomingQueue*: seq[IncomingConnection]
    incomingLock*: Lock
    incomingEventArmed*: bool # Protected by incomingLock
    # One 128-byte slot per Dekker wakeup flag, for the same reason.
    wakeupPad: array[128, byte]
    ioInSelect*: Atomic[bool]
    ioInSelectPad: array[127, byte]
    responseQueueNonEmpty*: Atomic[bool]
    responseQueueNonEmptyPad: array[127, byte]
    sendQueueNonEmpty*: Atomic[bool]
    sendQueueNonEmptyPad: array[127, byte]
    incomingQueueNonEmpty*: Atomic[bool]
    incomingQueueNonEmptyPad: array[127, byte]
    queuedBytes*: Table[WebSocket, int]
    closingWebSockets*: HashSet[WebSocket]
    activeWebSockets*: HashSet[WebSocket]
    activeWebSocketsLen*: Atomic[int]
    activeStreams*: HashSet[tuple[clientSocket: SocketHandle, clientId: uint64]]
    activeStreamsLen*: Atomic[int]
    activeStreamSerials*: Table[tuple[clientSocket: SocketHandle, clientId: uint64], uint64]
    streamSerial*: Atomic[uint64] # Bumped once per started stream
    liveWebSocketCount*: int
    goneEventQueuesPending*: int
    closeDancesPending*: int
    rrNextReactor*: int # Reactor 0 only (non-Linux accept distribution)
    deliverInline*: DeliverInlineProc

  Reactor* = ptr ReactorObj

  WorkerLaneObj* = object
    ## One worker lane. A reactor dispatches into lane
    ## `reactorIdx mod lanes.len`, so on the common path a request's cache
    ## lines travel reactor-core -> its own lane's worker cores and the
    ## response returns the same way. Blocking capacity stays global: a
    ## worker that finds its own lane empty steals from the other lanes,
    ## and idle workers re-poll on a bounded condvar timeout, so a request
    ## never waits behind another lane's busy (e.g. sleeping) workers.
    ## Lane count is
    ## `min(ioThreads, workerThreads)` (1 when no workers run). The
    ## `maxQueuedTasks` bound stays global: a slot is reserved on the
    ## shared `queuedTasks` counter before enqueue, never per lane.
    lock*: Lock
    cond*: Cond
    queue*: Deque[WorkerTask]
    waitingWorkers*: int
    destroyCalled*: bool

  WorkerLane* = ptr WorkerLaneObj

  # Decision (2026-12-02, API-04): ServerObj stays public. The zero-breaking
  # constraint forbids hiding the 83 exported fields in a patch or minor, and
  # consumers already compile against them. Revisit at 1.0 with a deprecation
  # window per the compatibility policy in MIGRATING.md.
  ServerObj* = object
    handler*: RequestHandler
    websocketHandler*: WebSocketHandler
    logHandler*: LogHandler
    maxHeadersLen*, maxBodyLen*, maxMessageLen*: int
    maxConnections*, maxQueuedTasks*, maxQueuedBytes*: int
    tcpNoDelay*: bool
    inlineHandler*: bool
    ioThreads*: int
    headerTimeout*, bodyTimeout*, idleTimeout*, writeTimeout*: float64 # Seconds
    websocketIdleTimeout*: float64 # Seconds
    shutdownDrainTimeout*: float64 # Seconds
    fileTransferTimeout*: float64 # Seconds, total deadline for one file body
    trustedProxies*: seq[string]
      ## CIDR blocks (or the literal `"unix"`) whose `X-Forwarded-For` is read.
    maxConnectionsPerPeer*: int
      ## Cap on simultaneous connections from one transport peer (0 = no cap).
    overloadRetryAfter*: int
      ## `Retry-After` delay-seconds on every 503 the server answers (0 omits it).
    closeReasonsPrinted*: bool
    unixSocketPath*: string # Empty unless `serveUnix` bound this server
    unixSocketDev*: uint64
    unixSocketIno*: uint64
    unixSocketOwned*: bool
    unixListener*: bool # Accepts on AF_UNIX: no TCP options, peer is "unix"
    trustedCidrs*: seq[CidrBlock]
    trustUnixPeer*: bool
    peerLimiter*: PeerConnectionLimiter
    rejectedPerPeer*: Atomic[int]
    responses2xx*, responses3xx*, responses4xx*, responses5xx*: Atomic[int]
    reactors*: seq[Reactor]
    reactorThreads*: seq[Thread[Reactor]]
    reactorThreadsStarted*: int
    exitedReactors*: Atomic[int]
    reactorFailed*: Atomic[bool]
    activeConnections*: Atomic[int] # Global live connections across all reactors
    workerThreads*: seq[Thread[Server]]
    threadsStarted*: int
    exitedWorkers*: Atomic[int]
    locksInitialized*: bool
    lifecycleState*: Atomic[uint8]
    closeSignalingDone*: Atomic[bool]
    serving*: Atomic[bool]
    drainingFlag*: Atomic[bool]
      ## Set by `close()` before the drain wait begins; read lock-free by
      ## `isDraining()` and the readiness probe.
    destroyCalled*: bool
    taskQueueLock*: Lock
    taskQueueCond*: Cond
    taskQueue*: Deque[WorkerTask]
      ## Retained for the public surface and partial-init teardown; live
      ## queues are the per-reactor `lanes` below.
    waitingWorkers*: int
      ## Retained for the public surface; the live count is per lane.
    lanes*: seq[WorkerLaneObj]
      ## Per-reactor worker lanes, set once in `newServer` and never resized,
      ## so `addr lanes[i]` is stable for the life of the server.
    laneLocksInitialized*: bool
    requestPoolLock*: Lock
      ## Guards `requestPool`/`requestPoolLen` now that the task queue lock
      ## is per lane.
    laneAssignCounter*: Atomic[int]
      ## Round-robin claim counter handing each spawned worker its lane.
    requestPool*: array[requestPoolCap, Request]
    requestPoolLen*: int
    websocketClaimed*: Table[WebSocket, bool]
    websocketQueues*: Table[WebSocket, Deque[WebSocketUpdate]]
    websocketQueuesLock*: Lock
    websocketsAwaitingDispatch*: Table[WebSocket, float64]
    awaitingDispatchPending*: Atomic[int]
    queuedEventBytes*: Table[WebSocket, int]
    websocketGoneSince*: Table[WebSocket, float64]
    # One 128-byte slot per hot counter: Apple M-series lines are 128.
    countersPad: array[128, byte]
    queuedTasks*: Atomic[int]
    queuedTasksPad: array[120, byte]
    busyWorkers*: Atomic[int]
    busyWorkersPad: array[120, byte]
    totalRequests*: Atomic[int]
    totalRequestsPad: array[120, byte]
    enqueueEpoch*: Atomic[int]
      ## Bumped on every lane enqueue; an idle worker re-woken by the steal
      ## poll re-sleeps on one load when nothing was enqueued anywhere.
    enqueueEpochPad: array[120, byte]
    totalBytesRead*: Atomic[int]
    totalBytesReadPad: array[120, byte]
    totalBytesWritten*: Atomic[int]
    totalBytesWrittenPad: array[120, byte]
    acceptFailures*: Atomic[int]
    acceptFailuresPad: array[120, byte]
    # Cold counters share one line of their own, off the hot lines above.
    rejectedConnections*, rejectedTasks*, slowConsumerCloses*: Atomic[int]
    websocketsDropped*, eventBytesDropped*: Atomic[int]
    lastRejectedLogAt*, lastAcceptFailureLogAt*: Atomic[int64] # Monotonic ticks
    logHandlerFailed*: Atomic[bool]
    maxAwaitingDispatch*: int
    maxQueuedEventBytes*: int
    lastDroppedLogAt*, lastEventDropLogAt*: Atomic[int64] # Monotonic ticks
    retainedEventBytes*: Atomic[int] # Lock-free: `metrics()` reads it without a lock

  Server* = ptr ServerObj

  WorkerTask* = object
    request*: Request
    websocket*: WebSocket

  PendingRequest* = object
    clientSocket*: SocketHandle
    dataEntry*: DataEntry
    request*: Request

  DataEntryKind* = enum
    ServerSocketEntry, ClientSocketEntry, EventEntry

  DataEntry* {.acyclic.} = ref object
    case kind*: DataEntryKind:
    of ServerSocketEntry:
      discard
    of EventEntry:
      event*: SelectEvent
    of ClientSocketEntry:
      clientId*: uint64
      remoteAddress*: string
      recvBuf*: string
      bytesReceived*: int
      requestState*: IncomingRequestState
      frameState*: IncomingFrameState
      outgoingBuffers*: Deque[OutgoingBuffer]
      closeFrameQueuedAt*: float64
      upgradedToWebSocket*, closeFrameSent*, closeDanceCounted*: bool
      wsClosingRead*: bool # Close reply queued with closeConnection; halt further WS reads
      closeFrameSentAt*: float64
      closeReason*: CloseReason
      httpRejected*: bool # A 400 is queued, discard further input
      readClosed*: bool
      inInlineHandler*: bool
      countedInActive*: bool
      countedInPeerTable*: bool # Holds a slot in the per-peer limiter
      pipelinedQueued*: bool
      sendsWaitingForUpgrade*: seq[OutgoingBuffer]
      requestCounter*: int # Incoming request incs, outgoing response decs
      armedEvents*: set[Event] # Current selector event mask registered for this socket
      lastActivityAt*: int64 # Monotonic ticks of the last recv or send
      lastWriteAt*: int64 # Monotonic ticks of last write progress or queue start
      phaseStartedAt*: int64 # Monotonic ticks when current header or body phase started

  ParseResult* = enum
    prDispatched
    prWaitForData ## Nothing complete: wait for the next Read
    prClose ## The parser refused this connection; close it
    prRejected ## A 400 is queued and the connection closes after it is sent

  SendResult* = enum
    srSent
    srWouldBlock
    srError

  StreamOp* = enum
    soStart
    soChunk
    soFinish

  IncomingRequestState* = object
    headersParsed*: bool
    chunked*: bool
    inTrailer*: bool
    reqClose*: bool
    reqKeepAlive*: bool
    trailerBytes*: int
    contentLength*: int
    httpVersion*: HttpVersion
    httpMethod*: string
    uri*: string
    path*: string
    queryParams*: QueryParams
    headers*: HttpHeaders
    body*: string

  IncomingFrameState* = object
    opcode*: uint8
    buffer*: string
    frameLen*: int

  OutgoingBuffer* = object
    clientSocket*: SocketHandle
    clientId*: uint64
    closeConnection*, isWebSocketUpgrade*, isCloseFrame*: bool
    isStreamContinuation*: bool
    countedBytes*: int
    buffer1*, buffer2*: string
    bytesSent*: int
    hasFile*: bool ## True when the body streams from `fileFd`.
    fileFd*: cint ## Open file body descriptor, valid only while `hasFile`.
    fileOffset*: int64 ## Next byte of the file to send.
    fileRemaining*: int64 ## Bytes of the file still to send.
    fileDeadlineAt*: int64 ## Monotonic ticks deadline, 0 disables it.

  WebSocketUpdate* = object
    event*: WebSocketEvent
    message*: Message
    countedBytes*: int

proc `$`*(request: Request): string {.gcsafe.} =
  result = request.httpMethod & " " & request.uri & " "
  {.gcsafe.}:
    case request.httpVersion:
    of Http10:
      result &= http10
    else:
      result &= http11
  result &= " (" & $cast[uint](request) & ")"

proc `$`*(websocket: WebSocket): string =
  "WebSocket " & $cast[uint](hash(websocket))

proc responded*(request: Request): bool {.inline, raises: [], gcsafe.} =
  ## True once this request has been responded to. Informational responses
  ## (1xx status codes) do not mark a request responded.
  request.responseState in {rsStreaming, rsResponded}

proc allowedMethods*(request: Request): string {.inline, raises: [], gcsafe.} =
  ## Returns the comma-separated HTTP methods allowed for the matched path when
  ## handling a 405 Method Not Allowed response, or an empty string otherwise.
  request.allowMethods

proc shouldLogRateLimited*(
  stamp: var Atomic[int64],
  now: int64
): bool {.inline, raises: [].} =
  ## Atomically claims the next rate-limited log slot when
  ## `rejectionLogInterval` has elapsed since `stamp`. Safe across worker
  ## threads and the select loop.
  var prev = stamp.load(moRelaxed)
  while true:
    if prev != 0 and float64(now - prev) / 1e9 < rejectionLogInterval:
      return false
    if stamp.compareExchange(prev, now, moRelaxed, moRelaxed):
      return true

proc countStatusClass*(server: Server, statusCode: int) {.inline, raises: [].} =
  ## OPS-1: one relaxed atomic add on response commit, so an operator can alert
  ## on 5xx rate without a latency histogram on the hot path.
  case statusCode div 100
  of 2: discard server.responses2xx.fetchAdd(1, moRelaxed)
  of 3: discard server.responses3xx.fetchAdd(1, moRelaxed)
  of 4: discard server.responses4xx.fetchAdd(1, moRelaxed)
  of 5: discard server.responses5xx.fetchAdd(1, moRelaxed)
  else: discard # 1xx is not a final response class

proc log*(server: Server, level: LogLevel, args: varargs[string]) {.raises: [].} =
  if server.logHandler == nil:
    return
  try:
    server.logHandler(level, args)
  except Exception as e:
    if not server.logHandlerFailed.exchange(true):
      try:
        stderr.writeLine(
          "Qummy: the log handler raised " & $e.name & ": " & e.msg &
          "; further failures of this handler are not reported"
        )
      except Exception:
        discard

proc closeReasonName*(reason: CloseReason): string {.raises: [].} =
  case reason
  of crNone: "none"
  of crRecvEof: "recv-eof"
  of crRecvError: "recv-error"
  of crSendError: "send-error"
  of crErrorEvent: "error-event"
  of crParserClose: "parser-close"
  of crAfterSendClose: "after-send-close"
  of crIdleTimeout: "idle-timeout"
  of crHeaderTimeout: "header-timeout"
  of crBodyTimeout: "body-timeout"
  of crWriteTimeout: "write-timeout"
  of crFileTransferTimeout: "file-transfer-timeout"
  of crHalfCloseSweep: "half-close-sweep"
  of crWebSocketDeadline: "websocket-deadline"
  of crWebSocketQueuedClose: "websocket-queued-close"
  of crWebSocketIdleTimeout: "websocket-idle-timeout"
  of crMaxConnections: "max-connections"
  of crMaxConnectionsPerPeer: "max-connections-per-peer"
  of crDraining: "draining"
  of crDrainDeadline: "drain-deadline"
  of crSelectorError: "selector-error"
  of crShutdown: "shutdown"

proc markClose*(dataEntry: DataEntry, reason: CloseReason) {.inline.} =
  if dataEntry.closeReason == crNone:
    dataEntry.closeReason = reason

proc owningReactor*(
  server: Server,
  idx: uint16
): Reactor {.inline, raises: [], gcsafe.} =
  server.reactors[idx.int]

proc wsHandle*(
  reactor: Reactor,
  clientSocket: SocketHandle,
  clientId: uint64
): WebSocket {.inline, raises: [], gcsafe.} =
  WebSocket(
    server: reactor.server,
    clientSocket: clientSocket,
    clientId: clientId,
    reactorIdx: reactor.id
  )

proc tryAcquireConnectionSlot*(server: Server): bool {.inline, raises: [], gcsafe.} =
  ## Atomically reserves one slot against `maxConnections` across all reactors.
  if server.maxConnections <= 0:
    discard server.activeConnections.fetchAdd(1, moRelaxed)
    return true
  var cur = server.activeConnections.load(moRelaxed)
  while true:
    if cur >= server.maxConnections:
      return false
    if server.activeConnections.compareExchange(
      cur, cur + 1, moAcquireRelease, moRelaxed
    ):
      return true

proc noteClose*(reactor: Reactor, dataEntry: DataEntry) {.inline, gcsafe.} =
  inc reactor.closeReasons[dataEntry.closeReason]

proc loopNow*(reactor: Reactor): int64 {.inline, raises: [], gcsafe.} =
  if reactor != nil and reactor.passNow != 0:
    reactor.passNow
  else:
    getMonoTime().ticks

proc acquireRecvBuf*(reactor: Reactor): string {.inline, raises: [], gcsafe.} =
  if reactor.recvBufPool.len > 0:
    result = move reactor.recvBufPool[^1]
    reactor.recvBufPool.setLen(reactor.recvBufPool.len - 1)
  else:
    result = newString(initialRecvBufLen)

proc releaseRecvBuf*(
  reactor: Reactor,
  dataEntry: DataEntry
) {.inline, raises: [], gcsafe.} =
  if dataEntry.bytesReceived == 0 and dataEntry.recvBuf.len > 0:
    if dataEntry.recvBuf.len == initialRecvBufLen and
      reactor.recvBufPool.len < maxRecvBufPool:
      reactor.recvBufPool.add(move dataEntry.recvBuf)
    else:
      dataEntry.recvBuf = ""

proc registerHandle2*(
  selector: Selector[DataEntry],
  socket: SocketHandle,
  events: set[Event],
  data: DataEntry
) {.raises: [IOSelectorsException].} =
  try:
    selector.registerHandle(socket, events, data)
  except ValueError:
    raise newException(IOSelectorsException, getCurrentExceptionMsg())

proc updateHandle2*(
  selector: Selector[DataEntry],
  socket: SocketHandle,
  events: set[Event]
) {.raises: [IOSelectorsException].} =
  try:
    selector.updateHandle(socket, events)
  except ValueError:
    raise newException(IOSelectorsException, getCurrentExceptionMsg())

proc setSocketEvents*(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  events: set[Event]
) {.inline, raises: [IOSelectorsException], gcsafe.} =
  if dataEntry.armedEvents != events:
    reactor.selector.updateHandle2(clientSocket, events)
    dataEntry.armedEvents = events

proc readableEvents*(
  reactor: Reactor,
  dataEntry: DataEntry
): set[Event] {.inline, gcsafe.} =
  if reactor.draining or dataEntry.readClosed or dataEntry.wsClosingRead or
    (not dataEntry.upgradedToWebSocket and dataEntry.requestCounter > 0 and
      dataEntry.bytesReceived >= reactor.server.maxHeadersLen):
    {}
  else:
    {Read}

proc syncReadableEvents*(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry
) {.inline, raises: [IOSelectorsException], gcsafe.} =
  reactor.setSocketEvents(
    clientSocket,
    dataEntry,
    readableEvents(reactor, dataEntry) + (dataEntry.armedEvents * {Write})
  )

proc hasSelectEvent*(ev: SelectEvent): bool {.inline, raises: [], gcsafe.} =
  when defined(nimdoc):
    true
  else:
    ev != nil

proc trigger*(server: Server, event: SelectEvent) {.raises: [].} =
  try:
    event.trigger()
  except Exception:
    # A Defect is caught too: this runs inside the select loop, where an
    # escaping exception ends `serve()` instead of losing one wake-up.
    let err = osLastError()
    server.log(
      ErrorLevel,
      "Error triggering event ", $err, " ", osErrorMsg(err)
    )

proc clearActiveStream*(
  reactor: Reactor,
  clientSocket: SocketHandle,
  clientId: uint64
) {.inline, raises: [], gcsafe.} =
  if reactor.activeStreamsLen.load(moAcquire) > 0:
    withLock reactor.responseQueueLock:
      reactor.activeStreams.excl((clientSocket, clientId))
      reactor.activeStreamSerials.del((clientSocket, clientId))
      reactor.activeStreamsLen.store(reactor.activeStreams.len, moRelease)

proc streamRegistered*(stream: ResponseStream): bool {.inline, raises: [], gcsafe.} =
  ## Shared liveness oracle for one stream (key → serial): present from
  ## `startStream` until finish/teardown; a mismatch means an inert copy.
  let reactor = stream.server.owningReactor(stream.reactorIdx)
  if stream.serial == 0 or reactor.activeStreamsLen.load(moAcquire) == 0:
    return false
  withLock reactor.responseQueueLock:
    result = reactor.activeStreamSerials.getOrDefault(
      (stream.clientSocket, stream.clientId), 0) == stream.serial

proc isStreamAlive*(stream: ResponseStream): bool {.inline, raises: [], gcsafe.} =
  not (stream.closed or stream.isHead or stream.server == nil) and
    streamRegistered(stream)

proc enqueueStreamBuffer*(
  reactor: Reactor, stream: ResponseStream,
  encoded: sink OutgoingBuffer, op: StreamOp
): bool {.inline, raises: [], gcsafe.} =
  let key = (stream.clientSocket, stream.clientId)
  var refused, shouldTrigger = false
  withLock reactor.responseQueueLock:
    case op
    of soStart:
      reactor.activeStreams.incl(key)
      reactor.activeStreamSerials[key] = stream.serial
      reactor.activeStreamsLen.store(reactor.activeStreams.len, moRelease)
      result = true
    of soChunk:
      # Serial check first: a refused chunk must never have counted bytes,
      # or a finish/teardown race leaks them into the next stream's budget.
      if reactor.activeStreamSerials.getOrDefault(key, 0) != stream.serial:
        return false
      if not stream.isHead and stream.server.maxQueuedBytes > 0:
        # Chunk bytes count against `maxQueuedBytes` like WS frames (released
        # in afterSend). Lock order: responseQueueLock then sendQueueLock.
        let frameLen = encoded.buffer1.len + encoded.buffer2.len
        withLock reactor.sendQueueLock:
          let wsKey = reactor.wsHandle(stream.clientSocket, stream.clientId)
          let queued = reactor.queuedBytes.getOrDefault(wsKey)
          if queued + frameLen > stream.server.maxQueuedBytes:
            refused = true
          else:
            encoded.countedBytes = frameLen
            reactor.queuedBytes[wsKey] = queued + frameLen
        if refused:
          reactor.activeStreams.excl(key)
          reactor.activeStreamSerials.del(key)
          reactor.activeStreamsLen.store(reactor.activeStreams.len, moRelease)
          encoded = OutgoingBuffer(
            clientSocket: stream.clientSocket, clientId: stream.clientId,
            isStreamContinuation: true, closeConnection: true)
      result = not refused
    of soFinish:
      reactor.activeStreams.excl(key)
      reactor.activeStreamSerials.del(key)
      reactor.activeStreamsLen.store(reactor.activeStreams.len, moRelease)
      result = true
    reactor.responseQueue.add(move encoded)
    reactor.responseQueueNonEmpty.store(true, moSequentiallyConsistent)
    if reactor.ioInSelect.load(moSequentiallyConsistent) and
      not reactor.responseEventArmed:
      reactor.responseEventArmed = true
      shouldTrigger = true
  if refused:
    let count = stream.server.slowConsumerCloses.fetchAdd(1, moRelaxed) + 1
    if shouldLogRateLimited(stream.server.lastRejectedLogAt, getMonoTime().ticks):
      stream.server.log(
        DebugLevel, "Closed HTTP stream, queued bytes past maxQueuedBytes ",
        $stream.server.maxQueuedBytes, " (", $count, " slow consumers closed)")
  if shouldTrigger:
    reactor.server.trigger(reactor.responseQueued)

proc activeWebSocketsTotal*(server: Server): int {.raises: [], gcsafe.} =
  ## WebSocket connections tracked as active across all reactors.
  for r in server.reactors:
    if r == nil:
      continue
    result += r.activeWebSocketsLen.load(moAcquire)

proc metrics*(server: Server): ServerMetrics {.raises: [], gcsafe.} =
  ## A weakly consistent snapshot of every counter. Each field is one atomic
  ## load, so two fields can disagree by one event; nothing here takes a lock.
  ServerMetrics(
    activeConnections: server.activeConnections.load(moRelaxed),
    activeWebSockets: server.activeWebSocketsTotal(),
    queuedTasks: server.queuedTasks.load(moRelaxed),
    busyWorkers: server.busyWorkers.load(moRelaxed),
    requestsTotal: server.totalRequests.load(moRelaxed),
    responses2xxTotal: server.responses2xx.load(moRelaxed),
    responses3xxTotal: server.responses3xx.load(moRelaxed),
    responses4xxTotal: server.responses4xx.load(moRelaxed),
    responses5xxTotal: server.responses5xx.load(moRelaxed),
    bytesReadTotal: server.totalBytesRead.load(moRelaxed),
    bytesWrittenTotal: server.totalBytesWritten.load(moRelaxed),
    connectionsRejectedTotal: server.rejectedConnections.load(moRelaxed),
    perPeerConnectionsRejectedTotal: server.rejectedPerPeer.load(moRelaxed),
    tasksRejectedTotal: server.rejectedTasks.load(moRelaxed),
    acceptFailuresTotal: server.acceptFailures.load(moRelaxed),
    slowConsumersClosedTotal: server.slowConsumerCloses.load(moRelaxed),
    websocketsDroppedTotal: server.websocketsDropped.load(moRelaxed),
    retainedEventBytes: server.retainedEventBytes.load(moRelaxed),
    eventBytesDroppedTotal: server.eventBytesDropped.load(moRelaxed)
  )

