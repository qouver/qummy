## Pure HTTP/1.1 request parsing: parser state plus input bytes give a verdict.
## No Reactor, Server, socket, logging, or I/O lives here.

import common, http_parse, internal, log_escape, server_types,
  webby/[httpheaders, urls]
from std/strutils import find, cmpIgnoreCase

type
  ParseVerdictKind* = enum
    pvNeedMoreData
    pvComplete
    pvReject

  ParseVerdict* = object
    kind*: ParseVerdictKind
    status*: int        ## HTTP status for a reject; 0 closes without a response
    reason*: string     ## log message for a reject; "" logs nothing
    consumed*: int      ## bytes taken from the front of the input buffer
    sendContinue*: bool ## head accepted: send 100 Continue before the body
    bodyStart*: int     ## fixed body complete: input offset of the body bytes
    bodyLen*: int       ## fixed body complete: body byte count

proc needMore(consumed = 0): ParseVerdict {.inline.} =
  ParseVerdict(kind: pvNeedMoreData, consumed: consumed)

proc done(consumed = 0, sendContinue = false): ParseVerdict {.inline.} =
  ParseVerdict(
    kind: pvComplete, consumed: consumed, sendContinue: sendContinue
  )

proc closeReason(reason = "", consumed = 0): ParseVerdict {.inline.} =
  ParseVerdict(kind: pvReject, status: 0, reason: reason, consumed: consumed)

proc rejectWith(
  status: int, reason = "", consumed = 0
): ParseVerdict {.inline.} =
  ParseVerdict(
    kind: pvReject, status: status, reason: reason, consumed: consumed
  )

proc parseContentLength(v: string): int {.raises: [], gcsafe.} =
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

proc parseRequestVersion(
  buf: string, lineStart, lineLen, space2: int,
  state: var IncomingRequestState
): ParseVerdict {.raises: [], gcsafe.} =
  if buf.find(' ', space2 + 1, lineStart + lineLen - 1) != -1:
    return closeReason()
  let httpVersionLen = lineLen - (space2 + 1 - lineStart)
  if httpVersionLen != 8:
    return closeReason()
  template version: untyped = buf.toOpenArray(space2 + 1, space2 + 8)
  if version == http11:
    state.httpVersion = Http11
  elif version == http10:
    state.httpVersion = Http10
  else:
    return closeReason()
  done()

proc parseRequestTarget(
  buf: string, lineStart, lineLen, space1: int,
  state: var IncomingRequestState
): ParseVerdict {.raises: [], gcsafe.} =
  let space2 = buf.find(' ', space1 + 1, lineStart + lineLen - 1)
  if space2 == -1:
    return closeReason()
  if space2 <= space1 + 1:
    return rejectWith(400, "Dropped connection, empty request target")
  let uriLen = space2 - (space1 + 1)
  var simplePath =
    buf[space1 + 1] == '/' and
    (uriLen == 1 or buf[space1 + 2] != '/')
  for i in space1 + 1 ..< space2:
    let c = buf[i]
    if c < ' ' or c == '\x7F':
      return rejectWith(
        400, "Dropped connection, control character in request URI"
      )
    if c in {'?', '%', '#'}:
      simplePath = false
  state.uri = buf[space1 + 1 ..< space2]
  if simplePath:
    state.path = state.uri
  else:
    try:
      var url = parseUrl(state.uri)
      state.path = move url.path
      state.queryParams = move url.query
    except CatchableError:
      # A malformed URI from the client, never a Defect: parseUrl raises
      # CatchableError for bad input, while a Defect out of it is a parser
      # bug that must surface instead of closing the connection.
      return closeReason(
        "Dropped connection, invalid request URI: " &
          escapeControlChars(state.uri)
      )
  parseRequestVersion(buf, lineStart, lineLen, space2, state)

proc parseRequestLine(
  buf: string, lineStart, lineLen: int, state: var IncomingRequestState
): ParseVerdict {.raises: [], gcsafe.} =
  ## RFC 9112 3: do not trim leading or trailing whitespace on the
  ## request-line; trimming creates parser differentials with proxies.
  if lineLen == 0 or buf[lineStart] in whitespace or
    buf[lineStart + lineLen - 1] in whitespace:
    return rejectWith(
      400, "Dropped connection, invalid request line whitespace"
    )
  let space1 = buf.find(' ', lineStart, lineStart + lineLen - 1)
  if space1 <= lineStart:
    return closeReason()
  # RFC 9110 9.1: method = token = 1*tchar.
  for i in lineStart ..< space1:
    if buf[i] notin tchar:
      return rejectWith(400, "Dropped connection, invalid request method")
  state.httpMethod = buf[lineStart ..< space1]
  parseRequestTarget(buf, lineStart, lineLen, space1, state)

proc fieldNameValid(
  buf: string, start, stop: int
): bool {.raises: [], gcsafe.} =
  if stop <= start:
    return false
  for i in start ..< stop:
    if buf[i] notin tchar:
      return false
  true

proc fieldValueHasCtl(
  buf: string, start, stop: int
): bool {.raises: [], gcsafe.} =
  for i in start ..< stop:
    let c = buf[i]
    if (c < ' ' and c != '\t') or c == '\x7F':
      return true

proc parseHeaderField(
  buf: string, rawStart, rawLen: int, state: var IncomingRequestState
): ParseVerdict {.raises: [], gcsafe.} =
  let lineStart = rawStart
  var lineLen = rawLen
  if lineLen > 0 and buf[lineStart] in whitespace:
    # RFC 9112 5.2: obs-fold is obsolete, and a server must either reject
    # the message or replace the fold with SP.
    return rejectWith(400, "Dropped connection, obs-fold in headers")
  while lineLen > 0 and buf[lineStart + lineLen - 1] in whitespace:
    dec lineLen
  let splitAt = buf.find(':', lineStart, lineStart + lineLen - 1)
  if splitAt == -1:
    # RFC 9112 5.1: every field line requires a colon separating
    # field-name and field-value.
    return rejectWith(400, "Dropped connection, header line missing colon")
  # RFC 9112 5.1: field-name = token, and nothing else may sit between it
  # and the colon.
  if not fieldNameValid(buf, lineStart, splitAt):
    return rejectWith(400, "Dropped connection, invalid field name")
  var
    rightStart = splitAt + 1
    rightEnd = lineStart + lineLen
  while rightStart < rightEnd and buf[rightStart] in whitespace:
    inc rightStart
  while rightEnd > rightStart and buf[rightEnd - 1] in whitespace:
    dec rightEnd
  # RFC 9112 5.5: a field value carries no control character.
  if fieldValueHasCtl(buf, rightStart, rightEnd):
    return rejectWith(
      400, "Dropped connection, control character in header value"
    )
  state.headers.add((buf[lineStart ..< splitAt], buf[rightStart ..< rightEnd]))
  done()

type HeaderScan = object
  ## What the header step has seen so far across one request's fields.
  foundContentLength, foundTransferEncoding: bool
  foundExpect, unknownExpect: bool
  hostCount: int
  hostValue: string

proc applyContentLength(
  state: var IncomingRequestState, scan: var HeaderScan, v: string
): ParseVerdict {.raises: [], gcsafe.} =
  if scan.foundContentLength:
    return closeReason()
  scan.foundContentLength = true
  let contentLength = parseContentLength(v)
  if contentLength < 0:
    return closeReason()
  state.contentLength = contentLength
  done()

proc applyTransferEncoding(
  state: var IncomingRequestState, scan: var HeaderScan, v: string
): ParseVerdict {.raises: [], gcsafe.} =
  if state.httpVersion == Http10:
    # RFC 9112 6.1: HTTP/1.0 does not define Transfer-Encoding.
    return rejectWith(
      400, "Dropped connection, Transfer-Encoding on HTTP/1.0"
    )
  if scan.foundTransferEncoding:
    return closeReason()
  scan.foundTransferEncoding = true
  if not transferEncodingIsChunkedOnly(v):
    # RFC 9112 6.1: a coding we do not decode must not be read as identity.
    return rejectWith(
      400, "Dropped connection, unsupported Transfer-Encoding: " &
        escapeControlChars(v)
    )
  state.chunked = true
  done()

proc applyHeader(
  state: var IncomingRequestState, scan: var HeaderScan, k, v: string
): ParseVerdict {.raises: [], gcsafe.} =
  if cmpIgnoreCase(k, "Host") == 0:
    inc scan.hostCount
    scan.hostValue = v
  elif cmpIgnoreCase(k, "Content-Length") == 0:
    return applyContentLength(state, scan, v)
  elif cmpIgnoreCase(k, "Transfer-Encoding") == 0:
    return applyTransferEncoding(state, scan, v)
  elif cmpIgnoreCase(k, "Connection") == 0:
    if valueContainsToken(v, "close"):
      state.reqClose = true
    elif valueContainsToken(v, "keep-alive"):
      state.reqKeepAlive = true
  elif cmpIgnoreCase(k, "Expect") == 0:
    scan.foundExpect = true
    if cmpIgnoreCase(v, "100-continue") != 0:
      scan.unknownExpect = true
  done()

proc checkHost(
  state: var IncomingRequestState, scan: HeaderScan
): ParseVerdict {.raises: [], gcsafe.} =
  if scan.hostCount > 1 or
    (state.httpVersion == Http11 and scan.hostCount == 0):
    # RFC 9112 3.2: HTTP/1.1 requires exactly one Host; duplicate Host is
    # rejected on HTTP/1.0 as well.
    return rejectWith(
      400, "Dropped connection, Host count is " & $scan.hostCount
    )
  if scan.hostCount == 1 and not validHost(scan.hostValue):
    return rejectWith(
      400, "Dropped connection, malformed Host: " &
        escapeControlChars(scan.hostValue)
    )
  var authorityStart, authorityStop: int
  if targetAuthority(state.uri, authorityStart, authorityStop):
    # RFC 9112 3.2.2: absolute-form authority replaces Host.
    let authority = state.uri[authorityStart ..< authorityStop]
    if not validHost(authority):
      return rejectWith(400, "Dropped connection, malformed target authority")
    state.headers["Host"] = authority
  done()

proc scanHeadersEnd(
  buf: string, bytesReceived: int, state: var IncomingRequestState,
  maxHeadersLen: int
): ParseVerdict {.raises: [], gcsafe.} =
  let last = min(bytesReceived, maxHeadersLen) - 1 # Inclusive
  let headersEnd = findHeaderEnd(buf, state.headerScanFrom, last)
  if headersEnd < 0:
    # Every start up to last - 3 is ruled out; resume past them next recv.
    state.headerScanFrom = max(0, last - 2)
    if bytesReceived > maxHeadersLen:
      return closeReason("Dropped connection, headers too long")
    return needMore()
  if headersEnd == 0:
    return closeReason() # Empty request line, close the connection
  done(headersEnd + 4)

proc validateRequestHead(
  state: var IncomingRequestState, bodyBytesAvailable, maxBodyLen: int
): ParseVerdict {.raises: [], gcsafe.} =
  ## Applies the parsed header fields, checks Host and framing, and reports
  ## whether the caller must send 100 Continue.
  var scan: HeaderScan
  for (k, v) in state.headers:
    let verdict = applyHeader(state, scan, k, v)
    if verdict.kind == pvReject:
      return verdict
  if scan.foundContentLength and scan.foundTransferEncoding:
    return closeReason()
  let hostVerdict = checkHost(state, scan)
  if hostVerdict.kind == pvReject:
    return hostVerdict
  if scan.unknownExpect:
    return rejectWith(417, "Rejected connection, unsupported Expect header")
  if state.contentLength > maxBodyLen:
    return rejectWith(413, "Rejected connection, body too long")
  state.headersParsed = true
  let wantContinue = scan.foundExpect and state.httpVersion == Http11 and
    ((state.chunked and bodyBytesAvailable == 0) or
      (not state.chunked and state.contentLength > 0 and
        bodyBytesAvailable < state.contentLength))
  done(0, wantContinue)

proc parseRequestHead(
  buf: string, bytesReceived: int, state: var IncomingRequestState,
  maxHeadersLen, maxBodyLen: int
): ParseVerdict {.raises: [], gcsafe.} =
  let scan = scanHeadersEnd(buf, bytesReceived, state, maxHeadersLen)
  if scan.kind != pvComplete:
    return scan
  let headersConsumed = scan.consumed
  let headersEnd = headersConsumed - 4
  state.headers = newSeqOfCap[(string, string)](8).HttpHeaders
  var lineNum, lineStart: int
  while lineStart < headersEnd:
    var lineEnd = findCrLf(buf, lineStart, headersEnd)
    if lineEnd == -1:
      lineEnd = headersEnd
    let lineLen = lineEnd - lineStart
    let verdict =
      if lineNum == 0:
        parseRequestLine(buf, lineStart, lineLen, state)
      else:
        parseHeaderField(buf, lineStart, lineLen, state)
    if verdict.kind != pvComplete:
      return verdict
    lineStart = lineEnd + 2
    inc lineNum
  let bodyAvailable = bytesReceived - headersConsumed
  let head = validateRequestHead(state, bodyAvailable, maxBodyLen)
  if head.kind != pvComplete:
    return head
  result = head
  result.consumed = headersConsumed

type
  ChunkStep = enum
    csLoop ## Re-enter the chunk loop
    csData ## A chunk-size line was parsed; read the chunk-data
    csDone ## Return `verdict` to the caller

  StepResult = object
    step: ChunkStep
    verdict: ParseVerdict
    consumed: int
    chunkLen: int
    chunkBodyStart: int

proc validateTrailerLine(
  buf: string, base, lineEnd: int
): ParseVerdict {.raises: [], gcsafe.} =
  if lineEnd <= base:
    return done()
  let colon = buf.find(':', base, lineEnd - 1)
  if colon <= base:
    return closeReason("Dropped connection, invalid trailer field line")
  if not fieldNameValid(buf, base, colon):
    return closeReason("Dropped connection, invalid trailer field name")
  if fieldValueHasCtl(buf, colon + 1, lineEnd):
    return closeReason("Dropped connection, control character in trailer")
  done()

proc trailerStep(
  buf: string, base, available: int, state: var IncomingRequestState,
  maxHeadersLen: int
): StepResult {.raises: [], gcsafe.} =
  # The trailer-section after the last-chunk is zero or more field lines
  # ended by an empty line (RFC 9112 7.1.1).
  let remainingBudget = maxHeadersLen - state.trailerBytes
  if remainingBudget < 2:
    return StepResult(
      step: csDone,
      verdict: closeReason("Dropped connection, trailer too long")
    )
  if available < 2:
    return StepResult(step: csDone, verdict: needMore())
  let trailerLineEnd = findCrLf(
    buf, base, base + min(available, remainingBudget) - 1
  )
  if trailerLineEnd < 0:
    if available >= remainingBudget:
      return StepResult(
        step: csDone,
        verdict: closeReason("Dropped connection, trailer too long")
      )
    return StepResult(step: csDone, verdict: needMore())
  let lineVerdict = validateTrailerLine(buf, base, trailerLineEnd)
  if lineVerdict.kind == pvReject:
    return StepResult(step: csDone, verdict: lineVerdict)
  let consumed = trailerLineEnd - base + 2
  state.trailerBytes += consumed
  if trailerLineEnd == base:
    return StepResult(
      step: csDone, verdict: done(consumed), consumed: consumed
    )
  StepResult(step: csLoop, consumed: consumed)

proc chunkSizeEnd(
  buf: string, base, lineEnd: int, sizeEnd: var int
): ParseVerdict {.raises: [], gcsafe.} =
  # A chunk extension may follow the size, separated by ';' (RFC 9112 7.1.1).
  let semiIdx = buf.find(';', base, lineEnd - 1)
  if semiIdx < 0:
    sizeEnd = lineEnd - base
    return done()
  for i in semiIdx ..< lineEnd:
    let c = buf[i]
    if (c < ' ' and c != '\t') or c == '\x7F':
      return closeReason("Dropped connection, control character in chunk extension")
  sizeEnd = semiIdx - base
  # RFC 9112 7.1.1: chunk-ext allows BWS (SP / HTAB) strictly before `;`.
  while sizeEnd > 0 and buf[base + sizeEnd - 1] in whitespace:
    dec sizeEnd
  done()

proc parseChunkSizeValue(
  buf: string, base, lineEnd: int, chunkLen: var int
): ParseVerdict {.raises: [], gcsafe.} =
  var sizeEnd: int
  let sizeVerdict = chunkSizeEnd(buf, base, lineEnd, sizeEnd)
  if sizeVerdict.kind == pvReject:
    return sizeVerdict
  if sizeEnd == 0:
    return closeReason()
  # Leading zeros are legal in chunk-size (RFC 9112 7.1: 1*HEXDIG).
  var sizeStart = 0
  while sizeStart < sizeEnd - 1 and buf[base + sizeStart] == '0':
    inc sizeStart
  try:
    chunkLen = strictParseHex(
      buf.toOpenArray(base + sizeStart, base + sizeEnd - 1)
    )
  except ValueError:
    return closeReason()
  done()

proc chunkSizeStep(
  buf: string, base, available: int, state: var IncomingRequestState,
  maxHeadersLen, maxBodyLen: int
): StepResult {.raises: [], gcsafe.} =
  if available < 3:
    return StepResult(step: csDone, verdict: needMore())
  let chunkLenEnd = findCrLf(
    buf, base, base + min(available - 1, maxHeadersLen)
  )
  if chunkLenEnd < 0:
    if available > maxHeadersLen:
      return StepResult(
        step: csDone,
        verdict: closeReason("Dropped connection, chunk size line too long")
      )
    return StepResult(step: csDone, verdict: needMore())
  var chunkLen: int
  let sizeVerdict = parseChunkSizeValue(buf, base, chunkLenEnd, chunkLen)
  if sizeVerdict.kind == pvReject:
    return StepResult(step: csDone, verdict: sizeVerdict)
  if state.contentLength > maxBodyLen or
      chunkLen > maxBodyLen - state.contentLength:
    return StepResult(
      step: csDone,
      verdict: rejectWith(413, "Rejected connection, body too long")
    )
  let lineConsumed = chunkLenEnd - base + 2
  if chunkLen == 0:
    return StepResult(step: csLoop, consumed: lineConsumed)
  StepResult(step: csData, chunkLen: chunkLen, chunkBodyStart: lineConsumed)

proc growBodyCapped(
  buf: var string, used, need, cap: int
) {.inline, raises: [], gcsafe.} =
  if buf.len >= need:
    return
  var grown = newString(min(max(buf.len * 2, need), cap))
  if used > 0:
    copyMem(grown[0].addr, buf[0].addr, used)
  buf = move grown

proc parseChunkedBody(
  buf: string, start, available: int, state: var IncomingRequestState,
  maxHeadersLen, maxBodyLen: int
): ParseVerdict {.raises: [], gcsafe.} =
  var
    pos = start
    remaining = available
  while true:
    if state.inTrailer:
      let step = trailerStep(buf, pos, remaining, state, maxHeadersLen)
      if step.step == csDone:
        result = step.verdict
        result.consumed += pos - start
        return
      pos += step.consumed
      remaining -= step.consumed
      continue
    let step = chunkSizeStep(
      buf, pos, remaining, state, maxHeadersLen, maxBodyLen
    )
    case step.step
    of csDone:
      result = step.verdict
      result.consumed += pos - start
      return
    of csLoop:
      state.inTrailer = true
      pos += step.consumed
      remaining -= step.consumed
      continue
    of csData:
      discard # The chunk-data path continues below.
    let chunkLen = step.chunkLen
    let chunkBodyStart = step.chunkBodyStart
    if remaining - chunkBodyStart < 2 or
        chunkLen > remaining - chunkBodyStart - 2:
      return needMore(pos - start)
    let dataStart = pos + chunkBodyStart
    # RFC 9112 7.1: every chunk-data is terminated by CRLF.
    if buf[dataStart + chunkLen] != '\r' or
        buf[dataStart + chunkLen + 1] != '\n':
      return closeReason(
        "Dropped connection, missing CRLF after chunk", pos - start
      )
    let newContentLength = state.contentLength + chunkLen
    state.body.growBodyCapped(state.contentLength, newContentLength, maxBodyLen)
    copyMem(
      state.body[state.contentLength].addr,
      buf[dataStart].addr,
      chunkLen
    )
    state.contentLength += chunkLen
    let advance = chunkBodyStart + chunkLen + 2
    pos += advance
    remaining -= advance

proc parseRequestBody(
  buf: string, start, available: int, state: var IncomingRequestState,
  maxHeadersLen, maxBodyLen: int
): ParseVerdict {.raises: [], gcsafe.} =
  if state.chunked:
    return parseChunkedBody(
      buf, start, available, state, maxHeadersLen, maxBodyLen
    )
  if available < state.contentLength:
    return needMore()
  let contentLength = state.contentLength
  # Leave the fixed-length body in the input buffer: the caller moves the
  # receive buffer when it holds only the body, and copies otherwise.
  result = done(contentLength)
  result.bodyStart = start
  result.bodyLen = contentLength

proc parseRequest*(
  buf: string, bytesReceived: int, state: var IncomingRequestState,
  maxHeadersLen, maxBodyLen: int
): ParseVerdict {.raises: [], gcsafe.} =
  ## Parses one request from `buf[0 ..< bytesReceived]`. A complete verdict
  ## leaves the parsed request in `state`; consumed is the bytes to drop.
  var
    headConsumed: int
    headContinue: bool
  if not state.headersParsed:
    let head = parseRequestHead(
      buf, bytesReceived, state, maxHeadersLen, maxBodyLen
    )
    if head.kind != pvComplete:
      return head
    headConsumed = head.consumed
    headContinue = head.sendContinue
  let body = parseRequestBody(
    buf, headConsumed, bytesReceived - headConsumed, state,
    maxHeadersLen, maxBodyLen
  )
  result = body
  result.consumed += headConsumed
  result.sendContinue = headContinue
