## Internal IO reactor event loop, send/drain state machine, timeout sweeps,
## and shutdown draining.

import common, http_conn, ip_limits, listener, response_io, server_types,
  workers, ws_conn,
  std/[atomics, deques, locks, monotimes, nativesockets, os, selectors, sets,
  tables, times]

when defined(linux):
  when defined(nimdoc):
    from std/posix import write, TPollfd, POLLIN, poll, close, EAGAIN, O_CLOEXEC, O_NONBLOCK
  else:
    import std/posix
  let SOCK_NONBLOCK
    {.importc: "SOCK_NONBLOCK", header: "<sys/socket.h>".}: cint
elif defined(windows):
  from std/winlean import WSAEWOULDBLOCK
elif defined(posix):
  from std/posix import EAGAIN, EWOULDBLOCK, EINTR, accept

proc printCloseReasons*(server: Server) {.raises: [].} =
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


proc afterRecv*(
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


proc headIsSent*(dataEntry: DataEntry): bool {.inline.} =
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
      key = WebSocket(
        server: reactor.server,
        clientSocket: clientSocket,
        clientId: clientId,
        reactorIdx: reactor.id
      )
      left = reactor.queuedBytes.getOrDefault(key) - countedBytes
    if left > 0:
      reactor.queuedBytes[key] = left
    else:
      reactor.queuedBytes.del(key)

proc forgetQueuedBytes*(reactor: Reactor, frame: OutgoingBuffer) {.inline, raises: [], gcsafe.} =
  ## The frame left the queue without being written: its bytes no longer count
  ## toward the connection's `maxQueuedBytes`.
  reactor.releaseQueuedBytes(frame.clientSocket, frame.clientId, frame.countedBytes)

proc afterSend*(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry
): bool {.raises: [IOSelectorsException], gcsafe.} =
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
    # The current outgoing buffer for this socket has been fully sent
    # Remove it from the outgoing buffer queue, releasing its file body (if
    # any) exactly once.
    outgoingBuffer.closeOutgoingFile()
    dataEntry.outgoingBuffers.shrink(fromFirst = 1)
    reactor.releaseQueuedBytes(frameSocket, frameClientId, countedBytes)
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
      # The next buffered request was dispatched or blocked mid-write: keep
      # Write armed if outgoing bytes remain, otherwise wait for its response.
      reactor.setSocketEvents(
        clientSocket,
        dataEntry,
        if dataEntry.outgoingBuffers.len > 0: {Write} else: {}
      )
      return false
    reactor.setSocketEvents(
      clientSocket, dataEntry, readableEvents(reactor, dataEntry)
    )

proc writeQueuedNow*(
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

proc schedulePipelinedParse*(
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

proc drainPipelinedParse*(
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

proc sweepTimeouts*(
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
      let head = addr dataEntry.outgoingBuffers.peekFirst()
      if head.hasFile and head.fileDeadlineAt > 0 and
        epochTime() >= head.fileDeadlineAt:
        # PERF-3: a trickling reader cannot pin the file descriptor past the
        # transfer deadline. writeTimeout alone does not cover it because it
        # measures progress, and a byte every 29 seconds is progress.
        server.log(DebugLevel, "Dropped connection, file transfer deadline")
        dataEntry.markClose(crFileTransferTimeout)
        needClosing.incl(clientSocket)
        continue
      if server.writeTimeout > 0 and
        float64(now - dataEntry.lastWriteAt) / 1e9 > server.writeTimeout:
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

proc beginShutdownDrain*(reactor: Reactor) {.raises: [], gcsafe.} =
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

proc registerAcceptedClient*(
  reactor: Reactor,
  clientSocket: SocketHandle,
  remoteAddress: sink string,
  countedInActive: bool,
  countedInPeerTable = false
): DataEntry {.raises: [IOSelectorsException], gcsafe.} =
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
      discard reactor.server.activeConnections.fetchSub(1, moRelaxed)
    if countedInPeerTable:
      reactor.server.peerLimiter.release(dataEntry.remoteAddress)
    raise e
  reactor.clientSockets.incl(clientSocket)
  inc reactor.acceptedConnections
  dataEntry

proc loopForever*(reactor: Reactor) {.raises: [OSError, IOSelectorsException], gcsafe.} =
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
        server.fileTransferTimeout > 0 or server.websocketIdleTimeout > 0 or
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
        elif hasSelectEvent(reactor.incomingEvent) and
          eventDataEntry.event == reactor.incomingEvent:
          incomingTriggered = true

    if incomingTriggered or
      (hasSelectEvent(reactor.incomingEvent) and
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
          # The accepting reactor acquired this slot before queueing the
          # connection; closing without registering must give it back.
          server.peerLimiter.release(conn.remoteAddress)
          inc reactor.closeReasons[crDraining]
        else:
          try:
            # The accepting reactor acquired the per-peer slot before handing
            # the connection over, so this reactor holds it from here on and
            # must release it at teardown.
            discard reactor.registerAcceptedClient(
              conn.clientSocket, move conn.remoteAddress, countedInActive = true,
              countedInPeerTable = true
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
            closeOutgoingFile(addr encodedResponse)
            if encodedResponse.isStreamContinuation:
              reactor.clearActiveStream(clientSocket, clientId)
        else:
          server.log(DebugLevel, "Dropped response to disconnected client")
          closeOutgoingFile(addr encodedResponse)
          if encodedResponse.isStreamContinuation:
            reactor.clearActiveStream(clientSocket, clientId)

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
                  if socket == osInvalidSocket: ""
                  elif server.unixListener: "unix"
                  else:
                    try:
                      getAddrString(cast[ptr SockAddr](sockAddr.addr))
                    except Exception:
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

            if not server.peerLimiter.tryAcquire(remoteAddress):
              # Release the global slot acquired above so per-peer rejections
              # never leak `activeConnections`.
              discard server.activeConnections.fetchSub(1, moRelaxed)
              let count = server.rejectedPerPeer.fetchAdd(1, moRelaxed) + 1
              if shouldLogRateLimited(server.lastRejectedLogAt, passNow):
                server.log(
                  DebugLevel,
                  "Answered 503, at maxConnectionsPerPeer ",
                  $server.maxConnectionsPerPeer, " (", $count,
                  " per-peer connections rejected so far)"
                )
              let dataEntry = reactor.registerAcceptedClient(
                clientSocket, "", countedInActive = false
              )
              dataEntry.markClose(crMaxConnectionsPerPeer)
              discard reactor.rejectHttp(clientSocket, dataEntry, 503)
              continue

            if server.tcpNoDelay and not server.unixListener:
              server.setNoDelay(clientSocket)

            let useLocalAccept =
              when defined(linux) and not defined(nimdoc):
                not server.unixListener or server.ioThreads == 1
              else:
                server.ioThreads == 1
            if useLocalAccept:
              discard reactor.registerAcceptedClient(
                clientSocket, remoteAddress, countedInActive = true,
                countedInPeerTable = true
              )
            else:
              let targetIdx = reactor.rrNextReactor mod server.ioThreads
              inc reactor.rrNextReactor
              if targetIdx == 0:
                discard reactor.registerAcceptedClient(
                  clientSocket, remoteAddress, countedInActive = true,
                  countedInPeerTable = true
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
        reactor.syncReadableEvents(clientSocket, dataEntry)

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
      # A file body still queued for this connection is never written: release
      # its descriptor before the socket goes.
      for outgoingBuffer in dataEntry.outgoingBuffers.mitems:
        closeOutgoingFile(addr outgoingBuffer)
      dataEntry.outgoingBuffers.clear()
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
        if dataEntry.countedInPeerTable:
          dataEntry.countedInPeerTable = false
          server.peerLimiter.release(dataEntry.remoteAddress)
      reactor.clearActiveStream(clientSocket, dataEntry.clientId)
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

proc reactorProc*(reactor: Reactor) {.thread, raises: [].} =
  let server = reactor.server
  defer:
    discard server.exitedReactors.fetchAdd(1, moRelease)
  try:
    reactor.loopForever()
  except Exception as e:
    server.log(ErrorLevel, e.msg & "\n" & e.getStackTrace())
    server.reactorFailed.store(true, moRelease)
    for r in server.reactors:
      if r != nil and hasSelectEvent(r.shutdown):
        server.trigger(r.shutdown)

proc initReactor*(
  server: Server,
  id: uint16
): Reactor {.raises: [OSError, IOSelectorsException].} =
  ## Allocates and initializes one IO reactor (selector, wake events, locks,
  ## and the `deliverInline` dispatch hook).
  result = cast[Reactor](allocShared0(sizeof(ReactorObj)))
  result.server = server
  result.id = id
  result.socket = osInvalidSocket
  result.deliverInline = deliverResponse
  server.reactors[id.int] = result

  result.responseQueued = newSelectEvent()
  result.sendQueued = newSelectEvent()
  result.shutdown = newSelectEvent()

  result.selector = newSelector[DataEntry]()

  let responseQueuedData = DataEntry(kind: EventEntry)
  responseQueuedData.event = result.responseQueued
  result.selector.registerEvent(result.responseQueued, responseQueuedData)

  let sendQueuedData = DataEntry(kind: EventEntry)
  sendQueuedData.event = result.sendQueued
  result.selector.registerEvent(result.sendQueued, sendQueuedData)

  let shutdownData = DataEntry(kind: EventEntry)
  shutdownData.event = result.shutdown
  result.selector.registerEvent(result.shutdown, shutdownData)

  if id > 0:
    result.incomingEvent = newSelectEvent()
    let incomingData = DataEntry(kind: EventEntry)
    incomingData.event = result.incomingEvent
    result.selector.registerEvent(result.incomingEvent, incomingData)

  initLock(result.responseQueueLock)
  initLock(result.sendQueueLock)
  initLock(result.incomingLock)
  result.locksInitialized = true

proc closeReactorResources*(server: Server) {.raises: [].} =
  ## Accounts for any connections still open at teardown, prints close reasons
  ## if enabled, and closes all reactor selectors, listeners, and client sockets.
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
          if dataEntry.countedInPeerTable:
            dataEntry.countedInPeerTable = false
            server.peerLimiter.release(dataEntry.remoteAddress)
          counted = true
          for outgoingBuffer in dataEntry.outgoingBuffers.mitems:
            closeOutgoingFile(addr outgoingBuffer)
        except Exception:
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
        discard
    if r.socket != osInvalidSocket and r.socket.int != 0 and not r.listenerClosed:
      r.socket.close()
      r.listenerClosed = true
    for clientSocket in r.clientSockets:
      clientSocket.close()
    if r.locksInitialized:
      withLock r.responseQueueLock:
        for buf in r.responseQueue.mitems:
          closeOutgoingFile(addr buf)
        r.responseQueue.setLen(0)
        r.activeStreams.clear()
        r.activeStreamsLen.store(0, moRelease)
    for conn in r.incomingQueue:
      conn.clientSocket.close()
      discard server.activeConnections.fetchSub(1, moRelaxed)
    r.incomingQueue.setLen(0)

proc closeEvent(ev: SelectEvent) {.inline, raises: [], gcsafe.} =
  if hasSelectEvent(ev):
    try:
      ev.close()
    except Exception:
      discard

proc destroyReactor*(r: Reactor) {.raises: [], gcsafe.} =
  ## Releases a reactor's pools, locks, wake events, and backing allocation.
  ## Safe on partially initialized reactors.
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
    # Nim 2.2.6 cannot prove synthesized `=destroy` on a `ptr` object is gcsafe.
    `=destroy`(r[])
  deallocShared(r)

