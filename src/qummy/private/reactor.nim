## Internal IO reactor event loop, send/drain state machine, timeout sweeps,
## and shutdown draining.
import common, http_conn, ip_limits, listener, response_io, server_types,
  stream_registry, workers, ws_conn,
  std/[atomics, deques, locks, monotimes, nativesockets, os, selectors, sets,
  tables]
when defined(windows):
  from std/winlean import WSAEWOULDBLOCK
elif defined(posix):
  from std/posix import EAGAIN, EWOULDBLOCK, EINTR, EMFILE, ENFILE, ENOMEM, ENOBUFS
const acceptFailureBackoffMs = 100
  ## Pause after an fd-exhaustion accept failure (EMFILE/ENFILE/ENOMEM/
  ## ENOBUFS); without it every reactor spins a core until fds free up.
const maxPipelinedParsesPerPass = 4096 # Safety cap across connections; leftovers wait in order
var
  deferredFlushes {.threadvar.}: seq[tuple[clientSocket: SocketHandle, dataEntry: DataEntry]]
  deferResponseFlush {.threadvar.}: bool
proc deferOutgoingFlush(
  reactor: Reactor, clientSocket: SocketHandle, dataEntry: DataEntry
) {.inline, raises: [].} =
  for entry in deferredFlushes:
    if entry.dataEntry == dataEntry:
      return
  deferredFlushes.add((clientSocket, dataEntry))

proc noteClose(reactor: Reactor, dataEntry: DataEntry) {.inline, gcsafe.} =
  inc reactor.closeReasons[dataEntry.closeReason]
proc printCloseReasons(server: Server) {.raises: [].} =
  ## One line per close reason at exit when `QUMMY_CLOSE_REASONS` is set in
  ## the environment; called once after all reactor loops have stopped.
  if server.impl.closeReasonsPrinted:
    return
  server.impl.closeReasonsPrinted = true
  if getEnv("QUMMY_CLOSE_REASONS") == "":
    return
  var
    reasons: array[CloseReason, int]
    total = 0
    accepted = 0
    errnos: Table[cint, int]
  for r in server.impl.reactors:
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
      $server.impl.acceptFailures.load(moRelaxed), " accept failure(s)"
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
  except CatchableError:
    discard # stderr is gone; there is nowhere left to report to
proc afterRecv(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  pendingTasks: var seq[PendingRequest]
): bool {.raises: [IOSelectorsException], gcsafe.} =
  if dataEntry.upgradedToWebSocket:
    reactor.afterRecvWebSocket(clientSocket, dataEntry)
  else:
    reactor.afterRecvHttp(clientSocket, dataEntry, pendingTasks)

proc headIsSent(dataEntry: DataEntry): bool {.inline.} =
  let outgoingBuffer = addr dataEntry.outgoingBuffers.peekFirst()
  outgoingBuffer.bytesSent == outgoingBuffer.buffer1.len +
    outgoingBuffer.buffer2.len and outgoingBuffer.fileRemaining <= 0
proc schedulePipelinedParse*(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry
) {.raises: [], gcsafe.}
proc closeReadClosedOrParse*(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry
): bool {.raises: [], gcsafe.} =
  ## Decides what a half-closed connection does once nothing is in flight
  ## and nothing is left to write. A half-close ends the peer's requests, not
  ## an abort: a request already in `recvBuf` is still owed an answer, so it
  ## is parsed here (no Read event will report those bytes again); bytes that
  ## cannot complete a request close now instead of at the idle deadline.
  ## Returns true when the connection must close.
  let server = reactor.server
  var parsed = 0
  while true:
    if dataEntry.requestCounter > 0 or dataEntry.outgoingBuffers.len > 0:
      return false
    if dataEntry.bytesReceived == 0 or reactor.draining or
      dataEntry.upgradedToWebSocket or dataEntry.httpRejected:
      dataEntry.markClose(crRecvEof)
      return true
    if server.config.inlineHandler and parsed >= maxRequestsPerRecvEvent:
      reactor.schedulePipelinedParse(clientSocket, dataEntry)
      return false
    var parsedRequest: Request
    case reactor.parseRequests(clientSocket, dataEntry, parsedRequest)
    of prDispatched:
      if server.config.inlineHandler:
        inc parsed
        if reactor.executeInlineRequest(dataEntry, parsedRequest):
          return true
        continue
      reactor.dispatch(clientSocket, dataEntry, parsedRequest)
      return false
    of prRejected:
      # A queued 400 is still owed before the connection can close.
      return false
    of prClose:
      dataEntry.markClose(crParserClose)
      return true
    of prWaitForData:
      dataEntry.markClose(crRecvEof)
      return true
proc releaseQueuedBytes(
  reactor: Reactor,
  clientSocket: SocketHandle,
  clientId: uint64,
  countedBytes: int
) {.raises: [], gcsafe.} =
  if countedBytes <= 0:
    return
  withLock reactor.sendQueueLock:
    let
      key = reactor.wsHandle(clientSocket, clientId)
      left = reactor.queuedBytes.getOrDefault(key) - countedBytes
    if left > 0:
      reactor.queuedBytes[key] = left
    else:
      reactor.queuedBytes.del(key)
proc forgetQueuedBytes*(reactor: Reactor, frame: OutgoingBuffer) {.inline, raises: [], gcsafe.} =
  ## The frame left the queue unwritten: its bytes no longer count toward
  ## the connection's `maxQueuedBytes`.
  reactor.releaseQueuedBytes(frame.clientSocket, frame.clientId, frame.countedBytes)
proc clearWebSocketState(reactor: Reactor, ws: WebSocket, clearQueuedBytes = true) {.raises: [], gcsafe.} =
  withLock reactor.sendQueueLock:
    if clearQueuedBytes:
      reactor.queuedBytes.del(ws)
    reactor.closingWebSockets.excl(ws)
    reactor.activeWebSockets.excl(ws)
    reactor.activeWebSocketsLen.store(reactor.activeWebSockets.len, moRelease)
proc afterSend*(reactor: Reactor, clientSocket: SocketHandle,
    dataEntry: DataEntry): bool {.raises: [IOSelectorsException], gcsafe.} =
  ## Internal: retires a fully sent head buffer and re-arms the socket;
  ## true when the connection must close.
  if dataEntry.outgoingBuffers.len == 0:
    return false
  let
    outgoingBuffer = addr dataEntry.outgoingBuffers.peekFirst()
    totalBytes = outgoingBuffer.buffer1.len + outgoingBuffer.buffer2.len
  if outgoingBuffer.bytesSent == totalBytes and outgoingBuffer.fileRemaining <= 0:
    let
      countedBytes = outgoingBuffer.countedBytes
      frameSocket = outgoingBuffer.clientSocket
      frameClientId = outgoingBuffer.clientId
      isCloseFrame = outgoingBuffer.isCloseFrame
      closeConnection = outgoingBuffer.closeConnection
    # Remove the sent buffer, releasing its file body (if any) exactly once.
    outgoingBuffer.closeOutgoingFile()
    dataEntry.outgoingBuffers.shrink(fromFirst = 1)
    reactor.releaseQueuedBytes(frameSocket, frameClientId, countedBytes)
    if isCloseFrame:
      # The dance is "we sent Close, the peer has to answer", timed from
      # when the frame went out; it counts as pending from when the frame was
      # queued (noteCloseQueued) so the sweep fires even if it never leaves.
      dataEntry.closeFrameSentAt = float64(reactor.loopNow()) / 1e9
    if closeConnection:
      dataEntry.markClose(crAfterSendClose)
      return true
  # A half-closed peer is owed nothing once the response has been flushed:
  # close instead of arming Read for a request that will never come.
  if dataEntry.outgoingBuffers.len == 0:
    reactor.releaseRecvBuf(dataEntry)
    if dataEntry.readClosed:
      if dataEntry.inInlineHandler:
        # The caller continues or closes iteratively, not via `afterSend`.
        reactor.setSocketEvents(clientSocket, dataEntry, {})
        return false
      if reactor.closeReadClosedOrParse(clientSocket, dataEntry):
        return true
      # The next buffered request was dispatched or blocked mid-write.
      reactor.setSocketEvents(
        clientSocket,
        dataEntry,
        if dataEntry.outgoingBuffers.len > 0: {Write} else: {}
      )
      return false
    reactor.setSocketEvents(
      clientSocket, dataEntry, readableEvents(reactor, dataEntry)
    )
proc sendQueuedHead(reactor: Reactor, clientSocket: SocketHandle,
    dataEntry: DataEntry): SendResult {.inline, raises: [], gcsafe.} =
  if dataEntry.outgoingBuffers.len > 1:
    reactor.trySendBatch(clientSocket, dataEntry)
  else:
    reactor.trySendHead(clientSocket, dataEntry)
proc writeQueuedNow*(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry
): bool {.raises: [IOSelectorsException], gcsafe.} =
  ## Writes the queued outgoing buffers in the pass that queued them instead
  ## of waiting for a Write event; a send the socket does not take stays
  ## armed for Write. Returns true when the connection must close; otherwise
  ## the selector mask is left correct: Write only while bytes remain.
  while dataEntry.outgoingBuffers.len > 0:
    if dataEntry.headIsSent():
      if reactor.afterSend(clientSocket, dataEntry):
        return true
      if dataEntry.outgoingBuffers.len == 0:
        # afterSend re-armed Read for a connection that has nothing left.
        return false
      continue
    let
      head = addr dataEntry.outgoingBuffers.peekFirst()
      wasFileStep = head.hasFile and
        head.bytesSent == head.buffer1.len + head.buffer2.len
    case reactor.sendQueuedHead(clientSocket, dataEntry)
    of srSent:
      if wasFileStep and head.fileRemaining > 0:
        # Cap each pass to one 512 KiB file step for connection fairness.
        break
    of srWouldBlock:
      break
    of srError:
      dataEntry.markClose(crSendError)
      return true
  if dataEntry.outgoingBuffers.len > 0:
    reactor.setSocketEvents(
      clientSocket, dataEntry, readableEvents(reactor, dataEntry) + {Write}
    )
proc deferResponseForBatch(reactor: Reactor, clientSocket: SocketHandle,
    dataEntry: DataEntry, isStreamContinuation, closeConnection: bool
): bool {.inline, raises: [], gcsafe.} =
  ## Only a response with another request already buffered behind it waits
  ## for the parse pass's batch; a lone response writes immediately.
  if deferResponseFlush and dataEntry.bytesReceived > 0 and
    not isStreamContinuation and not closeConnection:
    reactor.deferOutgoingFlush(clientSocket, dataEntry)
    return true
  false
proc flushOrDefer(reactor: Reactor, clientSocket: SocketHandle,
    dataEntry: DataEntry, isStreamContinuation, closeConnection: bool
): bool {.inline, raises: [IOSelectorsException], gcsafe.} =
  if reactor.deferResponseForBatch(clientSocket, dataEntry, isStreamContinuation, closeConnection):
    return false
  reactor.writeQueuedNow(clientSocket, dataEntry)
proc flushDeferredOutgoing(
  reactor: Reactor, needClosing: var HashSet[SocketHandle]
) {.raises: [IOSelectorsException], gcsafe.} =
  deferResponseFlush = false
  for i in 0 ..< deferredFlushes.len:
    let (clientSocket, dataEntry) = deferredFlushes[i]
    if clientSocket in needClosing or dataEntry.outgoingBuffers.len == 0:
      continue
    try:
      if reactor.writeQueuedNow(clientSocket, dataEntry):
        needClosing.incl(clientSocket)
    except IOSelectorsException:
      dataEntry.markClose(crSelectorError)
      needClosing.incl(clientSocket)
  deferredFlushes.setLen(0)
proc schedulePipelinedParse*(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry
) {.raises: [], gcsafe.} =
  ## A response for this connection has just been queued, so the next
  ## request already in `recvBuf` can be parsed now: no Read event will
  ## report those bytes again. `drainPipelinedParse` runs the parse after
  ## the ready sockets of the pass have had their turn.
  if not dataEntry.pipelinedQueued and
    dataEntry.requestCounter == 0 and dataEntry.bytesReceived > 0 and
    not dataEntry.httpRejected and not dataEntry.upgradedToWebSocket:
    dataEntry.pipelinedQueued = true
    reactor.pipelinedPending.addLast(
      (clientSocket: clientSocket, clientId: dataEntry.clientId)
    )
proc drainPipelinedParse*(
  reactor: Reactor,
  needClosing: var HashSet[SocketHandle],
  pendingTasks: var seq[PendingRequest]
) {.raises: [IOSelectorsException], gcsafe.} =
  ## Parses requests that were already in `recvBuf` when their connection's
  ## previous response got queued, oldest first: a starved connection has no
  ## new Read event coming for bytes already received. Each round takes only
  ## the entries queued when it starts, so a connection re-queued by its own
  ## response waits one round: every connection parses up to
  ## `maxRequestsPerRecvEvent` per pass, one per round, interleaved with the
  ## others. `maxPipelinedParsesPerPass` bounds the whole pass.
  var parsed = 0
  for _ in 0 ..< maxRequestsPerRecvEvent:
    var roundLen = reactor.pipelinedPending.len
    while roundLen > 0 and parsed < maxPipelinedParsesPerPass:
      dec roundLen
      let (clientSocket, clientId) = reactor.pipelinedPending.popFirst()
      if clientSocket in needClosing or clientSocket notin reactor.selector:
        continue
      let dataEntry = reactor.selector.getData(clientSocket)
      # The fd can have been reused by a later accept while this entry waited
      # for its pass; the response queue compares clientId for the same
      # reason, and a stale entry would read another connection's bytes.
      if dataEntry.clientId != clientId:
        continue
      dataEntry.pipelinedQueued = false
      if dataEntry.upgradedToWebSocket or dataEntry.httpRejected or
        dataEntry.requestCounter > 0 or dataEntry.bytesReceived == 0:
        continue
      # Only an entry that reaches the parse spends the pass budget.
      inc parsed
      let shouldClose =
        if dataEntry.readClosed:
          reactor.closeReadClosedOrParse(clientSocket, dataEntry)
        else:
          reactor.afterRecvHttp(clientSocket, dataEntry, pendingTasks)
      if shouldClose:
        needClosing.incl(clientSocket)
      else:
        reactor.releaseRecvBuf(dataEntry)
        reactor.syncReadableEvents(clientSocket, dataEntry)


proc deliverResponse*(
  reactor: Reactor,
  clientSocket: SocketHandle,
  clientDataEntry: DataEntry,
  encodedResponse: sink OutgoingBuffer
): bool {.raises: [IOSelectorsException], gcsafe.} =
  ## Appends a response to `clientDataEntry.outgoingBuffers`, transitions the
  ## connection if it is a WebSocket upgrade, writes immediately via
  ## `writeQueuedNow`, and schedules any buffered pipelined request. Shared by
  ## the `responseQueue` drain loop and the opt-in inline fast path.
  if encodedResponse.requestGeneration != 0 and
    encodedResponse.requestGeneration != clientDataEntry.activeRequestGen:
    closeOutgoingFile(addr encodedResponse)
    reactor.forgetQueuedBytes(encodedResponse)
    if encodedResponse.isStreamContinuation:
      reactor.unregisterStream(clientSocket, clientDataEntry.clientId, encodedResponse.requestGeneration)
    if encodedResponse.isWebSocketUpgrade and not clientDataEntry.upgradedToWebSocket:
      reactor.clearWebSocketState(reactor.wsHandle(clientSocket, clientDataEntry.clientId), false)
    return false
  let
    server = reactor.server
    isWebSocketUpgrade = encodedResponse.isWebSocketUpgrade
    isStreamContinuation = encodedResponse.isStreamContinuation
    hasPayload = encodedResponse.buffer1.len > 0 or encodedResponse.buffer2.len > 0
  if not isStreamContinuation:
    clientDataEntry.requestCounter = max(clientDataEntry.requestCounter - 1, 0)
    clientDataEntry.activeRequestGen = 0

  if not hasPayload:
    closeOutgoingFile(addr encodedResponse)
    # Empty terminator: never push a 0-byte buffer into `outgoingBuffers`.
    if clientDataEntry.outgoingBuffers.len > 0:
      if encodedResponse.closeConnection:
        clientDataEntry.outgoingBuffers[^1].closeConnection = true
      elif not isStreamContinuation:
        reactor.syncReadableEvents(clientSocket, clientDataEntry)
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
      reactor.syncReadableEvents(clientSocket, clientDataEntry)
      reactor.schedulePipelinedParse(clientSocket, clientDataEntry)
    return false

  if clientDataEntry.outgoingBuffers.len == 0:
    let now = reactor.loopNow()
    clientDataEntry.lastActivityAt = now
    clientDataEntry.lastWriteAt = now
  clientDataEntry.outgoingBuffers.addLast(move encodedResponse)

  if isWebSocketUpgrade:
    if not clientDataEntry.upgradedToWebSocket:
      clientDataEntry.upgradedToWebSocket = true
      inc reactor.liveWebSocketCount
    let websocket = reactor.wsHandle(clientSocket, clientDataEntry.clientId)
    withLock server.impl.websocketQueuesLock:
      server.impl.websocketQueues[websocket] = initDeque[WebSocketUpdate]()
      server.impl.websocketClaimed[websocket] = false
    websocket.postWebSocketUpdate(WebSocketUpdate(event: OpenEvent))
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
  if reactor.flushOrDefer(
      clientSocket, clientDataEntry, isStreamContinuation,
      encodedResponse.closeConnection):
    return true
  if not isStreamContinuation:
    reactor.schedulePipelinedParse(clientSocket, clientDataEntry)
  false
proc sweepTimeouts*(
  reactor: Reactor,
  needClosing: var HashSet[SocketHandle]
) {.raises: [IOSelectorsException], gcsafe.} =
  ## Closes connections silent past their phase deadline (0 disables).
  let
    server = reactor.server
    now = reactor.loopNow()
    # Close-dance stamps are monotonic seconds (see noteCloseQueued).
    nowSec = float64(now) / 1e9
  for clientSocket in reactor.clientSockets:
    if clientSocket in needClosing:
      continue
    let dataEntry = reactor.selector.getData(clientSocket)
    if dataEntry.upgradedToWebSocket:
      if dataEntry.closeFrameSentAt > 0 and
        nowSec - dataEntry.closeFrameSentAt > webSocketCloseDeadline:
        server.log(DebugLevel, "Closed WebSocket, close deadline")
        dataEntry.markClose(crWebSocketDeadline)
        needClosing.incl(clientSocket)
        continue
      if dataEntry.closeFrameSentAt == 0 and dataEntry.closeFrameQueuedAt > 0 and
        nowSec - dataEntry.closeFrameQueuedAt > webSocketCloseDeadline:
        server.log(DebugLevel, "Closed WebSocket, close deadline")
        dataEntry.markClose(crWebSocketQueuedClose)
        needClosing.incl(clientSocket)
        continue
      if dataEntry.closeFrameQueuedAt == 0 and dataEntry.closeFrameSentAt == 0 and
        server.config.websocketIdleTimeout > 0 and
        float64(now - dataEntry.lastActivityAt) / 1e9 > server.config.websocketIdleTimeout:
        server.log(DebugLevel, "Closed WebSocket, idle deadline")
        dataEntry.markClose(crWebSocketIdleTimeout)
        needClosing.incl(clientSocket)
        continue
      continue
    if dataEntry.outgoingBuffers.len > 0:
      let head = addr dataEntry.outgoingBuffers.peekFirst()
      if head.hasFile and head.fileDeadlineAt > 0 and
        now >= head.fileDeadlineAt:
        # Prevent a slow reader from pinning the file descriptor past the
        # transfer deadline (writeTimeout resets on any single-byte progress).
        server.log(DebugLevel, "Dropped connection, file transfer deadline")
        dataEntry.markClose(crFileTransferTimeout)
        needClosing.incl(clientSocket)
        continue
      if server.config.writeTimeout > 0 and
        float64(now - dataEntry.lastWriteAt) / 1e9 > server.config.writeTimeout:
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
    let (timeout, deadlineName, since, reason) =
      if dataEntry.requestState.headersParsed:
        (server.config.bodyTimeout, "body", dataEntry.phaseStartedAt, crBodyTimeout)
      elif dataEntry.bytesReceived > 0:
        (server.config.headerTimeout, "header", dataEntry.phaseStartedAt, crHeaderTimeout)
      else:
        (server.config.idleTimeout, "idle", dataEntry.lastActivityAt, crIdleTimeout)
    let startAt = if since > 0: since else: dataEntry.lastActivityAt
    if timeout > 0 and
      float64(now - startAt) / 1e9 > timeout:
      server.log(DebugLevel, "Dropped connection, ", deadlineName, " deadline")
      dataEntry.markClose(reason)
      needClosing.incl(clientSocket)

  # Heal stale `activeWebSockets` entries whose connection closed before
  # registration finished; skip the lock when no mismatch exists.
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
        reactor.clearWebSocketState(websocket)
proc beginShutdownDrain*(reactor: Reactor) {.raises: [], gcsafe.} =
  ## `close()` with a drain window: stop accepting and reading on this
  ## reactor while still draining in-flight responses.
  let server = reactor.server
  # A drain reached through the loop still flips the readiness probe.
  server.impl.drainingFlag.store(true, moRelease)
  reactor.draining = true
  reactor.drainDeadlineAt =
    float64(reactor.loopNow()) / 1e9 + server.config.shutdownDrainTimeout
  # Snapshot pre-drain close reasons before idle connections close as
  # `crDraining`; `destroy()` aggregates all reactors once they exit.
  reactor.preDrainCloseReasons = reactor.closeReasons
  reactor.preDrainCaptured = true
  if reactor.socket != osInvalidSocket and not reactor.listenerClosed:
    try:
      # The accept backoff may have deregistered it already.
      if reactor.socket in reactor.selector:
        reactor.selector.unregister(reactor.socket)
    except CatchableError:
      server.log(DebugLevel, "Error unregistering server socket")
    reactor.socket.close()
    reactor.listenerClosed = true
  for clientSocket in reactor.clientSockets:
    try:
      let dataEntry = reactor.selector.getData(clientSocket)
      if dataEntry.upgradedToWebSocket and dataEntry.closeFrameQueuedAt == 0 and
        dataEntry.closeFrameSentAt == 0:
        let ws = reactor.wsHandle(clientSocket, dataEntry.clientId)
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
    except CatchableError:
      server.log(DebugLevel, "Error updating draining client socket")
proc registerAcceptedClient*(reactor: Reactor, clientSocket: SocketHandle,
    remoteAddress: sink string, countedInActive: bool,
    countedInPeerTable = false): DataEntry {.raises: [IOSelectorsException], gcsafe.} =
  ## Internal: registers an accepted socket with this reactor's selector.
  inc reactor.nextClientId
  let dataEntry = DataEntry(kind: ClientSocketEntry)
  dataEntry.clientId = reactor.nextClientId
  dataEntry.remoteAddress = move remoteAddress
  dataEntry.lastActivityAt = reactor.loopNow()
  dataEntry.armedEvents = {Read}
  dataEntry.countedInActive = countedInActive
  dataEntry.countedInPeerTable = countedInPeerTable
  try:
    reactor.selector.registerHandle2(clientSocket, {Read}, dataEntry)
  except IOSelectorsException as e:
    clientSocket.close()
    if countedInActive:
      discard reactor.server.impl.activeConnections.fetchSub(1, moRelaxed)
    if countedInPeerTable:
      reactor.server.impl.peerLimiter.release(dataEntry.remoteAddress)
    raise e
  reactor.clientSockets.incl(clientSocket)
  inc reactor.acceptedConnections
  dataEntry
proc tryRegisterAccepted(
  reactor: Reactor,
  clientSocket: SocketHandle,
  remoteAddress: sink string,
  countedInActive: bool,
  countedInPeerTable = false
): DataEntry {.raises: [], gcsafe.} =
  try:
    reactor.registerAcceptedClient(
      clientSocket, move remoteAddress, countedInActive, countedInPeerTable
    )
  except IOSelectorsException as e:
    inc reactor.closeReasons[crSelectorError]
    reactor.server.log(DebugLevel, "Error registering accepted client socket: " & e.msg)
    nil
proc deferAccept(reactor: Reactor, passNow: int64) {.raises: [], gcsafe.} =
  ## EMFILE-class accept failure: deregister the listener for
  ## `acceptFailureBackoffMs`; loopForever re-registers and probes on expiry.
  try:
    if reactor.socket in reactor.selector: # a failed re-register left it out
      reactor.selector.unregister(reactor.socket)
  except CatchableError:
    discard
  reactor.acceptRetryAt = passNow + acceptFailureBackoffMs.int64 * 1_000_000
proc rejectAccepted503(
  reactor: Reactor, clientSocket: SocketHandle, passNow: int64,
  counter: var Atomic[int], reason: CloseReason,
  setting: string, limit: int, countLabel: string
) {.raises: [], gcsafe.} =
  ## Registers an over-limit socket only to send 503 and close it.
  let server = reactor.server
  let count = counter.fetchAdd(1, moRelaxed) + 1
  if shouldLogRateLimited(server.impl.lastRejectedLogAt, passNow):
    server.log(
      DebugLevel, "Answered 503, at ", setting, " ", $limit,
      " (", $count, " ", countLabel, " rejected so far)"
    )
  let dataEntry =
    reactor.tryRegisterAccepted(clientSocket, "", countedInActive = false)
  if dataEntry != nil:
    dataEntry.markClose(reason)
    reactor.rejectHttp(clientSocket, dataEntry, 503)
proc acceptPending(reactor: Reactor, passNow: int64) {.raises: [], gcsafe.} =
  ## One bounded pass over the listener backlog, run on listener readability
  ## and once per backoff expiry. The probe is needed because a connection
  ## queued across an EMFILE is never reported readable again.
  let server = reactor.server
  for _ in 0 ..< maxAcceptsPerPass:
    if server.impl.lifecycleState.load(moAcquire) != ssServing.uint8:
      break
    let (clientSocket, remoteAddress) =
      acceptClient(server, reactor.socket, reactor.selectorCeiling)

    if clientSocket == osInvalidSocket:
      let err = osLastError()
      when defined(windows):
        if err.cint == WSAEWOULDBLOCK:
          break
      elif defined(posix):
        if err.cint == EAGAIN or err.cint == EWOULDBLOCK or
          err.cint == EINTR:
          break
      let count = server.impl.acceptFailures.fetchAdd(1, moRelaxed) + 1
      if shouldLogRateLimited(server.impl.lastAcceptFailureLogAt, passNow):
        server.log(
          ErrorLevel, "Error accepting client connection: ",
          osErrorMsg(err), " (", $count, " accept failures so far)"
        )
      when defined(posix):
        if err.cint == EMFILE or err.cint == ENFILE or
          err.cint == ENOMEM or err.cint == ENOBUFS:
          reactor.deferAccept(passNow)
      break

    when not defined(linux):
      # Not needed on linux: accept4 sets CLOEXEC|NONBLOCK.
      when declared(setInheritable):
        discard setInheritable(clientSocket, false)
      try:
        clientSocket.setBlocking(false)
      except OSError:
        clientSocket.close()
        continue
    server.setNoSigPipe(clientSocket)

    if not server.tryAcquireConnectionSlot():
      reactor.rejectAccepted503(
        clientSocket, passNow, server.impl.rejectedConnections,
        crMaxConnections, "maxConnections", server.config.maxConnections,
        "connections"
      )
      continue

    if not server.impl.peerLimiter.tryAcquire(remoteAddress):
      # Release the global slot so per-peer rejects never leak it.
      discard server.impl.activeConnections.fetchSub(1, moRelaxed)
      reactor.rejectAccepted503(
        clientSocket, passNow, server.impl.rejectedPerPeer,
        crMaxConnectionsPerPeer, "maxConnectionsPerPeer",
        server.config.maxConnectionsPerPeer, "per-peer connections"
      )
      continue

    if not server.impl.unixListener:
      server.setKeepAlive(clientSocket)
      if server.config.tcpNoDelay:
        server.setNoDelay(clientSocket)

    let useLocalAccept =
      when defined(linux) and not defined(nimdoc):
        not server.impl.unixListener or server.config.ioThreads == 1
      else:
        server.config.ioThreads == 1
    let targetIdx =
      if useLocalAccept: 0
      else:
        let idx = reactor.rrNextReactor mod server.config.ioThreads
        inc reactor.rrNextReactor
        idx
    if targetIdx == 0:
      discard reactor.tryRegisterAccepted(
        clientSocket, remoteAddress, countedInActive = true,
        countedInPeerTable = true
      )
    else:
      server.impl.reactors[targetIdx].enqueueIncoming(clientSocket, remoteAddress)
proc computeSelectTimeout(reactor: Reactor): int {.inline, raises: [], gcsafe.} =
  let server = reactor.server
  result =
    if reactor.pipelinedPending.len > 0: 0
    elif server.config.idleTimeout > 0 or server.config.headerTimeout > 0 or
      server.config.bodyTimeout > 0 or server.config.writeTimeout > 0 or
      server.config.fileTransferTimeout > 0 or server.config.websocketIdleTimeout > 0 or
      reactor.closeDancesPending > 0 or reactor.goneEventQueuesPending > 0 or
      reactor.draining or server.impl.awaitingDispatchPending.load(moRelaxed) > 0:
      timeoutSweepIntervalMs
    else: -1
  if reactor.acceptRetryAt != 0:
    let capMs =
      int(max(0'i64, reactor.acceptRetryAt - getMonoTime().ticks) div 1_000_000) + 1
    if result < 0 or result > capMs:
      result = capMs
proc drainIncomingConnections(
  reactor: Reactor, triggered: bool, incomingConns: var seq[IncomingConnection]
) {.inline, raises: [], gcsafe.} =
  let server = reactor.server
  withLock reactor.incomingLock:
    if triggered:
      reactor.incomingEventArmed = false
    reactor.incomingQueueNonEmpty.store(false, moSequentiallyConsistent)
    swap(reactor.incomingQueue, incomingConns)
  for conn in incomingConns.mitems:
    if reactor.draining or server.impl.lifecycleState.load(moAcquire) != ssServing.uint8:
      conn.clientSocket.close()
      discard server.impl.activeConnections.fetchSub(1, moRelaxed)
      server.impl.peerLimiter.release(conn.remoteAddress)
      inc reactor.closeReasons[crDraining]
    else:
      discard reactor.tryRegisterAccepted(
        conn.clientSocket, move conn.remoteAddress,
        countedInActive = true, countedInPeerTable = true
      )
proc drainResponseQueue(
  reactor: Reactor, triggered: bool, encodedResponses: var seq[OutgoingBuffer],
  needClosing: var HashSet[SocketHandle]
) {.inline, raises: [IOSelectorsException], gcsafe.} =
  let server = reactor.server
  withLock reactor.responseQueueLock:
    if triggered:
      reactor.responseEventArmed = false
    reactor.responseQueueNonEmpty.store(false, moSequentiallyConsistent)
    swap(reactor.responseQueue, encodedResponses)
  for encodedResponse in encodedResponses.mitems:
    let
      clientSocket = encodedResponse.clientSocket
      clientId = encodedResponse.clientId
    var clientDataEntry: DataEntry = nil
    var delivered = clientSocket notin needClosing and clientSocket in reactor.selector
    if delivered:
      clientDataEntry = reactor.selector.getData(clientSocket)
      delivered = clientId == clientDataEntry.clientId
    if not delivered:
      server.log(DebugLevel, "Dropped response to disconnected client")
      reactor.forgetQueuedBytes(encodedResponse)
      closeOutgoingFile(addr encodedResponse)
      if encodedResponse.isStreamContinuation:
        reactor.unregisterStream(clientSocket, clientId)
      continue
    try:
      if reactor.deliverResponse(clientSocket, clientDataEntry, move encodedResponse):
        needClosing.incl(clientSocket)
    except IOSelectorsException:
      clientDataEntry.markClose(crSelectorError)
      needClosing.incl(clientSocket)
proc drainSendQueue(
  reactor: Reactor, triggered: bool, passNow: int64,
  encodedFrames: var seq[OutgoingBuffer], needClosing: var HashSet[SocketHandle]
) {.inline, raises: [IOSelectorsException], gcsafe.} =
  let server = reactor.server
  withLock reactor.sendQueueLock:
    if triggered:
      reactor.sendEventArmed = false
    reactor.sendQueueNonEmpty.store(false, moSequentiallyConsistent)
    swap(reactor.sendQueue, encodedFrames)
  for encodedFrame in encodedFrames.mitems:
    let
      clientSocket = encodedFrame.clientSocket
      clientId = encodedFrame.clientId
      isCloseFrame = encodedFrame.isCloseFrame
    var clientDataEntry: DataEntry = nil
    var matched = clientSocket notin needClosing and clientSocket in reactor.selector
    if matched:
      clientDataEntry = reactor.selector.getData(clientSocket)
      matched = clientId == clientDataEntry.clientId
    if not matched:
      if clientSocket notin needClosing:
        server.log(DebugLevel, "Dropped message to disconnected client")
      reactor.forgetQueuedBytes(encodedFrame)
      continue
    if not clientDataEntry.upgradedToWebSocket:
      clientDataEntry.sendsWaitingForUpgrade.add(move encodedFrame)
      continue
    if clientDataEntry.closeFrameQueuedAt > 0:
      server.log(DebugLevel, "Dropped message after WebSocket close")
      reactor.forgetQueuedBytes(encodedFrame)
      continue
    if clientDataEntry.outgoingBuffers.len == 0:
      clientDataEntry.lastActivityAt = passNow
    clientDataEntry.outgoingBuffers.addLast(move encodedFrame)
    if isCloseFrame:
      reactor.noteCloseQueued(clientDataEntry)
    if reactor.writeQueuedNow(clientSocket, clientDataEntry):
      needClosing.incl(clientSocket)
proc handleClientRead(
  reactor: Reactor, clientSocket: SocketHandle, dataEntry: DataEntry,
  passNow: int64, receivedFrom: var seq[SocketHandle],
  needClosing: var HashSet[SocketHandle]
): bool {.inline, raises: [], gcsafe.} =
  ## Drains kernel bytes for one readable client socket. Returns true when the
  ## connection hit EOF or a fatal recv error and should skip Write this pass.
  let server = reactor.server
  var drainedBytes = 0
  while true:
    if not dataEntry.upgradedToWebSocket and not dataEntry.requestState.headersParsed and
      dataEntry.bytesReceived > server.config.maxHeadersLen:
      receivedFrom.add(clientSocket)
      return false
    if dataEntry.recvBuf.len == 0:
      dataEntry.recvBuf = reactor.acquireRecvBuf()
    elif dataEntry.bytesReceived == dataEntry.recvBuf.len:
      dataEntry.recvBuf.setLen(dataEntry.recvBuf.len * 2)
    let
      requested = syscallLen(dataEntry.recvBuf.len - dataEntry.bytesReceived)
      bytesReceived = clientSocket.recv(
        dataEntry.recvBuf[dataEntry.bytesReceived].addr, requested, 0
      )
    if bytesReceived > 0:
      reactor.counters.bytesRead.bumpOwned(bytesReceived.int) # IO thread only
      if not dataEntry.upgradedToWebSocket and not dataEntry.requestState.headersParsed and
        dataEntry.bytesReceived == 0:
        dataEntry.phaseStartedAt = passNow
      dataEntry.bytesReceived += bytesReceived
      dataEntry.lastActivityAt = passNow
      drainedBytes += bytesReceived
      if dataEntry.upgradedToWebSocket or bytesReceived < requested or
        drainedBytes >= maxReadDrainPerEvent:
        receivedFrom.add(clientSocket)
        return false
      continue
    if drainedBytes > 0:
      receivedFrom.add(clientSocket)
      return false
    if bytesReceived == 0:
      if dataEntry.upgradedToWebSocket:
        dataEntry.markClose(crRecvEof)
        needClosing.incl(clientSocket)
        return true
      dataEntry.readClosed = true
      reactor.releaseRecvBuf(dataEntry)
      if dataEntry.requestCounter == 0 and dataEntry.outgoingBuffers.len == 0:
        if reactor.closeReadClosedOrParse(clientSocket, dataEntry):
          needClosing.incl(clientSocket)
          return true
      try:
        reactor.setSocketEvents(
          clientSocket, dataEntry,
          if dataEntry.outgoingBuffers.len > 0: {Write} else: {}
        )
      except CatchableError:
        dataEntry.markClose(crSelectorError)
        needClosing.incl(clientSocket)
      return true
    let err = osLastError()
    let transient =
      when defined(windows): err.cint == WSAEWOULDBLOCK
      elif defined(posix):
        err.cint == EAGAIN or err.cint == EWOULDBLOCK or err.cint == EINTR
      else: false
    if transient:
      reactor.releaseRecvBuf(dataEntry)
      return false
    dataEntry.markClose(crRecvError)
    when defined(posix):
      inc reactor.recvErrorErrnos.mgetOrPut(err.cint, 0)
    needClosing.incl(clientSocket)
    return true
proc resetNeedClosing(needClosing: var HashSet[SocketHandle]) {.inline.} =
  ## `clear` walks every slot and never shrinks, so a pass that grew the set
  ## (a close burst) drops its table instead of paying for it every pass.
  if needClosing.len > 64:
    needClosing = initHashSet[SocketHandle]()
  elif needClosing.len > 0:
    needClosing.clear()
proc releaseSlots(server: Server, dataEntry: DataEntry) {.inline, raises: [].} =
  ## Returns the maxConnections slot, then the per-peer slot, at most once.
  if dataEntry.countedInActive:
    dataEntry.countedInActive = false
    discard server.impl.activeConnections.fetchSub(1, moRelaxed)
  if dataEntry.countedInPeerTable:
    dataEntry.countedInPeerTable = false
    server.impl.peerLimiter.release(dataEntry.remoteAddress)
proc closeMarkedConnections(
  reactor: Reactor, passNow: int64, needClosing: HashSet[SocketHandle]
) {.inline, raises: [IOSelectorsException], gcsafe.} =
  let server = reactor.server
  for clientSocket in needClosing:
    let dataEntry = reactor.selector.getData(clientSocket)
    for outgoingBuffer in dataEntry.outgoingBuffers.mitems:
      closeOutgoingFile(addr outgoingBuffer)
    dataEntry.outgoingBuffers.clear()
    dataEntry.bytesReceived = 0
    reactor.releaseRecvBuf(dataEntry)
    reactor.noteClose(dataEntry)
    try:
      reactor.selector.unregister(clientSocket)
    except CatchableError:
      server.log(DebugLevel, "Error unregistering client socket")
    finally:
      clientSocket.close()
      reactor.clientSockets.excl(clientSocket)
      server.releaseSlots(dataEntry)
    reactor.unregisterStream(clientSocket, dataEntry.clientId)
    let key = reactor.wsHandle(clientSocket, dataEntry.clientId)
    reactor.clearWebSocketState(key)
    if dataEntry.closeDanceCounted and reactor.closeDancesPending > 0:
      dec reactor.closeDancesPending
    if dataEntry.upgradedToWebSocket:
      if reactor.liveWebSocketCount > 0:
        dec reactor.liveWebSocketCount
      withLock server.impl.websocketQueuesLock:
        if key in server.impl.websocketQueues and
          key notin server.impl.websocketGoneSince:
          server.impl.websocketGoneSince[key] = float64(passNow) / 1e9
          inc reactor.goneEventQueuesPending
      if dataEntry.closeFrameSentAt == 0:
        var error = WebSocketUpdate(event: ErrorEvent)
        key.postWebSocketUpdate(error)
      var close = WebSocketUpdate(event: CloseEvent)
      key.postWebSocketUpdate(close)
proc armSelect(reactor: Reactor, selectTimeout: var int): bool {.inline, raises: [], gcsafe.} =
  ## Zeroes the timeout when a queue already has work, else arms `ioInSelect`.
  if selectTimeout != 0:
    if reactor.responseQueueNonEmpty.load(moAcquire) or
      reactor.sendQueueNonEmpty.load(moAcquire) or
      (hasSelectEvent(reactor.incomingEvent) and
        reactor.incomingQueueNonEmpty.load(moAcquire)):
      selectTimeout = 0
    else:
      reactor.ioInSelect.store(true, moSequentiallyConsistent)
      if reactor.responseQueueNonEmpty.load(moSequentiallyConsistent) or
        reactor.sendQueueNonEmpty.load(moSequentiallyConsistent) or
        (hasSelectEvent(reactor.incomingEvent) and
          reactor.incomingQueueNonEmpty.load(moSequentiallyConsistent)):
        reactor.ioInSelect.store(false, moSequentiallyConsistent)
        selectTimeout = 0
      else:
        result = true
proc retryAccept(reactor: Reactor, passNow: int64) {.inline, raises: [], gcsafe.} =
  let server = reactor.server
  if reactor.acceptRetryAt != 0 and passNow >= reactor.acceptRetryAt:
    reactor.acceptRetryAt = 0
    if not reactor.listenerClosed and reactor.socket != osInvalidSocket and
      server.impl.lifecycleState.load(moAcquire) == ssServing.uint8:
      try:
        reactor.selector.registerHandle2(
          reactor.socket, {Read}, DataEntry(kind: ServerSocketEntry)
        )
        reactor.acceptPending(passNow)
      except IOSelectorsException:
        server.log(DebugLevel, "Error re-registering the listener")
        reactor.deferAccept(passNow)
proc collectUserEvents(
  reactor: Reactor, readyKeys: openArray[ReadyKey], readyCount: int, passNow: int64,
  incomingConns: var seq[IncomingConnection],
  encodedResponses, encodedFrames: var seq[OutgoingBuffer],
  needClosing: var HashSet[SocketHandle]
): bool {.inline, raises: [IOSelectorsException], gcsafe.} =
  ## Drains the wake-event queues; returns whether shutdown was triggered.
  var responseQueuedTriggered, sendQueuedTriggered, incomingTriggered: bool
  for i in 0 ..< readyCount:
    let readyKey = readyKeys[i]
    if User in readyKey.events:
      let ev = reactor.selector.getData(readyKey.fd).event
      if ev == reactor.responseQueued: responseQueuedTriggered = true
      elif ev == reactor.sendQueued: sendQueuedTriggered = true
      elif ev == reactor.shutdown: result = true
      elif hasSelectEvent(reactor.incomingEvent) and ev == reactor.incomingEvent:
        incomingTriggered = true
  if incomingTriggered or
    (hasSelectEvent(reactor.incomingEvent) and
      reactor.incomingQueueNonEmpty.load(moAcquire)):
    reactor.drainIncomingConnections(incomingTriggered, incomingConns)
  if responseQueuedTriggered or reactor.responseQueueNonEmpty.load(moAcquire):
    reactor.drainResponseQueue(responseQueuedTriggered, encodedResponses, needClosing)
  if sendQueuedTriggered or reactor.sendQueueNonEmpty.load(moAcquire):
    reactor.drainSendQueue(sendQueuedTriggered, passNow, encodedFrames, needClosing)
proc handleSocketEvents(
  reactor: Reactor, readyKeys: openArray[ReadyKey], readyCount: int, passNow: int64,
  receivedFrom: var seq[SocketHandle], needClosing: var HashSet[SocketHandle]
) {.inline, raises: [IOSelectorsException], gcsafe.} =
  for i in 0 ..< readyCount:
    let readyKey = readyKeys[i]
    if reactor.socket != osInvalidSocket and readyKey.fd == reactor.socket.int:
      if reactor.listenerClosed or
        reactor.server.impl.lifecycleState.load(moAcquire) != ssServing.uint8:
        continue
      if Read in readyKey.events and reactor.acceptRetryAt == 0:
        reactor.acceptPending(passNow)
      continue
    let clientSocket = readyKey.fd.SocketHandle
    if clientSocket in needClosing:
      continue
    let dataEntry = reactor.selector.getData(readyKey.fd)
    if Error in readyKey.events and
      (Read notin readyKey.events or dataEntry.upgradedToWebSocket):
      dataEntry.markClose(crErrorEvent)
      needClosing.incl(clientSocket)
      continue
    if Read in readyKey.events and not reactor.draining and
      reactor.handleClientRead(
        clientSocket, dataEntry, passNow, receivedFrom, needClosing
      ):
      continue
    if Write in readyKey.events and dataEntry.outgoingBuffers.len > 0:
      if reactor.writeQueuedNow(clientSocket, dataEntry):
        needClosing.incl(clientSocket)
    elif Write in readyKey.events:
      reactor.setSocketEvents(
        clientSocket, dataEntry, readableEvents(reactor, dataEntry)
      )
proc processSentAndReceived(
  reactor: Reactor, receivedFrom: var seq[SocketHandle],
  needClosing: var HashSet[SocketHandle], pendingTasks: var seq[PendingRequest]
) {.inline, raises: [IOSelectorsException], gcsafe.} =
  let wasDeferring = deferResponseFlush
  deferResponseFlush = true
  try:
    for clientSocket in receivedFrom:
      if clientSocket notin needClosing:
        let dataEntry = reactor.selector.getData(clientSocket)
        if reactor.afterRecv(clientSocket, dataEntry, pendingTasks):
          needClosing.incl(clientSocket)
        else:
          reactor.releaseRecvBuf(dataEntry)
          reactor.syncReadableEvents(clientSocket, dataEntry)
    if not reactor.draining:
      reactor.drainPipelinedParse(needClosing, pendingTasks)
    reactor.flushPendingTasks(pendingTasks)
  finally:
    deferResponseFlush = wasDeferring
  if deferredFlushes.len > 0:
    reactor.flushDeferredOutgoing(needClosing)
proc markDrainedIdle(
  reactor: Reactor, needClosing: var HashSet[SocketHandle]
) {.inline, raises: [IOSelectorsException], gcsafe.} =
  for clientSocket in reactor.clientSockets:
    if clientSocket notin needClosing:
      let dataEntry = reactor.selector.getData(clientSocket)
      if dataEntry.requestCounter == 0 and dataEntry.outgoingBuffers.len == 0:
        dataEntry.markClose(crDraining)
        needClosing.incl(clientSocket)
proc advanceDrain(reactor: Reactor, passNow: int64): bool {.inline, raises: [], gcsafe.} =
  ## True when the drain is over: no connections left or the deadline passed.
  if reactor.clientSockets.len == 0:
    return true
  if float64(passNow) / 1e9 >= reactor.drainDeadlineAt:
    reactor.server.log(
      InfoLevel, "Shutdown drain deadline reached, closing ",
      $reactor.clientSockets.len, " connection(s)"
    )
    for clientSocket in reactor.clientSockets:
      try:
        reactor.selector.getData(clientSocket).markClose(crDrainDeadline)
      except CatchableError:
        discard
    return true
proc loopForever*(reactor: Reactor) {.raises: [IOSelectorsException], gcsafe.} =
  ## Internal: the reactor's select loop; returns on shutdown once any drain ends.
  let server = reactor.server
  server.bindHotCounters(addr reactor.counters) # This thread is the slot's one writer
  defer: server.bindHotCounters(nil)
  var
    readyKeys: array[maxEventsPerSelectLoop, ReadyKey]
    receivedFrom: seq[SocketHandle]
    pendingTasks: seq[PendingRequest]
    needClosing: HashSet[SocketHandle]
    encodedResponses, encodedFrames: seq[OutgoingBuffer]
    incomingConns: seq[IncomingConnection]
    lastTimeoutSweepAt = getMonoTime().ticks
  while true:
    receivedFrom.setLen(0)
    pendingTasks.setLen(0)
    needClosing.resetNeedClosing()
    encodedResponses.setLen(0)
    encodedFrames.setLen(0)
    incomingConns.setLen(0)

    var selectTimeout = reactor.computeSelectTimeout()
    let armedSelect = reactor.armSelect(selectTimeout)
    let readyCount = reactor.selector.selectInto(selectTimeout, readyKeys)
    if armedSelect:
      reactor.ioInSelect.store(false, moSequentiallyConsistent)
    let passNow = getMonoTime().ticks
    reactor.passNow = passNow

    reactor.retryAccept(passNow)
    if reactor.collectUserEvents(readyKeys, readyCount, passNow, incomingConns,
        encodedResponses, encodedFrames, needClosing):
      if server.config.shutdownDrainTimeout <= 0 or server.impl.reactorFailed.load(moAcquire):
        return
      if not reactor.draining:
        reactor.beginShutdownDrain()
    reactor.handleSocketEvents(readyKeys, readyCount, passNow, receivedFrom, needClosing)
    reactor.processSentAndReceived(receivedFrom, needClosing, pendingTasks)

    if passNow - lastTimeoutSweepAt >= timeoutSweepIntervalMs * 1_000_000:
      lastTimeoutSweepAt = passNow
      reactor.sweepTimeouts(needClosing)
      reactor.dispatchPendingWebSockets()

    if reactor.draining:
      reactor.markDrainedIdle(needClosing)
    reactor.closeMarkedConnections(passNow, needClosing)
    reactor.releaseGoneWebSocketQueues()
    if reactor.draining and reactor.advanceDrain(passNow):
      return
proc reactorProc*(reactor: Reactor) {.thread, raises: [].} =
  ## Internal: IO thread entry; runs `loopForever` and, if it raises, logs
  ## the error, flags the failure and wakes every reactor to shut down.
  let server = reactor.server
  defer:
    discard server.impl.exitedReactors.fetchAdd(1, moRelease)
  try:
    reactor.loopForever()
  except Exception as e:
    server.log(ErrorLevel, e.msg & "\n" & e.getStackTrace())
    server.impl.reactorFailed.store(true, moRelease)
    for r in server.impl.reactors:
      if r != nil and hasSelectEvent(r.shutdown):
        server.trigger(r.shutdown)
proc registerWakeEvent(
  selector: Selector[DataEntry],
  ev: SelectEvent
) {.raises: [IOSelectorsException].} =
  let entry = DataEntry(kind: EventEntry)
  entry.event = ev
  selector.registerEvent(ev, entry)
proc initReactor*(
  server: Server, id: uint16
): Reactor {.raises: [OSError, IOSelectorsException].} =
  ## Allocates and initializes one IO reactor.
  result = cast[Reactor](allocShared0(sizeof(ReactorObj)))
  result.server = server
  result.id = id
  result.socket = osInvalidSocket
  result.deliverInline = deliverResponse
  server.impl.reactors[id.int] = result
  result.responseQueued = newSelectEvent()
  result.sendQueued = newSelectEvent()
  result.shutdown = newSelectEvent()
  result.selectorCeiling = selectorFdCeiling()
  result.selector = newSelector[DataEntry]()
  result.selector.registerWakeEvent(result.responseQueued)
  result.selector.registerWakeEvent(result.sendQueued)
  result.selector.registerWakeEvent(result.shutdown)
  if id > 0:
    result.incomingEvent = newSelectEvent()
    result.selector.registerWakeEvent(result.incomingEvent)
  initLock(result.responseQueueLock)
  initLock(result.sendQueueLock)
  initLock(result.incomingLock)
  result.locksInitialized = true
proc closeReactorResources*(server: Server) {.raises: [].} =
  ## Accounts for connections still open at teardown, prints close reasons
  ## if enabled, and closes selectors, listeners, and client sockets.
  for r in server.impl.reactors:
    if r == nil or r.selector == nil:
      continue
    for clientSocket in r.clientSockets:
      var counted = false
      try:
        let dataEntry = r.selector.getData(clientSocket)
        if dataEntry.closeReason == crNone:
          dataEntry.closeReason = crShutdown
        r.noteClose(dataEntry)
        server.releaseSlots(dataEntry)
        counted = true
        for outgoingBuffer in dataEntry.outgoingBuffers.mitems:
          closeOutgoingFile(addr outgoingBuffer)
      except CatchableError:
        discard
      if not counted:
        inc r.closeReasons[crShutdown]
  server.printCloseReasons()
  for r in server.impl.reactors:
    if r == nil:
      continue
    if r.selector != nil:
      try:
        r.selector.close()
      except CatchableError:
        discard
    if r.socket != osInvalidSocket and not r.listenerClosed:
      r.socket.close()
      r.listenerClosed = true
    for clientSocket in r.clientSockets:
      clientSocket.close()
    if r.locksInitialized:
      withLock r.responseQueueLock:
        for buf in r.responseQueue.mitems:
          closeOutgoingFile(addr buf)
        r.responseQueue.setLen(0)
        r.clearAllStreamsLocked()
    for conn in r.incomingQueue:
      conn.clientSocket.close()
      discard server.impl.activeConnections.fetchSub(1, moRelaxed)
    r.incomingQueue.setLen(0)
proc closeEvent(ev: SelectEvent) {.inline, raises: [], gcsafe.} =
  if hasSelectEvent(ev):
    try:
      ev.close()
    except CatchableError:
      discard
proc destroyReactor*(r: Reactor) {.raises: [], gcsafe.} =
  ## Releases a reactor's pools, locks, wake events, and backing allocation;
  ## safe on partially initialized reactors.
  for buf in r.responseQueue.mitems:
    closeOutgoingFile(addr buf)
  r.responseQueue.setLen(0)
  for req in r.ioRequestPool:
    deallocShared(req)
  r.ioRequestPool.setLen(0)
  if r.locksInitialized:
    deinitLock(r.responseQueueLock)
    deinitLock(r.sendQueueLock)
    deinitLock(r.incomingLock)
  closeEvent(r.responseQueued)
  closeEvent(r.sendQueued)
  closeEvent(r.shutdown)
  closeEvent(r.incomingEvent)
  {.gcsafe.}:
    # Nim cannot prove a synthesized `=destroy` on a `ptr` object is gcsafe.
    `=destroy`(r[])
  deallocShared(r)

