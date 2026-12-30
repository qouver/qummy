## Owns HTTP stream-liveness transitions, per-connection `maxQueuedBytes`
## enforcement (dispatched and inline modes), and Request generation-stamp
## lifetime guards.

import common, detach_gate, server_types,
  std/[atomics, locks, monotimes, nativesockets, selectors, tables]

const wakeAttempts = 3

proc wakeQueued*(server: Server, event: SelectEvent, lock: var Lock,
    armed: var bool) {.raises: [], gcsafe.} =
  ## Internal: wakes a reactor whose queue sets `armed` under `lock`. A failed
  ## wake-up is retried; when every attempt fails the flag is cleared, so the
  ## next enqueue wakes the reactor again instead of finding it armed forever.
  for _ in 1 .. wakeAttempts:
    if server.wakeReactor(event): return
  withLock lock:
    armed = false

proc enqueueResponse*(reactor: Reactor,
    encodedResponse: sink OutgoingBuffer) {.inline, raises: [], gcsafe.} =
  ## Internal: queues an encoded response for `reactor`, waking its select.
  var shouldTrigger = false
  withLock reactor.responseQueueLock:
    reactor.responseQueue.add(move encodedResponse)
    reactor.responseQueueNonEmpty.store(true, moSequentiallyConsistent)
    if reactor.ioInSelect.load(moSequentiallyConsistent) and
      not reactor.responseEventArmed:
      reactor.responseEventArmed = true
      shouldTrigger = true
  if shouldTrigger:
    reactor.server.wakeQueued(
      reactor.responseQueued, reactor.responseQueueLock, reactor.responseEventArmed)

proc registerLocked(
  reactor: Reactor,
  key: tuple[clientSocket: SocketHandle, clientId: uint64],
  serial: uint64,
  requestGen: uint64
) {.inline, raises: [], gcsafe.} =
  ## Caller holds `reactor.responseQueueLock`.
  reactor.activeStreamSerials[key] = serial
  reactor.activeStreamGens[key] = requestGen
  reactor.activeStreamsLen.store(reactor.activeStreamSerials.len, moRelease)

proc unregisterLocked(
  reactor: Reactor,
  key: tuple[clientSocket: SocketHandle, clientId: uint64]
) {.inline, raises: [], gcsafe.} =
  ## Caller holds `reactor.responseQueueLock`.
  reactor.activeStreamSerials.del(key)
  reactor.activeStreamGens.del(key)
  reactor.activeStreamsLen.store(reactor.activeStreamSerials.len, moRelease)

proc clearAllStreamsLocked*(reactor: Reactor) {.inline, raises: [], gcsafe.} =
  ## Clears all active stream entries during reactor shutdown.
  ## Caller holds `reactor.responseQueueLock`.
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

proc isStreamRegistered*(
  stream: ResponseStream
): bool {.raises: [], gcsafe.} =
  ## Shared liveness oracle for one stream (key -> serial): present from
  ## `startStream` until finish/teardown; a mismatch means an inert copy.
  if stream.impl.server == nil:
    return false
  if not enterCell(stream.impl.detachCell):
    return false
  defer: leaveCell(stream.impl.detachCell)
  let reactor = stream.impl.server.owningReactor(stream.impl.reactorIdx)
  if stream.impl.serial == 0 or reactor.activeStreamsLen.load(moAcquire) == 0:
    return false
  withLock reactor.responseQueueLock:
    result = reactor.activeStreamSerials.getOrDefault(
      (stream.impl.clientSocket, stream.impl.clientId), 0) == stream.impl.serial

proc stampRequest*(
  reactor: Reactor,
  dataEntry: DataEntry,
  request: Request
) {.inline, raises: [], gcsafe.} =
  ## Stamps a freshly materialized request with a non-zero generation on its
  ## owning reactor and records it as the connection's active request.
  inc reactor.requestSerial
  request.impl.requestGeneration = reactor.requestSerial
  dataEntry.activeRequestGen = request.impl.requestGeneration

proc beginInlineRequest*(
  reactor: Reactor,
  dataEntry: DataEntry,
  request: Request,
  needsClose: ptr bool
) {.inline, raises: [], gcsafe.} =
  ## Binds an inline request to the reactor's active inline generation before
  ## invoking the handler so stale copies cannot touch `inlineNeedsClose[]`.
  if request.impl.requestGeneration == 0:
    reactor.stampRequest(dataEntry, request)
  request.impl.inlineDataEntry = dataEntry
  request.impl.inlineNeedsClose = needsClose
  reactor.activeInlineRequestGen.store(request.impl.requestGeneration, moRelease)

proc endInlineRequest*(
  reactor: Reactor,
  request: Request
) {.inline, raises: [], gcsafe.} =
  ## Invalidates the active inline generation before `needsClose` leaves scope
  ## and before `request` returns to the pool.
  reactor.activeInlineRequestGen.store(0, moRelease)
  request.impl.requestGeneration = 0
  request.impl.inlineDataEntry = nil
  request.impl.inlineNeedsClose = nil

proc invalidateRequest*(request: Request) {.inline, raises: [], gcsafe.} =
  ## Marks a dispatched `Request` slot inactive before destroy and pool return.
  request.impl.requestGeneration = 0

proc isRequestLive*(request: Request): bool {.inline, raises: [], gcsafe.} =
  ## True while `request` belongs to an active handler invocation. Rejects
  ## invalidated pooled slots (`requestGeneration == 0`) and retained inline
  ## copies whose generation no longer matches the reactor's active inline call.
  if request == nil:
    return false
  if request.impl.server == nil:
    return request.impl.deliverResponse != nil
  if request.impl.requestGeneration == 0:
    return false
  if request.impl.inlineDataEntry != nil:
    let reactor = request.impl.server.owningReactor(request.impl.reactorIdx)
    if reactor.activeInlineRequestGen.load(moAcquire) != request.impl.requestGeneration:
      return false
    if request.impl.inlineDataEntry.clientId != request.impl.clientId:
      return false
  true

proc routeInline(
  request: Request,
  encodedResponse: var OutgoingBuffer,
  reactor: Reactor,
  stream: ResponseStream,
  op: StreamOp
): bool {.raises: [], gcsafe.} =
  ## Delivers through the inline path. Returns false when a stream must stop.
  doAssert reactor.deliverInline != nil
  var mustClose = false
  try:
    mustClose = reactor.deliverInline(
      reactor, request.impl.clientSocket, request.impl.inlineDataEntry,
      move encodedResponse
    )
    if mustClose and request.impl.inlineNeedsClose != nil:
      request.impl.inlineNeedsClose[] = true
  except CatchableError:
    request.impl.inlineDataEntry.markClose(crSelectorError)
    if request.impl.inlineNeedsClose != nil:
      request.impl.inlineNeedsClose[] = true
    mustClose = true
    if stream.impl.request == nil:
      return true
  if stream.impl.request == nil or not mustClose:
    return true
  if op == soStart or op == soChunk:
    reactor.unregisterStream(stream.impl.clientSocket, stream.impl.clientId)
  false

proc deliverResponse*(
  request: Request,
  encodedResponse: var OutgoingBuffer,
  stream: ResponseStream = ResponseStream(),
  op: StreamOp = soChunk
): bool {.raises: [], gcsafe.} =
  ## Routes one encoded buffer through the request delivery port first, then
  ## the inline fast path, then the reactor response queue. Returns false when
  ## an inline request is closed or an inline stream stops.
  if request != nil and request.impl.deliverResponse != nil:
    request.impl.deliverResponse(request, move encodedResponse)
    return true
  if request == nil or request.impl.server == nil:
    return false
  let reactor = request.impl.server.owningReactor(request.impl.reactorIdx)
  if request.impl.inlineDataEntry != nil:
    if request.impl.inlineNeedsClose != nil and request.impl.inlineNeedsClose[]:
      return false
    return routeInline(request, encodedResponse, reactor, stream, op)
  enqueueResponse(reactor, move encodedResponse)
  true

proc isStreamOpen*(stream: ResponseStream): bool {.inline, raises: [], gcsafe.} =
  ## Internal: true while the stream can send (open, not HEAD, live).
  if stream.impl.closed or stream.impl.isHead:
    return false
  if stream.impl.request != nil and
      stream.impl.request.impl.deliverResponse != nil:
    return stream.impl.request.isRequestLive()
  stream.impl.server != nil and isStreamRegistered(stream)

proc inlineStaleOrClosed(stream: ResponseStream): bool {.inline, raises: [], gcsafe.} =
  ## Caller has proven this stream belongs to the active inline handler on the
  ## owning reactor thread, so reading reactor-confined state is sound.
  stream.impl.inlineDataEntry.clientId != stream.impl.clientId or
    (stream.impl.inlineNeedsClose != nil and stream.impl.inlineNeedsClose[])

proc dispatchStream*(
  reactor: Reactor,
  stream: ResponseStream,
  encoded: sink OutgoingBuffer,
  op: StreamOp
): bool {.raises: [], gcsafe.} =
  ## Owns all stream-liveness transitions and per-connection `maxQueuedBytes`
  ## enforcement for both dispatched (queued) and inline streaming paths.
  let
    key = (stream.impl.clientSocket, stream.impl.clientId)
    inline = stream.impl.inlineDataEntry != nil
  if inline and op == soStart and stream.inlineStaleOrClosed():
    return false
  var refused = false
  withLock reactor.responseQueueLock:
    case op
    of soStart:
      if stream.impl.requestGeneration != 0 and
        reactor.activeStreamGens.getOrDefault(key, 0) >= stream.impl.requestGeneration:
        return false
      reactor.registerLocked(key, stream.impl.serial, stream.impl.requestGeneration)
      result = true
    of soChunk:
      # Serial check first: a retained stream from another thread never touches
      # reactor-confined `inlineDataEntry`, and a refused chunk never counts bytes.
      if reactor.activeStreamSerials.getOrDefault(key, 0) != stream.impl.serial:
        return false
      if inline and stream.inlineStaleOrClosed():
        reactor.unregisterLocked(key)
        return false
      if not stream.impl.isHead and stream.impl.server.config.maxQueuedBytes > 0:
        # Chunk bytes count against `maxQueuedBytes` like WS frames (released
        # in afterSend). Lock order: responseQueueLock then sendQueueLock.
        let frameLen = encoded.buffer1.len + encoded.buffer2.len
        withLock reactor.sendQueueLock:
          let wsKey = reactor.wsHandle(stream.impl.clientSocket, stream.impl.clientId)
          let queued = reactor.queuedBytes.getOrDefault(wsKey)
          if queued + frameLen > stream.impl.server.config.maxQueuedBytes:
            refused = true
          else:
            encoded.countedBytes = frameLen
            reactor.queuedBytes[wsKey] = queued + frameLen
        if refused:
          reactor.unregisterLocked(key)
          encoded = OutgoingBuffer(
            clientSocket: stream.impl.clientSocket, clientId: stream.impl.clientId,
            requestGeneration: stream.impl.requestGeneration,
            isStreamContinuation: true, closeConnection: true
          )
      result = not refused
    of soFinish:
      if reactor.activeStreamSerials.getOrDefault(key, 0) != stream.impl.serial:
        return false
      reactor.unregisterLocked(key)
      if inline and stream.inlineStaleOrClosed():
        return false
      result = true
  if refused:
    let count = stream.impl.server.impl.slowConsumerCloses.fetchAdd(1, moRelaxed) + 1
    if shouldLogRateLimited(stream.impl.server.impl.lastRejectedLogAt, getMonoTime().ticks):
      stream.impl.server.log(
        DebugLevel, "Closed HTTP stream, queued bytes past maxQueuedBytes ",
        $stream.impl.server.config.maxQueuedBytes, " (", $count, " slow consumers closed)"
      )
  if not deliverResponse(stream.impl.request, encoded, stream, op):
    return false
  return result
