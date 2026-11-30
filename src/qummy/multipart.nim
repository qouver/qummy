import ../qummy, std/strutils, std/options

export options

const
  # RFC 2046 5.1.1: a boundary is at most 70 characters. It is built into the
  # delimiter and searched for in every entry, so a longer one is refused
  # before `realBoundary` exists.
  maxBoundaryLen = 70
  # A real form has a handful of parts. Every part is a pass over the body, so
  # a body with thousands of them is built to be walked rather than submitted;
  # this is the bound that stops the loop, and 256 is well clear of a real form.
  maxParts = 256
  # A multipart part normally carries one or two headers (Content-Disposition,
  # Content-Type). Without per-part caps, a 1 MB body packed with tiny header
  # lines triggers hundreds of thousands of allocations inside a single part.
  maxPartHeaders = 64
  maxPartHeadersLen = 8 * 1024

type MultipartEntry* = object
  name*: string
  filename*: Option[string] ## Client-supplied filename; untrusted (e.g. path traversal) and must be sanitized before filesystem use.
  data*: Option[(int, int)] ## The (start, last) of this entry's data in the request body.
  headers*: HttpHeaders

proc decodeMultipart*(request: Request): seq[MultipartEntry] {.raises: [QummyError].} =

  template raiseInvalidContentType() =
    raise newException(QummyError, "Invalid Content-Type header for multipart")

  template raiseInvalidBody(extra = "") =
    var msg = "Invalid multipart body"
    if extra != "":
      msg &= ", " & extra
    raise newException(QummyError, move msg)

  var contentType = request.headers["Content-Type"]

  # Wolfram HTTPClient in Wolfram Language uses a comma instead of
  # a semicolon: multipart/form-data, boundary=vTd41rxm1e7O
  if request.headers["User-Agent"].startsWith("Wolfram HTTPClient"):
    contentType = contentType.replace(
      "multipart/form-data,",
      "multipart/form-data;"
    )

  let first = contentType.split(';', maxsplit = 1)

  if cmpIgnoreCase(first[0], "multipart/form-data") != 0 or first.len != 2:
    raiseInvalidContentType()

  let second = first[1].split("boundary=", maxsplit = 1)

  if second.len != 2:
    raiseInvalidContentType()

  var boundary = second[1]
  if boundary.len >= 2:
    # Remove quotes from around boundary if present
    # https://www.rfc-editor.org/rfc/rfc2046.html#section-5.1.1
    if boundary[0] == '"' and boundary[^1] == '"':
      boundary = boundary[1 ..< ^1]

  if boundary.len == 0:
    raiseInvalidContentType()

  if boundary.len > maxBoundaryLen:
    raise newException(
      BadRequestError,
      "Multipart boundary longer than " & $maxBoundaryLen & " characters"
    )

  let
    realBoundary = "--" & boundary
    crlfBoundary = "\r\n" & realBoundary

  var i: int
  while true:
    # Decodes one entry per iteration
    if result.len >= maxParts:
      raise newException(
        BadRequestError,
        "Multipart body has more than " & $maxParts & " parts"
      )
    var entry: MultipartEntry

    # Ensure we have room for a boundary line
    if i + realBoundary.len + 2 > request.body.len:
      raiseInvalidBody("no room for boundary line")

    # Each entry must start with a boundary
    if not equalMem(
      request.body[i].addr,
      realBoundary.cstring,
      realBoundary.len
    ):
      raiseInvalidBody("entry does not start with boundary")

    i += realBoundary.len

    # Is this the multipart end marker?
    if request.body[i] == '-' and request.body[i + 1] == '-':
      i += 2
      # We should be at the end of the request body
      if i == request.body.len:
        break
      # If we are not, allow \r\n at the end of the request body
      if request.body.len == i + 2:
        if request.body[i] == '\r' and request.body[i + 1] == '\n':
          break
      # Something is wrong
      raiseInvalidBody("error with multipart body end marker")

    # This is a multipart entry

    # Ensure the boundary line ends with \r\n
    if request.body[i] != '\r' or request.body[i + 1] != '\n':
      raiseInvalidBody("boundary line does not end with \\r\\n")

    i += 2

    block: # Entry headers
      var headerBytes = 0
      while true:
        if i >= request.body.len:
          raiseInvalidBody("header line does not end with \\r\\n")

        let
          remaining = maxPartHeadersLen - headerBytes
          searchLast = min(request.body.len - 1, i + max(remaining, 2) - 1)
          lineEnd = request.body.find("\r\n", start = i, last = searchLast)
        if lineEnd == -1:
          if request.body.len - i > remaining:
            raise newException(
              BadRequestError,
              "Multipart part headers longer than " & $maxPartHeadersLen & " bytes"
            )
          raiseInvalidBody("header line does not end with \\r\\n")

        if lineEnd == i:
          # No more headers
          i += 2
          break

        if entry.headers.len >= maxPartHeaders:
          raise newException(
            BadRequestError,
            "Multipart part has more than " & $maxPartHeaders & " headers"
          )

        headerBytes += (lineEnd - i) + 2
        if headerBytes > maxPartHeadersLen:
          raise newException(
            BadRequestError,
            "Multipart part headers longer than " & $maxPartHeadersLen & " bytes"
          )

        # A header line
        let
          header = request.body[i ..< lineEnd]
          parts = header.split(':', maxsplit = 1)
        if parts.len == 2:
          entry.headers.add((parts[0].strip(), parts[1].strip()))
        else:
          # Malformed header, include it for debugging purposes
          entry.headers.add((header, ""))

        i = lineEnd + 2

    # Entry data here

    let nextBoundary =
      if i < request.body.len:
        request.body.find(crlfBoundary, start = i)
      else:
        -1
    if nextBoundary == -1:
      raiseInvalidBody("entry missing next boundary")

    if nextBoundary > i:
      entry.data = some((i, nextBoundary - 1))

    i = nextBoundary + 2

    result.add(move entry)

  template raiseInvalidContentDisposition() =
    raise newException(QummyError, "Invalid Content-Disposition header")

  const ows = {' ', '\t'}

  proc eqIgnoreCase(s: string, start, stop: int, target: string): bool =
    if stop - start != target.len:
      return false
    for idx in 0 ..< target.len:
      if toLowerAscii(s[start + idx]) != toLowerAscii(target[idx]):
        return false
    true

  proc formDataValue(contentDisposition, name: string): Option[string] =
    var pos = contentDisposition.find(';')
    if pos == -1:
      return none(string)

    while pos < contentDisposition.len:
      # Move past ';' and skip optional whitespace
      inc pos
      while pos < contentDisposition.len and contentDisposition[pos] in ows:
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
      while keyEnd > keyStart and contentDisposition[keyEnd - 1] in ows:
        dec keyEnd

      let isMatch =
        result.isNone and eqIgnoreCase(contentDisposition, keyStart, keyEnd, name)

      # Move past '=' and skip optional whitespace
      inc pos
      while pos < contentDisposition.len and contentDisposition[pos] in ows:
        inc pos

      if pos < contentDisposition.len and contentDisposition[pos] == '"':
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
        while pos < contentDisposition.len and contentDisposition[pos] in ows:
          inc pos
        if pos < contentDisposition.len and contentDisposition[pos] != ';':
          raiseInvalidContentDisposition()
        if isMatch:
          result = some(move value)
      else:
        let valStart = pos
        while pos < contentDisposition.len and contentDisposition[pos] != ';':
          inc pos
        var valEnd = pos
        while valEnd > valStart and contentDisposition[valEnd - 1] in ows:
          dec valEnd
        if isMatch and valEnd > valStart:
          result = some(contentDisposition[valStart ..< valEnd])

  for entry in result.mitems:
    let contentDisposition = entry.headers["Content-Disposition"]
    let firstSemi = contentDisposition.find(';')
    if firstSemi == -1:
      raiseInvalidContentDisposition()
    var dispEnd = firstSemi
    while dispEnd > 0 and contentDisposition[dispEnd - 1] in ows:
      dec dispEnd
    if not eqIgnoreCase(contentDisposition, 0, dispEnd, "form-data"):
      raiseInvalidContentDisposition()
    var entryName = contentDisposition.formDataValue("name")
    if not entryName.isSome:
      raiseInvalidContentDisposition() # A name is required
    entry.name = move entryName.get
    entry.filename = contentDisposition.formDataValue("filename")
