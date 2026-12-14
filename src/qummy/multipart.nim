import ./private/[common, http_parse, server_types], std/[options, os, strutils, sysrand],
  webby/httpheaders

when defined(posix):
  from std/posix import open, close, O_WRONLY, O_CREAT, O_EXCL, O_CLOEXEC, Mode,
    errno, EEXIST

export options

const
  # RFC 2046 5.1.1: a boundary is at most 70 characters. It is built into the
  # delimiter and searched for in every entry, so a longer one is refused
  # before `realBoundary` exists.
  maxBoundaryLen = 70
  # Caps per-part header allocations and handler work; 256 exceeds normal forms.
  defaultMaxParts = 256
  # A multipart part normally carries one or two headers (Content-Disposition,
  # Content-Type). Without per-part caps, a 1 MB body packed with tiny header
  # lines triggers hundreds of thousands of allocations inside a single part.
  defaultMaxPartHeaders = 64
  defaultMaxPartHeadersLen = 8 * 1024
  hexDigits = "0123456789abcdef"
  maxTempCreateAttempts = 16

type
  MultipartEntry* = object
    name*: string
    filename*: Option[string] ## Client-supplied filename; untrusted (e.g. path traversal) and must be sanitized before filesystem use.
    data*: Option[(int, int)] ## The (start, last) of this entry's data in the request body.
    headers*: HttpHeaders

  MultipartPartMeta* = object
    name*: string
    filename*: Option[string] ## Client-supplied filename; untrusted (e.g. path traversal) and must be sanitized before filesystem use.
    headers*: HttpHeaders

  MultipartState = enum
    msInitialBoundary
    msAfterBoundary
    msHeaders
    msBody
    msEpilogue
    msDone

  MultipartStreamParser* = object
    realBoundary: string
    crlfBoundary: string
    maxParts: int
    maxPartHeaders: int
    maxPartHeadersLen: int
    partCount: int
    state: MultipartState
    buf: string
    curHeaders: HttpHeaders
    curHeaderBytes: int

  SpilledMultipartEntry* = object
    name*: string
    filename*: Option[string] ## Client-supplied filename; untrusted and never used in temp file paths.
    headers*: HttpHeaders
    data*: string ## Decoded part bytes when `size <= memoryThreshold`; empty when spilled to disk.
    tempFilePath*: Option[string] ## Path to randomized temp file inside `tempDir` when `size > memoryThreshold`.
    size*: int ## Total decoded byte length of this part.

  MultipartConfig* = object
    ## Options for `decodeMultipartToDir`; the defaults match its parameters.
    tempDir*: string ## Directory for spilled parts; set it, there is no default.
    memoryThreshold*: int = 64 * 1024
    maxParts*: int = defaultMaxParts

proc cMemchr(
  s: pointer,
  c: cint,
  n: csize_t
): pointer {.importc: "memchr", header: "<string.h>".}

template raiseInvalidContentType() =
  # A client's malformed request, not a server error: BadRequestError maps
  # to a quiet 400 in executeHttpRequest where a plain QummyError maps to
  # 500 with a stack-trace log.
  raise newException(BadRequestError, "Invalid Content-Type header for multipart")

template raiseInvalidBody(extra = "") =
  var msg = "Invalid multipart body"
  if extra != "":
    msg &= ", " & extra
  raise newException(BadRequestError, move msg)

template raiseInvalidContentDisposition() =
  raise newException(BadRequestError, "Invalid Content-Disposition header")

template raiseTooManyParts(limit: int) =
  raise newException(
    BadRequestError,
    "Multipart body has more than " & $limit & " parts"
  )

template raiseTooManyPartHeaders(limit: int) =
  raise newException(
    BadRequestError,
    "Multipart part has more than " & $limit & " headers"
  )

template raisePartHeadersTooLong(limit: int) =
  raise newException(
    BadRequestError,
    "Multipart part headers longer than " & $limit & " bytes"
  )

proc normalizeContentType(contentType, userAgent: string): string =
  result = contentType
  # Wolfram HTTPClient in Wolfram Language uses a comma instead of
  # a semicolon: multipart/form-data, boundary=vTd41rxm1e7O
  if userAgent.startsWith("Wolfram HTTPClient"):
    result = result.replace(
      "multipart/form-data,",
      "multipart/form-data;"
    )

proc formDataValue(
  contentDisposition: string,
  name: static string
): Option[string] {.raises: [QummyError].} =
  var pos = contentDisposition.find(';')
  if pos == -1:
    return none(string)

  while pos < contentDisposition.len:
    inc pos
    while pos < contentDisposition.len and contentDisposition[pos] in whitespace:
      inc pos
    if pos >= contentDisposition.len:
      break
    if contentDisposition[pos] == ';':
      continue

    let keyStart = pos
    while pos < contentDisposition.len and
        contentDisposition[pos] != '=' and
        contentDisposition[pos] != ';':
      inc pos

    if pos >= contentDisposition.len:
      break
    if contentDisposition[pos] == ';':
      # Parameter without '=', skip to next parameter
      continue

    var keyEnd = pos
    while keyEnd > keyStart and contentDisposition[keyEnd - 1] in whitespace:
      dec keyEnd

    let isMatch =
      result.isNone and
      eqIgnoreCaseSlice(contentDisposition, keyStart, keyEnd - keyStart, name)

    inc pos
    while pos < contentDisposition.len and contentDisposition[pos] in whitespace:
      inc pos

    if pos >= contentDisposition.len or contentDisposition[pos] != '"':
      let valStart = pos
      while pos < contentDisposition.len and contentDisposition[pos] != ';':
        inc pos
      var valEnd = pos
      while valEnd > valStart and contentDisposition[valEnd - 1] in whitespace:
        dec valEnd
      if isMatch and valEnd > valStart:
        result = some(contentDisposition[valStart ..< valEnd])
      continue
    inc pos
    var value = ""
    var closed = false
    while pos < contentDisposition.len:
      let ch = contentDisposition[pos]
      if ch == '"':
        inc pos
        closed = true
        break
      if ch == '\\' and pos + 1 < contentDisposition.len and
          contentDisposition[pos + 1] in {'"', '\\'}:
        inc pos
        if isMatch:
          value.add(contentDisposition[pos])
        inc pos
      else:
        if isMatch:
          value.add(ch)
        inc pos
    if not closed:
      raiseInvalidContentDisposition()
    while pos < contentDisposition.len and contentDisposition[pos] in whitespace:
      inc pos
    if pos < contentDisposition.len and contentDisposition[pos] != ';':
      raiseInvalidContentDisposition()
    if isMatch:
      result = some(move value)

proc extractBoundary(contentType: string): string {.raises: [QummyError].} =
  ## RFC 2046 5.1.1 / RFC 7578: strip OWS around the media type and extract
  ## the `boundary` parameter with proper `;` delimiting and quoted-string
  ## parsing (case-insensitive parameter name, trailing params allowed).
  let firstSemi = contentType.find(';')
  if firstSemi == -1:
    raiseInvalidContentType()

  var
    typeStart = 0
    typeEnd = firstSemi
  while typeStart < typeEnd and contentType[typeStart] in whitespace:
    inc typeStart
  while typeEnd > typeStart and contentType[typeEnd - 1] in whitespace:
    dec typeEnd
  if not eqIgnoreCaseSlice(
    contentType, typeStart, typeEnd - typeStart, "multipart/form-data"
  ):
    raiseInvalidContentType()

  var boundaryOpt: Option[string]
  try:
    boundaryOpt = formDataValue(contentType, "boundary")
  except BadRequestError:
    raiseInvalidContentType()
  if boundaryOpt.isNone:
    raiseInvalidContentType()

  result = move boundaryOpt.get
  if result.len == 0:
    raiseInvalidContentType()

  if result.len > maxBoundaryLen:
    raise newException(
      BadRequestError,
      "Multipart boundary longer than " & $maxBoundaryLen & " characters"
    )

proc addPartHeader(
  headers: var HttpHeaders,
  line: string,
  lineEnd: int
) {.inline.} =
  let colon = line.find(':', start = 0, last = lineEnd - 1)
  if colon >= 0:
    headers.add((
      line[0 ..< colon].strip(),
      line[colon + 1 ..< lineEnd].strip()
    ))
  else:
    # Keep malformed header lines intact for caller inspection.
    headers.add((line[0 ..< lineEnd], ""))

proc parseContentDisposition(
  headers: HttpHeaders
): tuple[name: string, filename: Option[string]] {.raises: [QummyError].} =
  let contentDisposition = headers["Content-Disposition"]
  let firstSemi = contentDisposition.find(';')
  if firstSemi == -1:
    raiseInvalidContentDisposition()
  var dispEnd = firstSemi
  while dispEnd > 0 and contentDisposition[dispEnd - 1] in whitespace:
    dec dispEnd
  if not eqIgnoreCaseSlice(contentDisposition, 0, dispEnd, "form-data"):
    raiseInvalidContentDisposition()
  var entryName = contentDisposition.formDataValue("name")
  if not entryName.isSome:
    raiseInvalidContentDisposition() # A name is required
  result.name = move entryName.get
  result.filename = contentDisposition.formDataValue("filename")

proc appendSlice(
  dst: var string,
  src: openArray[char],
  start, count: int
) {.inline.} =
  if count <= 0:
    return
  let oldLen = dst.len
  dst.setLen(oldLen + count)
  copyMem(dst[oldLen].addr, src[start].unsafeAddr, count)

proc findPattern(
  data: openArray[char],
  start: int,
  pattern: string
): int {.inline.} =
  let patLen = pattern.len
  if patLen == 0 or start < 0 or data.len - start < patLen:
    return -1
  let
    first = cint(ord(pattern[0]))
    base = cast[uint](data[0].unsafeAddr)
    lastStart = data.len - patLen
  var i = start
  while i <= lastStart:
    let hit = cMemchr(data[i].unsafeAddr, first, csize_t(lastStart - i + 1))
    if hit == nil:
      return -1
    i = int(cast[uint](hit) - base)
    if equalMem(hit, pattern[0].unsafeAddr, patLen):
      return i
    inc i
  -1

proc initMultipartParser*(
  contentType: string,
  maxParts = defaultMaxParts,
  maxPartHeaders = defaultMaxPartHeaders,
  maxPartHeadersLen = defaultMaxPartHeadersLen
): MultipartStreamParser {.raises: [QummyError].} =
  ## Initializes an incremental streaming multipart/form-data parser from a
  ## `Content-Type` header value.
  let boundary = extractBoundary(contentType)
  result.realBoundary = "--" & boundary
  result.crlfBoundary = "\r\n" & result.realBoundary
  result.maxParts = maxParts
  result.maxPartHeaders = maxPartHeaders
  result.maxPartHeadersLen = maxPartHeadersLen
  result.state = msInitialBoundary

type
  PartStartCb = proc(meta: MultipartPartMeta)
  PartDataCb = proc(data: openArray[char])
  PartEndCb = proc()

# Each feed step consumes from `chunk` at `pos` for one parser state and
# returns true when the outer feed loop must stop.

proc feedInitialBoundary(
  parser: var MultipartStreamParser,
  chunk: openArray[char],
  pos: var int
): bool =
  let
    need = parser.realBoundary.len - parser.buf.len
    take = min(chunk.len - pos, need)
  parser.buf.appendSlice(chunk, pos, take)
  pos += take
  if parser.buf.len < parser.realBoundary.len:
    return true
  if parser.buf != parser.realBoundary:
    raiseInvalidBody("entry does not start with boundary")
  parser.buf.setLen(0)
  parser.state = msAfterBoundary

proc feedAfterBoundary(
  parser: var MultipartStreamParser,
  chunk: openArray[char],
  pos: var int
): bool =
  let
    need = 2 - parser.buf.len
    take = min(chunk.len - pos, need)
  parser.buf.appendSlice(chunk, pos, take)
  pos += take
  if parser.buf.len < 2:
    return true
  if parser.buf[0] == '-' and parser.buf[1] == '-':
    parser.buf.setLen(0)
    parser.state = msEpilogue
  elif parser.buf[0] == '\r' and parser.buf[1] == '\n':
    if parser.partCount >= parser.maxParts:
      raiseTooManyParts(parser.maxParts)
    inc parser.partCount
    parser.buf.setLen(0)
    parser.curHeaders.setLen(0)
    parser.curHeaderBytes = 0
    parser.state = msHeaders
  else:
    raiseInvalidBody("boundary line does not end with \\r\\n")

proc endHeaderLine(
  parser: var MultipartStreamParser,
  onPartStart: PartStartCb
): bool {.effectsOf: onPartStart.} =
  ## Handles one complete CRLF-terminated line in `parser.buf`; returns true
  ## when it was the empty line that ends the part headers.
  if parser.buf.len == 2:
    parser.buf.setLen(0)
    let (name, filename) = parseContentDisposition(parser.curHeaders)
    let meta = MultipartPartMeta(
      name: name,
      filename: filename,
      headers: move parser.curHeaders
    )
    parser.curHeaderBytes = 0
    parser.state = msBody
    if onPartStart != nil:
      onPartStart(meta)
    return true
  if parser.curHeaders.len >= parser.maxPartHeaders:
    raiseTooManyPartHeaders(parser.maxPartHeaders)
  if parser.curHeaderBytes + parser.buf.len > parser.maxPartHeadersLen:
    raisePartHeadersTooLong(parser.maxPartHeadersLen)
  parser.curHeaderBytes += parser.buf.len
  parser.curHeaders.addPartHeader(parser.buf, parser.buf.len - 2)
  parser.buf.setLen(0)

proc feedHeaders(
  parser: var MultipartStreamParser,
  chunk: openArray[char],
  pos: var int,
  onPartStart: PartStartCb
) {.effectsOf: onPartStart.} =
  while pos < chunk.len:
    let
      remaining = parser.maxPartHeadersLen - parser.curHeaderBytes
      lineLimit = max(remaining, 2)
      allow = lineLimit - parser.buf.len
    if allow <= 0:
      raisePartHeadersTooLong(parser.maxPartHeadersLen)
    let
      scanLen = min(chunk.len - pos, allow)
      hit = cMemchr(
        chunk[pos].unsafeAddr,
        cint(ord('\n')),
        csize_t(scanLen)
      )
    if hit == nil:
      parser.buf.appendSlice(chunk, pos, scanLen)
      pos += scanLen
      if pos < chunk.len:
        raisePartHeadersTooLong(parser.maxPartHeadersLen)
      break
    let
      lfIdx = int(cast[uint](hit) - cast[uint](chunk[0].unsafeAddr))
      take = lfIdx - pos + 1
    parser.buf.appendSlice(chunk, pos, take)
    pos += take
    if parser.buf.len >= 2 and
        parser.buf[^2] == '\r' and parser.buf[^1] == '\n':
      if parser.endHeaderLine(onPartStart):
        break

proc feedBodyTail(
  parser: var MultipartStreamParser,
  chunk: openArray[char],
  pos: var int,
  onPartData: PartDataCb,
  onPartEnd: PartEndCb
): bool {.effectsOf: [onPartData, onPartEnd].} =
  ## Body step while a lookback tail from the previous chunk is buffered.
  let
    m = parser.crlfBoundary.len
    k = parser.buf.len
    oldPos = pos
    avail = chunk.len - oldPos
    take = min(avail, m - 1)
  parser.buf.appendSlice(chunk, oldPos, take)
  if parser.buf.len < m:
    pos = oldPos + take
    return true
  let idx = findPattern(parser.buf, 0, parser.crlfBoundary)
  if idx >= 0:
    if idx > 0 and onPartData != nil:
      onPartData(parser.buf.toOpenArray(0, idx - 1))
    parser.buf.setLen(0)
    pos = oldPos + (idx + m - k)
    parser.state = msAfterBoundary
    if onPartEnd != nil:
      onPartEnd()
  elif take == m - 1:
    # Every byte in the old lookback tail is cleared of starting crlfBoundary.
    if onPartData != nil:
      onPartData(parser.buf.toOpenArray(0, k - 1))
    parser.buf.setLen(0)
    pos = oldPos
  else:
    let safeLen = parser.buf.len - (m - 1)
    if onPartData != nil:
      onPartData(parser.buf.toOpenArray(0, safeLen - 1))
    moveMem(parser.buf[0].addr, parser.buf[safeLen].addr, m - 1) # overlap-shift-guard
    parser.buf.setLen(m - 1)
    pos = oldPos + take
    return true

proc feedBody(
  parser: var MultipartStreamParser,
  chunk: openArray[char],
  pos: var int,
  onPartData: PartDataCb,
  onPartEnd: PartEndCb
): bool {.effectsOf: [onPartData, onPartEnd].} =
  if parser.buf.len > 0:
    return parser.feedBodyTail(chunk, pos, onPartData, onPartEnd)
  let
    m = parser.crlfBoundary.len
    avail = chunk.len - pos
  if avail < m:
    parser.buf.appendSlice(chunk, pos, avail)
    pos = chunk.len
    return true
  let matchIdx = findPattern(chunk, pos, parser.crlfBoundary)
  if matchIdx >= 0:
    if matchIdx > pos and onPartData != nil:
      onPartData(chunk.toOpenArray(pos, matchIdx - 1))
    pos = matchIdx + m
    parser.state = msAfterBoundary
    if onPartEnd != nil:
      onPartEnd()
  else:
    let emitEnd = chunk.len - (m - 1)
    if onPartData != nil:
      onPartData(chunk.toOpenArray(pos, emitEnd - 1))
    parser.buf.appendSlice(chunk, emitEnd, m - 1)
    pos = chunk.len
    return true

proc feedEpilogue(
  parser: var MultipartStreamParser,
  chunk: openArray[char],
  pos: var int
) =
  let ch = chunk[pos]
  inc pos
  if parser.buf.len == 0:
    if ch != '\r':
      raiseInvalidBody("error with multipart body end marker")
    parser.buf.add(ch)
  else:
    if ch != '\n':
      raiseInvalidBody("error with multipart body end marker")
    parser.buf.setLen(0)
    parser.state = msDone

proc feed*(
  parser: var MultipartStreamParser,
  chunk: openArray[char],
  onPartStart: proc(meta: MultipartPartMeta),
  onPartData: proc(data: openArray[char]),
  onPartEnd: proc()
) {.effectsOf: [onPartStart, onPartData, onPartEnd].} =
  ## Feeds the next body chunk into the streaming multipart parser, invoking
  ## `onPartStart`, `onPartData`, and `onPartEnd` incrementally while keeping
  ## only a bounded lookback tail (`< boundary.len + 4` bytes) during body data.
  var pos = 0
  while pos < chunk.len:
    case parser.state
    of msInitialBoundary:
      if parser.feedInitialBoundary(chunk, pos):
        break
    of msAfterBoundary:
      if parser.feedAfterBoundary(chunk, pos):
        break
    of msHeaders:
      parser.feedHeaders(chunk, pos, onPartStart)
    of msBody:
      if parser.feedBody(chunk, pos, onPartData, onPartEnd):
        break
    of msEpilogue:
      parser.feedEpilogue(chunk, pos)
    of msDone:
      raiseInvalidBody("error with multipart body end marker")

proc finish*(parser: var MultipartStreamParser) {.raises: [QummyError].} =
  ## Verifies that the closing `--boundary--` marker was reached; raises
  ## `QummyError` on truncated streams.
  case parser.state
  of msDone:
    discard
  of msEpilogue:
    if parser.buf.len != 0:
      raiseInvalidBody("error with multipart body end marker")
    parser.state = msDone
  of msInitialBoundary, msAfterBoundary:
    raiseInvalidBody("no room for boundary line")
  of msHeaders:
    if parser.curHeaderBytes + parser.buf.len > parser.maxPartHeadersLen:
      raisePartHeadersTooLong(parser.maxPartHeadersLen)
    raiseInvalidBody("header line does not end with \\r\\n")
  of msBody:
    raiseInvalidBody("entry missing next boundary")

proc decodeMultipart*(request: Request): seq[MultipartEntry] {.raises: [QummyError].} =
  ## Parses a buffered `multipart/form-data` body into entries whose `data`
  ## indexes `request.body`; raises QummyError on a malformed body. For large
  ## uploads use `decodeMultipartToDir`, which streams and spills to disk.
  let contentType = normalizeContentType(
    request.headers["Content-Type"], request.headers["User-Agent"])
  var
    parser = initMultipartParser(contentType)
    entries: seq[MultipartEntry]
    cur: MultipartEntry
  let baseAddr =
    if request.body.len > 0: cast[uint](request.body[0].unsafeAddr)
    else: 0'u

  proc onStart(meta: MultipartPartMeta) {.raises: [].} =
    cur = MultipartEntry(
      name: meta.name,
      filename: meta.filename,
      headers: meta.headers
    )

  proc onData(data: openArray[char]) {.raises: [].} =
    if data.len > 0:
      let start = int(cast[uint](data[0].unsafeAddr) - baseAddr)
      cur.data = some((start, start + data.len - 1))

  proc onEnd() {.raises: [].} =
    entries.add(move cur)

  if request.body.len > 0:
    parser.feed(request.body.toOpenArray(0, request.body.len - 1), onStart, onData, onEnd)
  parser.finish()
  result = move entries

proc cleanup*(entries: seq[SpilledMultipartEntry]) {.raises: [], gcsafe.} =
  ## Removes all temporary files created for spilled multipart entries.
  for entry in entries:
    if entry.tempFilePath.isSome:
      discard tryRemoveFile(entry.tempFilePath.get)

proc randomHex16(): string {.raises: [OSError].} =
  var raw: array[16, byte]
  if not urandom(raw):
    raise newException(OSError, "Failed to generate random bytes for temp file")
  result = newString(32)
  for i, b in raw:
    result[i * 2] = hexDigits[int(b shr 4)]
    result[i * 2 + 1] = hexDigits[int(b and 0x0F)]

proc createTempSpillFile(
  tempDir: string
): tuple[path: string, file: File] {.raises: [IOError, OSError].} =
  for _ in 0 ..< maxTempCreateAttempts:
    let path = tempDir / ("qummy_part_" & randomHex16() & ".tmp")
    when defined(posix):
      let fd = posix.open(
        path.cstring,
        O_WRONLY or O_CREAT or O_EXCL or O_CLOEXEC,
        Mode(0o600)
      )
      if fd < 0:
        if errno == EEXIST:
          continue
        raiseOSError(osLastError(), path)
      var f: File
      if not open(f, FileHandle(fd), fmWrite):
        discard posix.close(fd)
        discard tryRemoveFile(path)
        raise newException(IOError, "Failed to open temporary file stream: " & path)
      return (path, f)
    else:
      if fileExists(path):
        continue
      var f: File
      if not open(f, path, fmWrite):
        raise newException(IOError, "Failed to create temporary file: " & path)
      return (path, f)
  raise newException(IOError, "Failed to create unique temporary file in: " & tempDir)

proc writeAll(f: File, data: openArray[char]) {.raises: [IOError].} =
  if data.len == 0:
    return
  let written = f.writeBuffer(data[0].unsafeAddr, data.len)
  if written != data.len:
    raise newException(IOError, "Short write to temporary multipart file")

proc decodeMultipartToDir*(
  request: Request,
  tempDir: string,
  memoryThreshold = 64 * 1024,
  maxParts = defaultMaxParts
): seq[SpilledMultipartEntry] {.raises: [QummyError, IOError, OSError].} =
  ## Streams `request.body` through `MultipartStreamParser`. Parts whose decoded
  ## size is `<= memoryThreshold` stay in memory (`data`); larger parts spill to
  ## randomized temporary files inside `tempDir` (never using client filenames).
  ## Automatically deletes all created temporary files on any parse or IO error.
  let
    contentType = normalizeContentType(
      request.headers["Content-Type"],
      request.headers["User-Agent"]
    )
    threshold = max(memoryThreshold, 0)
  var
    parser = initMultipartParser(contentType, maxParts = maxParts)
    entries: seq[SpilledMultipartEntry]
    curEntry: SpilledMultipartEntry
    curFile: File
    fileOpen = false

  proc onStart(meta: MultipartPartMeta) {.raises: [].} =
    curEntry = SpilledMultipartEntry(
      name: meta.name,
      filename: meta.filename,
      headers: meta.headers
    )

  proc onData(data: openArray[char]) {.raises: [IOError, OSError].} =
    if data.len == 0:
      return
    curEntry.size += data.len
    if fileOpen:
      writeAll(curFile, data)
    elif curEntry.size > threshold:
      let (path, f) = createTempSpillFile(tempDir)
      curFile = f
      fileOpen = true
      curEntry.tempFilePath = some(path)
      if curEntry.data.len > 0:
        writeAll(curFile, curEntry.data)
        curEntry.data.setLen(0)
      writeAll(curFile, data)
    else:
      curEntry.data.appendSlice(data, 0, data.len)

  proc onEnd() {.raises: [].} =
    if fileOpen:
      flushFile(curFile)
      close(curFile)
      fileOpen = false
    entries.add(move curEntry)

  var ok = false
  try:
    if request.body.len > 0:
      parser.feed(
        request.body.toOpenArray(0, request.body.len - 1),
        onStart,
        onData,
        onEnd
      )
    parser.finish()
    ok = true
    result = move entries
  finally:
    if not ok:
      if fileOpen:
        close(curFile)
        fileOpen = false
      if curEntry.tempFilePath.isSome:
        discard tryRemoveFile(curEntry.tempFilePath.get)
      cleanup(entries)

proc decodeMultipartToDir*(
  request: Request,
  config: MultipartConfig
): seq[SpilledMultipartEntry] {.raises: [QummyError, IOError, OSError].} =
  ## `decodeMultipartToDir` with its options taken from `config`.
  decodeMultipartToDir(
    request,
    config.tempDir,
    memoryThreshold = config.memoryThreshold,
    maxParts = config.maxParts
  )
