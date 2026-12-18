## Internal HTTP/1.1 connection parser, request materialization, and receive
## dispatch.

import common, http_request_parse as requestParse, response_io, server_types,
  stream_registry, workers, std/nativesockets

proc consumeRecvBuf*(
  dataEntry: DataEntry,
  consumed: int
) {.inline, raises: [], gcsafe.} =
  ## Shifts unread bytes in `recvBuf` left by `consumed` bytes.
  let bytesRemaining = dataEntry.bytesReceived - consumed
  if bytesRemaining > 0:
    moveMem( # overlap-shift-guard
      dataEntry.recvBuf[0].addr,
      dataEntry.recvBuf[consumed].addr,
      bytesRemaining
    )
  dataEntry.bytesReceived = bytesRemaining

proc growCapped*(
  buf: var string,
  used, need, cap: int
) {.inline, raises: [], gcsafe.} =
  ## Grows `buf` to hold `need` bytes, keeping its first `used` bytes. Doubles
  ## for amortisation but clamps at `cap` into an exact allocation: setLen adds
  ## its own geometric slack, which let a buffer reach 2x the cap.
  if buf.len >= need:
    return
  var grown = newString(min(max(buf.len * 2, need), cap))
  if used > 0:
    copyMem(grown[0].addr, buf[0].addr, used)
  buf = move grown

proc popRequest*(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry
): Request {.inline, raises: [], gcsafe.} =
  ## Materializes the completed request and resets the parse state.
  result = reactor.acquireRequest()
  reactor.stampRequest(dataEntry, result)
  result.impl.server = reactor.server
  result.impl.clientSocket = clientSocket
  result.impl.clientId = dataEntry.clientId
  result.impl.reactorIdx = reactor.id
  result.impl.reqClose = dataEntry.requestState.reqClose
  result.impl.reqKeepAlive = dataEntry.requestState.reqKeepAlive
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


proc applyFixedBody(
  reactor: Reactor,
  dataEntry: DataEntry,
  verdict: ParseVerdict
) {.inline, raises: [], gcsafe.} =
  let
    bodyStart = verdict.bodyStart
    bodyLen = verdict.bodyLen
  if bodyStart == 0 and bodyLen == dataEntry.bytesReceived:
    # Move a full body directly instead of copying it. The moved buffer
    # becomes the body, leaving recvBuf empty for the next Read.
    dataEntry.requestState.body = move dataEntry.recvBuf
    dataEntry.bytesReceived = 0
    return
  dataEntry.requestState.body.setLen(bodyLen)
  copyMem(
    dataEntry.requestState.body[0].addr,
    dataEntry.recvBuf[bodyStart].addr,
    bodyLen
  )
  dataEntry.consumeRecvBuf(bodyStart + bodyLen)
  # Shrink oversized recvBuf back to initial size when only a small
  # remainder stays buffered.
  if dataEntry.recvBuf.len > recvBufReclaimThreshold and
    dataEntry.bytesReceived <= initialRecvBufLen:
    var fresh = reactor.acquireRecvBuf()
    copyMem(fresh[0].addr, dataEntry.recvBuf[0].addr, dataEntry.bytesReceived)
    dataEntry.recvBuf = move fresh

proc rejectRequest(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  verdict: ParseVerdict
): ParseResult {.inline, raises: [], gcsafe.} =
  if verdict.reason.len > 0:
    reactor.server.log(DebugLevel, verdict.reason)
  if verdict.status == 0:
    return prClose
  reactor.rejectHttp(clientSocket, dataEntry, verdict.status)
  prRejected

proc sendContinue(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry
) {.inline, raises: [], gcsafe.} =
  # RFC 9110 10.1.1: send 100 Continue on HTTP/1.1 when body bytes are still
  # awaited after header validation succeeds.
  var cont = OutgoingBuffer()
  cont.clientSocket = clientSocket
  cont.clientId = dataEntry.clientId
  cont.isStreamContinuation = true
  cont.buffer1 = "HTTP/1.1 100 Continue\r\n\r\n"
  reactor.enqueueResponse(move cont)

proc applyNeedMore(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  verdict: ParseVerdict,
  hadHead: bool
) {.inline, raises: [], gcsafe.} =
  if verdict.consumed > 0:
    dataEntry.consumeRecvBuf(verdict.consumed)
  if verdict.sendContinue:
    reactor.sendContinue(clientSocket, dataEntry)
  if not hadHead and dataEntry.requestState.headersParsed:
    dataEntry.phaseStartedAt = reactor.loopNow()

proc applyCompleteBody(
  reactor: Reactor,
  dataEntry: DataEntry,
  verdict: ParseVerdict
) {.inline, raises: [], gcsafe.} =
  if dataEntry.requestState.chunked:
    if verdict.consumed > 0:
      dataEntry.consumeRecvBuf(verdict.consumed)
  elif verdict.bodyLen > 0:
    var fixed = verdict
    if fixed.bodyStart > 0:
      dataEntry.consumeRecvBuf(fixed.bodyStart)
      fixed.bodyStart = 0
    reactor.applyFixedBody(dataEntry, fixed)
  elif verdict.consumed > 0:
    dataEntry.consumeRecvBuf(verdict.consumed)

proc parseRequests*(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  parsedRequest: var Request
): ParseResult {.raises: [], gcsafe.} =
  ## Parses at most one HTTP request from `recvBuf` into `parsedRequest`.
  ## Returns `prWaitForData` while a request is in flight, after rejection, or
  ## when `recvBuf` holds an incomplete request. Otherwise returns
  ## `prDispatched`, `prRejected`, or `prClose`.
  if dataEntry.httpRejected:
    # The rejection response is queued; anything else this client sends is
    # dropped until the response is sent and the connection is closed.
    dataEntry.bytesReceived = 0
    return prWaitForData

  if dataEntry.requestCounter > 0:
    # RFC 9112 9.3.2: keep at most one request in flight per connection so a
    # second TCP segment never races Response 1 or interleaves mid-stream.
    return prWaitForData

  let server = reactor.server
  let hadHead = dataEntry.requestState.headersParsed
  let verdict = requestParse.parseRequest(
    dataEntry.recvBuf, dataEntry.bytesReceived, dataEntry.requestState,
    server.config.maxHeadersLen, server.config.maxBodyLen
  )
  if verdict.kind == pvReject:
    return reactor.rejectRequest(clientSocket, dataEntry, verdict)
  if verdict.kind == pvNeedMoreData:
    reactor.applyNeedMore(clientSocket, dataEntry, verdict, hadHead)
    return prWaitForData
  reactor.applyCompleteBody(dataEntry, verdict)
  parsedRequest = reactor.popRequest(clientSocket, dataEntry)
  prDispatched

proc afterRecvHttp*(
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
    if reactor.server.config.inlineHandler:
      return reactor.executeInlineRequest(dataEntry, parsedRequest)
    pendingTasks.add(PendingRequest(
      clientSocket: clientSocket,
      dataEntry: dataEntry,
      request: parsedRequest
    ))
    false
  of prWaitForData, prRejected:
    false

proc afterRecvHttp*(
  server: Server,
  clientSocket: SocketHandle,
  dataEntry: DataEntry
): bool {.raises: [].} =
  ## Direct-test overload used by `tests/fuzz_recv.nim`.
  let reactor = server.impl.reactors[0]
  var pendingTasks: seq[PendingRequest]
  result = reactor.afterRecvHttp(clientSocket, dataEntry, pendingTasks)
  reactor.flushPendingTasks(pendingTasks)

