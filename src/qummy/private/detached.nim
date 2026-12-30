## Detached requests: a handler hands its request to another thread, which
## answers or streams it later. The first answer wins. A reactor answers 503
## to a request that stays unanswered past `detachTimeout`.

import detach_gate, response_io, server_types, stream_registry,
  std/[atomics, locks, monotimes], webby/httpheaders

proc registerDetached(reactor: Reactor, handle: DetachedRequest) {.raises: [], gcsafe.} =
  ## Hands a timed request to its reactor, which answers it at the deadline.
  withLock reactor.responseQueueLock:
    reactor.detachCells.add(handle)

proc detach*(request: Request): DetachedRequest {.raises: [], gcsafe.} =
  ## Takes `request` out of its handler, so that `answer` or `answerStream` can
  ## respond later from any thread. Call it before the handler returns: the
  ## copy taken here is what gets answered. After `detach`, `respond` and
  ## `startStream` on `request` are ignored. Returns nil when the request is
  ## not live, already responded to, or the server is closing.
  if request == nil or request.impl.responseState != rsFresh or
      not request.isRequestLive():
    return
  let server = request.impl.server
  result.cell = createShared(DetachCellObj)
  result.cell.refs.store(1, moRelaxed)
  if server != nil:
    result.cell.gate = server.impl.detachGate
    if result.cell.gate != nil: discard result.cell.gate.refs.fetchAdd(1, moRelaxed)
  if not enterGate(result.cell.gate):
    result = DetachedRequest()
    return
  defer: leaveGate(result.cell.gate)
  result.cell.req = request[]
  # The reactor-confined inline state must not outlive the handler.
  let snapshot = addr result.cell.req
  snapshot.impl.inlineDataEntry = nil
  snapshot.impl.inlineNeedsClose = nil
  snapshot.impl.responseState = rsFresh
  if server != nil and server.config.detachTimeout > 0:
    result.cell.deadlineAt =
      getMonoTime().ticks + int64(server.config.detachTimeout * 1e9)
    server.owningReactor(request.impl.reactorIdx).registerDetached(result)
  request.impl.responseState = rsDetached

proc answer*(
  detached: DetachedRequest,
  statusCode: int,
  headers: sink HttpHeaders = emptyHttpHeaders(),
  body: sink string = ""
): bool {.discardable, raises: [], gcsafe.} =
  ## Sends the response for a detached request and returns true when this call
  ## is the first answer. A late answer, a request already streaming, or a
  ## closing server returns false and writes nothing. Safe from any thread. The
  ## reactor drops the response if the connection has closed or moved on to
  ## another request.
  if not detached.claimCell(dsResponded): return false
  defer: leaveGate(detached.cell.gate)
  (addr detached.cell.req).respond(statusCode, move headers, move body)
  true

proc answerStream*(
  detached: DetachedRequest,
  statusCode: int,
  headers: sink HttpHeaders = emptyHttpHeaders()
): ResponseStream {.raises: [], gcsafe.} =
  ## Starts a streaming response for a detached request, such as server-sent
  ## events. Write with `writeChunk` and end with `finish`; one thread at a
  ## time may write to the handle. A late call or a closing server returns a
  ## closed handle.
  if not detached.claimCell(dsStreaming):
    return initResponseStream(ResponseStreamInternalObj(closed: true))
  defer: leaveGate(detached.cell.gate)
  result = (addr detached.cell.req).startStream(statusCode, move headers)
  # The handle keeps the request alive, since its request snapshot lives there.
  result.implMut.detachCell = detached

proc sweepDetached*(reactor: Reactor, passNow: int64) {.raises: [], gcsafe.} =
  ## Reactor thread: answers 503 to the detached requests past their deadline,
  ## and forgets the ones that were answered or started streaming.
  var expired: seq[DetachedRequest]
  withLock reactor.responseQueueLock:
    var kept: seq[DetachedRequest]
    for handle in reactor.detachCells:
      if handle.cell.state.load(moAcquire) != dsPending: continue
      if handle.cell.deadlineAt <= passNow: expired.add handle
      else: kept.add handle
    reactor.detachCells = move kept
  for handle in expired:
    var headers: HttpHeaders
    if reactor.server.config.overloadRetryAfter > 0:
      headers["Retry-After"] = $reactor.server.config.overloadRetryAfter
    handle.answer(503, move headers)
