## Internal HTTP/1.1 connection parser, request materialization, and receive
## dispatch.

import common, http_parse, internal, response_io, server_types, stream_registry,
  workers, std/nativesockets, webby/[httpheaders, urls]

from std/strutils import find, cmpIgnoreCase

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


proc parseRequestLine(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  lineStart, lineLen: int,
  status: var ParseResult
): bool {.inline, raises: [], gcsafe.} =
  let server = reactor.server
  # RFC 9112 3: do not trim leading or trailing whitespace on the
  # request-line; trimming creates parser differentials with proxies.
  if lineLen == 0 or dataEntry.recvBuf[lineStart] in whitespace or
    dataEntry.recvBuf[lineStart + lineLen - 1] in whitespace:
    server.log(DebugLevel, "Dropped connection, invalid request line whitespace")
    reactor.rejectHttp(clientSocket, dataEntry, 400)
    status = prRejected
    return false
  let space1 = dataEntry.recvBuf.find(' ', lineStart, lineStart + lineLen - 1)
  if space1 <= lineStart:
    status = prClose
    return false
  # RFC 9110 9.1: method = token = 1*tchar.
  for i in lineStart ..< space1:
    if dataEntry.recvBuf[i] notin tchar:
      server.log(DebugLevel, "Dropped connection, invalid request method")
      reactor.rejectHttp(clientSocket, dataEntry, 400)
      status = prRejected
      return false
  dataEntry.requestState.httpMethod = dataEntry.recvBuf[lineStart ..< space1]
  let
    remainingLen = lineLen - (space1 + 1 - lineStart)
    space2 = dataEntry.recvBuf.find(
      ' ',
      space1 + 1,
      space1 + 1 + remainingLen - 1
    )
  if space2 == -1:
    status = prClose
    return false
  if space2 <= space1 + 1:
    server.log(DebugLevel, "Dropped connection, empty request target")
    reactor.rejectHttp(clientSocket, dataEntry, 400)
    status = prRejected
    return false
  let uriLen = space2 - (space1 + 1)
  var simplePath =
    dataEntry.recvBuf[space1 + 1] == '/' and
    (uriLen == 1 or dataEntry.recvBuf[space1 + 2] != '/')
  for i in space1 + 1 ..< space2:
    let c = dataEntry.recvBuf[i]
    if c < ' ' or c == '\x7F':
      server.log(DebugLevel, "Dropped connection, control character in request URI")
      reactor.rejectHttp(clientSocket, dataEntry, 400)
      status = prRejected
      return false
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
      status = prClose
      return false
  if dataEntry.recvBuf.find(' ', space2 + 1, lineStart + lineLen - 1) != -1:
    status = prClose
    return false
  let httpVersionLen = lineLen - (space2 + 1 - lineStart)
  if httpVersionLen != 8:
    status = prClose
    return false
  template version: untyped = dataEntry.recvBuf.toOpenArray(space2 + 1, space2 + 8)
  if version == http11:
    dataEntry.requestState.httpVersion = Http11
  elif version == http10:
    dataEntry.requestState.httpVersion = Http10
  else:
    status = prClose
    return false
  true

proc parseHeaderField(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  rawStart, rawLen: int,
  status: var ParseResult
): bool {.inline, raises: [], gcsafe.} =
  let server = reactor.server
  let lineStart = rawStart
  var lineLen = rawLen
  if lineLen > 0 and dataEntry.recvBuf[lineStart] in whitespace:
    # RFC 9112 5.2: obs-fold is obsolete, and a server must either reject
    # the message or replace the fold with SP. A parser that trims instead
    # invents a field of its own, which is neither.
    server.log(DebugLevel, "Dropped connection, obs-fold in headers")
    reactor.rejectHttp(clientSocket, dataEntry, 400)
    status = prRejected
    return false
  while lineLen > 0 and dataEntry.recvBuf[lineStart + lineLen - 1] in whitespace:
    dec lineLen

  let splitAt = dataEntry.recvBuf.find(':', lineStart, lineStart + lineLen - 1)
  if splitAt == -1:
    # RFC 9112 5.1: every field line requires a colon separating
    # field-name and field-value. Accepting colon-less lines bypassed
    # both field-name and CTL/bare-LF validation.
    server.log(DebugLevel, "Dropped connection, header line missing colon")
    reactor.rejectHttp(clientSocket, dataEntry, 400)
    status = prRejected
    return false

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
    reactor.rejectHttp(clientSocket, dataEntry, 400)
    status = prRejected
    return false

  var
    rightStart = splitAt + 1
    rightLen = lineStart + lineLen - rightStart

  while rightLen > 0 and dataEntry.recvBuf[rightStart] in whitespace:
    inc rightStart
    dec rightLen
  while rightLen > 0 and dataEntry.recvBuf[rightStart + rightLen - 1] in whitespace:
    dec rightLen

  # RFC 9112 5.5: a field value carries no control character, and a bare
  # CR or LF in one is followed by whatever the client puts next.
  for i in rightStart ..< rightStart + rightLen:
    if (dataEntry.recvBuf[i] < ' ' and dataEntry.recvBuf[i] != '\t') or
      dataEntry.recvBuf[i] == '\x7F':
      server.log(
        DebugLevel,
        "Dropped connection, control character in header value"
      )
      reactor.rejectHttp(clientSocket, dataEntry, 400)
      status = prRejected
      return false

  dataEntry.requestState.headers.add((
    dataEntry.recvBuf[lineStart ..< splitAt],
    dataEntry.recvBuf[rightStart ..< rightStart + rightLen]
  ))
  true

type HeaderScan = object
  ## What the header step has seen so far across one request's fields.
  foundContentLength, foundTransferEncoding: bool
  foundExpect, unknownExpect: bool
  hostCount: int
  hostValue: string

proc parseContentLength(v: string): int {.raises: [].} =
  ## RFC 9110 8.6: Content-Length is 1*DIGIT (non-negative, leading zeros
  ## legal). Returns the value, or -1 when `v` is not one.
  if v.len == 0 or v[0] == '-':
    return -1
  var clStart = 0
  while clStart < v.len - 1 and v[clStart] == '0':
    inc clStart
  if v[clStart] notin {'0'..'9'}:
    return -1
  try:
    strictParseInt(v.toOpenArray(clStart, v.len - 1))
  except ValueError:
    # strictParseInt raises ValueError only; a Defect here is our bug and
    # must surface rather than be answered with a closed connection.
    -1

proc applyHeader(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  scan: var HeaderScan,
  k, v: string,
  status: var ParseResult
): bool {.inline, raises: [], gcsafe.} =
  ## Applies one field to `scan` and the request state. False ends the
  ## request with `status` set.
  let server = reactor.server
  if cmpIgnoreCase(k, "Host") == 0:
    inc scan.hostCount
    scan.hostValue = v
  elif cmpIgnoreCase(k, "Content-Length") == 0:
    if scan.foundContentLength:
      status = prClose
      return false
    scan.foundContentLength = true
    let contentLength = parseContentLength(v)
    if contentLength < 0:
      status = prClose
      return false
    dataEntry.requestState.contentLength = contentLength
  elif cmpIgnoreCase(k, "Transfer-Encoding") == 0:
    if dataEntry.requestState.httpVersion == Http10:
      # RFC 9112 6.1: HTTP/1.0 does not define Transfer-Encoding.
      server.log(
        DebugLevel,
        "Dropped connection, Transfer-Encoding on HTTP/1.0"
      )
      reactor.rejectHttp(clientSocket, dataEntry, 400)
      status = prRejected
      return false
    if scan.foundTransferEncoding:
      status = prClose
      return false
    scan.foundTransferEncoding = true
    if not transferEncodingIsChunkedOnly(v):
      # RFC 9112 6.1: reading a coding we do not decode as identity framing
      # is what lets the bytes behind the body be served as a second request.
      server.log(
        DebugLevel,
        "Dropped connection, unsupported Transfer-Encoding: ", v
      )
      reactor.rejectHttp(clientSocket, dataEntry, 400)
      status = prRejected
      return false
    dataEntry.requestState.chunked = true
  elif cmpIgnoreCase(k, "Connection") == 0:
    if valueContainsToken(v, "close"):
      dataEntry.requestState.reqClose = true
    elif valueContainsToken(v, "keep-alive"):
      dataEntry.requestState.reqKeepAlive = true
  elif cmpIgnoreCase(k, "Expect") == 0:
    scan.foundExpect = true
    if cmpIgnoreCase(v, "100-continue") != 0:
      scan.unknownExpect = true
  true

proc checkHost(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  scan: HeaderScan,
  status: var ParseResult
): bool {.inline, raises: [], gcsafe.} =
  ## Host count, Host syntax, then the absolute-form authority, in that
  ## order. False ends the request with `status` set.
  let server = reactor.server
  if scan.hostCount > 1 or
    (dataEntry.requestState.httpVersion == Http11 and scan.hostCount == 0):
    # RFC 9112 3.2: HTTP/1.1 requires exactly one Host; duplicate Host is
    # rejected on HTTP/1.0 as well.
    server.log(DebugLevel, "Dropped connection, Host count is ", $scan.hostCount)
    reactor.rejectHttp(clientSocket, dataEntry, 400)
    status = prRejected
    return false

  if scan.hostCount == 1 and not validHost(scan.hostValue):
    # RFC 9112 3.2: Host is uri-host[:port] (RFC 3986 3.2.2). An empty value
    # is a legal empty reg-name to RFC 9110 4.2.3, but there is nothing to
    # route on, so it is refused here on purpose.
    server.log(DebugLevel, "Dropped connection, malformed Host: ", scan.hostValue)
    reactor.rejectHttp(clientSocket, dataEntry, 400)
    status = prRejected
    return false

  var authorityStart, authorityStop: int
  if targetAuthority(dataEntry.requestState.uri, authorityStart, authorityStop):
    # RFC 9112 3.2.2: for an absolute-form target the server MUST ignore Host
    # and use the target's authority, so Host readers see the routed host.
    let authority =
      dataEntry.requestState.uri[authorityStart ..< authorityStop]
    if not validHost(authority):
      server.log(DebugLevel, "Dropped connection, malformed target authority")
      reactor.rejectHttp(clientSocket, dataEntry, 400)
      status = prRejected
      return false
    dataEntry.requestState.headers["Host"] = authority
  true

proc parseHeaders(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  status: var ParseResult
): bool {.inline, raises: [], gcsafe.} =
  let server = reactor.server
  let last = min(dataEntry.bytesReceived, server.config.maxHeadersLen) - 1 # Inclusive
  let headersEnd = findHeaderEnd(
    dataEntry.recvBuf, dataEntry.requestState.headerScanFrom, last
  )
  if headersEnd < 0:
    # Every start up to last - 3 is ruled out; resume past them next recv.
    dataEntry.requestState.headerScanFrom = max(0, last - 2)
    if dataEntry.bytesReceived > server.config.maxHeadersLen:
      server.log(DebugLevel, "Dropped connection, headers too long")
      status = prClose
      return false
    status = prWaitForData
    return false

  if headersEnd == 0:
    status = prClose # Empty request line, close the connection
    return false

  # Parse the header lines in place, avoiding excess allocations. Eight slots
  # skip the 4 -> 8 regrowth a default seq takes for a typical client.
  dataEntry.requestState.headers = newSeqOfCap[(string, string)](8).HttpHeaders
  var lineNum, lineStart: int
  while lineStart < headersEnd:
    var lineEnd = findCrLf(dataEntry.recvBuf, lineStart, headersEnd)
    if lineEnd == -1:
      lineEnd = headersEnd
    let lineLen = lineEnd - lineStart
    if lineNum == 0:
      if not reactor.parseRequestLine(
        clientSocket, dataEntry, lineStart, lineLen, status
      ):
        return false
    else:
      if not reactor.parseHeaderField(
        clientSocket, dataEntry, lineStart, lineLen, status
      ):
        return false
    lineStart = lineEnd + 2
    inc lineNum

  var scan: HeaderScan
  for (k, v) in dataEntry.requestState.headers:
    if not reactor.applyHeader(clientSocket, dataEntry, scan, k, v, status):
      return false

  if scan.foundContentLength and scan.foundTransferEncoding:
    status = prClose
    return false

  if not reactor.checkHost(clientSocket, dataEntry, scan, status):
    return false

  if scan.unknownExpect:
    server.log(DebugLevel, "Rejected connection, unsupported Expect header")
    reactor.rejectHttp(clientSocket, dataEntry, 417)
    status = prRejected
    return false

  if dataEntry.requestState.contentLength > server.config.maxBodyLen:
    server.log(DebugLevel, "Rejected connection, body too long")
    reactor.rejectHttp(clientSocket, dataEntry, 413)
    status = prRejected
    return false

  # Remove the headers from the receive buffer so we can move a full body
  # directly instead of copying it.
  dataEntry.consumeRecvBuf(headersEnd + 4)

  # RFC 9110 10.1.1: send 100 Continue on HTTP/1.1 when body bytes are still
  # awaited after header validation succeeds.
  if scan.foundExpect and dataEntry.requestState.httpVersion == Http11 and
    ((dataEntry.requestState.chunked and dataEntry.bytesReceived == 0) or
      (not dataEntry.requestState.chunked and
        dataEntry.requestState.contentLength > 0 and
        dataEntry.bytesReceived < dataEntry.requestState.contentLength)):
    var cont = OutgoingBuffer()
    cont.clientSocket = clientSocket
    cont.clientId = dataEntry.clientId
    cont.isStreamContinuation = true
    cont.buffer1 = "HTTP/1.1 100 Continue\r\n\r\n"
    reactor.enqueueResponse(move cont)

  dataEntry.requestState.headersParsed = true
  dataEntry.phaseStartedAt = reactor.loopNow()
  true

type ChunkStep = enum
  csLoop ## Re-enter the chunk loop
  csData ## A chunk-size line was parsed; copy the chunk-data
  csDone ## Return `outcome` to the caller

proc consumeTrailerLine(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  parsedRequest: var Request,
  outcome: var ParseResult
): ChunkStep {.inline, raises: [], gcsafe.} =
  # The trailer-section after the last-chunk is zero or more field lines
  # ended by an empty line, which ends the request body (RFC 9112 7.1.1).
  # The cumulative trailer section is bounded by `maxHeadersLen` so a
  # peer cannot stream trailer lines indefinitely on one request.
  let server = reactor.server
  result = csDone
  let remainingBudget =
    server.config.maxHeadersLen - dataEntry.requestState.trailerBytes
  if remainingBudget < 2:
    server.log(DebugLevel, "Dropped connection, trailer too long")
    outcome = prClose
    return
  if dataEntry.bytesReceived < 2:
    outcome = prWaitForData
    return
  let trailerLineEnd = findCrLf(
    dataEntry.recvBuf,
    0,
    min(dataEntry.bytesReceived, remainingBudget) - 1
  )
  if trailerLineEnd < 0:
    if dataEntry.bytesReceived >= remainingBudget:
      server.log(DebugLevel, "Dropped connection, trailer too long")
      outcome = prClose
      return
    outcome = prWaitForData
    return

  if trailerLineEnd > 0:
    let colon = dataEntry.recvBuf.find(':', 0, trailerLineEnd - 1)
    if colon <= 0:
      server.log(DebugLevel, "Dropped connection, invalid trailer field line")
      outcome = prClose
      return
    for i in 0 ..< colon:
      if dataEntry.recvBuf[i] notin tchar:
        server.log(DebugLevel, "Dropped connection, invalid trailer field name")
        outcome = prClose
        return
    for i in colon + 1 ..< trailerLineEnd:
      let c = dataEntry.recvBuf[i]
      if (c < ' ' and c != '\t') or c == '\x7F':
        server.log(
          DebugLevel,
          "Dropped connection, control character in trailer"
        )
        outcome = prClose
        return

  let consumed = trailerLineEnd + 2
  dataEntry.consumeRecvBuf(consumed)
  dataEntry.requestState.trailerBytes += consumed

  if trailerLineEnd == 0:
    parsedRequest = reactor.popRequest(clientSocket, dataEntry)
    outcome = prDispatched
    return
  result = csLoop

proc parseChunkSizeLine(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  chunkLen, chunkStart: var int,
  outcome: var ParseResult
): ChunkStep {.inline, raises: [], gcsafe.} =
  let server = reactor.server
  result = csDone
  if dataEntry.bytesReceived < 3:
    outcome = prWaitForData
    return

  # Look for the end of the chunk-size line. A chunk extension may follow
  # the size, separated by ';', and is skipped (RFC 9112 7.1.1).
  let chunkLenEnd = findCrLf(
    dataEntry.recvBuf,
    0,
    min(dataEntry.bytesReceived - 1, server.config.maxHeadersLen)
  )
  if chunkLenEnd < 0:
    if dataEntry.bytesReceived > server.config.maxHeadersLen:
      server.log(DebugLevel, "Dropped connection, chunk size line too long")
      outcome = prClose
      return
    outcome = prWaitForData
    return

  let semiIdx = dataEntry.recvBuf.find(';', 0, chunkLenEnd - 1)
  var sizeEnd: int
  if semiIdx >= 0:
    for i in semiIdx ..< chunkLenEnd:
      let c = dataEntry.recvBuf[i]
      if (c < ' ' and c != '\t') or c == '\x7F':
        server.log(
          DebugLevel,
          "Dropped connection, control character in chunk extension"
        )
        outcome = prClose
        return
    sizeEnd = semiIdx
    # RFC 9112 7.1.1: chunk-ext allows BWS (SP / HTAB) strictly before `;`.
    while sizeEnd > 0 and dataEntry.recvBuf[sizeEnd - 1] in whitespace:
      dec sizeEnd
  else:
    sizeEnd = chunkLenEnd
  if sizeEnd == 0:
    # No chunk size before the extension, close the connection
    outcome = prClose
    return

  # Leading zeros are legal in chunk-size (RFC 9112 7.1: 1*HEXDIG)
  var sizeStart = 0
  while sizeStart < sizeEnd - 1 and dataEntry.recvBuf[sizeStart] == '0':
    inc sizeStart

  try:
    chunkLen =
      strictParseHex(dataEntry.recvBuf.toOpenArray(sizeStart, sizeEnd - 1))
  except ValueError:
    # strictParseHex raises ValueError only; see the Content-Length case.
    outcome = prClose
    return

  if dataEntry.requestState.contentLength > server.config.maxBodyLen or
    chunkLen > server.config.maxBodyLen - dataEntry.requestState.contentLength:
    server.log(DebugLevel, "Rejected connection, body too long")
    reactor.rejectHttp(clientSocket, dataEntry, 413)
    outcome = prRejected
    return

  chunkStart = chunkLenEnd + 2
  if chunkLen == 0: # A chunk of len 0 marks the end of the request body
    # Only the chunk-size line is consumed: the trailer-section follows
    dataEntry.consumeRecvBuf(chunkStart)
    dataEntry.requestState.inTrailer = true
    return csLoop
  result = csData

proc parseChunkedBody(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  parsedRequest: var Request
): ParseResult {.inline, raises: [], gcsafe.} =
  let server = reactor.server
  while true:
    var outcome: ParseResult
    if dataEntry.requestState.inTrailer:
      if reactor.consumeTrailerLine(
        clientSocket, dataEntry, parsedRequest, outcome
      ) == csDone:
        return outcome
      continue

    var chunkLen, chunkStart: int
    case reactor.parseChunkSizeLine(
      clientSocket, dataEntry, chunkLen, chunkStart, outcome
    )
    of csDone: return outcome
    of csLoop: continue
    of csData: discard

    if dataEntry.bytesReceived - chunkStart < 2 or
      chunkLen > dataEntry.bytesReceived - chunkStart - 2:
      return prWaitForData

    # RFC 9112 7.1: every chunk-data is terminated by CRLF. Skipping that
    # check lets a malformed delimiter desynchronise framing with a front-end.
    if dataEntry.recvBuf[chunkStart + chunkLen] != '\r' or
      dataEntry.recvBuf[chunkStart + chunkLen + 1] != '\n':
      server.log(DebugLevel, "Dropped connection, missing CRLF after chunk")
      return prClose

    let newContentLength = dataEntry.requestState.contentLength + chunkLen
    dataEntry.requestState.body.growCapped(dataEntry.requestState.contentLength,
      newContentLength, server.config.maxBodyLen)

    copyMem(
      dataEntry.requestState.body[dataEntry.requestState.contentLength].addr,
      dataEntry.recvBuf[chunkStart].addr,
      chunkLen
    )
    dataEntry.requestState.contentLength += chunkLen

    dataEntry.consumeRecvBuf(chunkStart + chunkLen + 2)

proc parseFixedBody(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  parsedRequest: var Request
): ParseResult {.inline, raises: [], gcsafe.} =
  if dataEntry.bytesReceived < dataEntry.requestState.contentLength:
    return prWaitForData

  if dataEntry.requestState.contentLength > 0:
    # If the receive buffer only has the body in it, just move it and leave
    # recvBuf empty until the next Read acquires one from the pool.
    if dataEntry.requestState.contentLength == dataEntry.bytesReceived:
      dataEntry.requestState.body = move dataEntry.recvBuf
      dataEntry.bytesReceived = 0
    else:
      dataEntry.requestState.body.setLen(dataEntry.requestState.contentLength)
      copyMem(
        dataEntry.requestState.body[0].addr,
        dataEntry.recvBuf[0].addr,
        dataEntry.requestState.contentLength
      )
      let bytesRemaining =
        dataEntry.bytesReceived - dataEntry.requestState.contentLength
      moveMem( # overlap-shift-guard
        dataEntry.recvBuf[0].addr,
        dataEntry.recvBuf[dataEntry.requestState.contentLength].addr,
        bytesRemaining
      )
      dataEntry.bytesReceived = bytesRemaining
      # Shrink oversized recvBuf back to initial size when only a small
      # remainder stays buffered.
      if dataEntry.recvBuf.len > recvBufReclaimThreshold and
        bytesRemaining <= initialRecvBufLen:
        var fresh = reactor.acquireRecvBuf()
        copyMem(fresh[0].addr, dataEntry.recvBuf[0].addr, bytesRemaining)
        dataEntry.recvBuf = move fresh

  parsedRequest = reactor.popRequest(clientSocket, dataEntry)
  prDispatched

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

  if not dataEntry.requestState.headersParsed:
    var headerStatus: ParseResult
    if not reactor.parseHeaders(clientSocket, dataEntry, headerStatus):
      return headerStatus

  if dataEntry.requestState.chunked:
    reactor.parseChunkedBody(clientSocket, dataEntry, parsedRequest)
  else:
    reactor.parseFixedBody(clientSocket, dataEntry, parsedRequest)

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

