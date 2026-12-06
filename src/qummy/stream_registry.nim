## Single GRASP expert for HTTP stream-liveness transitions, per-connection
## stream `maxQueuedBytes` enforcement (dispatched and inline modes), and
## Request generation-stamp lifetime guards.

import common, server_types,
  std/[atomics, locks, monotimes, nativesockets, sets, tables]

proc registerLocked(
  reactor: Reactor,
  key: tuple[clientSocket: SocketHandle, clientId: uint64],
  serial: uint64,
  requestGen: uint64
) {.inline, raises: [], gcsafe.} =
  ## Caller holds `reactor.responseQueueLock`.
  reactor.activeStreams.incl(key)
  reactor.activeStreamSerials[key] = serial
  reactor.activeStreamGens[key] = requestGen
  reactor.activeStreamsLen.store(reactor.activeStreams.len, moRelease)

proc unregisterLocked(
  reactor: Reactor,
  key: tuple[clientSocket: SocketHandle, clientId: uint64]
) {.inline, raises: [], gcsafe.} =
  ## Caller holds `reactor.responseQueueLock`.
  reactor.activeStreams.excl(key)
  reactor.activeStreamSerials.del(key)
  reactor.activeStreamGens.del(key)
  reactor.activeStreamsLen.store(reactor.activeStreams.len, moRelease)

proc clearAllStreamsLocked*(reactor: Reactor) {.inline, raises: [], gcsafe.} =
  ## Clears all active stream entries during reactor shutdown.
  ## Caller holds `reactor.responseQueueLock`.
  reactor.activeStreams.clear()
  reactor.activeStreamSerials.clear()
  reactor.activeStreamGens.clear()
  reactor.activeStreamsLen.store(0, moRelease)

proc nextStreamSerial*(reactor: Reactor): uint64 {.inline, raises: [], gcsafe.} =
  ## Allocates the next non-zero stream serial for `reactor`.
  reactor.streamSerial.fetchAdd(1, moRelaxed) + 1

proc unregisterStream*(
  reactor: Reactor,
  clientSocket: SocketHandle,
  clientId: uint64,
  expectedGen: uint64 = 0
) {.raises: [], gcsafe.} =
  ## Removes the active stream for `(clientSocket, clientId)`. When
  ## `expectedGen != 0`, removes only if the stored generation matches so a
  ## stale response drop cannot clobber a newer stream on the same connection.
  if reactor.activeStreamsLen.load(moAcquire) > 0:
    withLock reactor.responseQueueLock:
      let key = (clientSocket, clientId)
      if expectedGen == 0 or
        reactor.activeStreamGens.getOrDefault(key, 0) == expectedGen:
        reactor.unregisterLocked(key)

proc clearStreamLegacy*(
  reactor: Reactor,
  clientSocket: SocketHandle,
  clientId: uint64
) {.raises: [], gcsafe.} =
  ## 3-arg hook target for the deprecated `server_types.clearActiveStream` shim.
  reactor.unregisterStream(clientSocket, clientId)

proc isStreamRegistered*(
  stream: ResponseStream
): bool {.raises: [], gcsafe.} =
  ## Shared liveness oracle for one stream (key -> serial): present from
  ## `startStream` until finish/teardown; a mismatch means an inert copy.
  if stream.server == nil:
    return false
  let reactor = stream.server.owningReactor(stream.reactorIdx)
  if stream.serial == 0 or reactor.activeStreamsLen.load(moAcquire) == 0:
    return false
  withLock reactor.responseQueueLock:
    result = reactor.activeStreamSerials.getOrDefault(
      (stream.clientSocket, stream.clientId), 0) == stream.serial

proc isStreamOpen*(stream: ResponseStream): bool {.inline, raises: [], gcsafe.} =
  not (stream.closed or stream.isHead or stream.server == nil) and
    isStreamRegistered(stream)

proc stampRequest*(
  reactor: Reactor,
  dataEntry: DataEntry,
  request: Request
) {.inline, raises: [], gcsafe.} =
  ## Stamps a freshly materialized request with a non-zero generation on its
  ## owning reactor and records it as the connection's active request.
  inc reactor.requestSerial
  request.requestGeneration = reactor.requestSerial
  dataEntry.activeRequestGen = request.requestGeneration

proc beginInlineRequest*(
  reactor: Reactor,
  dataEntry: DataEntry,
  request: Request,
  needsClose: ptr bool
) {.inline, raises: [], gcsafe.} =
  ## Binds an inline request to the reactor's active inline generation before
  ## invoking the handler so stale copies cannot touch `inlineNeedsClose[]`.
  if request.requestGeneration == 0:
    reactor.stampRequest(dataEntry, request)
  request.inlineDataEntry = dataEntry
  request.inlineNeedsClose = needsClose
  reactor.activeInlineRequestGen.store(request.requestGeneration, moRelease)

proc endInlineRequest*(
  reactor: Reactor,
  request: Request
) {.inline, raises: [], gcsafe.} =
  ## Invalidates the active inline generation before `needsClose` leaves scope
  ## and before `request` returns to the pool.
  reactor.activeInlineRequestGen.store(0, moRelease)
  request.requestGeneration = 0
  request.inlineDataEntry = nil
  request.inlineNeedsClose = nil

proc invalidateRequest*(request: Request) {.inline, raises: [], gcsafe.} =
  ## Marks a dispatched `Request` slot inactive before destroy and pool return.
  request.requestGeneration = 0

proc isRequestLive*(request: Request): bool {.inline, raises: [], gcsafe.} =
  ## True while `request` belongs to an active handler invocation. Rejects
  ## invalidated pooled slots (`requestGeneration == 0`) and retained inline
  ## copies whose generation no longer matches the reactor's active inline call.
  if request == nil or request.server == nil or request.requestGeneration == 0:
    return false
  if request.inlineDataEntry != nil:
    let reactor = request.server.owningReactor(request.reactorIdx)
    if reactor.activeInlineRequestGen.load(moAcquire) != request.requestGeneration:
      return false
    if request.inlineDataEntry.clientId != request.clientId:
      return false
  true

proc inlineStaleOrClosed(stream: ResponseStream): bool {.inline, raises: [], gcsafe.} =
  ## Caller has proven this stream belongs to the active inline handler on the
  ## owning reactor thread, so reading reactor-confined state is sound.
  stream.inlineDataEntry.clientId != stream.clientId or
    (stream.inlineNeedsClose != nil and stream.inlineNeedsClose[])

proc dispatchStream*(
  reactor: Reactor,
  stream: ResponseStream,
  encoded: sink OutgoingBuffer,
  op: StreamOp
): bool {.raises: [], gcsafe.} =
  ## Owns all stream-liveness transitions and per-connection `maxQueuedBytes`
  ## enforcement for both dispatched (queued) and inline streaming paths.
  let
    key = (stream.clientSocket, stream.clientId)
    inline = stream.inlineDataEntry != nil
  if inline and op == soStart and stream.inlineStaleOrClosed():
    return false
  var
    refused = false
    shouldTrigger = false
  withLock reactor.responseQueueLock:
    case op
    of soStart:
      if stream.requestGeneration != 0 and
        reactor.activeStreamGens.getOrDefault(key, 0) >= stream.requestGeneration:
        return false
      reactor.registerLocked(key, stream.serial, stream.requestGeneration)
      result = true
    of soChunk:
      # Serial check first: a retained stream from another thread never touches
      # reactor-confined `inlineDataEntry`, and a refused chunk never counts bytes.
      if reactor.activeStreamSerials.getOrDefault(key, 0) != stream.serial:
        return false
      if inline and stream.inlineStaleOrClosed():
        reactor.unregisterLocked(key)
        return false
      if not stream.isHead and stream.server.config.maxQueuedBytes > 0:
        # Chunk bytes count against `maxQueuedBytes` like WS frames (released
        # in afterSend). Lock order: responseQueueLock then sendQueueLock.
        let frameLen = encoded.buffer1.len + encoded.buffer2.len
        withLock reactor.sendQueueLock:
          let wsKey = reactor.wsHandle(stream.clientSocket, stream.clientId)
          let queued = reactor.queuedBytes.getOrDefault(wsKey)
          if queued + frameLen > stream.server.config.maxQueuedBytes:
            refused = true
          else:
            encoded.countedBytes = frameLen
            reactor.queuedBytes[wsKey] = queued + frameLen
        if refused:
          reactor.unregisterLocked(key)
          encoded = OutgoingBuffer(
            clientSocket: stream.clientSocket, clientId: stream.clientId,
            requestGeneration: stream.requestGeneration,
            isStreamContinuation: true, closeConnection: true
          )
      result = not refused
    of soFinish:
      if reactor.activeStreamSerials.getOrDefault(key, 0) != stream.serial:
        return false
      reactor.unregisterLocked(key)
      if inline and stream.inlineStaleOrClosed():
        return false
      result = true
    if not inline:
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
        $stream.server.config.maxQueuedBytes, " (", $count, " slow consumers closed)"
      )
  if not inline:
    if shouldTrigger:
      reactor.server.trigger(reactor.responseQueued)
    return result
  doAssert reactor.deliverInline != nil
  try:
    let mustClose = reactor.deliverInline(
      reactor, stream.clientSocket, stream.inlineDataEntry, move encoded
    )
    if mustClose:
      if op == soStart or (op == soChunk and not refused):
        reactor.unregisterStream(stream.clientSocket, stream.clientId)
      if stream.inlineNeedsClose != nil:
        stream.inlineNeedsClose[] = true
      return false
    return result
  except Exception:
    stream.inlineDataEntry.markClose(crSelectorError)
    if stream.inlineNeedsClose != nil:
      stream.inlineNeedsClose[] = true
    if op == soStart or (op == soChunk and not refused):
      reactor.unregisterStream(stream.clientSocket, stream.clientId)
    return false
