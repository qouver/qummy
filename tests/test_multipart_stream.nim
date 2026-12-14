import qummy, qummy/multipart, std/os, std/strutils

type
  CollectedPart = object
    meta: MultipartPartMeta
    data: string

proc streamDecode(
  contentType, body: string,
  chunkSize: int,
  maxParts = 256,
  maxPartHeaders = 64,
  maxPartHeadersLen = 8 * 1024
): seq[CollectedPart] =
  var parser = initMultipartParser(
    contentType,
    maxParts = maxParts,
    maxPartHeaders = maxPartHeaders,
    maxPartHeadersLen = maxPartHeadersLen
  )
  var
    parts: seq[CollectedPart]
    cur: CollectedPart
    inPart = false

  proc onStart(meta: MultipartPartMeta) =
    doAssert not inPart
    inPart = true
    cur = CollectedPart(meta: meta, data: "")

  proc onData(data: openArray[char]) =
    doAssert inPart
    if data.len > 0:
      let oldLen = cur.data.len
      cur.data.setLen(oldLen + data.len)
      copyMem(cur.data[oldLen].addr, data[0].unsafeAddr, data.len)

  proc onEnd() =
    doAssert inPart
    inPart = false
    parts.add(move cur)

  var offset = 0
  while offset < body.len:
    let last = min(offset + chunkSize - 1, body.len - 1)
    parser.feed(body.toOpenArray(offset, last), onStart, onData, onEnd)
    # Exercise empty chunks between real chunks.
    parser.feed(body.toOpenArray(0, -1), onStart, onData, onEnd)
    offset = last + 1
  parser.finish()
  doAssert not inPart
  parts

proc makeRequest(contentType, body: string): Request =
  result = cast[Request](allocShared0(sizeof(RequestObj)))
  result.headers["Content-Type"] = contentType
  result.body = body

proc freeRequest(req: Request) =
  `=destroy`(req[])
  deallocShared(req)

proc listDirEntries(dir: string): seq[string] =
  for kind, path in walkDir(dir):
    discard kind
    result.add(path)

proc checkGcSafe(req: Request, tempDir: string): int {.gcsafe.} =
  let entries = decodeMultipartToDir(req, tempDir, memoryThreshold = 16)
  result = entries.len
  cleanup(entries)

block: # Content-Type validation & empty forms
  doAssertRaises QummyError:
    discard initMultipartParser("text/plain; boundary=123")
  doAssertRaises QummyError:
    discard initMultipartParser("multipart/form-data; boundary=")
  doAssertRaises QummyError:
    discard initMultipartParser("multipart/form-data")
  doAssertRaises BadRequestError:
    discard initMultipartParser("multipart/form-data; boundary=" & repeat('b', 71))

  for ct in [
    "multipart/form-data; boundary=123",
    "MULTIPART/FoRm-DaTa; boundary=123",
    "multipart/form-data;boundary=\"123\""
  ]:
    for body in ["--123--", "--123--\r\n"]:
      for sz in [1, 2, 3, 7, 64]:
        let parts = streamDecode(ct, body, sz)
        doAssert parts.len == 0

  # 70-char boundary passes
  let b70 = repeat('b', 70)
  let body70 =
    "--" & b70 & "\r\nContent-Disposition: form-data; name=\"ok\"\r\n\r\nhi\r\n--" &
    b70 & "--"
  for sz in [1, 3, 7, 64]:
    let parts = streamDecode("multipart/form-data; boundary=" & b70, body70, sz)
    doAssert parts.len == 1
    doAssert parts[0].meta.name == "ok"
    doAssert parts[0].data == "hi"

block: # 1-byte and 3/7/64-byte chunked feeding across boundary splits + mid-line --boundary binary payload
  let
    ct = "multipart/form-data; boundary=B123"
    safeBinaryPayload =
      "--B123start\x00mid--B123--mid\r--B123\n--B123\r\n--B12" &
      "\r\n-B123\x01\x02\xFE\xFFend--B123"
    body =
      "--B123\r\n" &
      "Content-Disposition: form-data; name=\"bin\"; filename=\"blob.bin\"\r\n" &
      "Content-Type: application/octet-stream\r\n" &
      "\r\n" &
      safeBinaryPayload & "\r\n" &
      "--B123\r\n" &
      "Content-Disposition: form-data; name=\"empty\"\r\n" &
      "\r\n" &
      "\r\n" &
      "--B123\r\n" &
      "Content-Disposition: form-data; name=\"crlf\"\r\n" &
      "\r\n" &
      "\r\n\r\n" &
      "--B123\r\n" &
      "Content-Disposition: form-data; name=\"tail\"\r\n" &
      "Dummy-Header: 42\r\n" &
      "Broken-Header\r\n" &
      "\r\n" &
      "ok\r\n" &
      "--B123--\r\n"

  for sz in [1, 2, 3, 5, 7, 13, 64, body.len]:
    let parts = streamDecode(ct, body, sz)
    doAssert parts.len == 4, "chunkSize=" & $sz
    doAssert parts[0].meta.name == "bin"
    doAssert parts[0].meta.filename == some("blob.bin")
    doAssert parts[0].meta.headers["Content-Type"] == "application/octet-stream"
    doAssert parts[0].data == safeBinaryPayload
    doAssert parts[1].meta.name == "empty"
    doAssert parts[1].data == ""
    doAssert parts[2].meta.name == "crlf"
    doAssert parts[2].data == "\r\n"
    doAssert parts[3].meta.name == "tail"
    doAssert parts[3].data == "ok"
    doAssert parts[3].meta.headers == @[
      ("Content-Disposition", "form-data; name=\"tail\""),
      ("Dummy-Header", "42"),
      ("Broken-Header", "")
    ]

  # Parity check against decodeMultipart
  let req = makeRequest(ct, body)
  try:
    let legacy = req.decodeMultipart()
    let streamed = streamDecode(ct, body, 7)
    doAssert legacy.len == streamed.len
    for i in 0 ..< legacy.len:
      doAssert legacy[i].name == streamed[i].meta.name
      doAssert legacy[i].filename == streamed[i].meta.filename
      doAssert legacy[i].headers == streamed[i].meta.headers
      let legacyData =
        if legacy[i].data.isSome:
          let (s, e) = legacy[i].data.get
          req.body[s .. e]
        else:
          ""
      doAssert legacyData == streamed[i].data
  finally:
    freeRequest(req)

block: # filename before name & quoted semicolons / escapes
  let ct = "multipart/form-data; boundary=123"
  template partWith(disp: string): string =
    "--123\r\nContent-Disposition: " & disp & "\r\n\r\nval\r\n--123--"

  for sz in [1, 3, 7, 64]:
    let p1 = streamDecode(
      ct,
      partWith("form-data; filename=\"evil.txt\"; name=\"real_field\""),
      sz
    )
    doAssert p1.len == 1
    doAssert p1[0].meta.name == "real_field"
    doAssert p1[0].meta.filename == some("evil.txt")
    doAssert p1[0].data == "val"

    let p2 = streamDecode(
      ct,
      partWith("form-data; filename=\"foo; name=\\\"bar\\\"; baz\"; name=\"real\""),
      sz
    )
    doAssert p2.len == 1
    doAssert p2[0].meta.name == "real"
    doAssert p2[0].meta.filename == some("foo; name=\"bar\"; baz")

    doAssertRaises QummyError:
      discard streamDecode(ct, partWith("form-data; filename=\"foo; name=bar\""), sz)

    doAssertRaises QummyError:
      discard streamDecode(ct, partWith("form-data; name=\"unclosed"), sz)

block: # Bounds enforcement: maxParts, maxPartHeaders, maxPartHeadersLen
  let ct = "multipart/form-data; boundary=123"

  proc makeParts(n: int): string =
    for i in 0 ..< n:
      result &= "--123\r\nContent-Disposition: form-data; name=\"p" & $i & "\"\r\n\r\nv" & $i & "\r\n"
    result &= "--123--"

  for sz in [1, 3, 7, 64]:
    let ok3 = streamDecode(ct, makeParts(3), sz, maxParts = 3)
    doAssert ok3.len == 3
    doAssertRaises BadRequestError:
      discard streamDecode(ct, makeParts(4), sz, maxParts = 3)

  proc partWithHeaders(count: int): string =
    result = "--123\r\nContent-Disposition: form-data; name=\"a\"\r\n"
    for i in 1 ..< count:
      result &= "X-H" & $i & ": 1\r\n"
    result &= "\r\nval\r\n--123--"

  for sz in [1, 7, 64]:
    let ok64 = streamDecode(ct, partWithHeaders(64), sz, maxPartHeaders = 64)
    doAssert ok64.len == 1 and ok64[0].meta.headers.len == 64
    doAssertRaises BadRequestError:
      discard streamDecode(ct, partWithHeaders(65), sz, maxPartHeaders = 64)

  proc partWithHeaderBytes(totalBytes: int): string =
    let
      first = "Content-Disposition: form-data; name=\"a\"\r\n"
      prefix = "X-Pad: "
      padLen = totalBytes - first.len - prefix.len - 2
    doAssert padLen >= 0
    "--123\r\n" & first & prefix & repeat('a', padLen) & "\r\n\r\nval\r\n--123--"

  for sz in [1, 7, 64]:
    let ok8k = streamDecode(ct, partWithHeaderBytes(8192), sz, maxPartHeadersLen = 8192)
    doAssert ok8k.len == 1 and ok8k[0].data == "val"
    doAssertRaises BadRequestError:
      discard streamDecode(ct, partWithHeaderBytes(8193), sz, maxPartHeadersLen = 8192)
    doAssertRaises BadRequestError:
      discard streamDecode(ct, "--123\r\nX-Big: " & repeat('a', 9000), sz, maxPartHeadersLen = 8192)

block: # Truncated streams & malformed epilogues raise QummyError
  let ct = "multipart/form-data; boundary=123"
  let truncatedCases = [
    "",
    "--12",
    "--123",
    "--123-",
    "--123\r",
    "--123\r\n",
    "--123\r\nContent-Disposition: form-data; name=\"a\"",
    "--123\r\nContent-Disposition: form-data; name=\"a\"\r\n",
    "--123\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n",
    "--123\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nhello",
    "--123\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nhello\r\n--123",
    "--123\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nhello\r\n--123-",
    "--123--\r",
    "--123--X",
    "--123--\r\nX",
    "--123\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n--123--"
  ]
  for bad in truncatedCases:
    for sz in [1, 3, 7, 64]:
      doAssertRaises QummyError:
        discard streamDecode(ct, bad, sz)

  # Prefix fuzzing: every strict prefix of a valid body must raise QummyError
  let valid =
    "--123\r\nContent-Disposition: form-data; name=\"a\"; filename=\"f.bin\"\r\n\r\n" &
    "payload\r\n--123\r\nContent-Disposition: form-data; name=\"b\"\r\n\r\n2\r\n--123--"
  for cut in 0 ..< valid.len:
    doAssertRaises QummyError:
      discard streamDecode(ct, valid[0 ..< cut], 3)

block: # decodeMultipartToDir: spilling, path-traversal safety, cleanup, and error cleanup
  let tempDir = getTempDir() / ("qummy_mp_test_" & $getCurrentProcessId())
  if dirExists(tempDir):
    removeDir(tempDir)
  createDir(tempDir)
  try:
    let
      ct = "multipart/form-data; boundary=SPILL"
      smallData = "hello-small"
      exactData = repeat('E', 64)
      largeChunk = "0123456789\x00--SPILL--mid\xFF"
      largeData = repeat(largeChunk, 4000) # > 96 KB, spans multiple 64 KB chunks
      body =
        "--SPILL\r\n" &
        "Content-Disposition: form-data; name=\"empty\"\r\n\r\n\r\n" &
        "--SPILL\r\n" &
        "Content-Disposition: form-data; name=\"small\"\r\n\r\n" &
        smallData & "\r\n" &
        "--SPILL\r\n" &
        "Content-Disposition: form-data; name=\"exact\"\r\n\r\n" &
        exactData & "\r\n" &
        "--SPILL\r\n" &
        "Content-Disposition: form-data; name=\"upload\"; filename=\"../../etc/passwd\"\r\n" &
        "Content-Type: application/octet-stream\r\n\r\n" &
        largeData & "\r\n" &
        "--SPILL--\r\n"

    block: # Normal spill + traversal filename safety + cleanup()
      let req = makeRequest(ct, body)
      try:
        let entries = decodeMultipartToDir(req, tempDir, memoryThreshold = 64)
        try:
          doAssert entries.len == 4
          doAssert entries[0].name == "empty"
          doAssert entries[0].size == 0
          doAssert entries[0].data == ""
          doAssert entries[0].tempFilePath.isNone

          doAssert entries[1].name == "small"
          doAssert entries[1].size == smallData.len
          doAssert entries[1].data == smallData
          doAssert entries[1].tempFilePath.isNone

          doAssert entries[2].name == "exact"
          doAssert entries[2].size == 64
          doAssert entries[2].data == exactData
          doAssert entries[2].tempFilePath.isNone

          doAssert entries[3].name == "upload"
          doAssert entries[3].filename == some("../../etc/passwd")
          doAssert entries[3].headers["Content-Type"] == "application/octet-stream"
          doAssert entries[3].size == largeData.len
          doAssert entries[3].data == ""
          doAssert entries[3].tempFilePath.isSome

          let spillPath = entries[3].tempFilePath.get
          doAssert parentDir(spillPath) == tempDir
          doAssert "passwd" notin extractFilename(spillPath)
          doAssert ".." notin extractFilename(spillPath)
          doAssert fileExists(spillPath)
          doAssert readFile(spillPath) == largeData
          when defined(posix):
            let perms = getFilePermissions(spillPath)
            doAssert perms == {fpUserRead, fpUserWrite}
        finally:
          cleanup(entries)
          # Second cleanup is idempotent
          cleanup(entries)
        doAssert listDirEntries(tempDir).len == 0
      finally:
        freeRequest(req)

    block: # MultipartConfig overload decodes the same as the parameter call
      let req = makeRequest(ct, body)
      try:
        let
          byParams = decodeMultipartToDir(req, tempDir, memoryThreshold = 64)
          byConfig = decodeMultipartToDir(
            req, MultipartConfig(tempDir: tempDir, memoryThreshold: 64))
        try:
          doAssert byConfig.len == byParams.len
          for i in 0 ..< byParams.len:
            doAssert byConfig[i].name == byParams[i].name
            doAssert byConfig[i].size == byParams[i].size
            doAssert byConfig[i].data == byParams[i].data
            doAssert byConfig[i].tempFilePath.isSome ==
              byParams[i].tempFilePath.isSome
          doAssert readFile(byConfig[3].tempFilePath.get) == largeData
          doAssert MultipartConfig().maxParts == 256
          doAssert MultipartConfig().memoryThreshold == 64 * 1024
        finally:
          cleanup(byParams)
          cleanup(byConfig)
        doAssert listDirEntries(tempDir).len == 0
      finally:
        freeRequest(req)

    block: # Automatic temp-file cleanup on malformed trailing part
      let badTrailingBody =
        "--SPILL\r\n" &
        "Content-Disposition: form-data; name=\"big1\"; filename=\"a.bin\"\r\n\r\n" &
        repeat('X', 200) & "\r\n" &
        "--SPILL\r\n" &
        "Content-Disposition: invalid-disposition\r\n\r\n" &
        "oops\r\n" &
        "--SPILL--"
      let req = makeRequest(ct, badTrailingBody)
      try:
        doAssertRaises QummyError:
          discard decodeMultipartToDir(req, tempDir, memoryThreshold = 32)
        doAssert listDirEntries(tempDir).len == 0
      finally:
        freeRequest(req)

    block: # Automatic temp-file cleanup when truncated mid-second-spilled-part
      let truncatedSpillBody =
        "--SPILL\r\n" &
        "Content-Disposition: form-data; name=\"big1\"\r\n\r\n" &
        repeat('A', 200) & "\r\n" &
        "--SPILL\r\n" &
        "Content-Disposition: form-data; name=\"big2\"\r\n\r\n" &
        repeat('B', 200)
      let req = makeRequest(ct, truncatedSpillBody)
      try:
        doAssertRaises QummyError:
          discard decodeMultipartToDir(req, tempDir, memoryThreshold = 32)
        doAssert listDirEntries(tempDir).len == 0
      finally:
        freeRequest(req)

    block: # Automatic temp-file cleanup when maxParts exceeded after spill
      let tooManyPartsBody =
        "--SPILL\r\n" &
        "Content-Disposition: form-data; name=\"big1\"\r\n\r\n" &
        repeat('C', 200) & "\r\n" &
        "--SPILL\r\n" &
        "Content-Disposition: form-data; name=\"p2\"\r\n\r\nok\r\n" &
        "--SPILL--"
      let req = makeRequest(ct, tooManyPartsBody)
      try:
        doAssertRaises BadRequestError:
          discard decodeMultipartToDir(req, tempDir, memoryThreshold = 32, maxParts = 1)
        doAssert listDirEntries(tempDir).len == 0
      finally:
        freeRequest(req)

    block: # gcsafe verification
      let req = makeRequest(ct, body)
      try:
        doAssert checkGcSafe(req, tempDir) == 4
        doAssert listDirEntries(tempDir).len == 0
      finally:
        freeRequest(req)
  finally:
    if dirExists(tempDir):
      removeDir(tempDir)

block: # Overlapping lookback-tail shift (buf.len < 2 * (m - 1))
  # With a 32-byte boundary, m = crlfBoundary.len = 36 and m - 1 = 35.
  # Feeding 4-byte chunks keeps parser.buf.len <= 39 < 2 * (m - 1) = 70, so
  # shifting the 35-byte tail down by safeLen (<= 4) overlaps source and dest.
  let
    boundary = "OVERLAP_BOUNDARY_0123456789ABCDE"
    ct = "multipart/form-data; boundary=" & boundary
    payload = repeat("abcdefghij0123456789", 25)
    body =
      "--" & boundary & "\r\n" &
      "Content-Disposition: form-data; name=\"overlap\"\r\n\r\n" &
      payload & "\r\n" &
      "--" & boundary & "--\r\n"
  for sz in [1, 2, 4, 8, 17]:
    let parts = streamDecode(ct, body, sz)
    doAssert parts.len == 1, "chunkSize=" & $sz
    doAssert parts[0].meta.name == "overlap"
    doAssert parts[0].data == payload

echo "test_multipart_stream: OK"
