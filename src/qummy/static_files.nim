## Static file serving over `sendfile` (`respondFile`, `staticDirHandler`).
##
## The containment check works on the *opened* descriptor: open, `fstat` that
## it is a regular file, then resolve the descriptor's own canonical path and
## require it under the canonical root. Resolving the path first and opening
## after is a TOCTOU race a symlink swap wins; this direction closes it.

import ./common, ./server_types, ./response_io, std/[
  os, strutils, times, uri
], webby/httpheaders
export times

when defined(posix) and not defined(nimdoc):
  import posix

const
  maxResolvedPathLen = 4096
  httpDayNames = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
  httpMonthNames = [
    "Jan", "Feb", "Mar", "Apr", "May", "Jun",
    "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"
  ]

type
  StaticDirConfig* = object
    indexFile*: string
    allowDotfiles*: bool
    cacheControl*: string
    enableEtag*: bool
    enableRange*: bool

proc defaultStaticDirConfig*(): StaticDirConfig {.raises: [], gcsafe.} =
  ## Returns the defaults `staticDirHandler` uses: no dotfiles, one hour of
  ## caching, and both `ETag` and `Range` handling on.
  StaticDirConfig(
    indexFile: "index.html",
    allowDotfiles: false,
    cacheControl: "public, max-age=3600",
    enableEtag: true,
    enableRange: true
  )

proc mimeTypeForExt*(ext: string): string {.raises: [], gcsafe.} =
  ## Returns the content type for a lower-case extension including the dot, or
  ## `application/octet-stream` when it is not a type this module knows.
  case ext
  of ".html", ".htm": "text/html; charset=utf-8"
  of ".css": "text/css; charset=utf-8"
  of ".js", ".mjs": "text/javascript; charset=utf-8"
  of ".json": "application/json; charset=utf-8"
  of ".txt", ".md": "text/plain; charset=utf-8"
  of ".xml": "application/xml; charset=utf-8"
  of ".csv": "text/csv; charset=utf-8"
  of ".svg": "image/svg+xml"
  of ".png": "image/png"
  of ".jpg", ".jpeg": "image/jpeg"
  of ".gif": "image/gif"
  of ".webp": "image/webp"
  of ".avif": "image/avif"
  of ".ico": "image/x-icon"
  of ".woff": "font/woff"
  of ".woff2": "font/woff2"
  of ".ttf": "font/ttf"
  of ".otf": "font/otf"
  of ".pdf": "application/pdf"
  of ".wasm": "application/wasm"
  of ".zip": "application/zip"
  of ".mp4": "video/mp4"
  of ".webm": "video/webm"
  of ".mp3": "audio/mpeg"
  else: "application/octet-stream"

when defined(posix) and not defined(nimdoc):
  var
    oDirectory {.importc: "O_DIRECTORY", header: "<fcntl.h>", nodecl.}: cint
    oNofollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>", nodecl.}: cint
    atSymlinkNofollow {.importc: "AT_SYMLINK_NOFOLLOW", header: "<fcntl.h>", nodecl.}: cint

  proc closeFd(fd: cint) {.importc: "close", header: "<unistd.h>".}
  proc openatFd(dirfd: cint, path: cstring, flags: cint): cint {.
    importc: "openat", header: "<fcntl.h>", varargs.}
  proc fstatatFd(dirfd: cint, path: cstring, st: var Stat, flags: cint): cint {.
    importc: "fstatat", header: "<sys/stat.h>".}
  proc readlinkatFd(dirfd: cint, path: cstring, buf: cstring, bufsize: int): int {.
    importc: "readlinkat", header: "<unistd.h>".}

  proc canonicalFdPath(fd: cint): string {.raises: [].} =
    ## The canonical path of an already opened descriptor, so the check is on
    ## the file that will actually be read, not on a name that can be swapped.
    when defined(linux):
      let procPath = "/proc/self/fd/" & $fd
      var buffer = newString(maxResolvedPathLen)
      let n = readlink(procPath.cstring, buffer.cstring, buffer.len)
      if n > 0 and n < buffer.len:
        buffer.setLen(n)
        return buffer
    elif defined(macosx):
      var buffer = newString(maxResolvedPathLen)
      # fcntl is variadic, so it cannot be imported with the path typed; the
      # wrapper takes the two fixed arguments and the pointer as varargs.
      proc fcntlGetPath(fd, cmd: cint, path: pointer): cint {.
        importc: "fcntl", header: "<fcntl.h>", varargs.}
      const F_GETPATH = 50
      if fcntlGetPath(fd, F_GETPATH, buffer[0].addr) == 0:
        let n = buffer.find('\0')
        if n > 0:
          buffer.setLen(n)
          return buffer
    ""

  proc isFdExhausted(): bool {.inline, raises: [].} =
    let err = osLastError().cint
    err == EMFILE or err == ENFILE

  proc appendPathParts(dest: var seq[string], path: string) {.inline, raises: [].} =
    for seg in path.split('/'):
      if seg.len > 0 and seg != ".":
        dest.add seg

  proc resolveStaticFile(
    rootDir: string,
    relativePath: string,
    config: StaticDirConfig
  ): tuple[fd: cint, size: int64, mtime: int64, canonical: string, fdExhausted: bool] {.
    raises: [].} =
    ## Traverses `relativePath` component-wise from a pinned `rootDir` fd using
    ## `openat`/`O_NOFOLLOW`, rejecting escapes, special files, and disallowed
    ## dotfiles before opening regular files and re-verifying on the descriptor.
    result.fd = -1
    var rootBuffer = newString(maxResolvedPathLen)
    if realpath(rootDir.cstring, rootBuffer.cstring) == nil:
      return
    let nulPos = rootBuffer.find('\0')
    if nulPos <= 0:
      return
    rootBuffer.setLen(nulPos)
    let root = rootBuffer
    let canonicalRoot = if root[^1] == DirSep: root else: root & DirSep

    let rootFd = posix.open(root.cstring, O_RDONLY or oDirectory or O_CLOEXEC, 0.Mode)
    if rootFd < 0:
      result.fdExhausted = isFdExhausted()
      return
    defer: closeFd(rootFd)

    var
      parts, dirParts: seq[string]
      curFd = rootFd
      idx = 0
      hopsLeft = 16
      appendedIndex = false
      fd: cint = -1
      statBuf: Stat
    defer:
      if curFd != rootFd and curFd >= 0:
        closeFd(curFd)

    proc tryAppendIndex(): bool =
      if appendedIndex or config.indexFile.len == 0:
        return false
      appendedIndex = true
      appendPathParts(parts, config.indexFile)
      parts.len > idx

    appendPathParts(parts, relativePath)
    if parts.len == 0 and not tryAppendIndex():
      return

    while idx < parts.len:
      let seg = parts[idx]
      if seg == ".." or seg.len == 0 or
        fstatatFd(curFd, seg.cstring, statBuf, atSymlinkNofollow) < 0:
        return
      if S_ISLNK(statBuf.st_mode):
        if hopsLeft <= 0:
          return
        dec hopsLeft
        var linkBuf = newString(maxResolvedPathLen)
        let n = readlinkatFd(curFd, seg.cstring, linkBuf.cstring, linkBuf.len)
        if n <= 0 or n >= linkBuf.len:
          return
        linkBuf.setLen(n)
        var nextParts: seq[string]
        if linkBuf[0] == '/':
          if linkBuf.startsWith(canonicalRoot):
            linkBuf = linkBuf[canonicalRoot.len .. ^1]
          elif linkBuf == root:
            linkBuf.setLen(0)
          else:
            return
        else:
          nextParts = dirParts
        for s in linkBuf.split('/'):
          if s == "..":
            if nextParts.len == 0:
              return
            nextParts.setLen(nextParts.len - 1)
          elif s.len > 0 and s != ".":
            nextParts.add s
        for k in idx + 1 ..< parts.len:
          nextParts.add parts[k]
        if curFd != rootFd:
          closeFd(curFd)
          curFd = rootFd
        dirParts.setLen(0)
        parts = nextParts
        idx = 0
        if parts.len == 0 and not tryAppendIndex():
          return
        continue
      let isLast = idx == parts.len - 1
      if S_ISDIR(statBuf.st_mode):
        let nextFd = openatFd(
          curFd, seg.cstring, O_RDONLY or oDirectory or oNofollow or O_CLOEXEC
        )
        if nextFd < 0:
          result.fdExhausted = isFdExhausted()
          return
        if curFd != rootFd:
          closeFd(curFd)
        curFd = nextFd
        dirParts.add seg
        inc idx
        if isLast and not tryAppendIndex():
          return
        continue
      if not isLast or not S_ISREG(statBuf.st_mode):
        return
      fd = openatFd(
        curFd, seg.cstring, O_RDONLY or oNofollow or O_CLOEXEC or O_NONBLOCK
      )
      if fd < 0:
        result.fdExhausted = isFdExhausted()
        return
      break

    if fd < 0 or fstat(fd, statBuf) < 0 or not S_ISREG(statBuf.st_mode):
      if fd >= 0: closeFd(fd)
      return

    let canonical = canonicalFdPath(fd)
    # canonicalRoot ends in a separator, so a sibling directory whose name
    # merely starts with the root's name cannot pass.
    if canonical.len == 0 or not canonical.startsWith(canonicalRoot):
      closeFd(fd)
      return
    if not config.allowDotfiles:
      for seg in canonical[canonicalRoot.len .. ^1].split(DirSep):
        if seg.len > 0 and seg[0] == '.':
          closeFd(fd)
          return

    result.fd = fd
    result.size = statBuf.st_size.int64
    result.mtime = statBuf.st_mtim.tv_sec.int64
    result.canonical = canonical

proc httpDateOf(epochSeconds: int64): string {.raises: [], gcsafe.} =
  ## Formats an RFC 9110 IMF-fixdate `Last-Modified` timestamp.
  let t = fromUnix(epochSeconds).utc
  let md = t.monthday.int
  result = httpDayNames[(ord(t.weekday) + 1) mod 7] & ", " &
    (if md < 10: "0" else: "") & $md & " " &
    httpMonthNames[t.month.ord - 1] & " " & $t.year & " " &
    (if t.hour < 10: "0" else: "") & $t.hour & ":" &
    (if t.minute < 10: "0" else: "") & $t.minute & ":" &
    (if t.second < 10: "0" else: "") & $t.second & " GMT"

proc parseTwoDigits(s: string, i: int): int {.inline, raises: [], gcsafe.} =
  if s[i] notin {'0'..'9'} or s[i + 1] notin {'0'..'9'}:
    return -1
  (ord(s[i]) - ord('0')) * 10 + (ord(s[i + 1]) - ord('0'))

proc findThreeChar(
  s: string,
  i: int,
  names: openArray[string]
): int {.inline, raises: [], gcsafe.} =
  for idx, lit in names:
    if s[i] == lit[0] and s[i + 1] == lit[1] and s[i + 2] == lit[2]:
      return idx
  -1

proc parseHttpDate(value: string): int64 {.raises: [], gcsafe.} =
  ## Strict allocation-free RFC 9110 IMF-fixdate parser (`ddd, dd MMM yyyy HH:mm:ss GMT`).
  ## Malformed dates return -1, which never matches and so never answers 304.
  var lo = 0
  var hi = value.len - 1
  while lo <= hi and value[lo] in {' ', '\t', '\r', '\n'}: inc lo
  while hi >= lo and value[hi] in {' ', '\t', '\r', '\n'}: dec hi
  if hi - lo + 1 != 29 or
    value[lo + 3] != ',' or value[lo + 4] != ' ' or
    value[lo + 7] != ' ' or value[lo + 11] != ' ' or
    value[lo + 16] != ' ' or value[lo + 19] != ':' or
    value[lo + 22] != ':' or value[lo + 25] != ' ' or
    value[lo + 26] != 'G' or value[lo + 27] != 'M' or value[lo + 28] != 'T':
    return -1
  if findThreeChar(value, lo, httpDayNames) < 0:
    return -1
  let month = findThreeChar(value, lo + 8, httpMonthNames) + 1
  if month == 0:
    return -1
  let
    day = parseTwoDigits(value, lo + 5)
    yearHi = parseTwoDigits(value, lo + 12)
    yearLo = parseTwoDigits(value, lo + 14)
    hour = parseTwoDigits(value, lo + 17)
    minute = parseTwoDigits(value, lo + 20)
    second = parseTwoDigits(value, lo + 23)
  if day < 1 or yearHi < 0 or yearLo < 0 or
    hour < 0 or hour > 23 or minute < 0 or minute > 59 or
    second < 0 or second > 59:
    return -1
  let year = yearHi * 100 + yearLo
  if year < 1970:
    return -1
  let isLeap = (year mod 4 == 0 and year mod 100 != 0) or (year mod 400 == 0)
  const monthLengths = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
  let maxDay = if month == 2 and isLeap: 29 else: monthLengths[month - 1]
  if day > maxDay:
    return -1
  # Howard Hinnant days-from-civil algorithm (exact for year >= 1970).
  let
    y = int64(year - (if month <= 2: 1 else: 0))
    era = y div 400
    yoe = y - era * 400
    mAdj = int64(if month > 2: month - 3 else: month + 9)
    doy = (153 * mAdj + 2) div 5 + int64(day) - 1
    doe = yoe * 365 + yoe div 4 - yoe div 100 + doy
    days = era * 146097 + doe - 719468
  days * 86400 + int64(hour) * 3600 + int64(minute) * 60 + int64(second)

proc weakEtag(size, mtime: int64): string {.raises: [], gcsafe.} =
  ## A weak validator built from the size and mtime: cheap, and correct for a
  ## file that is replaced rather than edited in place.
  "W/\"" & toHex(mtime, 16) & "-" & toHex(size, 16) & "\""

proc unquoteEtag(value: string): string {.raises: [], gcsafe.} =
  if value.startsWith("W/"):
    value[2 .. ^1]
  else:
    value

proc matchesIfNoneMatch(headerValue, etag: string): bool {.raises: [], gcsafe.} =
  let target = unquoteEtag(etag)
  for part in headerValue.split(','):
    let candidate = part.strip()
    if candidate == "*" or (candidate.len > 0 and unquoteEtag(candidate) == target):
      return true
  false

proc parseRange(
  header: string,
  size: int64
): tuple[status: int, first, last: int64] {.raises: [].} =
  ## Parses one `bytes=` range into `206` bounds, `416` when it cannot be
  ## satisfied, or `200` meaning serve the whole file. Multi-range requests
  ## fall back to `200`: a multipart/byteranges body is more machinery than a
  ## static handler needs, and RFC 9110 allows ignoring a `Range`.
  result = (200, 0'i64, size - 1)
  if not header.startsWith("bytes="):
    return
  let spec = header[6 .. ^1].strip()
  if ',' in spec or spec.len == 0:
    return
  let dash = spec.find('-')
  if dash < 0:
    return
  let
    firstText = spec[0 ..< dash].strip()
    lastText = spec[dash + 1 .. ^1].strip()

  var first, last: int64
  try:
    if firstText.len == 0:
      # `bytes=-500` is the last 500 bytes.
      let suffix = parseBiggestInt(lastText)
      if suffix <= 0:
        return (416, 0'i64, 0'i64)
      first = max(size - suffix, 0'i64)
      last = size - 1
    else:
      first = parseBiggestInt(firstText)
      if first < 0:
        return
      last = if lastText.len > 0: parseBiggestInt(lastText) else: size - 1
      if last < first:
        return (416, 0'i64, 0'i64)
      last = min(last, size - 1)
  except ValueError:
    # PERF-6: an overflowing or non-numeric bound is not "the whole file"; the
    # range is ignored exactly like a malformed one.
    return
  if first >= size:
    return (416, 0'i64, 0'i64)
  result = (206, first, last)

when defined(posix) and not defined(nimdoc):
  proc respondFdExhausted(
    request: Request,
    headers: sink HttpHeaders = emptyHttpHeaders()
  ) {.raises: [], gcsafe.} =
    # PERF-3: out of descriptors is the server's condition, not a 404.
    if request.server.overloadRetryAfter > 0:
      headers["Retry-After"] = $request.server.overloadRetryAfter
    request.respond(503, headers)

  proc serveOpenedFile(
    request: Request,
    fd: cint,
    size: int64,
    mtime: int64,
    filePathForMime: string,
    headers: sink HttpHeaders,
    defaultCacheControl: string,
    enableEtag: bool,
    enableRange: bool
  ) {.raises: [], gcsafe.} =
    var fdOwned = true
    defer:
      if fdOwned:
        closeFd(fd)

    if headers["Content-Type"].len == 0:
      headers["Content-Type"] =
        mimeTypeForExt(splitFile(filePathForMime).ext.toLowerAscii)
    if headers["Cache-Control"].len == 0 and defaultCacheControl.len > 0:
      headers["Cache-Control"] = defaultCacheControl
    headers["Accept-Ranges"] = if enableRange: "bytes" else: "none"

    var etag = ""
    if enableEtag:
      etag = weakEtag(size, mtime)
      headers["ETag"] = etag
      headers["Last-Modified"] = httpDateOf(mtime)

    # RFC 9110 13.1.2 / 13.1.3: If-None-Match takes precedence over
    # If-Modified-Since; evaluate If-Modified-Since whenever If-None-Match is absent.
    let ifNoneMatch = request.headers["If-None-Match"]
    if etag.len > 0 and ifNoneMatch.len > 0 and
      matchesIfNoneMatch(ifNoneMatch, etag):
      request.respond(304, headers)
      return
    if ifNoneMatch.len == 0 and request.headers["If-Modified-Since"].len > 0:
      let since = parseHttpDate(request.headers["If-Modified-Since"])
      if since >= 0 and mtime <= since:
        request.respond(304, headers)
        return

    var
      status = 200
      first = 0'i64
      last = size - 1
    let rangeHeader = request.headers["Range"]
    if enableRange and rangeHeader.len > 0:
      # RFC 9110 13.1.5: If-Range uses strong comparison for entity-tags; a
      # weak ETag never matches, so the range is dropped.
      let ifRange = request.headers["If-Range"].strip()
      let useRange =
        if ifRange.len == 0: true
        elif ifRange.startsWith("W/"): false
        elif ifRange.startsWith("\""):
          etag.len > 0 and not etag.startsWith("W/") and ifRange == etag
        else:
          let parsedDate = parseHttpDate(ifRange)
          parsedDate >= 0 and parsedDate == mtime
      if useRange:
        (status, first, last) = parseRange(rangeHeader, size)
        if status == 416:
          headers["Content-Range"] = "bytes */" & $size
          headers["Content-Length"] = "0"
          request.respond(416, headers)
          return
        if status == 206:
          headers["Content-Range"] =
            "bytes " & $first & "-" & $last & "/" & $size

    let bodyLength = if size == 0: 0'i64 else: last - first + 1
    headers["Content-Length"] = $bodyLength

    if request.httpMethod == "HEAD" or bodyLength == 0:
      # RFC 9110 9.3.2: HEAD sends the same headers with no body, so the
      # descriptor has nothing left to do.
      request.respondFileFd(status, headers, -1, 0, 0)
      return

    fdOwned = false
    request.respondFileFd(status, headers, fd, first, bodyLength)

proc respondFile*(
  request: Request,
  filePath: string,
  headers: sink HttpHeaders = emptyHttpHeaders(),
  enableEtag = true,
  enableRange = true
) {.raises: [], gcsafe.} =
  ## Serves one file. `filePath` is opened as given: callers that build it from
  ## a request must go through `staticDirHandler` (or validate containment
  ## themselves), because this proc has no root to compare against.
  when defined(posix) and not defined(nimdoc):
    let fd = posix.open(
      filePath.cstring, O_RDONLY or O_CLOEXEC or O_NONBLOCK, 0.Mode
    )
    if fd < 0:
      if isFdExhausted():
        request.respondFdExhausted(headers)
      else:
        request.respond(404)
      return
    var statBuf: Stat
    if fstat(fd, statBuf) < 0 or not S_ISREG(statBuf.st_mode):
      closeFd(fd)
      request.respond(404)
      return
    request.serveOpenedFile(
      fd, statBuf.st_size.int64, statBuf.st_mtim.tv_sec.int64,
      filePath, headers, "public, max-age=3600", enableEtag, enableRange
    )
  else:
    # Windows has no sendfile path here; read the file and answer normally.
    try:
      let content = readFile(filePath)
      if headers["Content-Type"].len == 0:
        headers["Content-Type"] =
          mimeTypeForExt(splitFile(filePath).ext.toLowerAscii)
      request.respond(200, headers, content)
    except IOError:
      request.respond(404)

proc staticDirHandler*(
  rootDir: string,
  urlPrefix = "/",
  config: StaticDirConfig = defaultStaticDirConfig()
): RequestHandler {.raises: [QummyError].} =
  ## Returns a handler that serves files under `rootDir`. Requests outside
  ## `urlPrefix` and any path that would escape the root answer 404.
  when not defined(posix) or defined(nimdoc):
    raise newException(QummyError, "staticDirHandler requires a POSIX target")
  else:
    let
      root =
        try: rootDir.expandFilename
        except OSError: rootDir
      cfg = config
      prefix =
        if urlPrefix.len > 1 and urlPrefix[^1] == '/':
          urlPrefix[0 ..< urlPrefix.len - 1]
        else:
          urlPrefix
    result = proc(request: Request) {.gcsafe.} =
      if request.httpMethod notin ["GET", "HEAD"]:
        var allowHeaders: HttpHeaders
        allowHeaders["Allow"] = "GET, HEAD"
        request.respond(405, allowHeaders)
        return
      var path = request.path
      if path.len == 0 and request.uri.len > 0:
        let stopAt = request.uri.find({'?', '#'})
        let rawPath = if stopAt >= 0: request.uri[0 ..< stopAt] else: request.uri
        try:
          path = decodeUrl(rawPath, decodePlus = false)
        except ValueError:
          request.respond(400)
          return
      if prefix.len > 1:
        if not path.startsWith(prefix) or
          (path.len > prefix.len and path[prefix.len] != '/'):
          request.respond(404)
          return
        path = path[prefix.len .. ^1]
        if path.len == 0: path = "/"
      if path.contains('\0') or '\\' in path:
        request.respond(404)
        return
      var relative = path
      while relative.startsWith("/"):
        relative = relative[1 .. ^1]
      for segment in relative.split('/'):
        if segment == ".." or
          (not cfg.allowDotfiles and segment.len > 1 and segment[0] == '.'):
          request.respond(404)
          return
      let resolved = resolveStaticFile(
        root, if relative.len > 0: relative else: ".", cfg
      )
      if resolved.fd < 0:
        if resolved.fdExhausted: request.respondFdExhausted()
        else: request.respond(404)
        return
      var headers: HttpHeaders
      request.serveOpenedFile(
        resolved.fd, resolved.size, resolved.mtime, resolved.canonical,
        headers, cfg.cacheControl, cfg.enableEtag, cfg.enableRange
      )
