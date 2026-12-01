when not defined(nimdoc):
  when not defined(gcArc) and not defined(gcOrc) and not defined(gcAtomicArc):
    {.error: "Using --mm:arc, --mm:orc or --mm:atomicArc is required by Qummy.".}

when not compileOption("threads"):
  {.error: "Using --threads:on is required by Qummy.".}

import qummy/common, qummy/internal, std/atomics, std/base64,
    std/cpuinfo, std/deques, std/hashes, std/monotimes, std/nativesockets,
    std/os, std/selectors, std/sets, crunchy,
    std/tables, std/times, webby/httpheaders, webby/queryparams, webby/urls,
    zippy, std/options

from std/strutils import find, cmpIgnoreCase, toLowerAscii

type
  WebSocketVersionError* = object of QummyError
    ## A WebSocket handshake that offered a version other than 13 (RFC 6455
    ## 4.2.2). workerProc answers 426 with the version the server speaks, so
    ## this deliberate rejection never becomes a 500 with a stack trace. It is
    ## a QummyError, so a caller that catches QummyError keeps working.

  BadRequestError* = object of QummyError
    ## A request the library refuses as malformed before a handler can make
    ## sense of it (multipart bounds today). workerProc answers 400, quietly:
    ## a client's broken request is not a server error.

when defined(linux):
  when defined(nimdoc):
    # Why am I doing this?
    from std/posix import write, TPollfd, POLLIN, poll, close, EAGAIN, O_CLOEXEC, O_NONBLOCK
  else:
    import std/posix

  let SOCK_NONBLOCK
    {.importc: "SOCK_NONBLOCK", header: "<sys/socket.h>".}: cint
  when not declared(SO_REUSEPORT):
    let SO_REUSEPORT
      {.importc: "SO_REUSEPORT", header: "<sys/socket.h>".}: cint

when defined(windows):
  from std/winlean import TCP_NODELAY, WSAEWOULDBLOCK
elif defined(posix) and (not defined(linux) or defined(nimdoc)):
  when defined(macosx):
    from std/posix import
      TCP_NODELAY, EAGAIN, EWOULDBLOCK, EINTR, IOVec, Tmsghdr, sendmsg,
      MSG_NOSIGNAL, accept, SO_NOSIGPIPE, IPPROTO_IPV6, IPV6_V6ONLY
  else:
    from std/posix import
      TCP_NODELAY, EAGAIN, EWOULDBLOCK, EINTR, IOVec, Tmsghdr, sendmsg,
      MSG_NOSIGNAL, accept, IPPROTO_IPV6, IPV6_V6ONLY

import std/locks

export Port, common, httpheaders, queryparams

const
  whitespace = {' ', '\t'}
  # RFC 9110 5.6.2: tchar is everything a field-name may be built from
  tchar = {
    'a'..'z', 'A'..'Z', '0'..'9', '!', '#', '$', '%', '&', '\'', '*', '+',
    '-', '.', '^', '_', '`', '|', '~'
  }
  listenBacklogLen =
    when defined(posix): 4096'i32
    else: min(SOMAXCONN.int32, 4096'i32)
  maxEventsPerSelectLoop = 256
  maxAcceptsPerPass = 64
  initialRecvBufLen = (4 * 1024) - 9 # 8 byte cap field + null terminator
  recvBufReclaimThreshold = 64 * 1024
    ## Plan-performance row 5: a receive buffer is only allowed to stay this
    ## large once a request's bytes have been taken out of it. Below this size
    ## the buffer came from the connection's own traffic, not from one body.
  # How often the select loop closes connections past a deadline. The select
  # wait uses it as a timeout, and the deadline scan itself is gated on the same
  # clock: once sockets are ready the loop passes far faster than 500 ms, and a
  # full scan per pass cost most of the throughput at 20,000 idle connections.
  timeoutSweepIntervalMs = 500
  # A rejected transfer (past `maxConnections` or past the task queue bound) is
  # counted every time and logged at most once per interval, so a client that
  # retries in a loop cannot fill the log.
  rejectionLogInterval = 5.0 # Seconds
  # Smallest body worth compressing. Measured at BestSpeed on real project text
  # (docs/benchmarks.md, "Gzip threshold"): a 2 KB body costs about the same as
  # a 860 B one (2.9-3.3 us gzip, 2.6-3.1 us deflate) but shrinks to 58% instead
  # of 86%, while past 3 KB the cost jumps to 39-58 us for a 30-48% result. So
  # the threshold is where the saving per microsecond is best, and a body under
  # it is sent whole instead of paying that cost for little gain.
  responseCompressionThreshold = 2048
  # RFC 6455 7.4.1: 1013 "Try Again Later" is the code for a server that
  # cannot process the connection right now. A WebSocket client that stops
  # reading makes its send queue grow without bound, so it is closed with this
  # code once it is past `maxQueuedBytes` instead of being queued forever.
  webSocketGoingAwayCloseCode = 1001
  webSocketOverloadedCloseCode = 1013
  # How long the closing handshake may take before the connection is closed
  # anyway. A peer that ignores the Close frame sends nothing back, so the dance
  # cannot wait for a Read event that never comes.
  webSocketCloseDeadline = 10.0 # Seconds
  # The default for `maxAwaitingDispatch`: how many WebSockets may wait for a
  # worker task at once. One entry is one connection whose event could not be
  # posted because the task queue was full; at most `maxConnections` connections
  # can be live, so this only matters under churn while the queue stays full.
  # Past it a new arrival is dropped instead of retained, counted and logged, so
  # the set stays bounded and the select loop stops scanning entries that no
  # worker will ever dispatch.
  defaultMaxAwaitingDispatch = 1024
  # How long a retained WebSocket whose connection has gone may keep its queued
  # events. Past this the events are dropped: the close window is 10 s, so a
  # socket that died without its Close being delivered has had longer than any
  # delivery could reasonably take.
  webSocketDispatchRetryDeadline = 30.0 # Seconds
  # How long queued events survive a connection that is gone. They exist only
  # so a worker can still deliver the terminal Error/Close; one close window is
  # the same time the closing handshake itself gets, so a worker that was going
  # to deliver them has had it. Without this the bytes stayed held with every
  # worker blocked: 160 MB was still there 120 s after every socket closed.
  webSocketGoneEventRetention = webSocketCloseDeadline # Seconds
  # The default for `maxQueuedEventBytes`: how many bytes of incoming WebSocket
  # events one connection may have waiting for a worker. Those bytes only pile
  # up while no worker can take them, so the bound is about a stall, not normal
  # traffic; a burst that fills a task queue is absorbed, a peer that keeps
  # sending into a stalled server is not. 1 MB is sixteen messages at the
  # default `maxMessageLen`, and fifty stalled peers then cost 50 MB instead of
  # the 160 MB measured before this bound existed.
  defaultMaxQueuedEventBytes = 1024 * 1024
  # How long `destroy(true)` waits for workers to exit after signaling shutdown
  # before logging stuck workers and returning without hanging indefinitely.
  workerJoinGraceNs = 1_000_000_000'i64 # 1 second
  requestPoolCap = 256
  maxRecvBufPool = 256

let
  http10 = "HTTP/1.0"
  http11 = "HTTP/1.1"

type
  RequestObj* = object
    httpVersion*: HttpVersion ## HTTP version from the request line.
    httpMethod*: string ## HTTP method from the request line.
    uri*: string ## Raw URI from the HTTP request line.
    path*: string ## Decoded request URI path.
    queryParams*: QueryParams ## Decoded request query parameter key-value pairs.
    pathParams*: PathParams ## Router named path parameter key-value pairs.
    headers*: HttpHeaders ## HTTP headers key-value pairs.
    body*: string ## Request body.
    remoteAddress*: string ## Network address of the request sender.
    server: Server
    clientSocket: SocketHandle
    clientId: uint64
    reactorIdx: uint16
    reqClose: bool
    reqKeepAlive: bool
    responded: bool
    streaming: bool
    upgraded: bool
    inlineDataEntry: DataEntry
    inlineNeedsClose: ptr bool

  Request* = ptr RequestObj

  ResponseStream* = object
    ## Handle for writing an HTTP/1.1 chunked response incrementally (e.g.
    ## Server-Sent Events or large streamed payloads) via `startStream`,
    ## `writeChunk`, and `finish`.
    server: Server
    clientSocket: SocketHandle
    clientId: uint64
    reactorIdx: uint16
    request: Request
    inlineDataEntry: DataEntry
    inlineNeedsClose: ptr bool
    closeConnection: bool
    isHead: bool
    closed: bool

  WebSocket* = object
    server: Server
    clientSocket: SocketHandle
    clientId: uint64
    reactorIdx: uint16

  Message* = object
    kind*: MessageKind
    data*: string

  WebSocketEvent* = enum
    OpenEvent, MessageEvent, ErrorEvent, CloseEvent

  MessageKind* = enum
    TextMessage, BinaryMessage, Ping, Pong

  CloseReason = enum
    ## Why the select loop closed a client connection. Plan-performance row 4:
    ## at -c4000 wrk reported 100k+ read errors per run and nothing in the
    ## process counted a cut, so the number could not be attributed to this
    ## server or to the client. These are counters only: no close decision
    ## reads them, and a connection is counted once, when it is closed.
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
    crHalfCloseSweep ## Read-closed with nothing in flight, closed by the sweep
    crWebSocketDeadline ## A WebSocket close dance ran past its deadline
    crWebSocketQueuedClose ## A queued WebSocket Close frame never left
    crWebSocketIdleTimeout ## A WebSocket was silent past websocketIdleTimeout
    crMaxConnections ## 503 past maxConnections
    crDraining ## Shutdown drain: nothing left to deliver
    crDrainDeadline ## Shutdown drain window ran out
    crSelectorError ## The selector refused an update on an open connection
    crShutdown ## Still open when the server was torn down

  ServerLifecycleState = enum
    ssInit = 0'u8
    ssServing = 1'u8
    ssClosing = 2'u8
    ssClosed = 3'u8

  RequestHandler* = proc(request: Request) {.gcsafe.}

  WebSocketHandler* = proc(
    websocket: WebSocket,
    event: WebSocketEvent,
    message: Message
  ) {.gcsafe.}

  IncomingConnection = tuple[clientSocket: SocketHandle, remoteAddress: string]

  ReactorObj = object
    ## Owns one independent IO event loop: selector, client socket table,
    ## response/send queues, Dekker wakeup flags, and per-reactor pools.
    ## Multiple reactors run concurrently with zero shared per-request locking
    ## on the IO hot path.
    server: Server
    id: uint16
    socket: SocketHandle
    listenerClosed: bool # The listening socket is already gone
    draining: bool # Select loop only
    drainDeadlineAt: float64 # epochTime(), valid while draining
    # Connections whose previous response was just queued while more complete
    # requests were already in their receive buffer. Select loop only. The
    # clientId travels with the socket: an fd can be reused by a later accept
    # while a leftover entry waits for its pass, and a bare handle would drain
    # the new connection's bytes with the old one's parse state.
    pipelinedPending: seq[tuple[clientSocket: SocketHandle, clientId: uint64]]
    # Plan-performance row 4: one count per closed connection, by the path that
    # closed it, aggregated across reactors when the server exits. Select loop
    # only, so a plain array is enough; nothing reads it to decide anything.
    closeReasons: array[CloseReason, int]
    preDrainCloseReasons: array[CloseReason, int]
    preDrainCaptured: bool
    acceptedConnections: int ## Plan-performance row 4: accepted, for the ratio
      ## against closed. Select loop only.
    # Plan-performance row 4: errno of each recv() failure that closed a
    # connection. "recv-error" alone does not say whether the peer reset, the
    # kernel ran out of buffer, or the descriptor was already gone. Select loop
    # only.
    recvErrorErrnos: Table[cint, int]
    nextClientId: uint64
    passNow: int64 # Cached monotonic ticks for the current selectInto pass
    recvBufPool: seq[string] # IO-thread-local pool of initialRecvBufLen buffers
    ioRequestPool: seq[Request] # IO-thread-local batch cache refilled from requestPool
    selector: Selector[DataEntry]
    responseQueued, sendQueued, shutdown: SelectEvent
    incomingEvent: SelectEvent # Non-nil on non-Linux secondary reactors (id > 0)
    clientSockets: HashSet[SocketHandle]
    locksInitialized: bool
    responseQueue: seq[OutgoingBuffer]
    responseQueueLock: Lock
    responseEventArmed: bool # Protected by responseQueueLock
    sendQueue: seq[OutgoingBuffer]
    sendQueueLock: Lock
    sendEventArmed: bool # Protected by sendQueueLock
    incomingQueue: seq[IncomingConnection]
    incomingLock: Lock
    incomingEventArmed: bool # Protected by incomingLock
    # Dekker pair with *QueueNonEmpty (seq-cst):
    # producers skip kernel SelectEvent.trigger() while this reactor is awake.
    ioInSelect: Atomic[bool]
    responseQueueNonEmpty: Atomic[bool]
    sendQueueNonEmpty: Atomic[bool]
    incomingQueueNonEmpty: Atomic[bool]
    # WebSocket bytes queued for a connection and not yet written to its socket,
    # keyed by `WebSocket` under `sendQueueLock`. A connection past
    # `maxQueuedBytes` is in `closingWebSockets`: its close frame is already
    # queued and later sends are dropped. The key is the connection identity,
    # not the descriptor: `WebSocket` already carries `clientId`, and frames are
    # matched on `(clientSocket, clientId)` when they are drained. A handle an
    # application kept past its connection therefore cannot charge, mute or
    # close the connection that reuses its descriptor.
    queuedBytes: Table[WebSocket, int]
    closingWebSockets: HashSet[WebSocket]
    # Connections upgraded to a WebSocket and not yet torn down, under
    # `sendQueueLock`. `send()` checks this first: a handle an application kept
    # past its connection must be inert, not queue bytes for, mute, or mark the
    # connection that reuses its descriptor.
    activeWebSockets: HashSet[WebSocket]
    activeWebSocketsLen: Atomic[int]
    # Live WebSocket connections currently registered on this reactor (select
    # loop only). `sweepTimeouts` skips copying `activeWebSockets` unless
    # `activeWebSocketsLen > liveWebSocketCount`.
    liveWebSocketCount: int
    # How many connections owned by this reactor in `websocketGoneSince` still
    # hold queued events, as this reactor last saw it.
    goneEventQueuesPending: int
    # WebSocket connections owned by this reactor whose Close frame is queued
    # and whose dance has not finished. Touched only from this reactor loop.
    closeDancesPending: int
    rrNextReactor: int # Reactor 0 only (non-Linux accept distribution)

  Reactor = ptr ReactorObj

  ServerObj = object
    handler: RequestHandler
    websocketHandler: WebSocketHandler
    logHandler: LogHandler
    maxHeadersLen, maxBodyLen, maxMessageLen: int
    maxConnections, maxQueuedTasks, maxQueuedBytes: int
    tcpNoDelay: bool
    inlineHandler: bool
    ioThreads: int
    headerTimeout, bodyTimeout, idleTimeout, writeTimeout: float64 # Seconds
    websocketIdleTimeout: float64 # Seconds
    # How long a `close()` may wait for responses already in flight. On
    # shutdown the listener is closed and reading stops, so no new request is
    # dispatched, while a response a worker is about to produce is still
    # written and flushed. Bounded so a peer that stops reading cannot hold the
    # shutdown open. `<= 0` destroys immediately, as before this existed.
    shutdownDrainTimeout: float64 # Seconds
    closeReasonsPrinted: bool
    reactors: seq[Reactor]
    reactorThreads: seq[Thread[Reactor]]
    reactorThreadsStarted: int
    exitedReactors: Atomic[int]
    reactorFailed: Atomic[bool]
    activeConnections: Atomic[int] # Global live connections across all reactors
    workerThreads: seq[Thread[Server]]
    threadsStarted: int
    exitedWorkers: Atomic[int]
    locksInitialized: bool
    lifecycleState: Atomic[uint8]
    closeSignalingDone: Atomic[bool]
    serving: Atomic[bool]
    destroyCalled: bool
    taskQueueLock: Lock
    taskQueueCond: Cond
    taskQueue: Deque[WorkerTask]
    waitingWorkers: int
    requestPool: array[requestPoolCap, Request]
    requestPoolLen: int
    websocketClaimed: Table[WebSocket, bool]
    websocketQueues: Table[WebSocket, Deque[WebSocketUpdate]]
    websocketQueuesLock: Lock
    # WebSockets whose queued events have no worker task yet: the task queue
    # was full when the event arrived. The owning reactor retries them. Each
    # value is the epoch time it started waiting. Bounded by `maxAwaitingDispatch`.
    websocketsAwaitingDispatch: Table[WebSocket, float64]
    # How many entries `websocketsAwaitingDispatch` holds, kept under
    # `websocketQueuesLock` wherever the table changes. Reactors read this
    # without the lock to decide whether to wake for retries.
    awaitingDispatchPending: Atomic[int]
    # Bytes of incoming WebSocket event payloads queued for a connection and
    # not yet handed to the handler, under `websocketQueuesLock`.
    queuedEventBytes: Table[WebSocket, int]
    # Connections whose socket is gone and whose queued events have not been
    # delivered yet, with the time the teardown saw them go.
    websocketGoneSince: Table[WebSocket, float64]
    # Counters and their log rate limiters. Both counters and timestamps are
    # atomics because an app or test reads the counters from another thread and
    # both worker threads (`send()`) and reactors update the rate-limit
    # timestamps.
    rejectedConnections, rejectedTasks, acceptFailures: Atomic[int]
    slowConsumerCloses: Atomic[int]
    websocketsDropped: Atomic[int]
    eventBytesDropped: Atomic[int]
    queuedTasks, busyWorkers, totalRequests: Atomic[int]
    totalBytesRead, totalBytesWritten: Atomic[int]
    lastRejectedLogAt, lastAcceptFailureLogAt: Atomic[int64] # Monotonic ticks
    # Set by the first log handler that raises, read by every worker. An atomic
    # and not a plain bool because workers and reactors both log.
    logHandlerFailed: Atomic[bool]
    maxAwaitingDispatch: int
    maxQueuedEventBytes: int
    lastDroppedLogAt, lastEventDropLogAt: Atomic[int64] # Monotonic ticks
    # Payload bytes of every queued WebSocket event, under
    # `websocketQueuesLock`. The per-connection table above says where they
    # are; this total is what an operator or a test reads without walking it.
    retainedEventBytes: int

  Server* = ptr ServerObj

  WorkerTask = object
    request: Request
    websocket: WebSocket

  PendingRequest = object
    clientSocket: SocketHandle
    dataEntry: DataEntry
    request: Request

  DataEntryKind = enum
    ServerSocketEntry, ClientSocketEntry, EventEntry

  DataEntry {.acyclic.} = ref object
    case kind: DataEntryKind:
    of ServerSocketEntry:
      discard
    of EventEntry:
      event: SelectEvent
    of ClientSocketEntry:
      clientId: uint64
      remoteAddress: string
      recvBuf: string
      bytesReceived: int
      requestState: IncomingRequestState
      frameState: IncomingFrameState
      outgoingBuffers: Deque[OutgoingBuffer]
      closeFrameQueuedAt: float64
      upgradedToWebSocket, closeFrameSent, closeDanceCounted: bool
      closeFrameSentAt: float64

      # Plan-performance row 4: the first close path that decides this
      # connection is finished names itself here, and the select loop counts it
      # once when the socket is actually closed. Never read by a close decision.
      closeReason: CloseReason
      httpRejected: bool # A 400 is queued, discard further input
      # The peer half-closed its side: it will not send another request, but it
      # still reads the response. Read is not armed again for this connection,
      # because a level-triggered selector would report the EOF every pass.
      readClosed: bool
      inInlineHandler: bool
      countedInActive: bool
      pipelinedQueued: bool
      sendsWaitingForUpgrade: seq[OutgoingBuffer]
      requestCounter: int # Incoming request incs, outgoing response decs
      armedEvents: set[Event] # Current selector event mask registered for this socket
      lastActivityAt: int64 # Monotonic ticks of the last recv or send
      phaseStartedAt: int64 # Monotonic ticks when current header or body phase started

  ParseResult = enum
    ## What `parseRequests` did with the bytes in `recvBuf`. `afterRecvHttp`
    ## loops only on `prDispatched`: a request that is complete is answered by
    ## a worker and the next one in the same buffer is parsed now.
    prDispatched
    prWaitForData ## Nothing complete: wait for the next Read
    prClose ## The parser refused this connection; close it
    prRejected ## A 400 is queued and the connection closes after it is sent

  SendResult = enum
    srSent
    srWouldBlock
    srError

  IncomingRequestState = object
    headersParsed: bool
    chunked: bool
    inTrailer: bool
    reqClose: bool
    reqKeepAlive: bool
    trailerBytes: int
    contentLength: int
    httpVersion: HttpVersion
    httpMethod: string
    uri: string
    path: string
    queryParams: QueryParams
    headers: HttpHeaders
    body: string

  IncomingFrameState = object
    opcode: uint8
    buffer: string
    frameLen: int

  OutgoingBuffer = object
    clientSocket: SocketHandle
    clientId: uint64
    closeConnection, isWebSocketUpgrade, isCloseFrame: bool
    isStreamContinuation: bool
    # Bytes of this frame counted in the server's per-connection queue total,
    # so a frame that is dropped or written subtracts exactly what it added.
    countedBytes: int
    buffer1, buffer2: string
    bytesSent: int

  WebSocketUpdate = object
    event: WebSocketEvent
    message: Message
    # Payload bytes counted in the connection's `queuedEventBytes` and in the
    # server total, so popping or dropping this event subtracts exactly what it
    # added. 0 for the events the server posts itself (Open, Error, Close).
    countedBytes: int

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

proc shouldLogRateLimited(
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

proc log(server: Server, level: LogLevel, args: varargs[string]) {.raises: [].} =
  if server.logHandler == nil:
    return
  try:
    server.logHandler(level, args)
  except Exception as e:
    # `Exception`, not `CatchableError`: the logging path must not take the
    # server down, so a Defect raised inside a caller's handler is caught here
    # too. A handler that raises used to lose every line it would have written
    # with no signal at all. The first failure is reported once on stderr; the
    # later ones stay quiet because retrying the handler per line would let a
    # caller's bug fill stderr. The handler is not retried and its signature is
    # unchanged: the next line calls it again, and a handler that stops raising
    # simply logs normally.
    if not server.logHandlerFailed.exchange(true):
      try:
        stderr.writeLine(
          "Qummy: the log handler raised " & $e.name & ": " & e.msg &
          "; further failures of this handler are not reported"
        )
      except Exception:
        discard # stderr itself is gone; there is nowhere left to report to

proc closeReasonName(reason: CloseReason): string {.raises: [].} =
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
  of crHalfCloseSweep: "half-close-sweep"
  of crWebSocketDeadline: "websocket-deadline"
  of crWebSocketQueuedClose: "websocket-queued-close"
  of crWebSocketIdleTimeout: "websocket-idle-timeout"
  of crMaxConnections: "max-connections"
  of crDraining: "draining"
  of crDrainDeadline: "drain-deadline"
  of crSelectorError: "selector-error"
  of crShutdown: "shutdown"

proc markClose(dataEntry: DataEntry, reason: CloseReason) {.inline.} =
  ## Names the path that decided this connection is finished. The first path to
  ## decide wins: the close happens later in the same pass, and a sweep or a
  ## teardown that re-checks the entry must not relabel it. Never read by any
  ## close decision.
  if dataEntry.closeReason == crNone:
    dataEntry.closeReason = reason

proc owningReactor(server: Server, idx: uint16): Reactor {.inline, raises: [], gcsafe.} =
  server.reactors[idx.int]

proc tryAcquireConnectionSlot(server: Server): bool {.inline, raises: [], gcsafe.} =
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

proc noteClose(reactor: Reactor, dataEntry: DataEntry) {.inline, gcsafe.} =
  inc reactor.closeReasons[dataEntry.closeReason]

proc printCloseReasons(server: Server) {.raises: [].} =
  ## Plan-performance row 4: one line per close reason, at exit, when
  ## `QUMMY_CLOSE_REASONS` is set in the environment. Off by default so a
  ## library user's stderr stays what it was and a test that captures stderr
  ## is not surprised by it. Called once after all reactor loops have stopped.
  if server.closeReasonsPrinted:
    return
  server.closeReasonsPrinted = true
  if getEnv("QUMMY_CLOSE_REASONS") == "":
    return
  var
    reasons: array[CloseReason, int]
    total = 0
    accepted = 0
    errnos: Table[cint, int]
  for r in server.reactors:
    if r == nil:
      continue
    let counts = if r.preDrainCaptured: r.preDrainCloseReasons else: r.closeReasons
    for reason in CloseReason:
      reasons[reason] += counts[reason]
      total += counts[reason]
    accepted += r.acceptedConnections
    for errno, count in r.recvErrorErrnos:
      errnos.mgetOrPut(errno, 0) += count
  try:
    stderr.writeLine("Qummy: connection close reasons, ", $total, " closed")
    stderr.writeLine(
      "Qummy: accepted ", $accepted, " connection(s), ",
      $server.acceptFailures.load(moRelaxed), " accept failure(s)"
    )
    for reason in CloseReason:
      if reasons[reason] > 0:
        stderr.writeLine(
          "Qummy:   ", closeReasonName(reason), " ", $reasons[reason]
        )
    for errno, count in errnos:
      stderr.writeLine(
        "Qummy:   recv-error errno ", $errno, " (",
        osErrorMsg(OSErrorCode(errno)), ") ", $count
      )
  except Exception:
    discard # stderr is gone; there is nowhere left to report to

proc findHeaderEnd(s: string, last: int): int {.inline, raises: [].} =
  ## Equivalent to `s.find("\r\n\r\n", 0, last)` without strutils's 256-byte
  ## Boyer-Moore table setup per call.
  if last < 3:
    return -1
  var pos = 0
  let limit = last - 3
  while pos <= limit:
    let cr = s.find('\r', pos, limit)
    if cr < 0:
      return -1
    if s[cr + 1] == '\n' and s[cr + 2] == '\r' and s[cr + 3] == '\n':
      return cr
    pos = cr + 1
  -1

proc findCrLf(s: string, start, last: int): int {.inline, raises: [].} =
  ## Equivalent to `s.find("\r\n", start, last)` without Boyer-Moore table setup.
  let limit = last - 1
  if limit < start:
    return -1
  var pos = start
  while pos <= limit:
    let cr = s.find('\r', pos, limit)
    if cr < 0:
      return -1
    if s[cr + 1] == '\n':
      return cr
    pos = cr + 1
  -1

proc loopNow(reactor: Reactor): int64 {.inline, raises: [], gcsafe.} =
  if reactor != nil and reactor.passNow != 0:
    reactor.passNow
  else:
    getMonoTime().ticks

proc acquireRecvBuf(reactor: Reactor): string {.inline, raises: [], gcsafe.} =
  if reactor.recvBufPool.len > 0:
    result = move reactor.recvBufPool[^1]
    reactor.recvBufPool.setLen(reactor.recvBufPool.len - 1)
  else:
    result = newString(initialRecvBufLen)

proc releaseRecvBuf(reactor: Reactor, dataEntry: DataEntry) {.inline, raises: [], gcsafe.} =
  if dataEntry.bytesReceived == 0 and dataEntry.recvBuf.len > 0:
    if dataEntry.recvBuf.len == initialRecvBufLen and
      reactor.recvBufPool.len < maxRecvBufPool:
      reactor.recvBufPool.add(move dataEntry.recvBuf)
    else:
      dataEntry.recvBuf = ""

proc valueContainsToken(v, token: string): bool {.inline, raises: [].} =
  var first = 0
  while first < v.len:
    var comma = v.find(',', start = first)
    if comma == -1:
      comma = v.len
    var len = comma - first
    while len > 0 and v[first] in whitespace:
      inc first
      dec len
    while len > 0 and v[first + len - 1] in whitespace:
      dec len
    if len > 0 and len == token.len:
      var matches = true
      for i in 0 ..< len:
        if ord(toLowerAscii(v[first + i])) != ord(toLowerAscii(token[i])):
          matches = false
          break
      if matches:
        return true
    first = comma + 1

proc headerContainsToken(headers: var HttpHeaders, key, token: string): bool =
  # If a header looks like `Accept-Encoding: gzip,deflate` then we may want to
  # check if the value contains a specific token (in this case gzip or deflate)
  # This proc does a case-insensitive check while avoiding allocations
  for (k, v) in headers:
    if cmpIgnoreCase(k, key) == 0:
      if valueContainsToken(v, token):
        return true

type CompressionEncoding = enum
  ceNone, ceGzip, ceDeflate

proc eqIgnoreCaseSlice(
  s: string,
  start, len: int,
  lit: static string
): bool {.inline, raises: [].} =
  if len != lit.len:
    return false
  for i in 0 ..< lit.len:
    if toLowerAscii(s[start + i]) != lit[i]:
      return false
  true

proc parseQValue(v: string, start, stop: int): int {.raises: [].} =
  ## Parses an RFC 9110 qvalue into 0..1000, or -1 if malformed.
  var
    a = start
    b = stop
  while a < b and v[a] in whitespace: inc a
  while b > a and v[b - 1] in whitespace: dec b
  let n = b - a
  if n == 0:
    return -1
  if v[a] == '1':
    if n == 1:
      return 1000
    if v[a + 1] != '.' or n > 5:
      return -1
    for i in a + 2 ..< b:
      if v[i] != '0':
        return -1
    return 1000
  elif v[a] == '0':
    if n == 1:
      return 0
    if v[a + 1] != '.' or n > 5:
      return -1
    var
      q = 0
      mult = 100
    for i in a + 2 ..< b:
      if v[i] notin {'0'..'9'}:
        return -1
      q += (ord(v[i]) - ord('0')) * mult
      mult = mult div 10
    return q
  else:
    return -1

proc negotiateEncoding(headers: HttpHeaders): CompressionEncoding {.raises: [].} =
  ## RFC 9110 12.5.3 Accept-Encoding negotiation with q-values and `*`.
  var
    gzipQ = -1
    deflateQ = -1
    starQ = -1
  for (k, v) in headers:
    if cmpIgnoreCase(k, "Accept-Encoding") != 0:
      continue
    var first = 0
    while first < v.len:
      var comma = v.find(',', start = first)
      if comma == -1:
        comma = v.len
      if comma > first:
        let semi = v.find(';', start = first, last = comma - 1)
        let codingEnd = if semi == -1: comma else: semi
        var
          cStart = first
          cEnd = codingEnd
        while cStart < cEnd and v[cStart] in whitespace: inc cStart
        while cEnd > cStart and v[cEnd - 1] in whitespace: dec cEnd
        let cLen = cEnd - cStart
        if cLen > 0:
          var q = 1000
          var valid = true
          if semi != -1:
            var pStart = semi + 1
            while pStart < comma:
              var nextSemi = v.find(';', start = pStart, last = comma - 1)
              if nextSemi == -1:
                nextSemi = comma
              if nextSemi > pStart:
                let eq = v.find('=', start = pStart, last = nextSemi - 1)
                if eq != -1:
                  var
                    pnStart = pStart
                    pnEnd = eq
                  while pnStart < pnEnd and v[pnStart] in whitespace: inc pnStart
                  while pnEnd > pnStart and v[pnEnd - 1] in whitespace: dec pnEnd
                  if eqIgnoreCaseSlice(v, pnStart, pnEnd - pnStart, "q"):
                    q = parseQValue(v, eq + 1, nextSemi)
                    if q < 0:
                      valid = false
                      break
              pStart = nextSemi + 1
          if not valid:
            q = 0
          if eqIgnoreCaseSlice(v, cStart, cLen, "gzip"):
            if q == 0:
              gzipQ = 0
            elif gzipQ != 0 and q > gzipQ:
              gzipQ = q
          elif eqIgnoreCaseSlice(v, cStart, cLen, "deflate"):
            if q == 0:
              deflateQ = 0
            elif deflateQ != 0 and q > deflateQ:
              deflateQ = q
          elif cLen == 1 and v[cStart] == '*':
            if q == 0:
              starQ = 0
            elif starQ != 0 and q > starQ:
              starQ = q
      first = comma + 1
  let
    effGzip = if gzipQ >= 0: gzipQ elif starQ >= 0: starQ else: 0
    effDeflate = if deflateQ >= 0: deflateQ elif starQ >= 0: starQ else: 0
  if effGzip <= 0 and effDeflate <= 0:
    return ceNone
  if effGzip >= effDeflate:
    return ceGzip
  ceDeflate

proc isAlreadyCompressedContentType(v: string): bool {.raises: [].} =
  ## True for media types that are already compressed on the wire and should
  ## not waste CPU or expand under gzip/deflate.
  var stop = v.find(';')
  if stop == -1:
    stop = v.len
  var start = 0
  while start < stop and v[start] in whitespace: inc start
  while stop > start and v[stop - 1] in whitespace: dec stop
  if stop <= start:
    return false
  let slash = v.find('/', start = start, last = stop - 1)
  if slash == -1:
    return false
  let
    typeLen = slash - start
    subStart = slash + 1
    subLen = stop - subStart
  if eqIgnoreCaseSlice(v, start, typeLen, "image"):
    return not eqIgnoreCaseSlice(v, subStart, subLen, "svg+xml")
  if eqIgnoreCaseSlice(v, start, typeLen, "video") or
    eqIgnoreCaseSlice(v, start, typeLen, "audio"):
    return true
  if eqIgnoreCaseSlice(v, start, typeLen, "application"):
    return eqIgnoreCaseSlice(v, subStart, subLen, "zip") or
      eqIgnoreCaseSlice(v, subStart, subLen, "gzip") or
      eqIgnoreCaseSlice(v, subStart, subLen, "zstd") or
      eqIgnoreCaseSlice(v, subStart, subLen, "br")
  if eqIgnoreCaseSlice(v, start, typeLen, "font"):
    return eqIgnoreCaseSlice(v, subStart, subLen, "woff2")
  false

proc ensureVaryAcceptEncoding(headers: var HttpHeaders) {.raises: [].} =
  ## RFC 9110 12.5.5: caches must key compressed variants on Accept-Encoding.
  var firstVaryIdx = -1
  for i, (k, v) in headers:
    if cmpIgnoreCase(k, "Vary") == 0:
      if valueContainsToken(v, "*") or valueContainsToken(v, "Accept-Encoding"):
        return
      if firstVaryIdx == -1:
        firstVaryIdx = i
  if firstVaryIdx == -1:
    headers.add(("Vary", "Accept-Encoding"))
  elif headers.toBase[firstVaryIdx][1].len == 0:
    headers.toBase[firstVaryIdx][1] = "Accept-Encoding"
  else:
    headers.toBase[firstVaryIdx][1].add(", Accept-Encoding")

proc transferEncodingIsChunkedOnly(value: string): bool =
  ## True only for a Transfer-Encoding value whose coding list is exactly
  ## `chunked`. Qummy decodes no other transfer coding, so a list that names one
  ## (including `gzip, chunked`) cannot be framed and must not be read as
  ## identity framing. See RFC 9112 6.1.
  var
    first = 0
    codings = 0
  while first < value.len:
    var comma = value.find(',', start = first)
    if comma == -1:
      comma = value.len
    var
      start = first
      len = comma - start
    while len > 0 and value[start] in whitespace:
      inc start
      dec len
    while len > 0 and value[start + len - 1] in whitespace:
      dec len
    if len != 7:
      return false # Not `chunked`, or empty because of a stray comma
    for i in 0 ..< len:
      if toLowerAscii(value[start + i]) != "chunked"[i]:
        return false
    inc codings
    first = comma + 1
  result = codings == 1

proc registerHandle2(
  selector: Selector[DataEntry],
  socket: SocketHandle,
  events: set[Event],
  data: DataEntry
) {.raises: [IOSelectorsException].} =
  try:
    selector.registerHandle(socket, events, data)
  except ValueError: # Why ValueError?
    raise newException(IOSelectorsException, getCurrentExceptionMsg())

proc updateHandle2(
  selector: Selector[DataEntry],
  socket: SocketHandle,
  events: set[Event]
) {.raises: [IOSelectorsException].} =
  try:
    selector.updateHandle(socket, events)
  except ValueError: # Why ValueError?
    raise newException(IOSelectorsException, getCurrentExceptionMsg())

proc setSocketEvents(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  events: set[Event]
) {.inline, raises: [IOSelectorsException], gcsafe.} =
  ## Updates the selector mask only when it actually changes, avoiding a
  ## redundant kevent/epoll_ctl syscall on every same-pass write.
  if dataEntry.armedEvents != events:
    reactor.selector.updateHandle2(clientSocket, events)
    dataEntry.armedEvents = events

proc readableEvents(reactor: Reactor, dataEntry: DataEntry): set[Event] {.inline, gcsafe.} =
  ## The Read half of a connection's selector mask. A peer that half-closed its
  ## side will never send another request, and a level-triggered selector would
  ## report that EOF on every pass if Read stayed armed. A draining reactor reads
  ## nothing at all, so Read goes too and no new request is dispatched. Both
  ## cases are decided here, at each of the places that queue a write.
  if reactor.draining or dataEntry.readClosed: {} else: {Read}

proc trigger(
  server: Server,
  event: SelectEvent
) {.raises: [].} =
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

proc setNoDelay(
  server: Server,
  socket: SocketHandle
) {.raises: [].} =
  try:
    socket.setSockOptInt(Protocol.IPPROTO_TCP.int, TCP_NODELAY.int, 1)
  except Exception as e:
    # A Defect is caught too: losing TCP_NODELAY costs latency, an exception
    # out of here would cost the connection.
    server.log(
      ErrorLevel,
      "Error setting TCP_NODELAY: ", e.msg
    )

proc setNoSigPipe(
  server: Server,
  socket: SocketHandle
) {.inline, raises: [].} =
  when defined(macosx) and not defined(nimdoc):
    try:
      socket.setSockOptInt(SOL_SOCKET, SO_NOSIGPIPE, 1)
    except Exception as e:
      server.log(
        ErrorLevel,
        "Error setting SO_NOSIGPIPE: ", e.msg
      )

proc markSendQueued(reactor: Reactor): bool {.inline, raises: [], gcsafe.} =
  ## Caller must hold `reactor.sendQueueLock`. Triggers `sendQueued` only if
  ## this reactor is entering/in `selectInto` and no wakeup token is armed.
  reactor.sendQueueNonEmpty.store(true, moSequentiallyConsistent)
  if reactor.ioInSelect.load(moSequentiallyConsistent) and
    not reactor.sendEventArmed:
    reactor.sendEventArmed = true
    return true

proc enqueueResponse(
  reactor: Reactor,
  encodedResponse: sink OutgoingBuffer
) {.inline, raises: [], gcsafe.} =
  var shouldTrigger = false
  withLock reactor.responseQueueLock:
    reactor.responseQueue.add(move encodedResponse)
    reactor.responseQueueNonEmpty.store(true, moSequentiallyConsistent)
    if reactor.ioInSelect.load(moSequentiallyConsistent) and
      not reactor.responseEventArmed:
      reactor.responseEventArmed = true
      shouldTrigger = true
  if shouldTrigger:
    reactor.server.trigger(reactor.responseQueued)

when not defined(linux) or defined(nimdoc):
  proc enqueueIncoming(
    reactor: Reactor,
    clientSocket: SocketHandle,
    remoteAddress: sink string
  ) {.inline, raises: [], gcsafe.} =
    var shouldTrigger = false
    withLock reactor.incomingLock:
      reactor.incomingQueue.add((clientSocket, move remoteAddress))
      reactor.incomingQueueNonEmpty.store(true, moSequentiallyConsistent)
      if reactor.ioInSelect.load(moSequentiallyConsistent) and
        not reactor.incomingEventArmed:
        reactor.incomingEventArmed = true
        shouldTrigger = true
    if shouldTrigger:
      reactor.server.trigger(reactor.incomingEvent)

proc closeFrame(
  clientSocket: SocketHandle,
  clientId: uint64,
  code: int
): OutgoingBuffer {.raises: [].} =
  ## A Close frame, with the 2-byte status code from RFC 6455 5.5.1 when one is
  ## given. A code of 0 sends the empty Close frame Qummy has always sent.
  result = OutgoingBuffer()
  result.clientSocket = clientSocket
  result.clientId = clientId
  result.isCloseFrame = true
  if code == 0:
    result.buffer1 = encodeFrameHeader(0x8, 0)
  else:
    result.buffer1 = encodeFrameHeader(0x8, 2)
    result.buffer2 = newString(2)
    result.buffer2[0] = char((code shr 8) and 0xFF)
    result.buffer2[1] = char(code and 0xFF)

proc send*(
  websocket: WebSocket,
  data: sink string,
  kind = TextMessage,
) {.raises: [], gcsafe.} =
  ## Enqueues the message to be sent over the WebSocket connection.
  ##
  ## A peer that stops reading cannot make this queue grow without bound: once
  ## the bytes queued for this connection would pass `maxQueuedBytes`, the
  ## connection is closed with code 1013 (Try Again Later) instead, and later
  ## sends are dropped. `server.slowConsumersClosed()` counts those closes.

  if kind in {Ping, Pong} and data.len > 125:
    # RFC 6455 5.5: control frames must have a payload length of 125 bytes or less.
    websocket.server.log(
      ErrorLevel,
      "Dropped outbound WebSocket control frame exceeding 125 bytes"
    )
    return

  var encodedFrame = OutgoingBuffer()
  encodedFrame.clientSocket = websocket.clientSocket
  encodedFrame.clientId = websocket.clientId

  case kind:
  of TextMessage:
    encodedFrame.buffer1 = encodeFrameHeader(0x1, data.len)
  of BinaryMessage:
    encodedFrame.buffer1 = encodeFrameHeader(0x2, data.len)
  of Ping:
    encodedFrame.buffer1 = encodeFrameHeader(0x9, data.len)
  of Pong:
    encodedFrame.buffer1 = encodeFrameHeader(0xA, data.len)

  encodedFrame.buffer2 = move data

  var
    shouldTrigger: bool
    refused: bool
  let reactor = websocket.server.owningReactor(websocket.reactorIdx)

  withLock reactor.sendQueueLock:
    # A handle kept past its connection (`WebSocket` is a copyable value) must
    # be inert: it can neither queue bytes for, nor mute, nor mark the
    # connection that reused its descriptor.
    if websocket notin reactor.activeWebSockets:
      return
    if websocket notin reactor.closingWebSockets:
      let
        queued = reactor.queuedBytes.getOrDefault(websocket)
        frameLen = encodedFrame.buffer1.len + encodedFrame.buffer2.len
      if websocket.server.maxQueuedBytes > 0 and
        queued + frameLen > websocket.server.maxQueuedBytes:
        refused = true
        reactor.closingWebSockets.incl(websocket)
        var close = closeFrame(
          websocket.clientSocket,
          websocket.clientId,
          webSocketOverloadedCloseCode
        )
        close.countedBytes = close.buffer1.len + close.buffer2.len
        reactor.queuedBytes[websocket] =
          queued + close.countedBytes
        reactor.sendQueue.add(move close)
      else:
        encodedFrame.countedBytes = frameLen
        reactor.queuedBytes[websocket] = queued + frameLen
        reactor.sendQueue.add(move encodedFrame)
      shouldTrigger = reactor.markSendQueued()

  if shouldTrigger:
    websocket.server.trigger(reactor.sendQueued)

  if refused:
    let count = websocket.server.slowConsumerCloses.fetchAdd(1, moRelaxed) + 1
    let now = getMonoTime().ticks
    if shouldLogRateLimited(websocket.server.lastRejectedLogAt, now):
      websocket.server.log(
        DebugLevel,
        "Closed WebSocket, send queue past maxQueuedBytes ", $websocket.server.maxQueuedBytes,
        " (", $count, " slow consumers closed so far)"
      )

proc enqueueClose(websocket: WebSocket, code: int): bool {.raises: [], gcsafe.} =
  ## Queues one Close frame, with `code` when it is non-zero, unless this
  ## connection is already closing. Returns true when the frame was queued.
  ##
  ## A protective close (`code != 0`, the server dropping a connection it can no
  ## longer serve) marks the connection here, so the sweep enforces
  ## `webSocketCloseDeadline` from the moment the frame was queued. For
  ## `close()` (code 0) the queued messages drain first, and the frame is
  ## closed the same way when it cannot be written within the deadline.
  var shouldTrigger: bool
  let reactor = websocket.server.owningReactor(websocket.reactorIdx)
  withLock reactor.sendQueueLock:
    if websocket notin reactor.activeWebSockets:
      return
    if websocket notin reactor.closingWebSockets:
      result = true
      if code != 0:
        reactor.closingWebSockets.incl(websocket)
      let queued = reactor.queuedBytes.getOrDefault(websocket)
      var close = closeFrame(websocket.clientSocket, websocket.clientId, code)
      close.countedBytes = close.buffer1.len + close.buffer2.len
      reactor.queuedBytes[websocket] =
        queued + close.countedBytes
      reactor.sendQueue.add(move close)
      shouldTrigger = reactor.markSendQueued()

  if result and shouldTrigger:
    websocket.server.trigger(reactor.sendQueued)

proc close*(websocket: WebSocket) {.raises: [], gcsafe.} =
  ## Begins the WebSocket closing handshake.
  ## This does not discard previously queued messages before starting the
  ## closing handshake; the handshake begins after they are sent, or the
  ## connection closes when they cannot be written within `webSocketCloseDeadline`.
  discard websocket.enqueueClose(0)

var
  cachedDateSec {.threadvar.}: int64
  cachedDateStr {.threadvar.}: string

proc httpDate(): string {.raises: [], gcsafe.} =
  ## The IMF-fixdate of RFC 9110 5.6.7, for the Date response header.
  ## Cached once per second per thread to avoid per-request timezone lookups
  ## and string allocations without cross-thread synchronization.
  const
    weekDays = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
    months = [
      "Jan", "Feb", "Mar", "Apr", "May", "Jun",
      "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"
    ]
  let sec = getTime().toUnix()
  if cachedDateStr.len == 0 or cachedDateSec != sec:
    let
      dt = fromUnix(sec).utc
      wd = weekDays[(ord(dt.weekday) + 1) mod 7]
      mo = months[ord(dt.month) - 1]
      yr = dt.year
      day = dt.monthday
      hr = dt.hour
      mi = dt.minute
      sc = dt.second
    var buf = newString(29)
    buf[0] = wd[0]
    buf[1] = wd[1]
    buf[2] = wd[2]
    buf[3] = ','
    buf[4] = ' '
    buf[5] = chr(ord('0') + day div 10)
    buf[6] = chr(ord('0') + day mod 10)
    buf[7] = ' '
    buf[8] = mo[0]
    buf[9] = mo[1]
    buf[10] = mo[2]
    buf[11] = ' '
    buf[12] = chr(ord('0') + (yr div 1000) mod 10)
    buf[13] = chr(ord('0') + (yr div 100) mod 10)
    buf[14] = chr(ord('0') + (yr div 10) mod 10)
    buf[15] = chr(ord('0') + yr mod 10)
    buf[16] = ' '
    buf[17] = chr(ord('0') + hr div 10)
    buf[18] = chr(ord('0') + hr mod 10)
    buf[19] = ':'
    buf[20] = chr(ord('0') + mi div 10)
    buf[21] = chr(ord('0') + mi mod 10)
    buf[22] = ':'
    buf[23] = chr(ord('0') + sc div 10)
    buf[24] = chr(ord('0') + sc mod 10)
    buf[25] = ' '
    buf[26] = 'G'
    buf[27] = 'M'
    buf[28] = 'T'
    cachedDateSec = sec
    cachedDateStr = move buf
  result = cachedDateStr

proc deliverResponse(
  reactor: Reactor,
  clientSocket: SocketHandle,
  clientDataEntry: DataEntry,
  encodedResponse: sink OutgoingBuffer
): bool {.raises: [IOSelectorsException], gcsafe.}

proc respond*(
  request: Request,
  statusCode: int,
  headers: sink HttpHeaders = emptyHttpHeaders(),
  body: sink string = ""
) {.raises: [], gcsafe.} =
  ## Sends the response for the request.
  ## This should usually only be called once per request.

  if request.streaming:
    request.server.log(
      InfoLevel,
      "Ignoring respond() on a request that has already started streaming"
    )
    return

  if request.responded:
    request.server.log(
      InfoLevel,
      "Responding to a request that has already received a non-1xx response"
    )

  var encodedResponse = OutgoingBuffer()
  encodedResponse.clientSocket = request.clientSocket
  encodedResponse.clientId = request.clientId
  encodedResponse.closeConnection =
    request.httpVersion == Http10 # Default behavior

  # Override default behavior based on request Connection header (parsed once
  # in parseRequests alongside Host/Content-Length/Transfer-Encoding).
  if request.reqClose:
    encodedResponse.closeConnection = true
  elif request.reqKeepAlive:
    encodedResponse.closeConnection = false

  # Single pass over caller-supplied response headers instead of repeated scans.
  var
    respClose, hasDate, hasContentEncoding, hasContentLength, isWsUpgrade: bool
    skipCompressionByType: bool
  for (k, v) in headers:
    if cmpIgnoreCase(k, "Connection") == 0:
      if not respClose and valueContainsToken(v, "close"):
        respClose = true
    elif cmpIgnoreCase(k, "Date") == 0:
      hasDate = true
    elif cmpIgnoreCase(k, "Content-Encoding") == 0:
      hasContentEncoding = true
    elif cmpIgnoreCase(k, "Content-Length") == 0:
      hasContentLength = true
    elif cmpIgnoreCase(k, "Content-Type") == 0:
      if not skipCompressionByType and isAlreadyCompressedContentType(v):
        skipCompressionByType = true
    elif cmpIgnoreCase(k, "Upgrade") == 0:
      if not isWsUpgrade and valueContainsToken(v, "websocket"):
        isWsUpgrade = true

  # If we are not already going to close the connection based on the request
  # headers, check if we should based on the response headers
  if not encodedResponse.closeConnection and respClose:
    encodedResponse.closeConnection = true

  if encodedResponse.closeConnection:
    headers["Connection"] = "close"
  elif request.httpVersion == Http10:
    headers["Connection"] = "keep-alive"

  # RFC 9110 6.6.1: an origin server with a clock sends Date on 2xx, 3xx and
  # 4xx responses. 1xx and 5xx are the two exceptions, and a Date the caller
  # set always wins.
  if not hasDate and statusCode >= 200 and statusCode < 500:
    headers["Date"] = httpDate()

  # If the body is big enough to justify compressing and not already compressed.
  # A caller who set Content-Length has said how many bytes follow that header:
  # compressing here would send a shorter body under the stated length, which
  # desynchronises the connection. The caller's header wins and nothing is
  # compressed; when the caller left it out, the length below is the compressed
  # one.
  if body.len > responseCompressionThreshold and
    not hasContentEncoding and not hasContentLength and
    not skipCompressionByType:
    case negotiateEncoding(request.headers):
    of ceGzip:
      try:
        body = compress(body.cstring, body.len, BestSpeed, dfGzip)
        headers["Content-Encoding"] = "gzip"
        headers.ensureVaryAcceptEncoding()
      except CatchableError as e:
        # This should never happen since exceptions are only thrown if
        # the data format is invalid or the level is invalid
        request.server.log(
          DebugLevel,
          "Unexpected gzip error: " & e.msg
        )
    of ceDeflate:
      try:
        body = compress(body.cstring, body.len, BestSpeed, dfDeflate)
        headers["Content-Encoding"] = "deflate"
        headers.ensureVaryAcceptEncoding()
      except CatchableError as e:
        # See gzip
        request.server.log(
          DebugLevel,
          "Unexpected deflate error: " & e.msg
        )
    of ceNone:
      discard

  # This is usually not set by the caller, however it needs to be for HEAD
  # responses where there is a Content-Length but no body
  if not hasContentLength:
    let shouldAddContentLengthHeader =
      statusCode != 204 and (statusCode < 100 or statusCode >= 200)
    # Do not add a Content-Length header for a 204 or 1xx response
    # See RFC 7230 3.3.2
    if shouldAddContentLengthHeader or body.len > 0:
      headers["Content-Length"] = $body.len

  let isHeadRequest = request.httpMethod == "HEAD"

  if isHeadRequest:
    # RFC 9110 9.3.2: the headers are the ones the GET would get, the body is
    # not sent.
    encodedResponse.buffer1 = encodeResponse(statusCode, headers, "")
  elif body.len < 32 * 1024:
    # Assemble headers and small body in one buffer allocation.
    encodedResponse.buffer1 = encodeResponse(statusCode, headers, body)
  else:
    encodedResponse.buffer1 = encodeResponse(statusCode, headers, "")
    encodedResponse.buffer2 = move body
  encodedResponse.isWebSocketUpgrade = isWsUpgrade

  if statusCode < 100 or statusCode >= 200:
    # Mark if this request has received a non-informational (1xx) response
    request.responded = true
  elif statusCode == 101:
    # 101 Switching Protocols ends the HTTP response cycle for this request
    request.upgraded = true

  let reactor = request.server.owningReactor(request.reactorIdx)
  if request.inlineDataEntry != nil:
    if request.inlineNeedsClose != nil and request.inlineNeedsClose[]:
      return
    try:
      if reactor.deliverResponse(
        request.clientSocket,
        request.inlineDataEntry,
        move encodedResponse
      ):
        if request.inlineNeedsClose != nil:
          request.inlineNeedsClose[] = true
    except Exception:
      request.inlineDataEntry.markClose(crSelectorError)
      if request.inlineNeedsClose != nil:
        request.inlineNeedsClose[] = true
  else:
    reactor.enqueueResponse(move encodedResponse)

proc dispatchStreamBuffer(
  stream: ResponseStream,
  encoded: sink OutgoingBuffer
) {.inline, raises: [], gcsafe.} =
  let reactor = stream.server.owningReactor(stream.reactorIdx)
  if stream.inlineDataEntry != nil:
    if stream.inlineNeedsClose != nil and stream.inlineNeedsClose[]:
      return
    try:
      if reactor.deliverResponse(
        stream.clientSocket,
        stream.inlineDataEntry,
        move encoded
      ):
        if stream.inlineNeedsClose != nil:
          stream.inlineNeedsClose[] = true
    except Exception:
      stream.inlineDataEntry.markClose(crSelectorError)
      if stream.inlineNeedsClose != nil:
        stream.inlineNeedsClose[] = true
  else:
    reactor.enqueueResponse(move encoded)

proc startStream*(
  request: Request,
  statusCode: int,
  headers: sink HttpHeaders = emptyHttpHeaders()
): ResponseStream {.raises: [], gcsafe.} =
  ## Begins a chunked HTTP/1.1 streaming response (such as Server-Sent Events)
  ## by queuing the status line and headers with `Transfer-Encoding: chunked`.
  ## Write chunks with `writeChunk` and end the response with `finish`.
  if request.responded or request.upgraded:
    request.server.log(
      InfoLevel,
      "Starting stream on a request that has already received a response"
    )
    return ResponseStream(closed: true)

  var closeConnection = request.httpVersion == Http10
  if request.reqClose:
    closeConnection = true
  elif request.reqKeepAlive:
    closeConnection = false

  # Strip caller Content-Length / Transfer-Encoding to keep chunked framing
  # RFC 9112 compliant while scanning Connection and Date in one pass.
  var
    cleanedHeaders: HttpHeaders
    respClose, hasDate: bool
  for (k, v) in headers:
    if cmpIgnoreCase(k, "Content-Length") == 0 or
      cmpIgnoreCase(k, "Transfer-Encoding") == 0:
      continue
    if cmpIgnoreCase(k, "Connection") == 0:
      if not respClose and valueContainsToken(v, "close"):
        respClose = true
    elif cmpIgnoreCase(k, "Date") == 0:
      hasDate = true
    cleanedHeaders.add((k, v))

  if not closeConnection and respClose:
    closeConnection = true

  if closeConnection:
    cleanedHeaders["Connection"] = "close"
  elif request.httpVersion == Http10:
    cleanedHeaders["Connection"] = "keep-alive"

  if not hasDate and statusCode >= 200 and statusCode < 500:
    cleanedHeaders["Date"] = httpDate()

  cleanedHeaders["Transfer-Encoding"] = "chunked"

  let isHead = request.httpMethod == "HEAD"
  request.responded = true
  request.streaming = true

  result = ResponseStream(
    server: request.server,
    clientSocket: request.clientSocket,
    clientId: request.clientId,
    reactorIdx: request.reactorIdx,
    request: request,
    inlineDataEntry: request.inlineDataEntry,
    inlineNeedsClose: request.inlineNeedsClose,
    closeConnection: closeConnection,
    isHead: isHead,
    closed: false
  )

  var encoded = OutgoingBuffer()
  encoded.clientSocket = request.clientSocket
  encoded.clientId = request.clientId
  encoded.isStreamContinuation = true
  encoded.buffer1 = encodeResponse(statusCode, cleanedHeaders, "")
  result.dispatchStreamBuffer(move encoded)

proc writeChunk*(
  stream: var ResponseStream,
  data: sink string
) {.raises: [], gcsafe.} =
  ## Encodes `data` as a single HTTP/1.1 chunk and queues it to the owning
  ## reactor. No-op when `data` is empty, the stream is closed, or the request
  ## method is `HEAD`.
  if stream.closed or stream.isHead or data.len == 0:
    return

  var encoded = OutgoingBuffer()
  encoded.clientSocket = stream.clientSocket
  encoded.clientId = stream.clientId
  encoded.isStreamContinuation = true
  let hexLen = toHexWithoutLeadingZeroes(data.len)
  if data.len < 32 * 1024:
    var buf = newStringOfCap(hexLen.len + 2 + data.len + 2)
    buf.add(hexLen)
    buf.add("\r\n")
    buf.add(data)
    buf.add("\r\n")
    encoded.buffer1 = move buf
  else:
    var head = newStringOfCap(hexLen.len + 2)
    head.add(hexLen)
    head.add("\r\n")
    encoded.buffer1 = move head
    var body = move data
    body.add("\r\n")
    encoded.buffer2 = move body
  stream.dispatchStreamBuffer(move encoded)

proc finish*(stream: var ResponseStream) {.raises: [], gcsafe.} =
  ## Terminates the chunked stream (idempotent), releases the in-flight request
  ## slot on the owning reactor, and closes or resumes keep-alive as negotiated.
  if stream.closed:
    return
  stream.closed = true
  if stream.request != nil:
    stream.request.streaming = false

  var encoded = OutgoingBuffer()
  encoded.clientSocket = stream.clientSocket
  encoded.clientId = stream.clientId
  encoded.closeConnection = stream.closeConnection
  if not stream.isHead:
    encoded.buffer1 = "0\r\n\r\n"
  stream.dispatchStreamBuffer(move encoded)

const hostChars = {
  'a'..'z', 'A'..'Z', '0'..'9', '-', '.', '_', '~', '!', '$', '&', '\'',
  '(', ')', '*', '+', ',', ';', '=', '%'
}

proc validIpv4Suffix(v: string, start, stop: int): bool {.raises: [].} =
  var
    i = start
    octets = 0
  while i < stop:
    if octets >= 4:
      return false
    let octetStart = i
    var val = 0
    while i < stop and v[i] in {'0'..'9'}:
      val = val * 10 + (ord(v[i]) - ord('0'))
      if val > 255:
        return false
      inc i
    let digits = i - octetStart
    if digits == 0 or digits > 3 or (digits > 1 and v[octetStart] == '0'):
      return false
    inc octets
    if i < stop:
      if v[i] != '.' or i + 1 == stop:
        return false
      inc i
  octets == 4

proc validIpv6Literal(v: string, start, stop: int): bool {.raises: [].} =
  if stop - start < 2:
    return false
  var
    i = start
    groups = 0
    compressed = false
    hasColon = false
  if v[i] == ':':
    if i + 1 >= stop or v[i + 1] != ':':
      return false
    compressed = true
    hasColon = true
    i += 2
    if i == stop:
      return true
  while i < stop:
    let segStart = i
    var
      hexLen = 0
      hasDot = false
    while i < stop and v[i] != ':':
      if v[i] == '.':
        hasDot = true
        break
      if v[i] notin {'0'..'9', 'a'..'f', 'A'..'F'}:
        return false
      inc hexLen
      inc i
    if hasDot:
      if not validIpv4Suffix(v, segStart, stop):
        return false
      groups += 2
      i = stop
      break
    if hexLen == 0 or hexLen > 4:
      return false
    inc groups
    if i == stop:
      break
    hasColon = true
    inc i
    if i == stop:
      return false
    if v[i] == ':':
      if compressed:
        return false
      compressed = true
      inc i
      if i == stop:
        break
      if v[i] == ':':
        return false
  if not hasColon:
    return false
  if compressed: groups < 8 else: groups == 8

proc validHost(v: string): bool {.raises: [].} =
  ## RFC 3986 3.2.2: uri-host is a reg-name, an IPv4address or an IP-literal,
  ## followed by an optional `:port`. The comma is a legal sub-delim inside a
  ## reg-name; a space is not, which is why `Host: a, b` is two values and
  ## `Host: a,b` is one host.
  if v.len == 0:
    return false
  var hostEnd = v.len
  if v[0] == '[': # IP-literal
    let closing = find(v, ']')
    if closing < 0 or not validIpv6Literal(v, 1, closing):
      return false
    hostEnd = closing + 1
  else:
    var colon = -1
    for i in 0 ..< v.len:
      if v[i] == ':':
        if colon >= 0:
          return false # A reg-name carries no colon, and a port comes once
        colon = i
      elif v[i] notin hostChars:
        return false
    if colon == 0:
      return false # Empty host
    if colon > 0:
      hostEnd = colon
  if hostEnd < v.len: # `:port`, 1..5 DIGIT in 0..65535
    if v[hostEnd] != ':':
      return false
    let
      portStart = hostEnd + 1
      portLen = v.len - portStart
    if portLen == 0 or portLen > 5:
      return false
    var port = 0
    for i in portStart ..< v.len:
      if v[i] notin {'0'..'9'}:
        return false
      port = port * 10 + (ord(v[i]) - ord('0'))
    if port > 65535:
      return false
  true

proc rejectHttp(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  statusCode: int
): bool {.raises: [], gcsafe.} =
  ## Answers with statusCode and a `Connection: close`, for a request that is
  ## rejected before or instead of reaching a handler: a request the parser
  ## refuses (400) and a transfer the server has no room for (503). Further
  ## bytes on the connection are discarded. Returns false: the connection is
  ## closed by the select loop once the response has been sent.
  var headers: HttpHeaders
  headers["Content-Length"] = "0"
  headers["Connection"] = "close"
  # RFC 9110 6.6.1: the response carries Date too, so a rejected request is
  # answered by a cacheable-looking message rather than a bare line.
  headers["Date"] = httpDate()

  var encodedResponse = OutgoingBuffer()
  encodedResponse.clientSocket = clientSocket
  encodedResponse.clientId = dataEntry.clientId
  encodedResponse.closeConnection = true
  encodedResponse.buffer1 = encodeResponse(statusCode, headers, "")

  dataEntry.httpRejected = true
  dataEntry.requestState = IncomingRequestState()
  dataEntry.bytesReceived = 0
  dataEntry.phaseStartedAt = 0
  reactor.releaseRecvBuf(dataEntry)

  reactor.enqueueResponse(move encodedResponse)

proc upgradeToWebSocket*(
  request: Request
): WebSocket {.raises: [QummyError], gcsafe.} =
  ## Upgrades the request to a WebSocket connection. You can immediately start
  ## calling send().
  ## Future updates for this WebSocket will be calls to the websocketHandler
  ## provided to `newServer`. The first event will be onOpen.
  ## Note: if the client disconnects before receiving this upgrade response,
  ## no onOpen event will be received.
  if request.httpMethod != "GET":
    raise newException(
      BadRequestError,
      "Invalid request to upgrade, method must be GET"
    )

  if request.httpVersion != Http11:
    raise newException(
      BadRequestError,
      "Invalid request to upgrade, HTTP/1.1 is required"
    )

  if not request.headers.headerContainsToken("Connection", "Upgrade"):
    raise newException(
      BadRequestError,
      "Invalid request to upgrade, missing 'Connection: upgrade' header"
    )

  if not request.headers.headerContainsToken("Upgrade", "websocket"):
    raise newException(
      BadRequestError,
      "Invalid request to upgrade, missing 'Upgrade: websocket' header"
    )

  let websocketKey = request.headers["Sec-WebSocket-Key"]
  if websocketKey.len != 24:
    raise newException(
      BadRequestError,
      "Invalid request to upgrade, invalid Sec-WebSocket-Key header"
    )
  var decodedKey: string
  try:
    decodedKey = base64.decode(websocketKey)
  except ValueError:
    raise newException(
      BadRequestError,
      "Invalid request to upgrade, invalid Sec-WebSocket-Key header"
    )
  if decodedKey.len != 16:
    raise newException(
      BadRequestError,
      "Invalid request to upgrade, Sec-WebSocket-Key must decode to 16 bytes"
    )

  let websocketVersion = request.headers["Sec-WebSocket-Version"]
  if websocketVersion != "13":
    raise newException(
      WebSocketVersionError,
      "Unsupported Sec-WebSocket-Version: " & websocketVersion
    )

  # Looks good to upgrade

  result = WebSocket(
    server: request.server,
    clientSocket: request.clientSocket,
    clientId: request.clientId,
    reactorIdx: request.reactorIdx
  )

  # Track the connection by identity from this moment: the handler may call
  # `send()` before the 101 has even gone out, so the entry cannot wait for the
  # select loop to process the upgrade response. Teardown removes it.
  let reactor = request.server.owningReactor(request.reactorIdx)
  withLock reactor.sendQueueLock:
    reactor.activeWebSockets.incl(result)
    reactor.activeWebSocketsLen.store(reactor.activeWebSockets.len, moRelease)

  let hash = sha1(websocketKey & "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")

  var headers: HttpHeaders
  headers["Connection"] = "Upgrade"
  headers["Upgrade"] = "websocket"
  headers["Sec-WebSocket-Accept"] = base64.encode(hash)

  request.respond(101, headers)

proc dropQueuedEvents(
  server: Server,
  websocket: WebSocket
) {.raises: [].} =
  ## Deletes whatever is left of one connection's queued events and returns
  ## their payload bytes to the total. `websocketQueuesLock` must be held.
  let bytes = server.queuedEventBytes.getOrDefault(websocket)
  if bytes > 0:
    server.retainedEventBytes = max(server.retainedEventBytes - bytes, 0)
  server.queuedEventBytes.del(websocket)
  server.websocketQueues.del(websocket)
  server.websocketClaimed.del(websocket)
  server.websocketsAwaitingDispatch.del(websocket)
  server.awaitingDispatchPending.store(
    server.websocketsAwaitingDispatch.len, moRelaxed
  )
  server.websocketGoneSince.del(websocket)

proc subtractQueuedEventBytes(
  server: Server,
  websocket: WebSocket,
  bytes: int
) {.raises: [].} =
  ## One event left the queue for a handler. `websocketQueuesLock` must be
  ## held, and `bytes` is what was counted when it was queued.
  if bytes <= 0:
    return
  let left = server.queuedEventBytes.getOrDefault(websocket) - bytes
  if left > 0:
    server.queuedEventBytes[websocket] = left
  else:
    server.queuedEventBytes.del(websocket)
  server.retainedEventBytes = max(server.retainedEventBytes - bytes, 0)

proc countDroppedEventBytes(
  server: Server,
  bytes: int,
  reason: string
) {.raises: [].} =
  ## Counts event bytes dropped instead of delivered and logs at most one line
  ## per interval, so a peer that keeps sending cannot fill the log.
  if bytes <= 0:
    return
  let total = server.eventBytesDropped.fetchAdd(bytes, moRelaxed) + bytes
  let now = getMonoTime().ticks
  if shouldLogRateLimited(server.lastEventDropLogAt, now):
    server.log(
      DebugLevel,
      "Dropped WebSocket events, ", reason, " (", $total,
      " bytes dropped so far)"
    )

proc executeHttpRequest(server: Server, request: Request) {.raises: [], gcsafe.} =
  ## Runs the HTTP request handler with Qummy's standard error-to-status mapping
  ## (426 / 400 / 500) and unresponded-handler guard. Shared by worker threads
  ## and the opt-in inline fast path so both paths behave identically.
  try:
    server.handler(request)
  except WebSocketVersionError:
    # RFC 6455 4.2.2: name the version we speak instead of a 500. A
    # deliberate rejection is not a server error, so no stack trace.
    if not request.responded and not request.upgraded:
      var headers: HttpHeaders
      headers["Sec-WebSocket-Version"] = "13"
      headers["Connection"] = "close"
      request.respond(426, headers)
  except BadRequestError:
    # A request the library refused as malformed, answered 400 for the same
    # reason: no stack trace for a client's mistake. Nothing more is read
    # from it, so the connection closes with the response.
    if not request.responded and not request.upgraded:
      var headers: HttpHeaders
      headers["Connection"] = "close"
      request.respond(400, headers)
  except Exception as e:
    # A Defect from a caller's handler is caught here on purpose: a bug in
    # one handler answers 500 for that request instead of killing the
    # thread and every connection it serves. This is why the 500 is
    # kept for Defects as well as CatchableError.
    server.log(
      ErrorLevel,
      "Handler exception: " & e.msg & " " & e.getStackTrace()
    )
    if not request.responded and not request.upgraded:
      request.respond(500)
  if request.streaming:
    # A handler called `startStream()` and returned (or raised) without calling
    # `finish()`. Terminate the stream and close so `requestCounter` never leaks.
    var fallback = ResponseStream(
      server: request.server,
      clientSocket: request.clientSocket,
      clientId: request.clientId,
      reactorIdx: request.reactorIdx,
      request: request,
      inlineDataEntry: request.inlineDataEntry,
      inlineNeedsClose: request.inlineNeedsClose,
      closeConnection: true,
      isHead: request.httpMethod == "HEAD",
      closed: false
    )
    fallback.finish()
  elif not request.responded and not request.upgraded:
    # A handler that returns without responding would otherwise leave
    # `requestCounter` incremented forever, bypassing `idleTimeout` and
    # holding `close()` until `shutdownDrainTimeout`.
    server.log(ErrorLevel, "Handler returned without responding")
    var headers: HttpHeaders
    headers["Connection"] = "close"
    request.respond(500, headers)

proc workerProc(server: Server) {.raises: [].} =
  # The worker threads run the task queue here
  let server = server
  defer:
    discard server.exitedWorkers.fetchAdd(1, moRelease)

  proc runTask(task: WorkerTask): Request =
    if task.request != nil:
      server.executeHttpRequest(task.request)
      {.gcsafe.}:
        `=destroy`(task.request[])
      return task.request
    else: # WebSocket
      withLock server.websocketQueuesLock:
        if server.websocketClaimed.getOrDefault(task.websocket, true):
          # If this websocket has been claimed or if it is not present in
          # the table (which indicates it has been closed), skip this task
          return
        # Claim this websocket
        server.websocketClaimed[task.websocket] = true

      while true: # Process the entire websocket queue
        var update: Option[WebSocketUpdate]
        withLock server.websocketQueuesLock:
          try:
            if server.websocketQueues[task.websocket].len > 0:
              update = some(server.websocketQueues[task.websocket].popFirst())
              server.subtractQueuedEventBytes(
                task.websocket,
                update.get.countedBytes
              )
              if update.get.event == CloseEvent:
                server.dropQueuedEvents(task.websocket)
            else:
              server.websocketClaimed[task.websocket] = false
          except KeyError:
            # The connection left these tables under this lock between the
            # queue lookup and the claim (a teardown runs in the select loop),
            # so there is no queue left to deliver from and nothing to claim.
            discard

        if not update.isSome:
          break

        try:
          server.websocketHandler(
            task.websocket,
            update.get.event,
            move update.get.message
          )
        except Exception as e:
          # Same as the request handler: a Defect in a caller's handler must
          # not take the worker down with it.
          server.log(
            ErrorLevel,
            "WebSocket exception: " & e.msg & " " & e.getStackTrace()
          )

        if update.get.event == CloseEvent:
          break

  when defined(qummyCheck22398):
    var loggedExceptionLeak: bool

  var finishedRequest: Request = nil
  while true:
    acquire(server.taskQueueLock)
    if finishedRequest != nil:
      if server.requestPoolLen < server.requestPool.len:
        server.requestPool[server.requestPoolLen] = finishedRequest
        inc server.requestPoolLen
        finishedRequest = nil

    while server.taskQueue.len == 0 and not server.destroyCalled:
      if finishedRequest != nil:
        release(server.taskQueueLock)
        deallocShared(finishedRequest)
        finishedRequest = nil
        acquire(server.taskQueueLock)
        continue
      inc server.waitingWorkers
      wait(server.taskQueueCond, server.taskQueueLock)
      dec server.waitingWorkers

    if server.destroyCalled:
      release(server.taskQueueLock)
      if finishedRequest != nil:
        deallocShared(finishedRequest)
      return

    let task = server.taskQueue.popFirst()
    server.queuedTasks.store(server.taskQueue.len, moRelaxed)
    release(server.taskQueueLock)

    if finishedRequest != nil:
      deallocShared(finishedRequest)
      finishedRequest = nil

    discard server.busyWorkers.fetchAdd(1, moRelaxed)
    finishedRequest = runTask(task)
    discard server.busyWorkers.fetchSub(1, moRelaxed)

    when defined(qummyCheck22398):
      # https://github.com/nim-lang/Nim/issues/22398
      if not loggedExceptionLeak and getCurrentExceptionMsg() != "":
        echo "Detected leaked exception: ", getCurrentExceptionMsg()
        loggedExceptionLeak = true

proc postTask(server: Server, task: WorkerTask): bool {.raises: [].} =
  ## Queues a task for a worker thread. Returns false, and queues nothing, when
  ## the queue already holds `maxQueuedTasks`, so the caller can answer 503
  ## instead of growing the queue: 5,000 queued requests held 94MB.
  var shouldSignal = false
  withLock server.taskQueueLock:
    result = server.maxQueuedTasks <= 0 or
      server.taskQueue.len < server.maxQueuedTasks
    if result:
      server.taskQueue.addLast(task)
      server.queuedTasks.store(server.taskQueue.len, moRelaxed)
      shouldSignal = server.waitingWorkers > 0
  if shouldSignal:
    signal(server.taskQueueCond)

proc rejectForCapacity(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  counter: var Atomic[int],
  reason: string
) {.raises: [], gcsafe.} =
  ## Answers 503 and counts the rejection. The log line is rate limited to one
  ## per `rejectionLogInterval`, so a client that retries in a loop cannot fill
  ## the log; the running total is in the line that does get written.
  let server = reactor.server
  let count = counter.fetchAdd(1, moRelaxed) + 1
  let now = getMonoTime().ticks
  if shouldLogRateLimited(server.lastRejectedLogAt, now):
    server.log(
      DebugLevel,
      "Answered 503, ", reason, " (", $count, " rejected so far)"
    )
  discard reactor.rejectHttp(clientSocket, dataEntry, 503)

proc postWebSocketUpdate(
  websocket: WebSocket,
  update: sink WebSocketUpdate
) {.raises: [].} =
  if websocket.server.websocketHandler == nil:
    websocket.server.log(DebugLevel, "WebSocket event but no WebSocket handler")
    return

  var
    needsTask: bool
    overCap: bool
    overCapDroppedBytes: int

  withLock websocket.server.websocketQueuesLock:
    if websocket notin websocket.server.websocketQueues:
      return

    let bytes = update.countedBytes
    if bytes > 0 and websocket.server.maxQueuedEventBytes > 0 and
      websocket.server.queuedEventBytes.getOrDefault(websocket) + bytes >
        websocket.server.maxQueuedEventBytes:
      # This connection does not get a worker, so its events are not going to
      # leave the queue by themselves, and the peer keeps sending. Holding all
      # of it is what grew the server to 160 MB and kept it there. The events
      # are dropped and the connection is closed with a close frame instead;
      # the terminal Error/Close then has nowhere to go, which is the same
      # trade `maxAwaitingDispatch` already makes.
      overCap = true
      overCapDroppedBytes =
        websocket.server.queuedEventBytes.getOrDefault(websocket) + bytes
      websocket.server.dropQueuedEvents(websocket)
      update = WebSocketUpdate()
    else:
      try:
        websocket.server.websocketQueues[websocket].addLast(move update)
        if bytes > 0:
          websocket.server.queuedEventBytes[websocket] =
            websocket.server.queuedEventBytes.getOrDefault(websocket) + bytes
          websocket.server.retainedEventBytes += bytes
        if not websocket.server.websocketClaimed[websocket]:
          needsTask = true
      except KeyError:
        # The connection left the tables between the check above and this add
        # (a teardown under the same lock). Its events are already dropped.
        discard

  if overCap:
    websocket.server.countDroppedEventBytes(
      overCapDroppedBytes,
      "inbound events past maxQueuedEventBytes " &
        $websocket.server.maxQueuedEventBytes
    )
    # Counted like the send-queue close: the connection is dropped because its
    # peer kept sending into a queue no worker can drain. The byte total above
    # is the log line; one per connection here would be noise.
    discard websocket.server.slowConsumerCloses.fetchAdd(1, moRelaxed)
    discard websocket.enqueueClose(webSocketOverloadedCloseCode)
    return

  if needsTask:
    if websocket.server.postTask(WorkerTask(websocket: websocket)):
      return
    # The task queue is at its bound. A WebSocket has no HTTP response to
    # answer, so it is closed with a close frame instead of holding events that
    # cannot be dispatched; 503 is for HTTP.
    #
    # The entry in `websocketQueues` is deliberately kept: a worker still has
    # to deliver the terminal Error/Close for this connection, and deleting the
    # entry here is why onClose never fired for a queue-full close (stability
    # row 8). The update stays in that connection's queue, and the select loop
    # retries the dispatch, so it is delivered as soon as a worker slot frees.
    # Past `maxAwaitingDispatch` the connection is forgotten instead, so a task
    # queue that stays full under churn cannot retain one entry per dead socket
    # forever: bounded memory wins over an onClose nobody will see.
    var
      retained: bool
      droppedBytes: int
    withLock websocket.server.websocketQueuesLock:
      if websocket in websocket.server.websocketsAwaitingDispatch or
        websocket.server.websocketsAwaitingDispatch.len <
          websocket.server.maxAwaitingDispatch:
        retained = true
        if websocket notin websocket.server.websocketsAwaitingDispatch:
          websocket.server.websocketsAwaitingDispatch[websocket] = epochTime()
          websocket.server.awaitingDispatchPending.store(
            websocket.server.websocketsAwaitingDispatch.len, moRelaxed
          )
      else:
        droppedBytes = websocket.server.queuedEventBytes.getOrDefault(websocket)
        websocket.server.dropQueuedEvents(websocket)

    if not retained:
      let count = websocket.server.websocketsDropped.fetchAdd(1, moRelaxed) + 1
      let now = getMonoTime().ticks
      if shouldLogRateLimited(websocket.server.lastDroppedLogAt, now):
        websocket.server.log(
          DebugLevel,
          "Dropped WebSocket events, too many awaiting dispatch (", $count,
          " dropped so far)"
        )
      websocket.server.countDroppedEventBytes(
        droppedBytes,
        "too many awaiting dispatch"
      )

    var firstClose: bool
    let reactor = websocket.server.owningReactor(websocket.reactorIdx)
    withLock reactor.sendQueueLock:
      firstClose = websocket notin reactor.closingWebSockets

    if firstClose:
      let count = websocket.server.rejectedTasks.fetchAdd(1, moRelaxed) + 1
      let now = getMonoTime().ticks
      if shouldLogRateLimited(websocket.server.lastRejectedLogAt, now):
        websocket.server.log(
          DebugLevel,
          "Closed WebSocket, task queue full (", $count,
          " tasks rejected so far)"
        )
      discard websocket.enqueueClose(webSocketOverloadedCloseCode)

proc noteCloseQueued(
  reactor: Reactor,
  dataEntry: DataEntry
) {.raises: [], gcsafe.} =
  ## A Close frame just moved into the connection's outgoing buffers. The dance
  ## is counted from here, not from when the frame is written: behind a peer
  ## that never reads, the last byte is never written, and the select loop must
  ## still keep waking to enforce `webSocketCloseDeadline`. Counted once per
  ## connection; the teardown decrements it.
  dataEntry.closeFrameQueuedAt = epochTime()
  if not dataEntry.closeDanceCounted:
    dataEntry.closeDanceCounted = true
    inc reactor.closeDancesPending

proc validCloseCode(code: int): bool {.inline, raises: [].} =
  ## RFC 6455 7.4.1: status codes valid on the wire.
  (code >= 1000 and code <= 1003) or
    (code >= 1007 and code <= 1014) or
    (code >= 3000 and code <= 4999)

proc sendCloseFrame(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  closeConnection: bool,
  code = 0
) {.raises: [IOSelectorsException], gcsafe.} =
  var outgoingBuffer = closeFrame(clientSocket, dataEntry.clientId, code)
  outgoingBuffer.closeConnection = closeConnection
  dataEntry.outgoingBuffers.addLast(move outgoingBuffer)
  reactor.noteCloseQueued(dataEntry)
  reactor.setSocketEvents(clientSocket, dataEntry, readableEvents(reactor, dataEntry) + {Write})

proc afterRecvWebSocket(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry
): bool {.raises: [IOSelectorsException], gcsafe.} =
  let server = reactor.server
  if dataEntry.closeFrameSentAt > 0 and
    epochTime() - dataEntry.closeFrameSentAt > webSocketCloseDeadline:
    # The Close frame dance didn't work out, just close the connection.
    # sweepTimeouts enforces the same deadline for a peer that sends nothing.
    return true

  # Try to parse entire frames out of the receive buffer
  while true:
    if dataEntry.bytesReceived < 2:
      return false # Need to receive more bytes

    let
      b0 = dataEntry.recvBuf[0].uint8
      b1 = dataEntry.recvBuf[1].uint8
      fin = (b0 and 0b10000000) != 0
      rsv1 = b0 and 0b01000000
      rsv2 = b0 and 0b00100000
      rsv3 = b0 and 0b00010000
      opcode = b0 and 0b00001111

    if rsv1 != 0 or rsv2 != 0 or rsv3 != 0:
      return true # Per spec this must fail, close the connection

    # Masking bit should be set
    if (b1 and 0b10000000) == 0:
      return true # Per spec, close the connection

    if opcode notin {0x0'u8, 0x1, 0x2, 0x8, 0x9, 0xA}:
      server.log(DebugLevel, "Dropped WebSocket, reserved opcode")
      return true # RFC 6455 5.2: reject reserved/unknown opcodes immediately

    if opcode == 0 and dataEntry.frameState.opcode == 0:
      # Per spec, the first frame must have an opcode > 0
      return true # Close the connection

    if dataEntry.frameState.opcode != 0 and opcode != 0 and
      opcode notin [0x8.uint8, 0x9, 0xA]:
      # Per spec, if we have buffered fragments the opcode must be 0. A control
      # frame is exempt (RFC 6455 5.4): it may land between fragments and is
      # processed there instead of ending the message.
      return true # Close the connection

    var pos = 2

    var payloadLen = (b1 and 0b01111111).int
    if payloadLen <= 125:
      discard
    elif payloadLen == 126:
      if dataEntry.bytesReceived < 4:
        return false # Need to receive more bytes
      var l: uint16
      copyMem(l.addr, dataEntry.recvBuf[pos].addr, 2)
      payloadLen = nativesockets.htons(l).int
      pos += 2
    else:
      if dataEntry.bytesReceived < 10:
        return false # Need to receive more bytes
      # RFC 6455 5.2: all 8 bytes are the length, big-endian. Reading only the
      # low 32 bits let the rest of the declared payload be served as frames of
      # its own (CVE-2026-27889, CVE-2026-43678), so bit 63 and the cap are
      # both checked here, before the frame can move the buffer or grow it.
      var l: uint64
      for i in 0 ..< 8:
        l = (l shl 8) or dataEntry.recvBuf[pos + i].uint8.uint64
      pos += 8
      if (l and 0x8000_0000_0000_0000'u64) != 0 or
        l > server.maxMessageLen.uint64:
        server.log(DebugLevel, "Dropped WebSocket, message too long")
        return true # Length is illegal or past the cap, close the connection
      payloadLen = l.int

    let isControlFrame = opcode in [0x8.uint8, 0x9, 0xA]
    if isControlFrame and not fin:
      # Per spec, control frames must not be fragmented
      return true # Close the connection
    if payloadLen > 125 and isControlFrame:
      # Per spec, control frames are only allowed payloads up to 125 bytes
      return true # Close the connection

    if not isControlFrame and
      (dataEntry.frameState.frameLen > server.maxMessageLen or
        payloadLen > server.maxMessageLen - dataEntry.frameState.frameLen):
      server.log(DebugLevel, "Dropped WebSocket, message too long")
      return true # Message is too large, close the connection

    if dataEntry.bytesReceived < pos + 4:
      return false # Need to receive more bytes

    var mask: array[4, uint8]
    copyMem(mask.addr, dataEntry.recvBuf[pos].addr, 4)

    pos += 4

    if dataEntry.bytesReceived - pos < payloadLen:
      return false # Need to receive more bytes

    # Unmask the payload
    if payloadLen > 0:
      unmaskPayload(dataEntry.recvBuf.toOpenArray(pos, pos + payloadLen - 1), mask)

    if isControlFrame:
      # RFC 6455 5.4: a control frame is processed where it lands. Its payload
      # never joins the fragmented message, and it leaves the fragment state
      # untouched, so a Ping between fragments neither ends nor corrupts the
      # message being assembled.
      var message: Message
      if payloadLen > 0:
        message.data = dataEntry.recvBuf[pos ..< pos + payloadLen]

      # Remove this frame from the receive buffer
      let controlFrameLen = pos + payloadLen
      if dataEntry.bytesReceived == controlFrameLen:
        dataEntry.bytesReceived = 0
      else:
        moveMem(
          dataEntry.recvBuf[0].addr,
          dataEntry.recvBuf[controlFrameLen].addr,
          dataEntry.bytesReceived - controlFrameLen
        )
        dataEntry.bytesReceived -= controlFrameLen

      if opcode == 0x8: # Close
        # If we already queued a close, just close the connection
        if dataEntry.closeFrameQueuedAt > 0:
          return true # Close the connection
        # RFC 6455 5.5.1, 7.4.1, 8.1: validate Close payload length, wire
        # status code, and UTF-8 reason text before replying and closing.
        var replyCode = 0
        if payloadLen == 1:
          replyCode = 1002
        elif payloadLen >= 2:
          let code =
            (message.data[0].uint8.int shl 8) or message.data[1].uint8.int
          if not validCloseCode(code):
            replyCode = 1002
          elif payloadLen > 2 and not validUtf8(message.data[2 .. ^1]):
            replyCode = 1007
          else:
            replyCode = code
        reactor.sendCloseFrame(clientSocket, dataEntry, true, replyCode)
        return false

      # Ping and Pong reach the handler as their own message. The library does
      # not answer a Ping on its own: the application sends the Pong (RFC 6455
      # 5.5.2), and auto-answering would send a second one.
      message.kind = if opcode == 0x9: Ping else: Pong
      let websocket = WebSocket(
        server: server,
        clientSocket: clientSocket,
        clientId: dataEntry.clientId,
        reactorIdx: reactor.id
      )
      websocket.postWebSocketUpdate(WebSocketUpdate(
        event: MessageEvent,
        message: move message,
        countedBytes: payloadLen
      ))
      continue

    if dataEntry.frameState.opcode == 0:
      # This is the first fragment
      dataEntry.frameState.opcode = opcode

    # Make room in the message buffer for this fragment
    let newFrameLen = dataEntry.frameState.frameLen + payloadLen
    if dataEntry.frameState.buffer.len < newFrameLen:
      let newBufferLen = max(dataEntry.frameState.buffer.len * 2, newFrameLen)
      dataEntry.frameState.buffer.setLen(newBufferLen)

    if payloadLen > 0:
      # Copy the fragment into the message buffer
      copyMem(
        dataEntry.frameState.buffer[dataEntry.frameState.frameLen].addr,
        dataEntry.recvBuf[pos].addr,
        payloadLen
      )
      dataEntry.frameState.frameLen += payloadLen

    # Remove this frame from the receive buffer
    let frameLen = pos + payloadLen
    if dataEntry.bytesReceived == frameLen:
      dataEntry.bytesReceived = 0
    else:
      moveMem( # overlap-shift-guard
        dataEntry.recvBuf[0].addr,
        dataEntry.recvBuf[frameLen].addr,
        dataEntry.bytesReceived - frameLen
      )
      dataEntry.bytesReceived -= frameLen

    if fin:
      let frameOpcode = dataEntry.frameState.opcode

      # We have a full message

      var message: Message
      message.data = move dataEntry.frameState.buffer
      message.data.setLen(dataEntry.frameState.frameLen)

      dataEntry.frameState = IncomingFrameState()

      case frameOpcode:
      of 0x1: # Text
        # RFC 6455 8.1: a Text message must be valid UTF-8. The check is here,
        # on the assembled message: a multi-byte character may straddle a
        # fragment boundary, so per-fragment validation would reject text that
        # is legal on the wire. Invalid text is closed with 1007 (5.5.1) and
        # never reaches the handler.
        if not validUtf8(message.data):
          server.log(DebugLevel, "Dropped WebSocket, invalid UTF-8 in text")
          reactor.sendCloseFrame(clientSocket, dataEntry, true, 1007)
          continue
        message.kind = TextMessage
      of 0x2: # Binary
        message.kind = BinaryMessage
      else:
        # Control frames are handled above, and 0x0 is never the first
        # fragment's opcode, so nothing else can reach a completed message.
        server.log(DebugLevel, "Dropped WebSocket, received invalid opcode")
        return true # Invalid opcode, close the connection

      let
        messageBytes = message.data.len
        websocket = WebSocket(
          server: server,
          clientSocket: clientSocket,
          clientId: dataEntry.clientId,
          reactorIdx: reactor.id
        )
        update = WebSocketUpdate(
          event: MessageEvent,
          message: move message,
          countedBytes: messageBytes
        )
      websocket.postWebSocketUpdate(update)

proc afterRecvWebSocket(
  server: Server,
  clientSocket: SocketHandle,
  dataEntry: DataEntry
): bool {.raises: [IOSelectorsException].} =
  ## Direct-test overload used by `tests/fuzz_recv.nim`.
  server.reactors[0].afterRecvWebSocket(clientSocket, dataEntry)

proc liveWebSocket(reactor: Reactor, websocket: WebSocket): bool {.raises: [], gcsafe.} =
  ## True when this exact connection (descriptor and clientId) is still
  ## registered on this reactor. Owning reactor loop only.
  if websocket.clientSocket notin reactor.clientSockets:
    return false
  try:
    let dataEntry = reactor.selector.getData(websocket.clientSocket)
    dataEntry.clientId == websocket.clientId
  except IOSelectorsException:
    false

proc forgetAwaitingDispatch(server: Server, websocket: WebSocket) {.raises: [].} =
  ## Drops a retained WebSocket and whatever is left of its event queue. Its
  ## socket is gone or its events have waited past the retry deadline, so no
  ## worker can deliver them: keeping them is memory nobody will read. Counted
  ## and logged because a vanished onClose is a behaviour change, not housework.
  var
    dropped = false
    droppedBytes: int
  withLock server.websocketQueuesLock:
    if websocket in server.websocketsAwaitingDispatch:
      dropped = true
    droppedBytes = server.queuedEventBytes.getOrDefault(websocket)
    server.dropQueuedEvents(websocket)
  if dropped:
    server.countDroppedEventBytes(droppedBytes, "awaiting dispatch retry deadline")
    let count = server.websocketsDropped.fetchAdd(1, moRelaxed) + 1
    let now = getMonoTime().ticks
    if shouldLogRateLimited(server.lastDroppedLogAt, now):
      server.log(
        DebugLevel,
        "Dropped WebSocket events, too many awaiting dispatch (", $count,
        " dropped so far)"
      )

proc releaseGoneWebSocketQueues(reactor: Reactor) {.raises: [], gcsafe.} =
  ## Releases the queued events of connections owned by this reactor that are
  ## gone once no worker is going to drain them, even when every worker stays
  ## blocked. Runs in the owning reactor loop, after teardown has stamped them.
  if reactor.goneEventQueuesPending == 0:
    return
  let server = reactor.server
  var pending = 0
  var gone: seq[WebSocket]
  let now = epochTime()
  withLock server.websocketQueuesLock:
    for websocket, goneSince in server.websocketGoneSince.mpairs:
      if websocket.reactorIdx != reactor.id:
        continue
      if now - goneSince > webSocketGoneEventRetention:
        gone.add websocket
      else:
        inc pending
  for websocket in gone:
    if reactor.liveWebSocket(websocket):
      # The descriptor was reused by a new connection: this stamp is stale.
      withLock server.websocketQueuesLock:
        server.websocketGoneSince.del(websocket)
      continue
    var droppedBytes: int
    withLock server.websocketQueuesLock:
      droppedBytes = server.queuedEventBytes.getOrDefault(websocket)
      server.dropQueuedEvents(websocket)
    server.countDroppedEventBytes(droppedBytes, "connection gone")
  reactor.goneEventQueuesPending = pending

proc dispatchPendingWebSockets(reactor: Reactor) {.raises: [], gcsafe.} =
  ## Retries the WebSocket events (for connections owned by this reactor) whose
  ## worker task could not be posted because the task queue was full.
  let server = reactor.server
  if server.awaitingDispatchPending.load(moRelaxed) == 0:
    return
  var dispatchable: seq[WebSocket]
  withLock server.websocketQueuesLock:
    for websocket in server.websocketsAwaitingDispatch.keys:
      if websocket.reactorIdx == reactor.id:
        dispatchable.add websocket
  let now = epochTime()
  for websocket in dispatchable:
    var
      stillQueued: bool
      waitingSince: float64
    withLock server.websocketQueuesLock:
      # The Close may already have been delivered, which removes the entry.
      stillQueued = websocket in server.websocketQueues
      waitingSince = server.websocketsAwaitingDispatch.getOrDefault(websocket)
    if not stillQueued:
      withLock server.websocketQueuesLock:
        server.websocketsAwaitingDispatch.del(websocket)
        server.awaitingDispatchPending.store(
          server.websocketsAwaitingDispatch.len, moRelaxed
        )
    elif not reactor.liveWebSocket(websocket) and
      now - waitingSince > webSocketDispatchRetryDeadline:
      # The connection that these events belong to is gone and the retry window
      # closed: nothing will ever dispatch them, and a task queue that stays
      # full under churn would otherwise retain one dead entry per connection.
      server.forgetAwaitingDispatch(websocket)
    elif server.postTask(WorkerTask(websocket: websocket)):
      withLock server.websocketQueuesLock:
        server.websocketsAwaitingDispatch.del(websocket)
        server.awaitingDispatchPending.store(
          server.websocketsAwaitingDispatch.len, moRelaxed
        )

proc acquireRequest(reactor: Reactor): Request {.inline, raises: [], gcsafe.} =
  let server = reactor.server
  if reactor.ioRequestPool.len == 0 and not server.inlineHandler:
    withLock server.taskQueueLock:
      let take = min(server.requestPoolLen, 64)
      for _ in 0 ..< take:
        dec server.requestPoolLen
        reactor.ioRequestPool.add(server.requestPool[server.requestPoolLen])
  if reactor.ioRequestPool.len > 0:
    result = reactor.ioRequestPool[^1]
    reactor.ioRequestPool.setLen(reactor.ioRequestPool.len - 1)
    zeroMem(result, sizeof(RequestObj))
  else:
    result = cast[Request](allocShared0(sizeof(RequestObj)))

proc executeInlineRequest(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  request: Request
): bool {.raises: [], gcsafe.} =
  ## Runs a parsed HTTP request directly on the owning reactor thread,
  ## bypassing the task queue, response queue, and SelectEvent wakeup.
  discard reactor.server.totalRequests.fetchAdd(1, moRelaxed)
  var needsClose = false
  dataEntry.inInlineHandler = true
  request.inlineDataEntry = dataEntry
  request.inlineNeedsClose = addr needsClose
  reactor.server.executeHttpRequest(request)
  dataEntry.inInlineHandler = false
  request.inlineDataEntry = nil
  request.inlineNeedsClose = nil
  {.gcsafe.}:
    `=destroy`(request[])
  if reactor.ioRequestPool.len < requestPoolCap:
    reactor.ioRequestPool.add(request)
  else:
    deallocShared(request)
  needsClose

proc popRequest(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry
): Request {.raises: [], gcsafe.} =
  ## Pops the completed HttpRequest from the socket and resets the parse state.
  result = reactor.acquireRequest()
  result.server = reactor.server
  result.clientSocket = clientSocket
  result.clientId = dataEntry.clientId
  result.reactorIdx = reactor.id
  result.reqClose = dataEntry.requestState.reqClose
  result.reqKeepAlive = dataEntry.requestState.reqKeepAlive
  result.remoteAddress = dataEntry.remoteAddress
  result.httpVersion = dataEntry.requestState.httpVersion
  result.httpMethod = move dataEntry.requestState.httpMethod
  result.uri = move dataEntry.requestState.uri
  result.path = move dataEntry.requestState.path
  result.queryParams = move dataEntry.requestState.queryParams
  result.headers = move dataEntry.requestState.headers
  result.body = move dataEntry.requestState.body
  result.body.setLen(dataEntry.requestState.contentLength)
  dataEntry.requestState = IncomingRequestState()
  dataEntry.phaseStartedAt =
    if dataEntry.bytesReceived > 0: reactor.loopNow() else: 0
  inc dataEntry.requestCounter

proc rejectTaskRequest(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  request: Request
) {.raises: [], gcsafe.} =
  let server = reactor.server
  reactor.rejectForCapacity(
    clientSocket,
    dataEntry,
    server.rejectedTasks,
    "task queue full (maxQueuedTasks " & $server.maxQueuedTasks & ")"
  )
  {.gcsafe.}:
    # `=destroy` on a `ptr` object whose fields came from the select loop's own
    # buffers: every string in it was moved out of a DataEntry on this same
    # thread, so freeing it here touches no other thread's GC state. 2.2.6
    # cannot prove that and refuses to infer gcsafe, which is what this asserts.
    `=destroy`(request[])
  deallocShared(request)

proc dispatch(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  request: Request
) {.raises: [], gcsafe.} =
  ## Hands a parsed request to a worker thread, or answers 503 and closes when
  ## the task queue is full. The request is freed either way: a rejected one
  ## never reaches a handler, so nothing else would free it.
  if reactor.server.postTask(WorkerTask(request: request)):
    discard reactor.server.totalRequests.fetchAdd(1, moRelaxed)
    return
  reactor.rejectTaskRequest(clientSocket, dataEntry, request)

proc flushPendingTasks(
  reactor: Reactor,
  pendingTasks: var seq[PendingRequest]
) {.raises: [], gcsafe.} =
  ## Enqueues all parsed requests collected in this select pass under a single
  ## `taskQueueLock` acquire, rejecting any excess past `maxQueuedTasks` with
  ## 503 and refilling `ioRequestPool` under the same lock.
  if pendingTasks.len == 0:
    return
  let server = reactor.server
  var
    enqueued = 0
    toSignal = 0
    wakeAllWaiting = false
    rejectedStart = pendingTasks.len
  withLock server.taskQueueLock:
    for i in 0 ..< pendingTasks.len:
      if server.maxQueuedTasks <= 0 or
        server.taskQueue.len < server.maxQueuedTasks:
        server.taskQueue.addLast(WorkerTask(request: pendingTasks[i].request))
        inc enqueued
      else:
        rejectedStart = i
        break
    if enqueued > 0:
      server.queuedTasks.store(server.taskQueue.len, moRelaxed)
    if enqueued > 0 and server.waitingWorkers > 0:
      toSignal = min(enqueued, server.waitingWorkers)
      wakeAllWaiting = toSignal == server.waitingWorkers
    if reactor.ioRequestPool.len < 64 and server.requestPoolLen > 0:
      let take = min(server.requestPoolLen, 64 - reactor.ioRequestPool.len)
      for _ in 0 ..< take:
        dec server.requestPoolLen
        reactor.ioRequestPool.add(server.requestPool[server.requestPoolLen])
  if enqueued > 0:
    discard server.totalRequests.fetchAdd(enqueued, moRelaxed)
  if toSignal == 1:
    signal(server.taskQueueCond)
  elif toSignal > 1:
    if wakeAllWaiting:
      broadcast(server.taskQueueCond)
    else:
      for _ in 0 ..< toSignal:
        signal(server.taskQueueCond)
  for i in rejectedStart ..< pendingTasks.len:
    reactor.rejectTaskRequest(
      pendingTasks[i].clientSocket,
      pendingTasks[i].dataEntry,
      pendingTasks[i].request
    )
  pendingTasks.setLen(0)

proc parseRequests(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  parsedRequest: var Request
): ParseResult {.raises: [], gcsafe.} =
  ## Parses at most one request out of `recvBuf` and dispatches it when it is
  ## complete. `afterRecvHttp` calls this again while it returns
  ## `prDispatched`, so bytes that arrived in one Read and carry several
  ## requests are answered in the same pass.
  let server = reactor.server
  if dataEntry.httpRejected:
    # The 400 is queued; anything else this client sends is dropped until the
    # response is sent and the connection is closed.
    dataEntry.bytesReceived = 0
    return prWaitForData

  # Have we completed parsing the headers?
  if not dataEntry.requestState.headersParsed:
    # Not done with headers yet, look for the end of the headers
    let headersEnd = findHeaderEnd(
      dataEntry.recvBuf,
      min(dataEntry.bytesReceived, server.maxHeadersLen) - 1 # Inclusive
    )
    if headersEnd < 0: # Headers end not found
      if dataEntry.bytesReceived > server.maxHeadersLen:
        server.log(DebugLevel, "Dropped connection, headers too long")
        return prClose # Headers too long or malformed, close the connection
      return prWaitForData # Try again after receiving more bytes

    if headersEnd == 0:
      return prClose # Empty request line, close the connection

    # We have the headers, now to parse them (avoiding excess allocations)

    var lineNum, lineStart: int
    while lineStart < headersEnd:
      var lineEnd = findCrLf(
        dataEntry.recvBuf,
        lineStart,
        headersEnd
      )
      if lineEnd == -1:
        lineEnd = headersEnd

      var lineLen = lineEnd - lineStart
      if lineNum == 0:
        # RFC 9112 3: do not trim leading or trailing whitespace on the
        # request-line; trimming creates parser differentials with proxies.
        if lineLen == 0 or dataEntry.recvBuf[lineStart] in whitespace or
          dataEntry.recvBuf[lineStart + lineLen - 1] in whitespace:
          server.log(DebugLevel, "Dropped connection, invalid request line whitespace")
          discard reactor.rejectHttp(clientSocket, dataEntry, 400)
          return prRejected
      else:
        if lineLen > 0 and dataEntry.recvBuf[lineStart] in whitespace:
          # RFC 9112 5.2: obs-fold is obsolete, and a server must either reject
          # the message or replace the fold with SP. A parser that trims instead
          # invents a field of its own, which is neither.
          server.log(DebugLevel, "Dropped connection, obs-fold in headers")
          discard reactor.rejectHttp(clientSocket, dataEntry, 400)
          return prRejected
        while lineLen > 0 and dataEntry.recvBuf[lineStart] in whitespace:
          inc lineStart
          dec lineLen
        while lineLen > 0 and
          dataEntry.recvBuf[lineStart + lineLen - 1] in whitespace:
          dec lineLen

      if lineNum == 0: # This is the request line
        let space1 = dataEntry.recvBuf.find(
          ' ',
          lineStart,
          lineStart + lineLen - 1
        )
        if space1 <= lineStart:
          return prClose # Invalid request line, close the connection
        # RFC 9110 9.1: method = token = 1*tchar.
        for i in lineStart ..< space1:
          if dataEntry.recvBuf[i] notin tchar:
            server.log(DebugLevel, "Dropped connection, invalid request method")
            discard reactor.rejectHttp(clientSocket, dataEntry, 400)
            return prRejected
        dataEntry.requestState.httpMethod = dataEntry.recvBuf[lineStart ..< space1]
        let
          remainingLen = lineLen - (space1 + 1 - lineStart)
          space2 = dataEntry.recvBuf.find(
            ' ',
            space1 + 1,
            space1 + 1 + remainingLen - 1
          )
        if space2 == -1:
          return prClose # Invalid request line, close the connection
        let uriLen = space2 - (space1 + 1)
        var simplePath =
          uriLen > 0 and dataEntry.recvBuf[space1 + 1] == '/' and
          (uriLen == 1 or dataEntry.recvBuf[space1 + 2] != '/')
        for i in space1 + 1 ..< space2:
          let c = dataEntry.recvBuf[i]
          if c < ' ' or c == '\x7F':
            server.log(DebugLevel, "Dropped connection, control character in request URI")
            discard reactor.rejectHttp(clientSocket, dataEntry, 400)
            return prRejected
          if c in {'?', '%', '#'}:
            simplePath = false
        dataEntry.requestState.uri = dataEntry.recvBuf[space1 + 1 ..< space2]
        if simplePath:
          dataEntry.requestState.path = dataEntry.requestState.uri
        else:
          try:
            var url = parseUrl(dataEntry.requestState.uri)
            dataEntry.requestState.path = move url.path
            dataEntry.requestState.queryParams = move url.query
          except CatchableError:
            # A malformed URI from the client, never a Defect: parseUrl raises
            # CatchableError for bad input, while a Defect out of it (an
            # out-of-bounds read under `--mm` bounds checking, say) is a parser
            # bug that must surface instead of being answered with a closed
            # connection.
            server.log(
              DebugLevel,
              "Dropped connection, invalid request URI: " &
              dataEntry.requestState.uri
            )
            return prClose # Invalid request URI, close the connection
        if dataEntry.recvBuf.find(
          ' ',
          space2 + 1,
          lineStart + lineLen - 1
        ) != -1:
          return prClose # Invalid request line, close the connection
        let httpVersionLen = lineLen - (space2 + 1 - lineStart)
        if httpVersionLen != 8:
          return prClose # Invalid request line, close the connection
        {.gcsafe.}:
          if equalMem(
            dataEntry.recvBuf[space2 + 1].addr,
            http11[0].unsafeAddr,
            8
          ):
            dataEntry.requestState.httpVersion = Http11
          elif equalMem(
            dataEntry.recvBuf[space2 + 1].addr,
            http10[0].unsafeAddr,
            8
          ):
            dataEntry.requestState.httpVersion = Http10
          else:
            return prClose # Unsupported HTTP version, close the connection
      else: # This is a header
        let splitAt = dataEntry.recvBuf.find(
          ':',
          lineStart,
          lineStart + lineLen - 1
        )
        if splitAt == -1:
          # RFC 9112 5.1: every field line requires a colon separating
          # field-name and field-value. Accepting colon-less lines bypassed
          # both field-name and CTL/bare-LF validation.
          server.log(DebugLevel, "Dropped connection, header line missing colon")
          discard reactor.rejectHttp(clientSocket, dataEntry, 400)
          return prRejected
        else:
          # RFC 9112 5.1: field-name = token, and nothing else may sit
          # between it and the colon. Whitespace before the colon is the shape
          # that lets a front-end and this parser disagree about where the
          # next field, and the body, begins (CVE-2021-22960, CVE-2023-4527).
          var nameOk = splitAt > lineStart
          if nameOk:
            for i in lineStart ..< splitAt:
              if dataEntry.recvBuf[i] notin tchar:
                nameOk = false
                break
          if not nameOk:
            server.log(DebugLevel, "Dropped connection, invalid field name")
            discard reactor.rejectHttp(clientSocket, dataEntry, 400)
            return prRejected

          var
            leftStart = lineStart
            leftLen = splitAt - leftStart
            rightStart = splitAt + 1
            rightLen = lineStart + lineLen - rightStart

          while leftLen > 0 and
            dataEntry.recvBuf[leftStart] in whitespace:
            inc leftStart
            dec leftLen
          while leftLen > 0 and
            dataEntry.recvBuf[leftStart + leftLen - 1] in whitespace:
            dec leftLen
          while rightLen > 0 and
            dataEntry.recvBuf[rightStart] in whitespace:
            inc rightStart
            dec rightLen
          while rightLen > 0 and
            dataEntry.recvBuf[rightStart + rightLen - 1] in whitespace:
            dec rightLen

          # RFC 9112 5.5: a field value carries no control character, and a bare
          # CR or LF in one is followed by whatever the client puts next
          for i in rightStart ..< rightStart + rightLen:
            if (dataEntry.recvBuf[i] < ' ' and dataEntry.recvBuf[i] != '\t') or
              dataEntry.recvBuf[i] == '\x7F':
              server.log(
                DebugLevel,
                "Dropped connection, control character in header value"
              )
              discard reactor.rejectHttp(clientSocket, dataEntry, 400)
              return prRejected

          dataEntry.requestState.headers.add((
            dataEntry.recvBuf[leftStart ..< leftStart + leftLen],
            dataEntry.recvBuf[rightStart ..< rightStart + rightLen]
          ))

      lineStart = lineEnd + 2
      inc lineNum

    var
      foundContentLength, foundTransferEncoding: bool
      hostCount: int
      hostValue: string
    for (k, v) in dataEntry.requestState.headers:
      if cmpIgnoreCase(k, "Host") == 0:
        inc hostCount
        hostValue = v
      elif cmpIgnoreCase(k, "Content-Length") == 0:
        if foundContentLength:
          # This is a second Content-Length header, not valid
          return prClose # Close the connection
        foundContentLength = true
        # RFC 9110 8.6: Content-Length is 1*DIGIT (non-negative, leading zeros legal).
        if v.len == 0 or v[0] == '-':
          return prClose
        var clStart = 0
        while clStart < v.len - 1 and v[clStart] == '0':
          inc clStart
        if v[clStart] notin {'0'..'9'}:
          return prClose
        try:
          dataEntry.requestState.contentLength =
            strictParseInt(v.toOpenArray(clStart, v.len - 1))
        except ValueError:
          # strictParseInt raises ValueError only; a Defect here is our bug and
          # must surface rather than be answered with a closed connection.
          return prClose # Parsing Content-Length failed, close the connection
      elif cmpIgnoreCase(k, "Transfer-Encoding") == 0:
        if foundTransferEncoding:
          # This is a second Transfer-Encoding header, not valid
          return prClose # Close the connection
        foundTransferEncoding = true
        if not transferEncodingIsChunkedOnly(v):
          # RFC 9112 6.1: reading a coding we do not decode as identity framing
          # is what lets the bytes behind the body be served as a second request
          server.log(
            DebugLevel,
            "Dropped connection, unsupported Transfer-Encoding: ", v
          )
          discard reactor.rejectHttp(clientSocket, dataEntry, 400)
          return prRejected
        dataEntry.requestState.chunked = true
      elif cmpIgnoreCase(k, "Connection") == 0:
        if valueContainsToken(v, "close"):
          dataEntry.requestState.reqClose = true
        elif valueContainsToken(v, "keep-alive"):
          dataEntry.requestState.reqKeepAlive = true

    if foundContentLength and foundTransferEncoding:
      # Found both Transfer-Encoding and Content-Length headers
      return prClose # Close the connection

    if dataEntry.requestState.httpVersion == Http11 and hostCount != 1:
      # RFC 9112 3.2: an HTTP/1.1 request has exactly one Host
      server.log(DebugLevel, "Dropped connection, Host count is ", $hostCount)
      discard reactor.rejectHttp(clientSocket, dataEntry, 400)
      return prRejected

    if hostCount == 1 and not validHost(hostValue):
      # RFC 9112 3.2: Host is uri-host[:port] (RFC 3986 3.2.2). An empty value
      # is a legal empty reg-name to RFC 9110 4.2.3, but there is nothing to
      # route on, so it is refused here on purpose.
      server.log(DebugLevel, "Dropped connection, malformed Host: ", hostValue)
      discard reactor.rejectHttp(clientSocket, dataEntry, 400)
      return prRejected

    if dataEntry.requestState.contentLength < 0:
      return prClose # Invalid Content-Length, close the connection

    # Remove the headers from the receive buffer
    # We do this so we can hopefully just move the receive buffer at the end
    # instead of always copying a potentially huge body
    let bodyStart = headersEnd + 4
    if dataEntry.bytesReceived == bodyStart:
      dataEntry.bytesReceived = 0
    else:
      # This could be optimized away by having [0] be [head] where head can move
      # without having to copy the headers out
      # Preferring to copy the headers out to avoid the worst case of copying
      # huge bodies
      moveMem( # overlap-shift-guard
        dataEntry.recvBuf[0].addr,
        dataEntry.recvBuf[bodyStart].addr,
        dataEntry.bytesReceived - bodyStart
      )
      dataEntry.bytesReceived -= bodyStart

    # One of three possible states for request body:
    # 1) We received a Content-Length header, so we know the content length
    # 2) We received a Transfer-Encoding: chunked header
    # 3) Neither, so we assume a content length of 0

    # Mark that headers have been parsed, must end this block
    dataEntry.requestState.headersParsed = true
    dataEntry.phaseStartedAt = reactor.loopNow()

  # Headers have been parsed, now for the body

  if dataEntry.requestState.chunked: # Chunked request
    # Process as many chunks as we have
    while true:
      if dataEntry.requestState.inTrailer:
        # The trailer-section after the last-chunk is zero or more field lines
        # ended by an empty line, which ends the request body (RFC 9112 7.1.1).
        # The cumulative trailer section is bounded by `maxHeadersLen` so a
        # peer cannot stream trailer lines indefinitely on one request.
        let remainingBudget =
          server.maxHeadersLen - dataEntry.requestState.trailerBytes
        if remainingBudget < 2:
          server.log(DebugLevel, "Dropped connection, trailer too long")
          return prClose # Trailer-section too long, close the connection
        if dataEntry.bytesReceived < 2:
          return prWaitForData # Need to receive more bytes
        let trailerLineEnd = findCrLf(
          dataEntry.recvBuf,
          0,
          min(dataEntry.bytesReceived, remainingBudget) - 1
        )
        if trailerLineEnd < 0:
          if dataEntry.bytesReceived >= remainingBudget:
            server.log(DebugLevel, "Dropped connection, trailer too long")
            return prClose # Trailer-section too long, close the connection
          return prWaitForData # Try again after receiving more bytes

        for i in 0 ..< trailerLineEnd:
          let c = dataEntry.recvBuf[i]
          if (c < ' ' and c != '\t') or c == '\x7F':
            server.log(
              DebugLevel,
              "Dropped connection, control character in trailer"
            )
            return prClose # Control character or bare CR/LF in trailer line

        let
          consumed = trailerLineEnd + 2
          bytesRemaining = dataEntry.bytesReceived - consumed
        if bytesRemaining > 0:
          moveMem(
            dataEntry.recvBuf[0].addr,
            dataEntry.recvBuf[consumed].addr,
            bytesRemaining
          )
        dataEntry.bytesReceived = bytesRemaining
        dataEntry.requestState.trailerBytes += consumed

        if trailerLineEnd == 0: # Empty line, the request is complete
          parsedRequest = reactor.popRequest(clientSocket, dataEntry)
          return prDispatched
        continue

      if dataEntry.bytesReceived < 3:
        return prWaitForData # Need to receive more bytes

      # Look for the end of the chunk-size line. A chunk extension may follow
      # the size, separated by ';', and is skipped (RFC 9112 7.1.1)
      let chunkLenEnd = findCrLf(
        dataEntry.recvBuf,
        0,
        min(dataEntry.bytesReceived - 1, server.maxHeadersLen)
      )
      if chunkLenEnd < 0: # Chunk length end not found
        if dataEntry.bytesReceived > server.maxHeadersLen:
          server.log(DebugLevel, "Dropped connection, chunk size line too long")
          return prClose # We should have found it, close the connection
        return prWaitForData # Try again after receiving more bytes

      # After we know we've seen the end of the chunk length, parse it
      var sizeEnd = dataEntry.recvBuf.find(';', 0, chunkLenEnd - 1)
      if sizeEnd >= 0:
        # RFC 9112 7.1.1: chunk-ext allows BWS (SP / HTAB) strictly before `;`.
        while sizeEnd > 0 and dataEntry.recvBuf[sizeEnd - 1] in whitespace:
          dec sizeEnd
      else:
        sizeEnd = chunkLenEnd
      if sizeEnd == 0:
        return prClose # No chunk size before the extension, close the connection

      # Leading zeros are legal in chunk-size (RFC 9112 7.1: 1*HEXDIG)
      var sizeStart = 0
      while sizeStart < sizeEnd - 1 and dataEntry.recvBuf[sizeStart] == '0':
        inc sizeStart

      var chunkLen: int
      try:
        chunkLen =
          strictParseHex(dataEntry.recvBuf.toOpenArray(sizeStart, sizeEnd - 1))
      except ValueError:
        # strictParseHex raises ValueError only; see the Content-Length case.
        return prClose # Parsing chunk length failed, close the connection

      if dataEntry.requestState.contentLength > server.maxBodyLen or
        chunkLen > server.maxBodyLen - dataEntry.requestState.contentLength:
        server.log(DebugLevel, "Dropped connection, body too long")
        return prClose # Body is too large, close the connection

      let chunkStart = chunkLenEnd + 2
      if chunkLen == 0: # A chunk of len 0 marks the end of the request body
        # Only the chunk-size line is consumed: the trailer-section follows
        let bytesRemaining = dataEntry.bytesReceived - chunkStart
        moveMem(
          dataEntry.recvBuf[0].addr,
          dataEntry.recvBuf[chunkStart].addr,
          bytesRemaining
        )
        dataEntry.bytesReceived = bytesRemaining
        dataEntry.requestState.inTrailer = true
        continue

      if dataEntry.bytesReceived - chunkStart < 2 or
        chunkLen > dataEntry.bytesReceived - chunkStart - 2:
        return prWaitForData # Need to receive more bytes

      # RFC 9112 7.1: every chunk-data is terminated by CRLF. Skipping that
      # check lets a malformed delimiter desynchronise framing with a front-end.
      if dataEntry.recvBuf[chunkStart + chunkLen] != '\r' or
        dataEntry.recvBuf[chunkStart + chunkLen + 1] != '\n':
        server.log(DebugLevel, "Dropped connection, missing CRLF after chunk")
        return prClose # Invalid chunk termination, close the connection

      # Make room in the body buffer for this chunk
      let newContentLength = dataEntry.requestState.contentLength + chunkLen
      if dataEntry.requestState.body.len < newContentLength:
        let newLen = max(dataEntry.requestState.body.len * 2, newContentLength)
        dataEntry.requestState.body.setLen(newLen)

      copyMem(
        dataEntry.requestState.body[dataEntry.requestState.contentLength].addr,
        dataEntry.recvBuf[chunkStart].addr,
        chunkLen
      )
      dataEntry.requestState.contentLength += chunkLen

      # Remove this chunk from the receive buffer
      let
        nextChunkStart = chunkLenEnd + 2 + chunkLen + 2
        bytesRemaining = dataEntry.bytesReceived - nextChunkStart
      moveMem( # overlap-shift-guard
        dataEntry.recvBuf[0].addr,
        dataEntry.recvBuf[nextChunkStart].addr,
        bytesRemaining
      )
      dataEntry.bytesReceived = bytesRemaining
  else:
    if dataEntry.requestState.contentLength > server.maxBodyLen:
      server.log(DebugLevel, "Dropped connection, body too long")
      return prClose # Body is too large, close the connection

    if dataEntry.bytesReceived < dataEntry.requestState.contentLength:
      return prWaitForData # Need to receive more bytes

    # We have the entire request body

    # If this request has a body
    if dataEntry.requestState.contentLength > 0:
      # If the receive buffer only has the body in it, just move it and leave
      # recvBuf empty until the next Read acquires one from the pool
      if dataEntry.requestState.contentLength == dataEntry.bytesReceived:
        dataEntry.requestState.body = move dataEntry.recvBuf
        dataEntry.bytesReceived = 0
      else:
        # Copy the body out of the buffer
        dataEntry.requestState.body.setLen(dataEntry.requestState.contentLength)
        copyMem(
          dataEntry.requestState.body[0].addr,
          dataEntry.recvBuf[0].addr,
          dataEntry.requestState.contentLength
        )
        # Remove this request from the receive buffer
        let bytesRemaining =
          dataEntry.bytesReceived - dataEntry.requestState.contentLength
        moveMem( # overlap-shift-guard
          dataEntry.recvBuf[0].addr,
          dataEntry.recvBuf[dataEntry.requestState.contentLength].addr,
          bytesRemaining
        )
        dataEntry.bytesReceived = bytesRemaining
        # Plan-performance row 5: the buffer grew to hold this body and would
        # otherwise stay that large for the life of a keep-alive connection.
        # `setLen` alone does not give the allocation back, so the remainder is
        # copied into a fresh initial-size buffer and the grown one is dropped.
        # Only when the remainder is small enough to fit in one such buffer:
        # anything larger is the next request, and copying it out of a buffer
        # that fits it would be the hot path paying for a saving it does not get.
        if dataEntry.recvBuf.len > recvBufReclaimThreshold and
          bytesRemaining <= initialRecvBufLen:
          if bytesRemaining > 0:
            var fresh = reactor.acquireRecvBuf()
            copyMem(fresh[0].addr, dataEntry.recvBuf[0].addr, bytesRemaining)
            dataEntry.recvBuf = move fresh
          else:
            dataEntry.recvBuf = ""

    parsedRequest = reactor.popRequest(clientSocket, dataEntry)
    return prDispatched

const maxRequestsPerRecvEvent = 16
  ## Upper bound on the pipelined requests the select loop parses in one pass
  ## from bytes it has already received. The loop costs no syscall; the bound
  ## only keeps one connection from holding the pass while a batch is served.

proc afterRecvHttp(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  pendingTasks: var seq[PendingRequest]
): bool {.raises: [], gcsafe.} =
  ## Parses one request out of `recvBuf` and either executes it inline
  ## (`inlineHandler = true`) or appends it to `pendingTasks` for batched
  ## enqueueing at the end of the pass.
  var parsedRequest: Request
  case reactor.parseRequests(clientSocket, dataEntry, parsedRequest)
  of prClose:
    dataEntry.markClose(crParserClose)
    true
  of prDispatched:
    if reactor.server.inlineHandler:
      return reactor.executeInlineRequest(clientSocket, dataEntry, parsedRequest)
    pendingTasks.add(PendingRequest(
      clientSocket: clientSocket,
      dataEntry: dataEntry,
      request: parsedRequest
    ))
    false
  of prWaitForData, prRejected:
    false

proc afterRecvHttp(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry
): bool {.raises: [], gcsafe.} =
  ## Immediate-dispatch overload used by direct parser tests/fuzzers.
  var parsedRequest: Request
  case reactor.parseRequests(clientSocket, dataEntry, parsedRequest)
  of prClose:
    dataEntry.markClose(crParserClose)
    true
  of prDispatched:
    if reactor.server.inlineHandler:
      return reactor.executeInlineRequest(clientSocket, dataEntry, parsedRequest)
    reactor.dispatch(clientSocket, dataEntry, parsedRequest)
    false
  of prWaitForData, prRejected:
    false

proc afterRecvHttp(
  server: Server,
  clientSocket: SocketHandle,
  dataEntry: DataEntry
): bool {.raises: [].} =
  ## Direct-test overload used by `tests/fuzz_recv.nim`.
  server.reactors[0].afterRecvHttp(clientSocket, dataEntry)

proc afterRecv(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  pendingTasks: var seq[PendingRequest]
): bool {.raises: [IOSelectorsException], gcsafe.} =
  # Have we upgraded this connection to a websocket?
  # If not, treat incoming bytes as part of HTTP requests.
  if dataEntry.upgradedToWebSocket:
    reactor.afterRecvWebSocket(clientSocket, dataEntry)
  else:
    reactor.afterRecvHttp(clientSocket, dataEntry, pendingTasks)

proc trySendHead(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry
): SendResult {.raises: [], gcsafe.} =
  ## Sends from the head outgoing buffer without blocking, advancing its
  ## `bytesSent` by exactly what the kernel accepted. Distinguishes progress
  ## (`srSent`), transient backpressure (`srWouldBlock`), and fatal errors
  ## (`srError`) so the Write-event path retries on EAGAIN/EWOULDBLOCK/EINTR
  ## and `writeQueuedNow` closes dead sockets immediately.
  let outgoingBuffer = addr dataEntry.outgoingBuffers.peekFirst()
  let sendFlags =
    when defined(posix) and not defined(nimdoc):
      when declared(MSG_NOSIGNAL): MSG_NOSIGNAL else: 0'i32
    else:
      0'i32
  let bytesSent =
    if outgoingBuffer.bytesSent < outgoingBuffer.buffer1.len:
      when defined(posix) and not defined(nimdoc):
        if outgoingBuffer.buffer2.len > 0:
          var iov: array[2, IOVec]
          iov[0].iov_base = outgoingBuffer.buffer1[outgoingBuffer.bytesSent].addr
          iov[0].iov_len =
            (outgoingBuffer.buffer1.len - outgoingBuffer.bytesSent).csize_t
          iov[1].iov_base = outgoingBuffer.buffer2[0].addr
          iov[1].iov_len = outgoingBuffer.buffer2.len.csize_t
          var msg: Tmsghdr
          msg.msg_iov = iov[0].addr
          msg.msg_iovlen = 2
          sendmsg(clientSocket, msg.addr, sendFlags)
        else:
          clientSocket.send(
            outgoingBuffer.buffer1[outgoingBuffer.bytesSent].addr,
            (outgoingBuffer.buffer1.len - outgoingBuffer.bytesSent).cint,
            sendFlags
          ).int
      else:
        clientSocket.send(
          outgoingBuffer.buffer1[outgoingBuffer.bytesSent].addr,
          (outgoingBuffer.buffer1.len - outgoingBuffer.bytesSent).cint,
          sendFlags
        ).int
    else:
      let buffer2Pos = outgoingBuffer.bytesSent - outgoingBuffer.buffer1.len
      clientSocket.send(
        outgoingBuffer.buffer2[buffer2Pos].addr,
        (outgoingBuffer.buffer2.len - buffer2Pos).cint,
        sendFlags
      ).int
  if bytesSent > 0:
    outgoingBuffer.bytesSent += bytesSent
    if reactor != nil and reactor.server != nil:
      discard reactor.server.totalBytesWritten.fetchAdd(bytesSent.int, moRelaxed)
    dataEntry.lastActivityAt = reactor.loopNow()
    return srSent
  if bytesSent == 0:
    return srError
  let err = osLastError()
  when defined(windows):
    if err.cint == WSAEWOULDBLOCK:
      return srWouldBlock
  elif defined(posix):
    if err.cint == EAGAIN or err.cint == EWOULDBLOCK or err.cint == EINTR:
      return srWouldBlock
  srError

proc headIsSent(dataEntry: DataEntry): bool {.inline.} =
  let outgoingBuffer = addr dataEntry.outgoingBuffers.peekFirst()
  outgoingBuffer.bytesSent == outgoingBuffer.buffer1.len +
    outgoingBuffer.buffer2.len

proc schedulePipelinedParse(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry
) {.raises: [], gcsafe.}

proc closeReadClosedOrParse(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry
): bool {.raises: [], gcsafe.} =
  ## Decides what a half-closed connection does once nothing is in flight and
  ## nothing is left to write. Rows 4+5 make a half-close the end of the peer's
  ## requests, not an abort: a request already in `recvBuf` was received before
  ## the EOF and is still owed an answer, so it is parsed here. No Read event
  ## will ever report those bytes again. Bytes that cannot complete a request
  ## (a partial head or a partial body) can never become one, so the connection
  ## closes now instead of waiting for the idle deadline. Returns true when the
  ## connection must close.
  let server = reactor.server
  var parsed = 0
  while true:
    if dataEntry.requestCounter > 0 or dataEntry.outgoingBuffers.len > 0:
      return false
    if dataEntry.bytesReceived == 0 or reactor.draining or
      dataEntry.upgradedToWebSocket or dataEntry.httpRejected:
      dataEntry.markClose(crRecvEof)
      return true
    if server.inlineHandler and parsed >= maxRequestsPerRecvEvent:
      reactor.schedulePipelinedParse(clientSocket, dataEntry)
      return false
    var parsedRequest: Request
    case reactor.parseRequests(clientSocket, dataEntry, parsedRequest)
    of prDispatched:
      if server.inlineHandler:
        inc parsed
        if reactor.executeInlineRequest(clientSocket, dataEntry, parsedRequest):
          return true
        continue
      reactor.dispatch(clientSocket, dataEntry, parsedRequest)
      return false
    of prRejected:
      # A 400 was queued: the connection is still owed that response before it
      # can close.
      return false
    of prClose:
      dataEntry.markClose(crParserClose)
      return true
    of prWaitForData:
      dataEntry.markClose(crRecvEof)
      return true

proc afterSend(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry
): bool {.raises: [IOSelectorsException], gcsafe.} =
  let
    outgoingBuffer = addr dataEntry.outgoingBuffers.peekFirst()
    totalBytes = outgoingBuffer.buffer1.len + outgoingBuffer.buffer2.len
  if outgoingBuffer.bytesSent == totalBytes:
    let
      countedBytes = outgoingBuffer.countedBytes
      frameSocket = outgoingBuffer.clientSocket
      frameClientId = outgoingBuffer.clientId
      isCloseFrame = outgoingBuffer.isCloseFrame
      closeConnection = outgoingBuffer.closeConnection
    # The current outgoing buffer for this socket has been fully sent
    # Remove it from the outgoing buffer queue
    dataEntry.outgoingBuffers.shrink(fromFirst = 1)
    if countedBytes > 0:
      withLock reactor.sendQueueLock:
        let
          key = WebSocket(
            server: reactor.server,
            clientSocket: frameSocket,
            clientId: frameClientId,
            reactorIdx: reactor.id
          )
          left = reactor.queuedBytes.getOrDefault(key) - countedBytes
        if left > 0:
          reactor.queuedBytes[key] = left
        else:
          reactor.queuedBytes.del(key)
    if isCloseFrame:
      # The dance is "we sent Close, the peer has to answer", timed from when
      # the frame went out: a peer whose kernel buffer was full is still being
      # written to, so its clock starts at the last byte. It is counted as
      # pending from when the frame was queued (noteCloseQueued) so the sweep
      # can still fire when the frame never leaves.
      dataEntry.closeFrameSent = true
      dataEntry.closeFrameSentAt = epochTime()
    if closeConnection:
      dataEntry.markClose(crAfterSendClose)
      return true
  # If we don't have any more outgoing buffers, update the selector. A peer
  # that half-closed its side is owed nothing else: the response has been
  # flushed, so the connection is closed here instead of arming Read for a
  # request that will never come.
  if dataEntry.outgoingBuffers.len == 0:
    reactor.releaseRecvBuf(dataEntry)
    if dataEntry.readClosed:
      if dataEntry.inInlineHandler:
        # Caller (`executeInlineRequest` / `closeReadClosedOrParse`) continues
        # or closes iteratively without recursing through `afterSend`.
        reactor.setSocketEvents(clientSocket, dataEntry, {})
        return false
      if reactor.closeReadClosedOrParse(clientSocket, dataEntry):
        return true
      # The next buffered request was dispatched: nothing is armed until its
      # response is queued, which wakes the loop through the response queue.
      reactor.setSocketEvents(clientSocket, dataEntry, {})
      return false
    reactor.setSocketEvents(
      clientSocket, dataEntry, readableEvents(reactor, dataEntry)
    )

proc writeQueuedNow(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry
): bool {.raises: [IOSelectorsException], gcsafe.} =
  ## Performance row 3: writes the queued outgoing buffers in the pass that
  ## queued them instead of waiting for a Write event, which costs a wake, a
  ## mask update and a kevent drop per response. A send the socket does not
  ## take leaves the rest armed for Write, and the Write event finishes it
  ## exactly as before, so no close path is added here.
  ## Returns true when the connection must be closed; otherwise the selector
  ## mask is left correct: Write only while bytes remain.
  while dataEntry.outgoingBuffers.len > 0:
    if dataEntry.headIsSent():
      if reactor.afterSend(clientSocket, dataEntry):
        return true
      if dataEntry.outgoingBuffers.len == 0:
        # afterSend re-armed Read for a connection that has nothing left.
        return false
      continue
    case reactor.trySendHead(clientSocket, dataEntry)
    of srSent:
      discard
    of srWouldBlock:
      break
    of srError:
      dataEntry.markClose(crSendError)
      return true
  if dataEntry.outgoingBuffers.len > 0:
    reactor.setSocketEvents(
      clientSocket, dataEntry, readableEvents(reactor, dataEntry) + {Write}
    )

proc schedulePipelinedParse(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry
) {.raises: [], gcsafe.} =
  ## A response for this connection has just been queued, so the next request
  ## already sitting in `recvBuf` can be parsed now. No Read event will report
  ## those bytes: the kernel handed them over in an earlier `recv`, and the
  ## socket has nothing left to wake the selector for. `drainPipelinedParse`
  ## runs the parse after the ready sockets of the pass have had their turn.
  if not dataEntry.pipelinedQueued and
    dataEntry.requestCounter == 0 and dataEntry.bytesReceived > 0 and
    not dataEntry.httpRejected and not dataEntry.upgradedToWebSocket:
    dataEntry.pipelinedQueued = true
    reactor.pipelinedPending.add(
      (clientSocket: clientSocket, clientId: dataEntry.clientId)
    )

proc drainPipelinedParse(
  reactor: Reactor,
  needClosing: var HashSet[SocketHandle],
  pendingTasks: var seq[PendingRequest]
) {.raises: [IOSelectorsException], gcsafe.} =
  ## Parses requests that were already in `recvBuf` when their connection's
  ## previous response got queued. Bounded by `maxRequestsPerRecvEvent` per
  ## pass, and only one request per connection is in flight, so a pipelined
  ## burst is answered one response cycle at a time, in the order the requests
  ## arrived.
  var parsed = 0
  while reactor.pipelinedPending.len > 0 and parsed < maxRequestsPerRecvEvent:
    inc parsed
    let (clientSocket, clientId) = reactor.pipelinedPending[^1]
    reactor.pipelinedPending.setLen(reactor.pipelinedPending.len - 1)
    if clientSocket in needClosing or clientSocket notin reactor.selector:
      continue
    let dataEntry = reactor.selector.getData(clientSocket)
    # The fd can have been reused by a later accept while this entry waited for
    # its pass; the response queue compares clientId for the same reason, and a
    # stale entry that parsed here would read another connection's bytes.
    if dataEntry.clientId != clientId:
      continue
    dataEntry.pipelinedQueued = false
    if dataEntry.upgradedToWebSocket or dataEntry.httpRejected or
      dataEntry.requestCounter > 0 or dataEntry.bytesReceived == 0:
      continue
    let shouldClose =
      if dataEntry.readClosed:
        reactor.closeReadClosedOrParse(clientSocket, dataEntry)
      else:
        reactor.afterRecvHttp(clientSocket, dataEntry, pendingTasks)
    if shouldClose:
      needClosing.incl(clientSocket)
    else:
      reactor.releaseRecvBuf(dataEntry)

proc destroy(server: Server, joinThreads: bool) {.raises: [].} =
  server.lifecycleState.store(ssClosed.uint8, moRelease)
  if server.locksInitialized:
    withLock server.taskQueueLock:
      server.destroyCalled = true
  else:
    server.destroyCalled = true
  # Plan-performance row 4: whatever is still open when the server is torn down
  # is counted under the reason that got it here, or as a shutdown close.
  for r in server.reactors:
    if r == nil:
      continue
    if r.selector != nil:
      for clientSocket in r.clientSockets:
        var counted = false
        try:
          let dataEntry = r.selector.getData(clientSocket)
          if dataEntry.closeReason == crNone:
            dataEntry.closeReason = crShutdown
          r.noteClose(dataEntry)
          if dataEntry.countedInActive:
            dataEntry.countedInActive = false
            discard server.activeConnections.fetchSub(1, moRelaxed)
          counted = true
        except Exception:
          # Tolerated: the descriptor is already gone from the selector, so there
          # is no entry to read and the connection still has to be closed.
          discard
        if not counted:
          inc r.closeReasons[crShutdown]
  server.printCloseReasons()
  for r in server.reactors:
    if r == nil:
      continue
    if r.selector != nil:
      try:
        r.selector.close()
      except Exception:
        # Tolerated: the selector is already closed, or its descriptor is gone
        # because the process is tearing down. Nothing is left to unregister.
        discard
    if r.socket != osInvalidSocket and r.socket.int != 0 and not r.listenerClosed:
      r.socket.close()
      r.listenerClosed = true
    for clientSocket in r.clientSockets:
      clientSocket.close()
    for conn in r.incomingQueue:
      conn.clientSocket.close()
      discard server.activeConnections.fetchSub(1, moRelaxed)
    r.incomingQueue.setLen(0)
  if server.locksInitialized:
    broadcast(server.taskQueueCond)
  if joinThreads:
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
    for i in 0 ..< server.requestPoolLen:
      deallocShared(server.requestPool[i])
    server.requestPoolLen = 0
    for r in server.reactors:
      if r == nil:
        continue
      for req in r.ioRequestPool:
        deallocShared(req)
      r.ioRequestPool.setLen(0)
      if r.locksInitialized:
        deinitLock(r.responseQueueLock)
        deinitLock(r.sendQueueLock)
        deinitLock(r.incomingLock)
      if r.responseQueued != nil:
        try:
          r.responseQueued.close()
        except Exception:
          discard
      if r.sendQueued != nil:
        try:
          r.sendQueued.close()
        except Exception:
          discard
      if r.shutdown != nil:
        try:
          r.shutdown.close()
        except Exception:
          discard
      if r.incomingEvent != nil:
        try:
          r.incomingEvent.close()
        except Exception:
          discard
      `=destroy`(r[])
      deallocShared(r)
    server.reactors.setLen(0)
    if server.locksInitialized:
      deinitLock(server.taskQueueLock)
      deinitCond(server.taskQueueCond)
      deinitLock(server.websocketQueuesLock)
    `=destroy`(server[])
    deallocShared(server)
  else:
    # This is not a clean exit, leak to avoid potential segfaults for now
    # The process is likely going to be exiting anyway
    discard

proc forgetQueuedBytes(reactor: Reactor, frame: OutgoingBuffer) {.raises: [], gcsafe.} =
  ## The frame left the queue without being written: its bytes no longer count
  ## toward the connection's `maxQueuedBytes`.
  if frame.countedBytes == 0:
    return
  withLock reactor.sendQueueLock:
    let
      key = WebSocket(
        server: reactor.server,
        clientSocket: frame.clientSocket,
        clientId: frame.clientId,
        reactorIdx: reactor.id
      )
      left = reactor.queuedBytes.getOrDefault(key) - frame.countedBytes
    if left > 0:
      reactor.queuedBytes[key] = left
    else:
      reactor.queuedBytes.del(key)

proc deliverResponse(
  reactor: Reactor,
  clientSocket: SocketHandle,
  clientDataEntry: DataEntry,
  encodedResponse: sink OutgoingBuffer
): bool {.raises: [IOSelectorsException], gcsafe.} =
  ## Appends a response to `clientDataEntry.outgoingBuffers`, transitions the
  ## connection if it is a WebSocket upgrade, writes immediately via
  ## `writeQueuedNow`, and schedules any buffered pipelined request. Shared by
  ## the `responseQueue` drain loop and the opt-in inline fast path.
  let
    server = reactor.server
    isWebSocketUpgrade = encodedResponse.isWebSocketUpgrade
    isStreamContinuation = encodedResponse.isStreamContinuation
    hasPayload =
      encodedResponse.buffer1.len > 0 or encodedResponse.buffer2.len > 0

  if not isStreamContinuation:
    clientDataEntry.requestCounter =
      max(clientDataEntry.requestCounter - 1, 0)

  if not hasPayload:
    # Empty terminator (e.g. `finish()` on a `HEAD` stream): never push a
    # 0-byte buffer into `outgoingBuffers`; propagate close or resume reading.
    if clientDataEntry.outgoingBuffers.len > 0:
      if encodedResponse.closeConnection:
        clientDataEntry.outgoingBuffers[^1].closeConnection = true
      elif not isStreamContinuation:
        reactor.schedulePipelinedParse(clientSocket, clientDataEntry)
      return false
    if encodedResponse.closeConnection:
      clientDataEntry.markClose(crAfterSendClose)
      return true
    if clientDataEntry.readClosed:
      if not clientDataEntry.inInlineHandler and
        reactor.closeReadClosedOrParse(clientSocket, clientDataEntry):
        return true
      return false
    if not isStreamContinuation:
      reactor.schedulePipelinedParse(clientSocket, clientDataEntry)
    return false

  if clientDataEntry.outgoingBuffers.len == 0:
    clientDataEntry.lastActivityAt = reactor.loopNow()
  clientDataEntry.outgoingBuffers.addLast(move encodedResponse)

  if isWebSocketUpgrade:
    if not clientDataEntry.upgradedToWebSocket:
      clientDataEntry.upgradedToWebSocket = true
      inc reactor.liveWebSocketCount
    let websocket = WebSocket(
      server: server,
      clientSocket: clientSocket,
      clientId: clientDataEntry.clientId,
      reactorIdx: reactor.id
    )
    withLock server.websocketQueuesLock:
      server.websocketQueues[websocket] = initDeque[WebSocketUpdate]()
      server.websocketClaimed[websocket] = false
    websocket.postWebSocketUpdate(WebSocketUpdate(event: OpenEvent))
    # Are there any sends that were waiting for this response?
    if clientDataEntry.sendsWaitingForUpgrade.len > 0:
      for encodedFrame in clientDataEntry.sendsWaitingForUpgrade.mitems:
        if clientDataEntry.closeFrameQueuedAt > 0:
          server.log(DebugLevel, "Dropped message after WebSocket close")
          reactor.forgetQueuedBytes(encodedFrame)
        else:
          let frameIsClose = encodedFrame.isCloseFrame
          clientDataEntry.outgoingBuffers.addLast(move encodedFrame)
          if frameIsClose:
            reactor.noteCloseQueued(clientDataEntry)
      clientDataEntry.sendsWaitingForUpgrade.setLen(0)
  # Performance row 3: write it now, in this pass, instead of waking
  # the loop again for a Write event. Anything the socket does not
  # take stays queued with Write armed.
  if reactor.writeQueuedNow(clientSocket, clientDataEntry):
    return true
  # The next pipelined request, if the buffer already holds a
  # complete one, is parsed in this pass: no Read event is coming
  # for bytes the kernel already handed over.
  if not isStreamContinuation:
    reactor.schedulePipelinedParse(clientSocket, clientDataEntry)
  false

proc sweepTimeouts(
  reactor: Reactor,
  needClosing: var HashSet[SocketHandle]
) {.raises: [IOSelectorsException], gcsafe.} =
  ## Closes HTTP connections owned by this reactor that have been silent past
  ## the deadline for the phase they are in. A timeout of 0 disables that deadline.
  let
    server = reactor.server
    now = reactor.loopNow()
  for clientSocket in reactor.clientSockets:
    if clientSocket in needClosing:
      continue
    let dataEntry = reactor.selector.getData(clientSocket)
    if dataEntry.upgradedToWebSocket:
      if dataEntry.closeFrameSentAt > 0 and
        epochTime() - dataEntry.closeFrameSentAt > webSocketCloseDeadline:
        server.log(DebugLevel, "Closed WebSocket, close deadline")
        dataEntry.markClose(crWebSocketDeadline)
        needClosing.incl(clientSocket)
        continue
      if dataEntry.closeFrameSentAt == 0 and dataEntry.closeFrameQueuedAt > 0 and
        epochTime() - dataEntry.closeFrameQueuedAt > webSocketCloseDeadline:
        server.log(DebugLevel, "Closed WebSocket, close deadline")
        dataEntry.markClose(crWebSocketQueuedClose)
        needClosing.incl(clientSocket)
        continue
      if dataEntry.closeFrameQueuedAt == 0 and dataEntry.closeFrameSentAt == 0 and
        server.websocketIdleTimeout > 0 and
        float64(now - dataEntry.lastActivityAt) / 1e9 > server.websocketIdleTimeout:
        server.log(DebugLevel, "Closed WebSocket, idle deadline")
        dataEntry.markClose(crWebSocketIdleTimeout)
        needClosing.incl(clientSocket)
        continue
      continue
    if dataEntry.outgoingBuffers.len > 0:
      if server.writeTimeout > 0 and
        float64(now - dataEntry.lastActivityAt) / 1e9 > server.writeTimeout:
        server.log(DebugLevel, "Dropped connection, write deadline")
        dataEntry.markClose(crWriteTimeout)
        needClosing.incl(clientSocket)
      continue
    if dataEntry.requestCounter > 0:
      # A request in flight belongs to its handler.
      continue
    if dataEntry.readClosed:
      needClosing.incl(clientSocket)
      dataEntry.markClose(crHalfCloseSweep)
      continue
    let (timeout, deadlineName, since) =
      if dataEntry.requestState.headersParsed:
        (server.bodyTimeout, "body", dataEntry.phaseStartedAt)
      elif dataEntry.bytesReceived > 0:
        (server.headerTimeout, "header", dataEntry.phaseStartedAt)
      else:
        (server.idleTimeout, "idle", dataEntry.lastActivityAt)
    let startAt = if since > 0: since else: dataEntry.lastActivityAt
    if timeout > 0 and
      float64(now - startAt) / 1e9 > timeout:
      server.log(DebugLevel, "Dropped connection, ", deadlineName, " deadline")
      dataEntry.markClose(
        if deadlineName == "body": crBodyTimeout
        elif deadlineName == "header": crHeaderTimeout
        else: crIdleTimeout
      )
      needClosing.incl(clientSocket)

  # Heal stale `activeWebSockets` entries whose connection closed before the
  # handler finished registering them. Skip the lock and set copy whenever no
  # upgrade-race mismatch exists (`activeWebSocketsLen <= liveWebSocketCount`).
  if reactor.activeWebSocketsLen.load(moAcquire) > reactor.liveWebSocketCount:
    var staleWebSockets: seq[WebSocket]
    withLock reactor.sendQueueLock:
      if reactor.activeWebSockets.len > reactor.liveWebSocketCount:
        for websocket in reactor.activeWebSockets:
          staleWebSockets.add websocket
    if staleWebSockets.len > 0:
      for websocket in staleWebSockets:
        if reactor.liveWebSocket(websocket):
          continue
        withLock reactor.sendQueueLock:
          reactor.activeWebSockets.excl(websocket)
          reactor.activeWebSocketsLen.store(
            reactor.activeWebSockets.len, moRelease
          )
          reactor.queuedBytes.del(websocket)
          reactor.closingWebSockets.excl(websocket)

proc beginShutdownDrain(reactor: Reactor) {.raises: [], gcsafe.} =
  ## `close()` was called and a drain window is configured: stop accepting and
  ## stop reading on this reactor, while still draining in-flight responses.
  let server = reactor.server
  reactor.draining = true
  reactor.drainDeadlineAt = epochTime() + server.shutdownDrainTimeout
  # Snapshot pre-drain close reasons before idle keep-alive connections close
  # as `crDraining`; `destroy()` aggregates all reactors once they exit.
  reactor.preDrainCloseReasons = reactor.closeReasons
  reactor.preDrainCaptured = true
  if reactor.socket != osInvalidSocket and reactor.socket.int != 0 and
    not reactor.listenerClosed:
    try:
      reactor.selector.unregister(reactor.socket)
    except Exception:
      server.log(DebugLevel, "Error unregistering server socket")
    reactor.socket.close()
    reactor.listenerClosed = true
  for clientSocket in reactor.clientSockets:
    try:
      let dataEntry = reactor.selector.getData(clientSocket)
      if dataEntry.upgradedToWebSocket and dataEntry.closeFrameQueuedAt == 0 and
        not dataEntry.closeFrameSent:
        let ws = WebSocket(
          server: server,
          clientSocket: clientSocket,
          clientId: dataEntry.clientId,
          reactorIdx: reactor.id
        )
        withLock reactor.sendQueueLock:
          reactor.closingWebSockets.incl(ws)
        var close = closeFrame(
          clientSocket, dataEntry.clientId, webSocketGoingAwayCloseCode
        )
        close.closeConnection = true
        dataEntry.outgoingBuffers.addLast(move close)
        reactor.noteCloseQueued(dataEntry)
      reactor.setSocketEvents(
        clientSocket,
        dataEntry,
        if dataEntry.outgoingBuffers.len > 0: {Write} else: {}
      )
    except Exception:
      server.log(DebugLevel, "Error updating draining client socket")

proc registerAcceptedClient(
  reactor: Reactor,
  clientSocket: SocketHandle,
  remoteAddress: sink string,
  countedInActive: bool
): DataEntry {.raises: [IOSelectorsException], gcsafe.} =
  inc reactor.nextClientId
  let dataEntry = DataEntry(kind: ClientSocketEntry)
  dataEntry.clientId = reactor.nextClientId
  dataEntry.remoteAddress = move remoteAddress
  dataEntry.lastActivityAt = reactor.loopNow()
  dataEntry.armedEvents = {Read}
  dataEntry.countedInActive = countedInActive
  try:
    reactor.selector.registerHandle2(clientSocket, {Read}, dataEntry)
  except IOSelectorsException as e:
    clientSocket.close()
    if countedInActive:
      discard reactor.server.activeConnections.fetchSub(1, moRelaxed)
    raise e
  reactor.clientSockets.incl(clientSocket)
  inc reactor.acceptedConnections
  dataEntry

proc loopForever(reactor: Reactor) {.raises: [OSError, IOSelectorsException], gcsafe.} =
  let server = reactor.server
  var
    readyKeys: array[maxEventsPerSelectLoop, ReadyKey]
    receivedFrom, sentTo: seq[SocketHandle]
    pendingTasks: seq[PendingRequest]
    needClosing: HashSet[SocketHandle]
    encodedResponses: seq[OutgoingBuffer]
    encodedFrames: seq[OutgoingBuffer]
    incomingConns: seq[IncomingConnection]
    lastTimeoutSweepAt = getMonoTime().ticks
  while true:
    receivedFrom.setLen(0)
    sentTo.setLen(0)
    pendingTasks.setLen(0)
    needClosing.clear()
    encodedResponses.setLen(0)
    encodedFrames.setLen(0)
    incomingConns.setLen(0)

    var selectTimeout =
      if reactor.pipelinedPending.len > 0:
        # A pipelined request is waiting to be parsed with bytes already in its
        # buffer: there is no new event to wait for, so make this pass.
        0
      elif server.idleTimeout > 0 or server.headerTimeout > 0 or
        server.bodyTimeout > 0 or server.writeTimeout > 0 or
        server.websocketIdleTimeout > 0 or
        reactor.closeDancesPending > 0 or
        reactor.goneEventQueuesPending > 0 or reactor.draining or
        server.awaitingDispatchPending.load(moRelaxed) > 0:
        timeoutSweepIntervalMs
      else:
        -1
    var armedSelect = false
    if selectTimeout != 0:
      if reactor.responseQueueNonEmpty.load(moAcquire) or
        reactor.sendQueueNonEmpty.load(moAcquire) or
        (reactor.incomingEvent != nil and
          reactor.incomingQueueNonEmpty.load(moAcquire)):
        selectTimeout = 0
      else:
        reactor.ioInSelect.store(true, moSequentiallyConsistent)
        if reactor.responseQueueNonEmpty.load(moSequentiallyConsistent) or
          reactor.sendQueueNonEmpty.load(moSequentiallyConsistent) or
          (reactor.incomingEvent != nil and
            reactor.incomingQueueNonEmpty.load(moSequentiallyConsistent)):
          reactor.ioInSelect.store(false, moSequentiallyConsistent)
          selectTimeout = 0
        else:
          armedSelect = true

    let readyCount = reactor.selector.selectInto(selectTimeout, readyKeys)
    if armedSelect:
      reactor.ioInSelect.store(false, moSequentiallyConsistent)
    let passNow = getMonoTime().ticks
    reactor.passNow = passNow

    # Collapse these events into simple flags
    var
      responseQueuedTriggered, sendQueuedTriggered, shutdownTriggered: bool
      incomingTriggered: bool
    for i in 0 ..< readyCount:
      let readyKey = readyKeys[i]
      if User in readyKey.events:
        let eventDataEntry = reactor.selector.getData(readyKey.fd)
        if eventDataEntry.event == reactor.responseQueued:
          responseQueuedTriggered = true
        elif eventDataEntry.event == reactor.sendQueued:
          sendQueuedTriggered = true
        elif eventDataEntry.event == reactor.shutdown:
          shutdownTriggered = true
        elif reactor.incomingEvent != nil and
          eventDataEntry.event == reactor.incomingEvent:
          incomingTriggered = true

    if incomingTriggered or
      (reactor.incomingEvent != nil and
        reactor.incomingQueueNonEmpty.load(moAcquire)):
      withLock reactor.incomingLock:
        if incomingTriggered:
          reactor.incomingEventArmed = false
        reactor.incomingQueueNonEmpty.store(false, moSequentiallyConsistent)
        swap(reactor.incomingQueue, incomingConns)

      for conn in incomingConns.mitems:
        if reactor.draining or
          server.lifecycleState.load(moAcquire) != ssServing.uint8:
          conn.clientSocket.close()
          discard server.activeConnections.fetchSub(1, moRelaxed)
          inc reactor.closeReasons[crDraining]
        else:
          try:
            discard reactor.registerAcceptedClient(
              conn.clientSocket, move conn.remoteAddress, countedInActive = true
            )
          except Exception:
            inc reactor.closeReasons[crSelectorError]
            server.log(DebugLevel, "Error registering accepted client socket")

    if responseQueuedTriggered or reactor.responseQueueNonEmpty.load(moAcquire):
      # If we have responses queued move them to the outgoing buffer queue of
      # the appropriate socket and update the socket selector to include Write

      withLock reactor.responseQueueLock:
        if responseQueuedTriggered:
          reactor.responseEventArmed = false
        reactor.responseQueueNonEmpty.store(false, moSequentiallyConsistent)
        swap(reactor.responseQueue, encodedResponses)

      for encodedResponse in encodedResponses.mitems:
        let
          clientSocket = encodedResponse.clientSocket
          clientId = encodedResponse.clientId
        if clientSocket in reactor.selector:
          let clientDataEntry =
            reactor.selector.getData(clientSocket)
          if clientId == clientDataEntry.clientId:
            if reactor.deliverResponse(
              clientSocket, clientDataEntry, move encodedResponse
            ):
              needClosing.incl(clientSocket)
          else:
            # Was this file descriptor reused for a different client?
            server.log(DebugLevel, "Dropped response to disconnected client")
        else:
          server.log(DebugLevel, "Dropped response to disconnected client")

    if sendQueuedTriggered or reactor.sendQueueNonEmpty.load(moAcquire):
      # If we have any sends queued move them to the outgoing buffer queue of
      # the appropriate socket and update the socket selector to include Write

      withLock reactor.sendQueueLock:
        if sendQueuedTriggered:
          reactor.sendEventArmed = false
        reactor.sendQueueNonEmpty.store(false, moSequentiallyConsistent)
        swap(reactor.sendQueue, encodedFrames)

      for encodedFrame in encodedFrames.mitems:
        let
          clientSocket = encodedFrame.clientSocket
          clientId = encodedFrame.clientId
          isCloseFrame = encodedFrame.isCloseFrame
        if clientSocket in needClosing:
          reactor.forgetQueuedBytes(encodedFrame)
          continue
        if clientSocket in reactor.selector:
          let clientDataEntry =
            reactor.selector.getData(clientSocket)
          if clientId == clientDataEntry.clientId:
            # Have we sent the upgrade response yet?
            if clientDataEntry.upgradedToWebSocket:
              if clientDataEntry.closeFrameQueuedAt > 0:
                server.log(DebugLevel, "Dropped message after WebSocket close")
                reactor.forgetQueuedBytes(encodedFrame)
              else:
                if clientDataEntry.outgoingBuffers.len == 0:
                  clientDataEntry.lastActivityAt = passNow
                clientDataEntry.outgoingBuffers.addLast(move encodedFrame)
                if isCloseFrame:
                  reactor.noteCloseQueued(clientDataEntry)
                if reactor.writeQueuedNow(clientSocket, clientDataEntry):
                  needClosing.incl(clientSocket)
            else:
              # If we haven't, queue this to wait for the upgrade response
              clientDataEntry.sendsWaitingForUpgrade.add(move encodedFrame)
          else:
            # Was this file descriptor reused for a different client?
            server.log(DebugLevel, "Dropped message to disconnected client")
            reactor.forgetQueuedBytes(encodedFrame)
        else:
          server.log(DebugLevel, "Dropped message to disconnected client")
          reactor.forgetQueuedBytes(encodedFrame)

    if shutdownTriggered:
      if server.shutdownDrainTimeout <= 0:
        # No drain: stop this reactor immediately; serve() joins and destroys.
        return
      if not reactor.draining:
        reactor.beginShutdownDrain()

    # This is the main client socket select loop
    for i in 0 ..< readyCount:
      let readyKey = readyKeys[i]

      if reactor.socket != osInvalidSocket and reactor.socket.int != 0 and
        readyKey.fd == reactor.socket.int:
        if reactor.listenerClosed or
          server.lifecycleState.load(moAcquire) != ssServing.uint8:
          # A drain that began in this same pass already closed and
          # unregistered the listener, but this key was collected before it.
          continue
        # We should have a new client socket to accept
        if Read in readyKey.events:
          for _ in 0 ..< maxAcceptsPerPass:
            if server.lifecycleState.load(moAcquire) != ssServing.uint8:
              break
            let (clientSocket, remoteAddress) =
              when defined(posix) and not defined(nimdoc):
                var
                  sockAddr: Sockaddr_storage
                  addrLen = sizeof(sockAddr).SockLen
                let socket =
                  when defined(linux):
                    accept4(
                      reactor.socket,
                      cast[ptr SockAddr](sockAddr.addr),
                      addrLen.addr,
                      SOCK_CLOEXEC or SOCK_NONBLOCK
                    )
                  else:
                    # Call posix.accept directly so errno (EAGAIN/EWOULDBLOCK)
                    # is never clobbered by nativesockets.accept's setInheritable
                    # on osInvalidSocket.
                    posix.accept(
                      reactor.socket,
                      cast[ptr SockAddr](sockAddr.addr),
                      addrLen.addr
                    )
                let sockAddrStr =
                  if socket != osInvalidSocket:
                    try:
                      getAddrString(cast[ptr SockAddr](sockAddr.addr))
                    except Exception:
                      ""
                  else:
                    ""
                (socket, sockAddrStr)
              else:
                reactor.socket.accept()

            if clientSocket == osInvalidSocket:
              let err = osLastError()
              when defined(windows):
                if err.cint == WSAEWOULDBLOCK:
                  break
              elif defined(posix):
                if err.cint == EAGAIN or err.cint == EWOULDBLOCK or
                  err.cint == EINTR:
                  break
              let count = server.acceptFailures.fetchAdd(1, moRelaxed) + 1
              if shouldLogRateLimited(server.lastAcceptFailureLogAt, passNow):
                server.log(
                  ErrorLevel,
                  "Error accepting client connection: ",
                  osErrorMsg(err), " (", $count,
                  " accept failures so far)"
                )
              break

            when not defined(linux):
              # Not needed on linux where we can use SOCK_CLOEXEC or SOCK_NONBLOCK
              when declared(setInheritable):
                discard setInheritable(clientSocket, false)
              clientSocket.setBlocking(false)
            server.setNoSigPipe(clientSocket)

            if not server.tryAcquireConnectionSlot():
              # Past the global cap: register the socket on this reactor only
              # far enough to write one 503 response and close it.
              let count =
                server.rejectedConnections.fetchAdd(1, moRelaxed) + 1
              if shouldLogRateLimited(server.lastRejectedLogAt, passNow):
                server.log(
                  DebugLevel,
                  "Answered 503, at maxConnections ", $server.maxConnections,
                  " (", $count, " connections rejected so far)"
                )
              let dataEntry = reactor.registerAcceptedClient(
                clientSocket, "", countedInActive = false
              )
              dataEntry.markClose(crMaxConnections)
              discard reactor.rejectHttp(clientSocket, dataEntry, 503)
              continue

            if server.tcpNoDelay:
              server.setNoDelay(clientSocket)

            when defined(linux) and not defined(nimdoc):
              discard reactor.registerAcceptedClient(
                clientSocket, remoteAddress, countedInActive = true
              )
            else:
              if server.ioThreads == 1:
                discard reactor.registerAcceptedClient(
                  clientSocket, remoteAddress, countedInActive = true
                )
              else:
                let targetIdx = reactor.rrNextReactor mod server.ioThreads
                inc reactor.rrNextReactor
                if targetIdx == 0:
                  discard reactor.registerAcceptedClient(
                    clientSocket, remoteAddress, countedInActive = true
                  )
                else:
                  server.reactors[targetIdx].enqueueIncoming(
                    clientSocket, remoteAddress
                  )
      else: # Client socket
        if readyKey.fd.SocketHandle in needClosing:
          # A same-pass write earlier in this loop already decided this
          # connection is done: it must not read or write again.
          continue
        if Error in readyKey.events:
          let dataEntry = reactor.selector.getData(readyKey.fd)
          if Read notin readyKey.events or dataEntry.upgradedToWebSocket:
            dataEntry.markClose(crErrorEvent)
            needClosing.incl(readyKey.fd.SocketHandle)
            continue

        let dataEntry = reactor.selector.getData(readyKey.fd)

        if Read in readyKey.events and not reactor.draining:
          # Acquire from the idle pool on first read, or expand if full
          if dataEntry.recvBuf.len == 0:
            dataEntry.recvBuf = reactor.acquireRecvBuf()
          elif dataEntry.bytesReceived == dataEntry.recvBuf.len:
            dataEntry.recvBuf.setLen(dataEntry.recvBuf.len * 2)

          let bytesReceived = readyKey.fd.SocketHandle.recv(
            dataEntry.recvBuf[dataEntry.bytesReceived].addr,
            (dataEntry.recvBuf.len - dataEntry.bytesReceived).cint,
            0
          )
          if bytesReceived > 0:
            discard server.totalBytesRead.fetchAdd(bytesReceived.int, moRelaxed)
            if not dataEntry.upgradedToWebSocket and
              not dataEntry.requestState.headersParsed and
              dataEntry.bytesReceived == 0:
              dataEntry.phaseStartedAt = passNow
            dataEntry.bytesReceived += bytesReceived
            dataEntry.lastActivityAt = passNow
            receivedFrom.add(readyKey.fd.SocketHandle)
          elif bytesReceived == 0 and not dataEntry.upgradedToWebSocket:
            dataEntry.readClosed = true
            reactor.releaseRecvBuf(dataEntry)
            if dataEntry.requestCounter == 0 and
              dataEntry.outgoingBuffers.len == 0:
              if reactor.closeReadClosedOrParse(
                readyKey.fd.SocketHandle, dataEntry
              ):
                needClosing.incl(readyKey.fd.SocketHandle)
                continue
            try:
              reactor.setSocketEvents(
                readyKey.fd.SocketHandle,
                dataEntry,
                if dataEntry.outgoingBuffers.len > 0: {Write} else: {}
              )
            except Exception:
              dataEntry.markClose(crSelectorError)
              needClosing.incl(readyKey.fd.SocketHandle)
            continue
          else:
            dataEntry.markClose(crRecvError)
            when defined(posix):
              inc reactor.recvErrorErrnos.mgetOrPut(osLastError().cint, 0)
            needClosing.incl(readyKey.fd.SocketHandle)
            continue

        if Write in readyKey.events and dataEntry.outgoingBuffers.len > 0:
          case reactor.trySendHead(readyKey.fd.SocketHandle, dataEntry)
          of srSent:
            sentTo.add(readyKey.fd.SocketHandle)
          of srWouldBlock:
            # Transient backpressure or spurious readiness: keep Write armed.
            discard
          of srError:
            dataEntry.markClose(crSendError)
            needClosing.incl(readyKey.fd.SocketHandle)
            continue
        elif Write in readyKey.events:
          # Write armed with nothing to send: drop it, or the selector reports
          # this socket writable on every pass for nothing.
          reactor.setSocketEvents(
            readyKey.fd.SocketHandle, dataEntry, readableEvents(reactor, dataEntry)
          )

    for clientSocket in receivedFrom:
      if clientSocket in needClosing:
        continue
      let
        dataEntry = reactor.selector.getData(clientSocket)
        needsClosing = reactor.afterRecv(clientSocket, dataEntry, pendingTasks)
      if needsClosing:
        needClosing.incl(clientSocket)
      else:
        reactor.releaseRecvBuf(dataEntry)

    for clientSocket in sentTo:
      if clientSocket in needClosing:
        continue
      let
        dataEntry = reactor.selector.getData(clientSocket)
        needsClosing = reactor.afterSend(clientSocket, dataEntry)
      if needsClosing:
        needClosing.incl(clientSocket)

    if not reactor.draining:
      reactor.drainPipelinedParse(needClosing, pendingTasks)

    reactor.flushPendingTasks(pendingTasks)

    if passNow - lastTimeoutSweepAt >= timeoutSweepIntervalMs * 1_000_000:
      lastTimeoutSweepAt = passNow
      reactor.sweepTimeouts(needClosing)
      reactor.dispatchPendingWebSockets()

    if reactor.draining:
      for clientSocket in reactor.clientSockets:
        if clientSocket in needClosing:
          continue
        let dataEntry = reactor.selector.getData(clientSocket)
        if dataEntry.requestCounter == 0 and
          dataEntry.outgoingBuffers.len == 0:
          dataEntry.markClose(crDraining)
          needClosing.incl(clientSocket)

    for clientSocket in needClosing:
      let dataEntry = reactor.selector.getData(clientSocket)
      if dataEntry.recvBuf.len == initialRecvBufLen and
        reactor.recvBufPool.len < maxRecvBufPool:
        reactor.recvBufPool.add(move dataEntry.recvBuf)
      else:
        dataEntry.recvBuf = ""
      reactor.noteClose(dataEntry)
      try:
        reactor.selector.unregister(clientSocket)
      except Exception:
        server.log(DebugLevel, "Error unregistering client socket")
      finally:
        clientSocket.close()
        reactor.clientSockets.excl(clientSocket)
        if dataEntry.countedInActive:
          dataEntry.countedInActive = false
          discard server.activeConnections.fetchSub(1, moRelaxed)
      withLock reactor.sendQueueLock:
        let key = WebSocket(
          server: server,
          clientSocket: clientSocket,
          clientId: dataEntry.clientId,
          reactorIdx: reactor.id
        )
        reactor.queuedBytes.del(key)
        reactor.closingWebSockets.excl(key)
        reactor.activeWebSockets.excl(key)
        reactor.activeWebSocketsLen.store(
          reactor.activeWebSockets.len, moRelease
        )
      if dataEntry.closeDanceCounted and reactor.closeDancesPending > 0:
        dec reactor.closeDancesPending
      if dataEntry.upgradedToWebSocket:
        if reactor.liveWebSocketCount > 0:
          dec reactor.liveWebSocketCount
        let websocket = WebSocket(
          server: server,
          clientSocket: clientSocket,
          clientId: dataEntry.clientId,
          reactorIdx: reactor.id
        )
        withLock server.websocketQueuesLock:
          if websocket in server.websocketQueues and
            websocket notin server.websocketGoneSince:
            server.websocketGoneSince[websocket] = epochTime()
            inc reactor.goneEventQueuesPending
        if not dataEntry.closeFrameSent:
          var error = WebSocketUpdate(event: ErrorEvent)
          websocket.postWebSocketUpdate(error)
        var close = WebSocketUpdate(event: CloseEvent)
        websocket.postWebSocketUpdate(close)

    reactor.releaseGoneWebSocketQueues()

    if reactor.draining:
      if reactor.clientSockets.len == 0:
        return
      if epochTime() >= reactor.drainDeadlineAt:
        server.log(
          InfoLevel,
          "Shutdown drain deadline reached, closing ",
          $reactor.clientSockets.len, " connection(s)"
        )
        for clientSocket in reactor.clientSockets:
          try:
            reactor.selector.getData(clientSocket).markClose(crDrainDeadline)
          except Exception:
            discard
        return

proc reactorProc(reactor: Reactor) {.thread, raises: [].} =
  let server = reactor.server
  defer:
    discard server.exitedReactors.fetchAdd(1, moRelease)
  try:
    reactor.loopForever()
  except Exception as e:
    server.log(ErrorLevel, e.msg & "\n" & e.getStackTrace())
    server.reactorFailed.store(true, moRelease)
    for r in server.reactors:
      if r != nil and r.shutdown != nil:
        server.trigger(r.shutdown)

proc listenerBindTarget(
  address: string
): tuple[address: string, domain: Domain] {.raises: [].} =
  let normalized =
    if address.len >= 2 and address[0] == '[' and address[^1] == ']':
      address[1 .. ^2]
    else:
      address
  let domain =
    if ':' in normalized: Domain.AF_INET6
    else: Domain.AF_INET
  (normalized, domain)

proc createListenerSocket(
  address: string,
  port: Port,
  reusePort: bool
): SocketHandle {.raises: [OSError].} =
  let (bindAddress, domain) = listenerBindTarget(address)
  result = createNativeSocket(
    domain,
    SockType.SOCK_STREAM,
    Protocol.IPPROTO_TCP,
    false
  )
  if result == osInvalidSocket:
    raiseOSError(osLastError())
  try:
    result.setBlocking(false)
    result.setSockOptInt(SOL_SOCKET, SO_REUSEADDR, 1)
    when defined(posix) and not defined(nimdoc):
      if domain == Domain.AF_INET6 and bindAddress == "::":
        try:
          result.setSockOptInt(IPPROTO_IPV6.int, IPV6_V6ONLY.int, 0)
        except OSError:
          discard # OS may disallow clearing IPV6_V6ONLY; continue IPv6-only
    when defined(linux) and not defined(nimdoc):
      if reusePort:
        result.setSockOptInt(SOL_SOCKET, SO_REUSEPORT, 1)

    let ai = getAddrInfo(
      bindAddress,
      port,
      domain,
      SockType.SOCK_STREAM,
      Protocol.IPPROTO_TCP,
    )
    try:
      if bindAddr(result, ai.ai_addr, ai.ai_addrlen.SockLen) < 0:
        raiseOSError(osLastError())
    finally:
      freeAddrInfo(ai)

    if nativesockets.listen(result, listenBacklogLen) < 0:
      raiseOSError(osLastError())
  except OSError:
    result.close()
    raise

proc waitCloseSignaling(server: Server) {.raises: [].} =
  ## Ensures any concurrent `close()` that won `ssServing -> ssClosing` has
  ## finished iterating `server.reactors` before `destroy()` frees them.
  var expected = ssServing.uint8
  if not server.lifecycleState.compareExchange(
    expected, ssClosed.uint8, moAcquireRelease, moAcquire
  ):
    if expected == ssClosing.uint8:
      while not server.closeSignalingDone.load(moAcquire):
        sleep(1)

proc close*(server: Server) {.raises: [], gcsafe.} =
  ## Cleanly stops and deallocates the server.
  ## In-flight request handler calls will be allowed to finish.
  ## No additional handler calls will be dispatched even if they are queued.
  ## Safe to call concurrently from multiple threads while the server is running.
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
          if r != nil and r.shutdown != nil:
            server.trigger(r.shutdown)
        server.closeSignalingDone.store(true, moRelease)
        return
    else:
      return

proc serve*(
  server: Server,
  port: Port,
  address = "localhost"
) {.raises: [QummyError].} =
  ## The server will serve on the address and port. The default address is
  ## localhost. Use "0.0.0.0" for IPv4 wildcard or "::" for IPv6/dual-stack
  ## wildcard (with caution), or "::1" for IPv6 loopback.
  ## This call does not return unless server.close() is called from another
  ## thread.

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
    # Stop any secondary reactors already spawned before destroying shared state.
    for i in 1 ..< server.reactorThreadsStarted + 1:
      server.trigger(server.reactors[i].shutdown)
    for i in 0 ..< server.reactorThreadsStarted:
      joinThread(server.reactorThreads[i])
    server.waitCloseSignaling()
    server.destroy(true)
    raise currentExceptionAsQummyError()

  server.serving.store(true, moRelease)

  var loopFailed = false
  try:
    server.reactors[0].loopForever()
  except Exception as e:
    loopFailed = true
    server.log(ErrorLevel, e.msg & "\n" & e.getStackTrace())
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

proc newServer*(
  handler: RequestHandler,
  websocketHandler: WebSocketHandler = nil,
  logHandler: LogHandler = nil,
  workerThreads = max(countProcessors() * 10, 1),
  maxHeadersLen = 8 * 1024, # 8 KB
  maxBodyLen = 1024 * 1024, # 1 MB
  maxMessageLen = 64 * 1024, # 64 KB
  maxConnections = 4096,
  maxQueuedTasks = 4096,
  maxQueuedBytes = 4 * 1024 * 1024, # 4 MB, WebSocket bytes queued per connection
  maxQueuedEventBytes = defaultMaxQueuedEventBytes,
  maxAwaitingDispatch = defaultMaxAwaitingDispatch,
  tcpNoDelay = true,
  headerTimeout = 10.0, # Seconds
  bodyTimeout = 60.0, # Seconds
  idleTimeout = 10.0, # Seconds
  shutdownDrainTimeout = 10.0, # Seconds
  writeTimeout = 30.0, # Seconds
  websocketIdleTimeout = 0.0, # Seconds
  inlineHandler = false,
  ioThreads = 1
): Server {.raises: [QummyError].} =
  ## Creates a new HTTP server. The request handler will be called for incoming
  ## HTTP requests. The WebSocket handler will be called for WebSocket events.
  ## Calls to the HTTP, WebSocket and log handlers are made from worker threads
  ## (unless `inlineHandler` is enabled, see below).
  ## WebSocket events are dispatched serially per connection. This means your
  ## WebSocket handler must return from a call before the next call will be
  ## dispatched for the same connection.
  ##
  ## `workerThreads` defaults to `max(countProcessors() * 10, 1)` to preserve
  ## high concurrency for blocking handlers (database queries, upstream RPCs,
  ## disk I/O), where throughput scales linearly with worker count. For fast
  ## CPU-bound or in-memory APIs, lower `workerThreads` to roughly `1..2x`
  ## cores (or `2..8` threads) to reduce lock contention and wakeup overhead
  ## and improve tail latency.
  ##
  ## **WARNING (`inlineHandler`)**: `inlineHandler = true` is strictly opt-in
  ## for fast, non-blocking HTTP handlers only (in-memory lookups, health
  ## checks, static/cached responses). When enabled, HTTP handlers execute
  ## directly on the owning IO reactor thread and write responses inline with
  ## zero queue locks or wakeups — **any blocking I/O, sleep, or slow compute
  ## inside an inline handler will stall every connection on that reactor**.
  ## `workerThreads = 0` is safe when `inlineHandler = true` and
  ## `websocketHandler == nil` (WebSocket events still run on worker threads,
  ## so keep `workerThreads >= 1` whenever `websocketHandler != nil`).
  ##
  ## `ioThreads` sets the number of independent IO reactor loops (clamped to
  ## `>= 1`, default `1`). On Linux with `ioThreads > 1`, each reactor binds
  ## its own `SO_REUSEPORT` listening socket so the kernel distributes accepts
  ## directly across reactors. On macOS, BSD, and Windows, reactor 0 accepts
  ## connections and round-robins them across all reactors. `maxConnections`
  ## is enforced globally across all reactors.
  ##
  ## Every connection has HTTP deadlines, in seconds. A client that sends
  ## nothing at all, or that is done with a request and sends no next one on
  ## the same keep-alive connection, is closed after `idleTimeout` of silence.
  ## `headerTimeout` and `bodyTimeout` bound the total duration of the header
  ## and body phases respectively (so 1-byte trickles cannot hold a slot
  ## indefinitely), while `writeTimeout` closes slow readers whose outgoing
  ## buffers make no progress. A deadline of 0 disables it.
  ##
  ## Two bounds keep the server from outgrowing the machine. `maxConnections`
  ## is how many client sockets are served at once; a connection past it is
  ## answered 503 with `Connection: close` and counted, never read. Beyond
  ## `maxQueuedTasks` waiting requests the next one is answered 503 rather than
  ## queued: before this, 5,000 queued requests held 94MB and every later
  ## request waited behind them. Both defaults are 4096: high enough that a
  ## normal burst never reaches either, low enough to sit under the descriptor
  ## ceiling of a small VPS, and the queue depth matches the connection cap so
  ## one queued request per connection is still allowed. A bound of 0 or less
  ## disables it, which is the behaviour before these options existed. Both bounds count their
  ## rejections and log at most one line per interval. When `accept` itself
  ## fails (the usual cause is the descriptor limit) there is no socket to
  ## answer, so that path is one rate-limited log line plus a counter.
  ##
  ## `maxQueuedBytes` bounds what one WebSocket peer can make the server hold.
  ## A peer that stops reading leaves every `send()` queued in memory; once those
  ## bytes would pass the bound the connection is closed with code 1013 (Try
  ## Again Later) instead of queued, and the frames queued ahead of the close are
  ## dropped. The default is 4 MB per connection: sixty-four messages at the
  ## default `maxMessageLen`, enough to absorb a real burst, and 4,096 such peers
  ## cost 16 GB only if every one of them stops reading at the same moment. The
  ## soak at 5 such peers reads a peak of about 20 MB against a 128 MB limit. A
  ## bound of 0 or less disables it and restores the old unbounded behaviour.
  ## `server.slowConsumersClosed()` reads the counter.
  ##
  ## `maxAwaitingDispatch` bounds the WebSockets whose events are waiting for a
  ## worker task because `maxQueuedTasks` was reached. Those events are retried
  ## by the select loop, which is what lets `onClose` arrive for a queue-full
  ## close; the bound keeps a task queue that stays full under connection churn
  ## from retaining one dead entry per connection and scanning them every pass.
  ## Past it the arriving connection's events are dropped, counted by
  ## `server.websocketsDropped()` and logged at most once per interval, and a
  ## retained entry whose socket is gone for longer than the retry deadline is
  ## dropped the same way. Unlike `maxConnections`, `maxQueuedTasks` and the two
  ## byte bounds, this one is not disabled by 0 or less: the set exists only so
  ## that it is bounded, and retaining every entry would be the unbounded
  ## behaviour it was added to remove. With `maxAwaitingDispatch <= 0` a
  ## connection is forgotten at its first undeliverable update.
  ##
  ## `maxQueuedEventBytes` bounds the incoming side of one WebSocket as well.
  ## Events a peer sends while no worker can take them are still queued, so a
  ## worker can deliver them and the `onClose` that follows; that queue is what
  ## `maxQueuedBytes` does not cover, because it counts what the server sends.
  ## Once those payload bytes would pass the bound, the connection is closed
  ## with code 1013 and its queued events are dropped instead of held. The
  ## default is 1 MB per connection: sixteen messages at the default
  ## `maxMessageLen`, enough to absorb a burst that fills the task queue. Before
  ## this bound, fifty such peers held 160 MB after every socket had closed.
  ## `server.retainedEventBytes()` reads what is held right now and
  ## `server.eventBytesDropped()` what was dropped; a bound of 0 or less
  ## disables it. The per-connection queue total reaching 0 means the state is
  ## gone: a process that still holds memory at that point is allocator
  ## high-water, not a leak.
  ##
  ## `shutdownDrainTimeout` is how long `close()` waits for the responses
  ## already in flight. On shutdown the server stops accepting and stops
  ## reading, so no new request is dispatched, but a handler that is already
  ## running still delivers its response and flushes it. Before this, shutdown
  ## destroyed the selector and every client socket at once, so a response a
  ## worker was about to produce was thrown away: a client that sent `/slow`
  ## and got `close()` at +300 ms read 0 bytes. The window closes when the last
  ## connection has nothing left to deliver, or when the deadline passes; a
  ## connection that never reads cannot hold the process open. A value of 0 or
  ## less destroys immediately, which is the behaviour before this option.
  ##
  ## A client that half-closes its side (`shutdown(SHUT_WR)`) after a complete
  ## request has finished sending: the server writes the response and closes,
  ## instead of treating the EOF as an abort and resetting the connection
  ## before the response is queued. A half-closed connection with a request in
  ## flight is kept until that request is answered, and one with nothing in
  ## flight and nothing half-sent is closed at once.

  if handler == nil:
    raise newException(QummyError, "The request handler must not be nil")

  var workerThreads = max(workerThreads, 0)
  when defined(qummyNoWorkers): # For testing, fuzzing etc
    workerThreads = 0

  let ioThreadCount = min(max(ioThreads, 1), int(high(uint16)))

  result = cast[Server](allocShared0(sizeof(ServerObj)))
  result.handler = handler
  result.websocketHandler = websocketHandler
  result.logHandler = if logHandler != nil: logHandler else: echoLogger
  result.maxHeadersLen = maxHeadersLen
  result.maxBodyLen = maxBodyLen
  result.maxMessageLen = maxMessageLen
  result.maxConnections = maxConnections
  result.maxQueuedTasks = maxQueuedTasks
  result.maxQueuedBytes = maxQueuedBytes
  result.maxQueuedEventBytes = maxQueuedEventBytes
  result.maxAwaitingDispatch = maxAwaitingDispatch
  result.tcpNoDelay = tcpNoDelay
  result.inlineHandler = inlineHandler
  result.ioThreads = ioThreadCount
  result.headerTimeout = headerTimeout
  result.bodyTimeout = bodyTimeout
  result.idleTimeout = idleTimeout
  result.writeTimeout = writeTimeout
  result.websocketIdleTimeout = websocketIdleTimeout
  result.shutdownDrainTimeout = shutdownDrainTimeout

  result.workerThreads.setLen(workerThreads)
  result.reactors.setLen(ioThreadCount)
  if ioThreadCount > 1:
    result.reactorThreads.setLen(ioThreadCount - 1)

  # Stuff that can fail
  try:
    initLock(result.taskQueueLock)
    initCond(result.taskQueueCond)
    initLock(result.websocketQueuesLock)
    result.locksInitialized = true

    for i in 0 ..< ioThreadCount:
      let r = cast[Reactor](allocShared0(sizeof(ReactorObj)))
      r.server = result
      r.id = i.uint16
      r.socket = osInvalidSocket
      result.reactors[i] = r

      r.responseQueued = newSelectEvent()
      r.sendQueued = newSelectEvent()
      r.shutdown = newSelectEvent()

      r.selector = newSelector[DataEntry]()

      let responseQueuedData = DataEntry(kind: EventEntry)
      responseQueuedData.event = r.responseQueued
      r.selector.registerEvent(r.responseQueued, responseQueuedData)

      let sendQueuedData = DataEntry(kind: EventEntry)
      sendQueuedData.event = r.sendQueued
      r.selector.registerEvent(r.sendQueued, sendQueuedData)

      let shutdownData = DataEntry(kind: EventEntry)
      shutdownData.event = r.shutdown
      r.selector.registerEvent(r.shutdown, shutdownData)

      when not defined(linux) or defined(nimdoc):
        if i > 0:
          r.incomingEvent = newSelectEvent()
          let incomingData = DataEntry(kind: EventEntry)
          incomingData.event = r.incomingEvent
          r.selector.registerEvent(r.incomingEvent, incomingData)

      initLock(r.responseQueueLock)
      initLock(r.sendQueueLock)
      initLock(r.incomingLock)
      r.locksInitialized = true

    for i in 0 ..< workerThreads:
      createThread(result.workerThreads[i], workerProc, result)
      inc result.threadsStarted
  except Exception:
    # Defect included: whatever was initialised is torn down before the
    # failure is reported, so a half-built server is never handed back.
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
  for r in server.reactors:
    if r == nil:
      continue
    withLock r.sendQueueLock:
      result += r.activeWebSockets.len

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
  withLock server.websocketQueuesLock:
    result = server.retainedEventBytes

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

proc responded*(request: Request): bool =
  ## Check if this request has been responded.
  ## Informational responses (1xx status codes) do not mark a request responded.
  # This is only safe to call on the request handler thread right now, improve?
  request.responded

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
