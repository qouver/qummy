## Detached requests: a handler hands its request to another thread, which
## answers or streams it later. The first answer wins.

import detach_gate, response_io, server_types, stream_registry, std/atomics,
  webby/httpheaders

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
