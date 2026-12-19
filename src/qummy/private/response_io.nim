## Internal HTTP response encoding, chunked streaming, and WebSocket send I/O.
import common, compression, http_parse, internal, server_types, stream_registry,
  crunchy, std/[atomics, base64, deques, locks, monotimes, nativesockets, os,
  sets, tables], webby/httpheaders
from std/sequtils import keepItIf
from std/strutils import cmpIgnoreCase, split, strip
export stream_registry.enqueueResponse
when defined(windows):
  from std/winlean import WSAEWOULDBLOCK
elif defined(posix):
  from std/posix import
    EAGAIN, EWOULDBLOCK, EINTR, IOVec, Tmsghdr, sendmsg, MSG_NOSIGNAL, Off
when defined(posix) and not defined(nimdoc):
  proc closeFd(fd: cint) {.importc: "close", header: "<unistd.h>".}
  when not defined(linux) and not defined(macosx):
    proc preadFd(fd: cint, buf: pointer, count: csize_t, offset: Off): int {.
      importc: "pread", header: "<unistd.h>".}
proc markSendQueued*(reactor: Reactor): bool {.inline, raises: [], gcsafe.} =
  ## Caller must hold `reactor.sendQueueLock`. Triggers `sendQueued` only if
  ## this reactor is entering/in `selectInto` and no wakeup token is armed.
  reactor.sendQueueNonEmpty.store(true, moSequentiallyConsistent)
  if reactor.ioInSelect.load(moSequentiallyConsistent) and
    not reactor.sendEventArmed:
    reactor.sendEventArmed = true
    return true
proc enqueueIncoming*(reactor: Reactor, clientSocket: SocketHandle,
    remoteAddress: sink string) {.inline, raises: [], gcsafe.} =
  ## Internal: hands an accepted socket to `reactor`, waking its select.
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
proc closeFrame*(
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
  ## Enqueues the message to be sent over the WebSocket connection. A peer
  ## that stops reading cannot grow this queue without bound: past
  ## `maxQueuedBytes` the connection is closed with 1013 (Try Again Later)
  ## and later sends are dropped;
  ## `server.metrics().slowConsumersClosedTotal` counts them.
  if kind in {Ping, Pong} and data.len > 125:
    # RFC 6455 5.5: control frames must have a payload length of 125 bytes or less.
    websocket.impl.server.log(
      ErrorLevel,
      "Dropped outbound WebSocket control frame exceeding 125 bytes"
    )
    return

  var encodedFrame = OutgoingBuffer()
  encodedFrame.clientSocket = websocket.impl.clientSocket
  encodedFrame.clientId = websocket.impl.clientId

  case kind:
  of TextMessage: encodedFrame.buffer1 = encodeFrameHeader(0x1, data.len)
  of BinaryMessage: encodedFrame.buffer1 = encodeFrameHeader(0x2, data.len)
  of Ping: encodedFrame.buffer1 = encodeFrameHeader(0x9, data.len)
  of Pong: encodedFrame.buffer1 = encodeFrameHeader(0xA, data.len)

  encodedFrame.buffer2 = move data

  var
    shouldTrigger: bool
    refused: bool
  let reactor = websocket.impl.server.owningReactor(websocket.impl.reactorIdx)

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
      if websocket.impl.server.config.maxQueuedBytes > 0 and
        queued + frameLen > websocket.impl.server.config.maxQueuedBytes:
        refused = true
        reactor.closingWebSockets.incl(websocket)
        var close = closeFrame(
          websocket.impl.clientSocket,
          websocket.impl.clientId,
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
    websocket.impl.server.trigger(reactor.sendQueued)

  if refused:
    let count = websocket.impl.server.impl.slowConsumerCloses.fetchAdd(1, moRelaxed) + 1
    let now = getMonoTime().ticks
    if shouldLogRateLimited(websocket.impl.server.impl.lastRejectedLogAt, now):
      websocket.impl.server.log(
        DebugLevel,
        "Closed WebSocket, send queue past maxQueuedBytes ", $websocket.impl.server.config.maxQueuedBytes,
        " (", $count, " slow consumers closed so far)"
      )
proc enqueueClose*(websocket: WebSocket, code: int): bool {.raises: [], gcsafe.} =
  ## Queues one Close frame, with `code` when it is non-zero, unless this
  ## connection is already closing. Returns true when the frame was queued.
  ##
  ## A protective close (`code != 0`, the server dropping a connection it can no
  ## longer serve) marks the connection here, so the sweep enforces
  ## `webSocketCloseDeadline` from the moment the frame was queued. For
  ## `close()` (code 0) the queued messages drain first, and the frame is
  ## closed the same way when it cannot be written within the deadline.
  var shouldTrigger: bool
  let reactor = websocket.impl.server.owningReactor(websocket.impl.reactorIdx)
  withLock reactor.sendQueueLock:
    if websocket notin reactor.activeWebSockets:
      return
    if websocket notin reactor.closingWebSockets:
      result = true
      if code != 0:
        reactor.closingWebSockets.incl(websocket)
      let queued = reactor.queuedBytes.getOrDefault(websocket)
      var close = closeFrame(websocket.impl.clientSocket, websocket.impl.clientId, code)
      close.countedBytes = close.buffer1.len + close.buffer2.len
      reactor.queuedBytes[websocket] =
        queued + close.countedBytes
      reactor.sendQueue.add(move close)
      shouldTrigger = reactor.markSendQueued()

  if result and shouldTrigger:
    websocket.impl.server.trigger(reactor.sendQueued)
proc close*(websocket: WebSocket) {.raises: [], gcsafe.} =
  ## Begins the WebSocket closing handshake.
  ## This does not discard previously queued messages before starting the
  ## closing handshake; the handshake begins after they are sent, or the
  ## connection closes when they cannot be written within `webSocketCloseDeadline`.
  discard websocket.enqueueClose(0)
proc findHeader(headers: var HttpHeaders, key: string): int {.raises: [], gcsafe.} =
  for i, (k, _) in headers:
    if cmpIgnoreCase(k, key) == 0:
      return i
  -1
proc mergeResponseHeaders*(
  headers: var HttpHeaders,
  extra: HttpHeaders
) {.raises: [], gcsafe.} =
  ## Folds `request.responseHeaders` into the headers a handler passed to
  ## `respond`/`startStream` (DX-2). `Set-Cookie` keeps one value per line
  ## (RFC 6265 5.4), `Vary` merges its tokens into one line, `Link` appends,
  ## and every other header keeps the caller's value.
  for (k, v) in extra:
    if cmpIgnoreCase(k, "Set-Cookie") == 0:
      headers.add((k, v))
    elif cmpIgnoreCase(k, "Vary") == 0:
      let idx = headers.findHeader(k)
      if idx < 0:
        headers.add((k, v))
        continue
      var merged = headers.toBase[idx][1]
      for token in v.split(','):
        let t = token.strip()
        if t.len > 0 and not valueContainsToken(merged, t):
          if merged.len > 0:
            merged.add(", ")
          merged.add(t)
      headers.toBase[idx][1] = merged
    elif cmpIgnoreCase(k, "Link") == 0:
      let idx = headers.findHeader(k)
      if idx < 0:
        headers.add((k, v))
      else:
        headers.toBase[idx][1] = headers.toBase[idx][1] & ", " & v
    elif not headers.contains(k):
      headers[k] = v
proc closeRawFd(fd: cint) {.inline, raises: [], gcsafe.} =
  when defined(posix) and not defined(nimdoc):
    if fd >= 0:
      closeFd(fd)
proc closeOutgoingFile*(outgoingBuffer: ptr OutgoingBuffer) {.raises: [].} =
  ## Closes the file descriptor on `outgoingBuffer` at most once. Every path
  ## that drops or finishes an `OutgoingBuffer` calls this; it resets `fileFd`
  ## to -1 before closing so repeated calls are no-ops.
  if outgoingBuffer.hasFile:
    let fd = outgoingBuffer.fileFd
    outgoingBuffer.hasFile = false
    outgoingBuffer.fileFd = -1
    outgoingBuffer.fileRemaining = 0
    closeRawFd(fd)
when defined(linux) and not defined(nimdoc):
  proc sendfile(
    outFd, inFd: cint, offset: ptr Off, count: csize_t
  ): int {.importc, header: "<sys/sendfile.h>".}
elif defined(macosx) and not defined(nimdoc):
  proc sendfile(
    inFd, outFd: cint, offset: Off, len: ptr Off, headers: pointer, flags: cint
  ): cint {.importc, header: "<sys/socket.h>".}
proc trySendFile(
  outgoingBuffer: ptr OutgoingBuffer,
  clientSocket: SocketHandle,
  bytesOut: var int
): SendResult {.raises: [].} =
  ## One file-body send step, capped at `512 KiB` so a large cold file cannot
  ## starve other connections. Uses `sendfile` on Linux/macOS and a `pread` +
  ## `send` fallback on other POSIX targets.
  bytesOut = 0
  when not defined(posix) or defined(nimdoc):
    return srError
  else:
    const maxChunk = 512 * 1024
    let chunk = min(outgoingBuffer.fileRemaining, maxChunk.int64).int
    if chunk <= 0:
      return srSent
    when defined(macosx):
      var len = chunk.Off
      let ret = sendfile(
        outgoingBuffer.fileFd, clientSocket.cint,
        outgoingBuffer.fileOffset.Off, addr len, nil, 0
      )
      let sent = len.int64
      if sent > 0:
        outgoingBuffer.fileOffset += sent
        outgoingBuffer.fileRemaining -= sent
        bytesOut = sent.int
        if outgoingBuffer.fileRemaining <= 0 or ret == 0:
          return srSent
      if ret < 0:
        let err = osLastError()
        if err.cint == EAGAIN or err.cint == EWOULDBLOCK or err.cint == EINTR:
          return srWouldBlock
      return srError
    elif defined(linux):
      var offset = outgoingBuffer.fileOffset.Off
      let sent = sendfile(
        clientSocket.cint, outgoingBuffer.fileFd, addr offset, chunk.csize_t
      )
      if sent > 0:
        outgoingBuffer.fileOffset += sent.int64
        outgoingBuffer.fileRemaining -= sent.int64
        bytesOut = sent.int
        return srSent
      if sent == 0:
        return srError
      let err = osLastError()
      if err.cint == EAGAIN or err.cint == EWOULDBLOCK or err.cint == EINTR:
        return srWouldBlock
      return srError
    else:
      const fallbackBufSize = 64 * 1024
      var buf: array[fallbackBufSize, char]
      let nRead = preadFd(
        outgoingBuffer.fileFd, addr buf[0],
        min(chunk, fallbackBufSize).csize_t, outgoingBuffer.fileOffset.Off
      )
      if nRead <= 0:
        if nRead < 0 and osLastError().cint == EINTR:
          return srWouldBlock
        return srError
      let sendFlags = when declared(MSG_NOSIGNAL): MSG_NOSIGNAL else: 0'i32
      let sent = clientSocket.send(addr buf[0], nRead.cint, sendFlags).int
      if sent > 0:
        outgoingBuffer.fileOffset += sent.int64
        outgoingBuffer.fileRemaining -= sent.int64
        bytesOut = sent
        return srSent
      if sent == 0:
        return srError
      let err = osLastError()
      if err.cint == EAGAIN or err.cint == EWOULDBLOCK or err.cint == EINTR:
        return srWouldBlock
      return srError
proc dispatchEncoded*(
  request: Request,
  encodedResponse: sink OutgoingBuffer
) {.raises: [], gcsafe.} =
  ## Hands an encoded response through the shared delivery routing, or closes
  ## its file descriptor when an inline request is already closed. Shared by
  ## `respond` and `respondFileFd` so a file body and an in-memory body are
  ## dispatched identically.
  if not request.isRequestLive():
    closeOutgoingFile(addr encodedResponse)
    return
  if not deliverResponse(request, encodedResponse):
    closeOutgoingFile(addr encodedResponse)
proc finalizeConnectionAndDate(
  request: Request,
  headers: var HttpHeaders,
  statusCode: int,
  respClose, hasDate: bool
): bool {.inline, raises: [], gcsafe.} =
  ## Sets Connection and Date headers and returns true when the connection must close.
  result = respClose or request.impl.reqClose or
    (not request.impl.reqKeepAlive and request.httpVersion == Http10)
  if result:
    headers["Connection"] = "close"
  elif request.httpVersion == Http10:
    headers["Connection"] = "keep-alive"
  # RFC 9110 6.6.1: origin servers send Date on 2xx..4xx; caller Date wins.
  if not hasDate and statusCode >= 200 and statusCode < 500:
    headers["Date"] = httpDate()
proc respond*(request: Request, statusCode: int, headers: sink HttpHeaders =
  emptyHttpHeaders(), body: sink string = "") {.raises: [], gcsafe.}
proc refuseResponse(request: Request, problem: string) {.raises: [], gcsafe.} =
  ## Fails closed: a response that cannot be encoded as asked (RFC 9110 5.1,
  ## 15) is replaced by a bare 500 that closes the connection.
  request.impl.server.log(ErrorLevel, "Refused response, answering 500: ", problem)
  request.responseHeaders = emptyHttpHeaders()
  request.respond(500, @[("Connection", "close")].HttpHeaders)
proc respondFileFd*(
  request: Request,
  statusCode: int,
  headers: sink HttpHeaders,
  fileFd: cint,
  fileOffset: int64,
  fileLength: int64
) {.raises: [], gcsafe.} =
  ## Answers with a body streamed from an already opened regular file. Takes
  ## ownership of `fileFd`: it is closed here when the request can no longer
  ## be answered, and by the reactor once the body is sent, dropped, or the
  ## transfer deadline expires.
  if not request.isRequestLive():
    closeRawFd(fileFd)
    return
  if request.impl.responseState != rsFresh:
    closeRawFd(fileFd)
    request.impl.server.log(
      ErrorLevel,
      "Ignoring respondFile() on a request that has already been answered"
    )
    return

  if request.responseHeaders.len > 0:
    mergeResponseHeaders(headers, request.responseHeaders)
  let problem = responseProblem(statusCode, headers)
  if problem.len > 0:
    closeRawFd(fileFd)
    request.refuseResponse(problem)
    return

  var respClose, hasDate: bool
  for (k, v) in headers:
    if cmpIgnoreCase(k, "Connection") == 0:
      if not respClose and valueContainsToken(v, "close"):
        respClose = true
    elif cmpIgnoreCase(k, "Date") == 0:
      hasDate = true
  let closeConnection =
    finalizeConnectionAndDate(request, headers, statusCode, respClose, hasDate)

  var encodedResponse = OutgoingBuffer()
  encodedResponse.clientSocket = request.impl.clientSocket
  encodedResponse.clientId = request.impl.clientId
  encodedResponse.requestGeneration = request.impl.requestGeneration
  encodedResponse.closeConnection = closeConnection
  encodedResponse.buffer1 = encodeResponse(statusCode, headers, "")
  encodedResponse.hasFile = fileFd >= 0
  encodedResponse.fileFd = fileFd
  encodedResponse.fileOffset = fileOffset
  encodedResponse.fileRemaining = fileLength
  if fileLength > 0 and request.impl.server != nil and
    request.impl.server.config.fileTransferTimeout > 0:
    encodedResponse.fileDeadlineAt =
      getMonoTime().ticks + int64(request.impl.server.config.fileTransferTimeout * 1e9)

  request.responseStatus = statusCode
  request.impl.responseState = rsResponded
  request.impl.server.countStatusClass(statusCode)
  request.dispatchEncoded(move encodedResponse)
type RespHeaderScan = object
  respClose, hasDate, hasContentLength, hasTransferEncoding: bool
  blocksCompression: bool ## Content-Encoding/-Length, compressed type, strong ETag.
proc isStrongEtag(v: string): bool {.inline, raises: [], gcsafe.} =
  var s = 0
  while s < v.len and v[s] in whitespace: inc s
  s < v.len and not (s + 1 < v.len and v[s] == 'W' and v[s + 1] == '/')
proc scanResponseHeaders(headers: HttpHeaders): RespHeaderScan {.raises: [], gcsafe.} =
  ## Single pass over caller-supplied response headers instead of repeated scans.
  for (k, v) in headers:
    if cmpIgnoreCase(k, "Connection") == 0:
      result.respClose = result.respClose or valueContainsToken(v, "close")
    elif cmpIgnoreCase(k, "Date") == 0:
      result.hasDate = true
    elif cmpIgnoreCase(k, "Content-Length") == 0:
      result.hasContentLength = true
      result.blocksCompression = true
    elif cmpIgnoreCase(k, "Transfer-Encoding") == 0:
      result.hasTransferEncoding = true
    elif cmpIgnoreCase(k, "Content-Encoding") == 0 or
        (cmpIgnoreCase(k, "Content-Type") == 0 and isAlreadyCompressedContentType(v)) or
        (cmpIgnoreCase(k, "ETag") == 0 and isStrongEtag(v)):
      result.blocksCompression = true
proc logRespondAfter(request: Request) {.raises: [], gcsafe.} =
  ## Logs a respond() call on a request that already left `rsFresh`.
  let msg = case request.impl.responseState
    of rsStreaming: "Ignoring respond() on a request that has already started streaming"
    of rsResponded: "Ignoring duplicate respond() on a request that has already received a non-1xx response"
    of rsUpgraded: "Ignoring respond() on a request that has already upgraded to WebSocket"
    of rsFresh: ""
  if msg.len > 0:
    request.impl.server.log(ErrorLevel, msg)
proc compressResponseBody(
  request: Request, headers: var HttpHeaders, body: var string
) {.raises: [], gcsafe.} =
  headers.ensureVaryAcceptEncoding()
  let encoding = negotiateEncoding(request.headers)
  if encoding != ceNone:
    try:
      body = compressBody(body, encoding)
      headers["Content-Encoding"] =
        if encoding == ceGzip: "gzip" else: "deflate"
    except CatchableError as e:
      request.impl.server.log(DebugLevel, "Unexpected compression error: " & e.msg)
proc markResponded(request: Request, statusCode: int) {.inline, raises: [], gcsafe.} =
  ## Records the final status; a non-upgrade 1xx leaves the request fresh.
  if statusCode < 100 or statusCode >= 200:
    request.responseStatus = statusCode
    request.impl.responseState = rsResponded
    request.impl.server.countStatusClass(statusCode)
  elif statusCode == 101:
    # 101 Switching Protocols ends the HTTP response cycle for this request
    request.responseStatus = 101
    request.impl.responseState = rsUpgraded
proc respond*(
  request: Request,
  statusCode: int,
  headers: sink HttpHeaders = emptyHttpHeaders(),
  body: sink string = ""
) {.raises: [], gcsafe.} =
  ## Sends the response for the request.
  ## A request produces at most one non-1xx response on the wire; duplicate
  ## calls after responding, streaming, or upgrading log at `ErrorLevel` and
  ## return without writing.

  if not request.isRequestLive():
    return
  if request.impl.responseState != rsFresh:
    request.logRespondAfter()
    return

  let
    isInformational = statusCode >= 100 and statusCode < 200
    isInformationalNonUpgrade = isInformational and statusCode != 101
    isBodylessStatus = isInformational or statusCode == 204 or statusCode == 304
  if isInformationalNonUpgrade and request.httpVersion == Http10:
    # RFC 9110 15.2: a server must not send a 1xx response to an HTTP/1.0 client.
    return

  if not isInformational and request.responseHeaders.len > 0:
    mergeResponseHeaders(headers, request.responseHeaders)
  # RFC 6455 4.2.2: a 101 only follows the handshake checks in upgradeToWebSocket.
  let problem = if statusCode == 101 and not request.impl.wsUpgradeAccepted:
    "101 outside upgradeToWebSocket()" else: responseProblem(statusCode, headers)
  if problem.len > 0:
    request.refuseResponse(problem)
    return

  var encodedResponse = OutgoingBuffer()
  encodedResponse.clientSocket = request.impl.clientSocket
  encodedResponse.clientId = request.impl.clientId
  encodedResponse.requestGeneration = request.impl.requestGeneration
  if isInformationalNonUpgrade:
    encodedResponse.isStreamContinuation = true

  let scan = scanResponseHeaders(headers)
  if scan.hasTransferEncoding:
    # RFC 9112 6.1: the body is sent whole, so it is framed by Content-Length only.
    headers.toBase.keepItIf(cmpIgnoreCase(it[0], "Transfer-Encoding") != 0)

  # Compress only when eligible and caller did not pin Content-Length/Encoding/strong ETag.
  let compressionThreshold = if request.impl.server != nil: request.impl.server.config.compressionThreshold else: responseCompressionThreshold
  let compress = not isBodylessStatus and compressionThreshold > 0 and
    body.len > compressionThreshold and not scan.blocksCompression
  # Date is written by the encoder unless compression adds headers after it.
  let tailDate = not compress and not scan.hasDate and statusCode >= 200 and statusCode < 500
  if not isInformational:
    encodedResponse.closeConnection = finalizeConnectionAndDate(
      request, headers, statusCode, scan.respClose, scan.hasDate or tailDate)
  if compress:
    request.compressResponseBody(headers, body)

  # Do not auto-add Content-Length on 1xx, 204, or 304 (RFC 9110 8.6 / 15.4.5).
  let contentLength = if scan.hasContentLength or isBodylessStatus: -1 else: body.len
  # RFC 9110 9.3.2 / 6.4.1: HEAD, 1xx, 204, and 304 carry no message body.
  let sendBody = request.httpMethod != "HEAD" and not isBodylessStatus
  if sendBody and body.len < 32 * 1024:
    encodedResponse.buffer1 =
      encodeResponseTail(statusCode, headers, body, tailDate, contentLength)
  else:
    encodedResponse.buffer1 =
      encodeResponseTail(statusCode, headers, "", tailDate, contentLength)
    if sendBody:
      encodedResponse.buffer2 = move body
  encodedResponse.isWebSocketUpgrade = statusCode == 101
  request.markResponded(statusCode)
  request.dispatchEncoded(move encodedResponse)
proc streamSerialFor(request: Request): uint64 {.inline, raises: [], gcsafe.} =
  if request.impl.server == nil:
    return 0
  request.impl.server.owningReactor(request.impl.reactorIdx).nextStreamSerial()
proc dispatchStreamBuffer(
  stream: ResponseStream, encoded: sink OutgoingBuffer, op: StreamOp
): bool {.inline, raises: [], gcsafe.} =
  if stream.impl.server == nil:
    return deliverResponse(stream.impl.request, encoded, stream, op)
  let reactor = stream.impl.server.owningReactor(stream.impl.reactorIdx)
  reactor.dispatchStream(stream, move encoded, op)
proc startStream*(
  request: Request,
  statusCode: int,
  headers: sink HttpHeaders = emptyHttpHeaders()
): ResponseStream {.raises: [], gcsafe.} =
  ## Begins a chunked HTTP/1.1 streaming response (such as Server-Sent Events)
  ## by queuing the status line and headers with `Transfer-Encoding: chunked`.
  ## Write chunks with `writeChunk`, end with `finish`; valid only until the
  ## handler returns (see `ResponseStream`).
  if not request.isRequestLive():
    return initResponseStream(ResponseStreamInternalObj(closed: true))
  if request.impl.responseState != rsFresh:
    request.impl.server.log(
      ErrorLevel,
      "Ignoring startStream() on a request that has already responded, started streaming, or upgraded"
    )
    return initResponseStream(ResponseStreamInternalObj(closed: true))

  # Strip caller Content-Length / Transfer-Encoding to keep chunked framing
  # RFC 9112 compliant while scanning Connection and Date in one pass.
  if request.responseHeaders.len > 0:
    mergeResponseHeaders(headers, request.responseHeaders)
  let problem = responseProblem(statusCode, headers)
  if problem.len > 0:
    request.refuseResponse(problem)
    return initResponseStream(ResponseStreamInternalObj(closed: true))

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

  let closeConnection =
    finalizeConnectionAndDate(request, cleanedHeaders, statusCode, respClose, hasDate)

  cleanedHeaders["Transfer-Encoding"] = "chunked"

  let
    isHead = request.httpMethod == "HEAD"
    serial = streamSerialFor(request)
  request.responseStatus = statusCode
  request.impl.responseState = rsStreaming
  request.impl.streamSerial = serial
  request.impl.server.countStatusClass(statusCode)

  result = initResponseStream(ResponseStreamInternalObj(
    server: request.impl.server,
    clientSocket: request.impl.clientSocket,
    clientId: request.impl.clientId,
    reactorIdx: request.impl.reactorIdx,
    serial: serial,
    requestGeneration: request.impl.requestGeneration,
    request: request,
    inlineDataEntry: request.impl.inlineDataEntry,
    inlineNeedsClose: request.impl.inlineNeedsClose,
    closeConnection: closeConnection,
    isHead: isHead,
    closed: false
  ))

  var encoded = OutgoingBuffer()
  encoded.clientSocket = request.impl.clientSocket
  encoded.clientId = request.impl.clientId
  encoded.requestGeneration = request.impl.requestGeneration
  encoded.isStreamContinuation = true
  encoded.buffer1 = encodeResponse(statusCode, cleanedHeaders, "")
  if not result.dispatchStreamBuffer(move encoded, soStart):
    result.implMut.closed = true
proc writeChunk*(
  stream: var ResponseStream,
  data: sink string
): bool {.discardable, raises: [], gcsafe.} =
  ## Encodes `data` as a single HTTP/1.1 chunk and queues it to the owning
  ## reactor. Returns `false` when the stream is closed, is `HEAD`, or the peer
  ## has disconnected.
  if stream.impl.closed or stream.impl.isHead:
    return false
  if data.len == 0:
    return stream.isStreamOpen()

  var encoded = OutgoingBuffer()
  encoded.clientSocket = stream.impl.clientSocket
  encoded.clientId = stream.impl.clientId
  encoded.requestGeneration = stream.impl.requestGeneration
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
  stream.dispatchStreamBuffer(move encoded, soChunk)
proc finish*(stream: var ResponseStream) {.raises: [], gcsafe.} =
  ## Terminates the chunked stream (idempotent), releases the in-flight request
  ## slot on the owning reactor, and closes or resumes keep-alive as negotiated.
  if stream.impl.closed:
    return
  stream.implMut.closed = true
  let portOnly = stream.impl.server == nil and
    stream.impl.request != nil and
    stream.impl.request.impl.deliverResponse != nil
  if not portOnly and
      (stream.impl.server == nil or not isStreamRegistered(stream)):
    # Already terminated (handler returned, connection died, byte cap): the
    # Request is pooled memory that may serve another request; do not touch it.
    return
  if stream.impl.request != nil:
    stream.impl.request.impl.responseState = rsResponded

  var encoded = OutgoingBuffer()
  encoded.clientSocket = stream.impl.clientSocket
  encoded.clientId = stream.impl.clientId
  encoded.requestGeneration = stream.impl.requestGeneration
  encoded.closeConnection = stream.impl.closeConnection
  if not stream.impl.isHead:
    encoded.buffer1 = "0\r\n\r\n"
  discard stream.dispatchStreamBuffer(move encoded, soFinish)
proc rejectHttp*(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  statusCode: int
) {.raises: [], gcsafe.} =
  ## Answers with statusCode and a `Connection: close`, for a request
  ## rejected before or instead of reaching a handler (400/413/503). Further
  ## bytes on the connection are discarded; the select loop closes the
  ## connection once the response has been sent.
  var headers: HttpHeaders
  headers["Content-Length"] = "0"
  headers["Connection"] = "close"
  # RFC 9110 6.6.1: the response carries Date too, so a rejected request is
  # answered by a cacheable-looking message rather than a bare line.
  headers["Date"] = httpDate()
  if statusCode == 503 and reactor.server.config.overloadRetryAfter > 0:
    # Every 503 in the overload table says how long to wait.
    headers["Retry-After"] = $reactor.server.config.overloadRetryAfter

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

  reactor.server.countStatusClass(statusCode)
  reactor.enqueueResponse(move encodedResponse)
proc selectedSubprotocol(request: Request): string {.raises: [BadRequestError], gcsafe.} =
  ## The handler's subprotocol; RFC 6455 4.2.2 step 4 requires one the client offered.
  result = request.responseHeaders["Sec-WebSocket-Protocol"]
  if result.len > 0 and (',' in result or
      not request.headers.headerContainsToken("Sec-WebSocket-Protocol", result)):
    raise newException(BadRequestError, "Invalid request to upgrade, subprotocol not offered by the client")
proc upgradeToWebSocket*(
  request: Request
): WebSocket {.raises: [QummyError], gcsafe.} =
  ## Upgrades the request to a WebSocket connection. You can immediately start
  ## calling send(). Later events for it go to the websocketHandler given to
  ## `newServer`, starting with onOpen (none if the client disconnects first).
  ## To select a subprotocol, set `request.responseHeaders["Sec-WebSocket-Protocol"]`
  ## to one token the client offered in its `Sec-WebSocket-Protocol` header
  ## before calling this; the 101 echoes it. A token the client did not offer
  ## raises `BadRequestError` (answered 400). Unset, the 101 names none.
  if not request.isRequestLive() or request.impl.server == nil:
    raise newException(QummyError, "Cannot upgrade a request after its handler has returned")
  if request.impl.responseState != rsFresh:
    request.impl.server.log(ErrorLevel,
      "Ignoring upgradeToWebSocket() on a request that has already responded, started streaming, or upgraded")
    raise newException(QummyError,
      "Cannot upgrade a request that has already responded, started streaming, or upgraded")

  if request.httpMethod != "GET":
    raise newException(BadRequestError, "Invalid request to upgrade, method must be GET")
  if request.httpVersion != Http11:
    raise newException(BadRequestError, "Invalid request to upgrade, HTTP/1.1 is required")
  if not request.headers.headerContainsToken("Connection", "Upgrade"):
    raise newException(BadRequestError, "Invalid request to upgrade, missing 'Connection: upgrade' header")
  if not request.headers.headerContainsToken("Upgrade", "websocket"):
    raise newException(BadRequestError, "Invalid request to upgrade, missing 'Upgrade: websocket' header")

  let websocketKey = request.headers["Sec-WebSocket-Key"]
  if websocketKey.len != 24:
    raise newException(BadRequestError, "Invalid request to upgrade, invalid Sec-WebSocket-Key header")
  var decodedKey: string
  try:
    decodedKey = base64.decode(websocketKey)
  except ValueError:
    raise newException(BadRequestError, "Invalid request to upgrade, invalid Sec-WebSocket-Key header")
  if decodedKey.len != 16:
    raise newException(BadRequestError, "Invalid request to upgrade, Sec-WebSocket-Key must decode to 16 bytes")

  let websocketVersion = request.headers["Sec-WebSocket-Version"]
  if websocketVersion != "13":
    raise newException(WebSocketVersionError, "Unsupported Sec-WebSocket-Version: " & websocketVersion)
  let subprotocol = request.selectedSubprotocol()

  result = initWebSocket(WebSocketInternalObj(
    server: request.impl.server,
    clientSocket: request.impl.clientSocket,
    clientId: request.impl.clientId,
    reactorIdx: request.impl.reactorIdx
  ))

  # Track the connection by identity from this moment: the handler may call
  # `send()` before the 101 has even gone out, so the entry cannot wait for the
  # select loop to process the upgrade response. Teardown removes it.
  let reactor = request.impl.server.owningReactor(request.impl.reactorIdx)
  withLock reactor.sendQueueLock:
    reactor.activeWebSockets.incl(result)
    reactor.activeWebSocketsLen.store(reactor.activeWebSockets.len, moRelease)

  let hash = sha1(websocketKey & "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
  var headers: HttpHeaders
  headers["Connection"] = "Upgrade"
  headers["Upgrade"] = "websocket"
  headers["Sec-WebSocket-Accept"] = base64.encode(hash)
  if subprotocol.len > 0: headers["Sec-WebSocket-Protocol"] = subprotocol

  request.impl.wsUpgradeAccepted = true
  request.respond(101, headers)
proc syscallLen*(remaining: int): cint {.inline, raises: [], gcsafe.} =
  ## One send/recv syscall length, clamped to `cint.high`: the conversion
  ## wraps negative past 2 GiB, so a larger buffer must go out in steps.
  cint min(remaining, int cint.high)
when defined(posix) and not defined(nimdoc):
  const maxBatchIovecs = 64
    # shortcut: at most 64 iovecs per sendmsg, raise maxBatchIovecs if one parse pass can queue more than 32 two-part responses.
proc noteSendProgress(
  reactor: Reactor, dataEntry: DataEntry, bytes: int
) {.inline, raises: [], gcsafe.} =
  if bytes > 0:
    if reactor != nil: # Select-loop only: the reactor's IO thread owns the slot
      reactor.counters.bytesWritten.bumpOwned(bytes)
    let now = reactor.loopNow()
    dataEntry.lastActivityAt = now
    dataEntry.lastWriteAt = now
proc sendOutcome(bytesSent: int): SendResult {.inline, raises: [].} =
  if bytesSent > 0: return srSent
  if bytesSent == 0: return srError
  let err = osLastError()
  when defined(windows):
    if err.cint == WSAEWOULDBLOCK: return srWouldBlock
  elif defined(posix):
    if err.cint == EAGAIN or err.cint == EWOULDBLOCK or err.cint == EINTR:
      return srWouldBlock
  srError
proc trySendHead*(
  reactor: Reactor, clientSocket: SocketHandle, dataEntry: DataEntry
): SendResult {.inline, raises: [], gcsafe.} =
  ## Sends from the head outgoing buffer without blocking, advancing its
  ## `bytesSent` by exactly what the kernel accepted. Distinguishes progress
  ## (`srSent`), transient backpressure (`srWouldBlock`), and fatal errors
  ## (`srError`) so the Write path retries and dead sockets close at once.
  let outgoingBuffer = addr dataEntry.outgoingBuffers.peekFirst()
  # The file body is only reached once both in-memory buffers are on the wire,
  # so a header that spans several sends never interleaves with file bytes.
  if outgoingBuffer.hasFile and
    outgoingBuffer.bytesSent ==
      outgoingBuffer.buffer1.len + outgoingBuffer.buffer2.len:
    var fileBytesSent = 0
    let fileResult = outgoingBuffer.trySendFile(clientSocket, fileBytesSent)
    noteSendProgress(reactor, dataEntry, fileBytesSent)
    return fileResult
  let sendFlags =
    when defined(posix) and not defined(nimdoc):
      when declared(MSG_NOSIGNAL): MSG_NOSIGNAL else: 0'i32
    else:
      0'i32
  var
    bytesSent: int
    usedScatter = false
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
        bytesSent = sendmsg(clientSocket, msg.addr, sendFlags)
        usedScatter = true
    if not usedScatter:
      bytesSent = clientSocket.send(
        outgoingBuffer.buffer1[outgoingBuffer.bytesSent].addr,
        syscallLen(outgoingBuffer.buffer1.len - outgoingBuffer.bytesSent),
        sendFlags
      ).int
  else:
    let buffer2Pos = outgoingBuffer.bytesSent - outgoingBuffer.buffer1.len
    bytesSent = clientSocket.send(
      outgoingBuffer.buffer2[buffer2Pos].addr,
      syscallLen(outgoingBuffer.buffer2.len - buffer2Pos),
      sendFlags
    ).int
  if bytesSent > 0:
    outgoingBuffer.bytesSent += bytesSent
    noteSendProgress(reactor, dataEntry, bytesSent)
  sendOutcome(bytesSent)
when defined(posix) and not defined(nimdoc):
  proc addBatchSeg(
    iov: var array[maxBatchIovecs, IOVec], count: var int, total: var int,
    data: string, pos: int
  ): bool {.inline, raises: [], gcsafe.} =
    let remaining = data.len - pos
    if remaining <= 0: return true
    if count >= maxBatchIovecs: return false
    let n = min(remaining, cint.high.int - total)
    if n <= 0: return false
    iov[count].iov_base = data[pos].addr
    iov[count].iov_len = n.csize_t
    inc count
    total += n
    n == remaining

  proc buildBatchIov(
    dataEntry: DataEntry, iov: var array[maxBatchIovecs, IOVec]
  ): int {.inline, raises: [], gcsafe.} =
    ## Fills `iov` with remaining in-memory segments from the head outward,
    ## stopping at `maxBatchIovecs`, the 2 GiB syscall cap, or a file body.
    var total = 0
    for buf in dataEntry.outgoingBuffers.mitems:
      let
        b1Pos = min(buf.bytesSent, buf.buffer1.len)
        b2Pos = max(buf.bytesSent - buf.buffer1.len, 0)
      if not addBatchSeg(iov, result, total, buf.buffer1, b1Pos): break
      if not addBatchSeg(iov, result, total, buf.buffer2, b2Pos): break
      if (buf.hasFile and buf.fileRemaining > 0) or result >= maxBatchIovecs: break

  proc advanceBatchSent(dataEntry: DataEntry, bytesSent: int) {.inline, raises: [].} =
    ## Charges one short write across the buffers in the order they were sent.
    var remaining = bytesSent
    for buf in dataEntry.outgoingBuffers.mitems:
      let available = buf.buffer1.len + buf.buffer2.len - buf.bytesSent
      if available > 0:
        let take = min(available, remaining)
        buf.bytesSent += take
        remaining -= take
      if remaining <= 0 or (buf.hasFile and buf.fileRemaining > 0): break
proc trySendBatch*(
  reactor: Reactor, clientSocket: SocketHandle, dataEntry: DataEntry
): SendResult {.inline, raises: [], gcsafe.} =
  ## Sends the queued outgoing buffers from the head through as many following
  ## in-memory buffers as one scatter-gather call accepts, so the responses of
  ## one parse pass leave together. A short write advances each buffer by the
  ## bytes the kernel took; EAGAIN leaves every buffer untouched.
  when not defined(posix) or defined(nimdoc):
    return trySendHead(reactor, clientSocket, dataEntry)
  else:
    let head = addr dataEntry.outgoingBuffers.peekFirst()
    if head.hasFile and head.bytesSent == head.buffer1.len + head.buffer2.len:
      return trySendHead(reactor, clientSocket, dataEntry)
    var iov: array[maxBatchIovecs, IOVec]
    let iovCount = buildBatchIov(dataEntry, iov)
    if iovCount == 0: return srError
    let sendFlags = when declared(MSG_NOSIGNAL): MSG_NOSIGNAL else: 0'i32
    var msg: Tmsghdr
    msg.msg_iov = iov[0].addr
    msg.msg_iovlen = when defined(linux): iovCount.csize_t else: iovCount.cint
    let bytesSent = sendmsg(clientSocket, msg.addr, sendFlags)
    if bytesSent <= 0: return sendOutcome(bytesSent)
    advanceBatchSent(dataEntry, bytesSent)
    noteSendProgress(reactor, dataEntry, bytesSent)
    srSent

