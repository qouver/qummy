## Internal shared types, constants, and minimal inline helpers for Qummy's
## server core. Contains no operational I/O or protocol logic.

import common, std/[
  atomics, deques, hashes, locks, monotimes, nativesockets, os, selectors,
  sets, tables
], webby/[httpheaders, queryparams]

const
  maxEventsPerSelectLoop* = 256
  maxAcceptsPerPass* = 64
  initialRecvBufLen* = (16 * 1024) - 9 # 8 byte cap field + null terminator
  maxReadDrainPerEvent* = 1024 * 1024
    ## Fairness cap on bytes drained from one socket in one readiness event.
    ## A request at or under this size completes in a single event-loop pass;
    ## anything larger resumes on the next pass, which the level-triggered
    ## selector reports immediately while bytes remain.
  recvBufReclaimThreshold* = 64 * 1024
    ## Maximum size a receive buffer keeps after a request is consumed.
    ## Buffers larger than this are reclaimed to avoid pinning memory from one
    ## large body.
  # How often the select loop closes connections past a deadline. The select
  # wait uses it as a timeout, and the deadline scan itself is gated on the same
  # clock: once sockets are ready the loop passes far faster than 500 ms, and a
  # full scan per pass cost most of the throughput at 20,000 idle connections.
  timeoutSweepIntervalMs* = 500
  # A rejected transfer (past `maxConnections` or past the task queue bound) is
  # counted every time and logged at most once per interval, so a client that
  # retries in a loop cannot fill the log.
  rejectionLogInterval* = 5.0 # Seconds
  # Smallest body worth compressing: gzip CPU cost rises sharply past this size.
  # See "Compression threshold" in docs/benchmarks.md.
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

const
  http10* = "HTTP/1.0"
  http11* = "HTTP/1.1"
  peerLimiterShards* = 64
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

  RequestInternalObj* = object
    cookiesParsed*: bool ## Per-request cookie parse cache, reset with the pool slot.
    parsedCookies*: seq[(string, string)] ## Cached result of `cookies()`.
    clientIpCached*: bool ## Per-request `clientIp()` cache, reset with the pool slot.
    cachedClientIp*: string ## Cached result of `clientIp()`.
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
    requestGeneration*: uint64 ## Per-request generation stamp (0 = inactive/pooled).
    deliverResponse*: DeliverResponseProc ## Optional internal delivery port (socket-free tests).
    wsUpgradeAccepted*: bool ## Set by `upgradeToWebSocket`: the only way a 101 is sent.

  RequestObj* = object
    httpVersion*: HttpVersion ## HTTP version from the request line.
    httpMethod*: string ## HTTP method from the request line.
    uri*: string ## Raw URI from the HTTP request line.
    path*: string
      ## Decoded request URI path: `%2F` becomes `/` and `..` segments are
      ## kept, so build file paths with a safe join (see `rawPath`).
    queryParams*: QueryParams ## Decoded request query parameter key-value pairs.
    pathParams*: PathParams ## Router named path parameter key-value pairs.
    headers*: HttpHeaders ## HTTP headers key-value pairs.
    body*: string ## Request body.
    responseHeaders*: HttpHeaders ## Headers merged into the response on `respond`/`startStream`.
    remoteAddress*: string ## Network address of the request sender.
    locals*: RequestLocals ## Per-request key-value storage reset on pool reuse.
    responseStatus*: int ## HTTP status code written for this request (0 if none yet).
    priv: RequestInternalObj

  Request* = ptr RequestObj

  ResponseStreamInternalObj* = object
    server*: Server
    clientSocket*: SocketHandle
    clientId*: uint64
    reactorIdx*: uint16
    serial*: uint64 ## Distinguishes this stream from a later one on the same connection.
    requestGeneration*: uint64 ## Generation of the Request that started this stream.
    request*: Request
    inlineDataEntry*: DataEntry
    inlineNeedsClose*: ptr bool
    closeConnection*: bool
    isHead*, unframed*: bool ## `unframed`: HTTP/1.0 body, raw and close-delimited.
    closed*: bool

  ResponseStream* = object
    ## Handle for writing a streamed response (chunked on HTTP/1.1, close-delimited
    ## on HTTP/1.0) via `startStream`, `writeChunk`, and `finish`. Valid only until
    ## the handler returns: the server terminates any stream still open then, and
    ## a retained copy is inert.
    priv: ResponseStreamInternalObj

  WebSocketInternalObj* = object
    server*: Server
    clientSocket*: SocketHandle
    clientId*: uint64
    reactorIdx*: uint16

  WebSocket* = object
    priv: WebSocketInternalObj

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
    seed*: uint64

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
    ## Configuration options for `newServer`. Every field except
    ## `workerThreads` and `ioThreads` declares its default, so `ServerConfig()`
    ## matches `defaultServerConfig()` apart from those two, which depend on
    ## the CPU count; start from `defaultServerConfig()` and override fields.
    ## Call `validate(config)` to check bounds and timeouts.
    workerThreads*: int
      ## Default `max(countProcessors() * 10, 1)`, set by `defaultServerConfig`
      ## (a field default cannot call `countProcessors()`: compile-time only).
      ## 0 = no worker pool; valid only with `inlineHandler`.
    ioThreads*: int
      ## Default `max(countProcessors(), 1)`, set by `defaultServerConfig`
      ## 0 is invalid (`validate` requires 1..65535).
    inlineHandler*: bool = false
      ## Runs handlers on the reactor threads instead of the worker pool.
      ## Any blocking call inside an inline handler stalls every connection
      ## on that reactor until it returns; if a handler can block, keep the
      ## default (`false`).
    tcpNoDelay*: bool = true
    maxHeadersLen*: int = 8 * 1024
      ## 0 is invalid.
    maxBodyLen*: int = 1024 * 1024
      ## 0 = no request body accepted (any non-empty body is refused).
    rejectHeaders*: seq[(string, string)] = @[]
      ## Sent on every transport-level rejection (400, 413, 503). qummy's own
      ## Content-Length, Connection, Date and Retry-After replace matching names.
    maxMessageLen*: int = 64 * 1024
      ## 0 is invalid.
    maxConnections*: int = 4096
      ## 0 = no cap.
    maxQueuedTasks*: int = 4096
      ## 0 = no cap.
    maxQueuedBytes*: int = 4 * 1024 * 1024
      ## Cap on one connection's queued send bytes (WS frames, stream chunks).
      ## 0 = no cap.
    maxQueuedEventBytes*: int = defaultMaxQueuedEventBytes
      ## 0 = no cap.
    maxAwaitingDispatch*: int = defaultMaxAwaitingDispatch
      ## 0 = none retained: an undispatchable WebSocket is dropped at once.
    headerTimeout*: float64 = 10.0
      ## Seconds; 0.0 disables it, as for every `*Timeout` field here.
    bodyTimeout*: float64 = 60.0
    idleTimeout*: float64 = 10.0
    writeTimeout*: float64 = 30.0
    websocketIdleTimeout*: float64 = 0.0
    shutdownDrainTimeout*: float64 = 10.0
      ## 0.0 skips the drain: `close()` tears connections down at once.
    installSignalHandlers*: bool = true
      ## false: `serve` and `serveUnix` leave SIGTERM and SIGHUP to the caller.
    reusePort*: bool = false
      ## Sets `SO_REUSEPORT` on Linux even with `ioThreads = 1`, so overlapping
      ## restarts can bind the same port. While the option is on, any process
      ## of the same user can bind the port silently.
    fileTransferTimeout*: float64 = 300.0
    trustedProxies*: seq[string] = @[]
      ## CIDR blocks (or the literal `"unix"`) whose `X-Forwarded-For` is read.
    maxConnectionsPerPeer*: int = 0
      ## Cap on simultaneous connections from one transport peer (0 = no cap).
    overloadRetryAfter*: int = 1
      ## `Retry-After` delay-seconds on every 503 the server answers (0 omits it).
    compressionThreshold*: int = responseCompressionThreshold
      ## Minimum response body length in bytes eligible for automatic
      ## gzip/deflate compression (0 disables automatic compression).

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

  Middleware* = proc(request: Request, next: RequestHandler) {.gcsafe.}
    ## Intercepts HTTP request handling. Call `next(request)` to continue down
    ## the chain, or write a response and return to short-circuit. Calling
    ## `next(request)` more than once is a deterministic no-op.

  RequestErrorHandler* = proc(request: Request, e: ref Exception) {.gcsafe.}

  WebSocketHandler* = proc(
    websocket: WebSocket,
    event: WebSocketEvent,
    message: Message
  ) {.gcsafe.}

  DeliverResponseProc* = proc(
    request: Request, encodedResponse: sink OutgoingBuffer
  ) {.raises: [], gcsafe.}

  DeliverInlineProc* = proc(
    reactor: Reactor,
    clientSocket: SocketHandle,
    clientDataEntry: DataEntry,
    encodedResponse: sink OutgoingBuffer
  ): bool {.raises: [IOSelectorsException], gcsafe.}

  IncomingConnection* = tuple[clientSocket: SocketHandle, remoteAddress: string]

  HotCountersObj* = object
    ## Request-path counters with one writer thread each (bumpOwned, no RMW);
    ## `metrics()` sums the slots. The pad keeps two slots 128 B apart.
    bytesRead*, bytesWritten*, requests*, busy*: Atomic[int]
    responses*: array[2..5, Atomic[int]]
    pad: array[192, byte]

  ReactorObj* = object
    ## Owns one independent IO event loop: selector, client socket table,
    ## response/send queues, Dekker wakeup flags, and per-reactor pools.
    ## Keeps queues per reactor and batches worker-lane locks off a global mutex.
    server*: Server
    id*: uint16
    socket*: SocketHandle
    listenerClosed*: bool # The listening socket is already gone
    acceptRetryAt*: int64 # Monotonic ticks; nonzero while the accept backoff has the listener deregistered
    draining*: bool # Select loop only
    drainDeadlineAt*: float64 # Monotonic seconds, valid while draining
    pipelinedPending*: Deque[tuple[clientSocket: SocketHandle, clientId: uint64]]
    closeReasons*: array[CloseReason, int]
    preDrainCloseReasons*: array[CloseReason, int]
    preDrainCaptured*: bool
    acceptedConnections*: int
    recvErrorErrnos*: Table[cint, int]
    nextClientId*: uint64
    passNow*: int64 # Cached monotonic ticks for the current selectInto pass
    recvBufPool*: seq[string] # IO-thread-local pool of initialRecvBufLen buffers
    ioRequestPool*: seq[Request] # IO-thread-local batch cache refilled from its lane's pool
    selector*: Selector[DataEntry]
    selectorCeiling*: int # First fd the selector refuses to register; read at creation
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
    # One 128-byte slot per Dekker wakeup flag (Apple M-series cache lines are 128 bytes).
    wakeupPad: array[128, byte]
    ioInSelect*: Atomic[bool]
    ioInSelectPad: array[127, byte]
    responseQueueNonEmpty*: Atomic[bool]
    responseQueueNonEmptyPad: array[127, byte]
    sendQueueNonEmpty*: Atomic[bool]
    sendQueueNonEmptyPad: array[127, byte]
    incomingQueueNonEmpty*: Atomic[bool]
    incomingQueueNonEmptyPad: array[127, byte]
    counters*: HotCountersObj # One writer: this reactor's IO thread
    queuedBytes*: Table[WebSocket, int]
    closingWebSockets*: HashSet[WebSocket]
    activeWebSockets*: HashSet[WebSocket]
    activeWebSocketsLen*: Atomic[int]
    activeStreamsLen*: Atomic[int]
    activeStreamSerials*: Table[tuple[clientSocket: SocketHandle, clientId: uint64], uint64]
    activeStreamGens*: Table[tuple[clientSocket: SocketHandle, clientId: uint64], uint64]
    streamSerial*: Atomic[uint64] # Bumped once per started stream
    requestSerial*: uint64 # Reactor-local monotonic counter for Request generation stamps
    activeInlineRequestGen*: Atomic[uint64] # Active inline Request generation (0 = idle)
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
    pool*: seq[Request] # Finished request slots, guarded by `lock`
    poolCap*: int # `requestPoolCap div lanes.len`, so all lanes stay under the cap

  WorkerLane* = ptr WorkerLaneObj

  ServerInternalObj* = object
    handler*: RequestHandler
    websocketHandler*: WebSocketHandler
    logHandler*: LogHandler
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
    closesInFlight*: Atomic[int] # close() callers serve must outwait
    serving*: Atomic[bool]
    drainingFlag*: Atomic[bool]
      ## Set by `close()` before the drain wait begins; read lock-free by
      ## `isDraining()` and the readiness probe.
    lanes*: seq[WorkerLaneObj]
      ## Per-reactor worker lanes, set once in `newServer` and never resized,
      ## so `addr lanes[i]` is stable for the life of the server.
    laneLocksInitialized*: bool
    laneAssignCounter*: Atomic[int]
      ## Round-robin claim counter handing each spawned worker its lane.
    workerCounters*: seq[HotCountersObj] # One writer: the worker that claimed slot i
    websocketClaimed*: Table[WebSocket, bool]
    websocketQueues*: Table[WebSocket, Deque[WebSocketUpdate]]
    websocketQueuesLock*: Lock
    websocketsAwaitingDispatch*: Table[WebSocket, float64]
    awaitingDispatchPending*: Atomic[int]
    queuedEventBytes*: Table[WebSocket, int]
    websocketGoneSince*: Table[WebSocket, float64]
    # One 128-byte cache-line slot per hot counter to prevent false sharing.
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
    lastDroppedLogAt*, lastEventDropLogAt*: Atomic[int64] # Monotonic ticks
    retainedEventBytes*: Atomic[int] # Lock-free: `metrics()` reads it without a lock

  ServerObj* = object
    config*: ServerConfig
    priv: ServerInternalObj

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
      upgradedToWebSocket*, closeDanceCounted*: bool
      wsClosingRead*: bool # Close reply queued with closeConnection; halt further WS reads
      closeFrameSentAt*: float64 # 0 until the close frame has been sent
      closeReason*: CloseReason
      httpRejected*: bool # A 400 is queued, discard further input
      readClosed*: bool
      inInlineHandler*: bool
      countedInActive*: bool
      countedInPeerTable*: bool # Holds a slot in the per-peer limiter
      pipelinedQueued*: bool
      sendsWaitingForUpgrade*: seq[OutgoingBuffer]
      requestCounter*: int # Incoming request incs, outgoing response decs
      activeRequestGen*: uint64 # Generation stamp of the in-flight request (0 = none)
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
    reqClose*, reqKeepAlive*: bool
    trailerBytes*: int
    headerScanFrom*: int ## Where the next `\r\n\r\n` search starts
    leadingCrlf*: int ## Empty lines skipped before this request-line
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
    requestGeneration*: uint64 # Non-zero for handler-originated responses; 0 for server-generated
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

proc impl*(server: Server): ptr ServerInternalObj {.inline, raises: [], gcsafe.} =
  ## Internal: the server's private state, for the private modules.
  addr server.priv

proc serverDraining*(server: Server): bool {.inline, raises: [], gcsafe.} =
  ## Shared drain check behind `isDraining` and the readiness probe: nil
  ## fails closed; one acquire load of the flag `close()` stores.
  server == nil or server.impl.drainingFlag.load(moAcquire)

proc impl*(request: Request): ptr RequestInternalObj {.inline, raises: [], gcsafe.} =
  ## Internal: the request's private state, for the private modules.
  addr request.priv

proc impl*(stream: ResponseStream): lent ResponseStreamInternalObj {.inline, raises: [], gcsafe.} =
  ## Internal: read-only view of the stream handle's private state.
  stream.priv

proc implMut*(stream: var ResponseStream): var ResponseStreamInternalObj {.inline, raises: [], gcsafe.} =
  ## Internal: mutable view of the stream handle's private state.
  stream.priv

proc initResponseStream*(inner: sink ResponseStreamInternalObj): ResponseStream {.inline, raises: [], gcsafe.} =
  ## Internal: wraps private stream state in the public handle.
  ResponseStream(priv: inner)

proc impl*(websocket: WebSocket): lent WebSocketInternalObj {.inline, raises: [], gcsafe.} =
  ## Internal: read-only view of the WebSocket handle's private state.
  websocket.priv

proc initWebSocket*(inner: sink WebSocketInternalObj): WebSocket {.inline, raises: [], gcsafe.} =
  ## Internal: wraps private WebSocket state in the public handle.
  WebSocket(priv: inner)

proc hash*(websocket: WebSocket): Hash {.inline, raises: [], gcsafe.} =
  ## Hashes the handle's identity, so a `WebSocket` can key a table or set.
  hash(websocket.priv)

proc `$`*(request: Request): string {.gcsafe.} =
  ## Debug form: method, URI, HTTP version and the request's address.
  let version = if request.httpVersion == Http10: "HTTP/1.0" else: "HTTP/1.1"
  request.httpMethod & " " & request.uri & " " & version &
    " (" & $cast[uint](request) & ")"

proc `$`*(websocket: WebSocket): string =
  ## Debug form: `WebSocket ` followed by the handle's hash.
  "WebSocket " & $cast[uint](hash(websocket))

proc isResponded*(request: Request): bool {.inline, raises: [], gcsafe.} =
  ## True once this request has been responded to. Informational responses
  ## (1xx status codes) do not mark a request responded.
  request.priv.responseState in {rsStreaming, rsResponded}

proc allowedMethods*(request: Request): string {.inline, raises: [], gcsafe.} =
  ## Returns the comma-separated HTTP methods allowed for the matched path when
  ## handling a 405 Method Not Allowed response, or an empty string otherwise.
  request.priv.allowMethods

proc shouldLogRateLimited*(stamp: var Atomic[int64], now: int64): bool {.inline, raises: [].} =
  ## Atomically claims the next rate-limited log slot when
  ## `rejectionLogInterval` has elapsed since `stamp`. Safe across worker
  ## threads and the select loop.
  var prev = stamp.load(moRelaxed)
  while true:
    if prev != 0 and float64(now - prev) / 1e9 < rejectionLogInterval: return false
    if stamp.compareExchange(prev, now, moRelaxed, moRelaxed): return true

var hotSlot {.threadvar.}: tuple[server: Server, slot: ptr HotCountersObj] # nil = unbound

proc bumpOwned*(counter: var Atomic[int], n = 1) {.inline, raises: [], gcsafe.} =
  ## Add for a counter with one writer thread: relaxed load + store, no RMW.
  counter.store(counter.load(moRelaxed) + n, moRelaxed)

proc bindHotCounters*(server: Server, slot: ptr HotCountersObj) {.inline, raises: [], gcsafe.} =
  ## Binds `slot` as this thread's counter slot for `server`; nil unbinds.
  hotSlot = (server, slot)

proc countStatusClass*(server: Server, statusCode: int) {.inline, raises: [].} =
  ## Counts the response class on commit in this thread's slot of `server`;
  ## an unbound thread falls back to the shared atomics.
  if server == nil: return
  let cls = statusCode div 100
  if hotSlot.server == server and hotSlot.slot != nil and cls in 2..5:
    hotSlot.slot.responses[cls].bumpOwned()
    return
  case cls
  of 2: discard server.priv.responses2xx.fetchAdd(1, moRelaxed)
  of 3: discard server.priv.responses3xx.fetchAdd(1, moRelaxed)
  of 4: discard server.priv.responses4xx.fetchAdd(1, moRelaxed)
  of 5: discard server.priv.responses5xx.fetchAdd(1, moRelaxed)
  else: discard # 1xx is not a final response class

proc log*(server: Server, level: LogLevel, args: varargs[string]) {.raises: [].} =
  ## Internal: calls the configured log handler; a raising handler is
  ## reported once to stderr. A nil server or handler drops the line.
  if server == nil or server.priv.logHandler == nil: return
  try:
    server.priv.logHandler(level, args)
  except Exception as e:
    if not server.priv.logHandlerFailed.exchange(true):
      try:
        stderr.writeLine(
          "Qummy: the log handler raised " & $e.name & ": " & e.msg &
          "; further failures of this handler are not reported"
        )
      except CatchableError:
        discard

proc config*(request: Request): lent ServerConfig {.inline, raises: [], gcsafe.} =
  ## Read-only view of the configuration the server that owns `request` runs with.
  request.impl.server.config

proc closeReasonName*(reason: CloseReason): string {.raises: [].} =
  ## Internal: the kebab-case label used for `reason` in debug logs.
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
  ## Internal: records the first close reason; later reasons are ignored.
  if dataEntry.closeReason == crNone:
    dataEntry.closeReason = reason

proc owningReactor*(server: Server, idx: uint16): Reactor {.inline, raises: [], gcsafe.} =
  ## Internal: the reactor at index `idx` (a connection's owner).
  server.priv.reactors[idx.int]

proc wsHandle*(reactor: Reactor, clientSocket: SocketHandle,
    clientId: uint64): WebSocket {.inline, raises: [], gcsafe.} =
  ## Internal: builds the public handle for a connection on `reactor`.
  WebSocket(priv: WebSocketInternalObj(
    server: reactor.server,
    clientSocket: clientSocket,
    clientId: clientId,
    reactorIdx: reactor.id
  ))

proc tryAcquireConnectionSlot*(server: Server): bool {.inline, raises: [], gcsafe.} =
  ## Atomically reserves one slot against `maxConnections` across all reactors.
  if server.config.maxConnections <= 0:
    discard server.priv.activeConnections.fetchAdd(1, moRelaxed)
    return true
  var cur = server.priv.activeConnections.load(moRelaxed)
  while true:
    if cur >= server.config.maxConnections: return false
    if server.priv.activeConnections.compareExchange(cur, cur + 1, moAcquireRelease, moRelaxed):
      return true

proc loopNow*(reactor: Reactor): int64 {.inline, raises: [], gcsafe.} =
  ## Internal: the reactor's cached pass time in mono ticks, else the clock.
  if reactor != nil and reactor.passNow != 0:
    reactor.passNow
  else:
    getMonoTime().ticks

proc acquireRecvBuf*(reactor: Reactor): string {.inline, raises: [], gcsafe.} =
  ## Internal: takes a receive buffer from the reactor's pool or makes one.
  if reactor.recvBufPool.len > 0:
    result = move reactor.recvBufPool[^1]
    reactor.recvBufPool.setLen(reactor.recvBufPool.len - 1)
  else:
    result = newString(initialRecvBufLen)

proc releaseRecvBuf*(reactor: Reactor, dataEntry: DataEntry) {.inline, raises: [], gcsafe.} =
  ## Internal: returns an idle connection's empty receive buffer to the pool.
  if dataEntry.bytesReceived == 0 and dataEntry.recvBuf.len > 0:
    if dataEntry.recvBuf.len == initialRecvBufLen and
      reactor.recvBufPool.len < maxRecvBufPool:
      reactor.recvBufPool.add(move dataEntry.recvBuf)
    else:
      dataEntry.recvBuf = ""

proc registerHandle2*(selector: Selector[DataEntry], socket: SocketHandle,
    events: set[Event], data: DataEntry) {.raises: [IOSelectorsException].} =
  ## Internal: `registerHandle` with its ValueError mapped to IOSelectorsException.
  try:
    selector.registerHandle(socket, events, data)
  except ValueError:
    raise newException(IOSelectorsException, getCurrentExceptionMsg())

proc updateHandle2(selector: Selector[DataEntry], socket: SocketHandle,
    events: set[Event]) {.raises: [IOSelectorsException].} =
  try:
    selector.updateHandle(socket, events)
  except ValueError:
    raise newException(IOSelectorsException, getCurrentExceptionMsg())

proc setSocketEvents*(reactor: Reactor, clientSocket: SocketHandle, dataEntry: DataEntry,
    events: set[Event]) {.inline, raises: [IOSelectorsException], gcsafe.} =
  ## Internal: re-arms the socket's selector events only when they change.
  if dataEntry.armedEvents != events:
    reactor.selector.updateHandle2(clientSocket, events)
    dataEntry.armedEvents = events

proc readableEvents*(reactor: Reactor, dataEntry: DataEntry): set[Event] {.inline, gcsafe.} =
  ## Internal: `{Read}` unless the connection must not read now (drain,
  ## half-close, or a full header buffer behind a pending request).
  if reactor.draining or dataEntry.readClosed or dataEntry.wsClosingRead or
    (not dataEntry.upgradedToWebSocket and dataEntry.requestCounter > 0 and
      dataEntry.bytesReceived >= reactor.server.config.maxHeadersLen):
    {}
  else:
    {Read}

proc syncReadableEvents*(reactor: Reactor, clientSocket: SocketHandle,
    dataEntry: DataEntry) {.inline, raises: [IOSelectorsException], gcsafe.} =
  ## Internal: re-arms Read per `readableEvents`, keeping any armed Write.
  reactor.setSocketEvents(clientSocket, dataEntry,
    readableEvents(reactor, dataEntry) + (dataEntry.armedEvents * {Write}))

proc hasSelectEvent*(ev: SelectEvent): bool {.inline, raises: [], gcsafe.} =
  ## Internal: true when `ev` was created (always true under nimdoc).
  when defined(nimdoc): true else: ev != nil

var injectTriggerFailures* = 0 ## Test seam: the next N triggers fail.

proc wakeReactor*(server: Server, event: SelectEvent): bool {.discardable, raises: [].} =
  ## Internal: wakes a reactor via `event`; false when it fails, after logging it.
  try:
    if injectTriggerFailures > 0: dec injectTriggerFailures; raise newException(OSError, "injected trigger failure")
    event.trigger()
    result = true
  except CatchableError:
    # Catch here so one lost wake-up does not end serve(); defects still propagate.
    let err = osLastError()
    server.log(ErrorLevel, "Error triggering event ", $err, " ", osErrorMsg(err))

## Internal: wakes a reactor via `event`; a failure is logged, not raised.
proc trigger*(server: Server, event: SelectEvent) {.raises: [].} = discard server.wakeReactor(event)

proc activeWebSocketsTotal(server: Server): int {.raises: [], gcsafe.} =
  ## WebSocket connections tracked as active across all reactors.
  for r in server.priv.reactors:
    if r == nil: continue
    result += r.activeWebSocketsLen.load(moAcquire)

proc addSlot(m: var ServerMetrics, c: var HotCountersObj) {.inline, raises: [], gcsafe.} =
  m.busyWorkers += c.busy.load(moRelaxed); m.requestsTotal += c.requests.load(moRelaxed)
  m.bytesReadTotal += c.bytesRead.load(moRelaxed); m.bytesWrittenTotal += c.bytesWritten.load(moRelaxed)
  m.responses2xxTotal += c.responses[2].load(moRelaxed)
  m.responses3xxTotal += c.responses[3].load(moRelaxed)
  m.responses4xxTotal += c.responses[4].load(moRelaxed)
  m.responses5xxTotal += c.responses[5].load(moRelaxed)

proc metrics*(server: Server): ServerMetrics {.raises: [], gcsafe.} =
  ## Weakly consistent snapshot (relaxed loads over per-thread slots; fields
  ## can disagree by one event). Do not call during server close or destroy.
  result = ServerMetrics(
    activeConnections: server.priv.activeConnections.load(moRelaxed),
    activeWebSockets: server.activeWebSocketsTotal(),
    queuedTasks: server.priv.queuedTasks.load(moRelaxed),
    busyWorkers: server.priv.busyWorkers.load(moRelaxed),
    requestsTotal: server.priv.totalRequests.load(moRelaxed),
    responses2xxTotal: server.priv.responses2xx.load(moRelaxed),
    responses3xxTotal: server.priv.responses3xx.load(moRelaxed),
    responses4xxTotal: server.priv.responses4xx.load(moRelaxed),
    responses5xxTotal: server.priv.responses5xx.load(moRelaxed),
    bytesReadTotal: server.priv.totalBytesRead.load(moRelaxed),
    bytesWrittenTotal: server.priv.totalBytesWritten.load(moRelaxed),
    connectionsRejectedTotal: server.priv.rejectedConnections.load(moRelaxed),
    perPeerConnectionsRejectedTotal: server.priv.rejectedPerPeer.load(moRelaxed),
    tasksRejectedTotal: server.priv.rejectedTasks.load(moRelaxed),
    acceptFailuresTotal: server.priv.acceptFailures.load(moRelaxed),
    slowConsumersClosedTotal: server.priv.slowConsumerCloses.load(moRelaxed),
    websocketsDroppedTotal: server.priv.websocketsDropped.load(moRelaxed),
    retainedEventBytes: server.priv.retainedEventBytes.load(moRelaxed),
    eventBytesDroppedTotal: server.priv.eventBytesDropped.load(moRelaxed)
  )
  for r in server.priv.reactors:
    if r != nil: result.addSlot(r.counters)
  for slot in server.priv.workerCounters.mitems: result.addSlot(slot)
