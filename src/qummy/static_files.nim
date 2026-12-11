## Static file serving over `sendfile` (`respondFile`, `staticDirHandler`).
##
## The containment check works on the *opened* descriptor: open, `fstat` that
## it is a regular file, then resolve the descriptor's own canonical path and
## require it under the canonical root. Resolving the path first and opening
## after is a TOCTOU race a symlink swap wins; this direction closes it.

import ./private/common, ./private/server_types, ./private/response_io, std/[
  os, strutils
], webby/httpheaders

when defined(posix) and not defined(nimdoc):
  import ./private/http_parse, ./private/static_encoding, posix

const
  maxResolvedPathLen = 4096
  defaultCacheControl = "public, max-age=3600"

type
  StaticDirConfig* = object
    indexFile*: string
    allowDotfiles*: bool
    cacheControl*: string
    enableEtag*: bool
    enableRange*: bool
    precompressedGzip*: bool = false
      ## Serve a `<path>.gz` sidecar when the client accepts `gzip`.
    precompressedBrotli*: bool = false
      ## Serve a `<path>.br` sidecar when the client accepts `br`.

proc defaultStaticDirConfig*(): StaticDirConfig {.raises: [], gcsafe.} =
  ## Returns the defaults `staticDirHandler` uses: no dotfiles, one hour of
  ## caching, and both `ETag` and `Range` handling on.
  StaticDirConfig(
    indexFile: "index.html",
    allowDotfiles: false,
    cacheControl: defaultCacheControl,
    enableEtag: true,
    enableRange: true,
    precompressedGzip: false,
    precompressedBrotli: false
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

  proc expandSymlink(
    curFd: cint,
    seg, root, canonicalRoot: string,
    dirParts, parts: seq[string],
    idx: int,
    hopsLeft: var int,
    nextParts: var seq[string]
  ): bool {.raises: [].} =
    ## Reads one symlink under `curFd` and resolves it into root-relative
    ## `nextParts`, enforcing `hopsLeft` and root containment.
    if hopsLeft <= 0:
      return false
    dec hopsLeft
    var linkBuf = newString(maxResolvedPathLen)
    let n = readlinkatFd(curFd, seg.cstring, linkBuf.cstring, linkBuf.len)
    if n <= 0 or n >= linkBuf.len:
      return false
    linkBuf.setLen(n)
    nextParts.setLen(0)
    if linkBuf[0] == '/':
      if linkBuf.startsWith(canonicalRoot):
        linkBuf = linkBuf[canonicalRoot.len .. ^1]
      elif linkBuf == root:
        linkBuf.setLen(0)
      else:
        return false
    else:
      nextParts = dirParts
    for s in linkBuf.split('/'):
      if s == "..":
        if nextParts.len == 0:
          return false
        nextParts.setLen(nextParts.len - 1)
      elif s.len > 0 and s != ".":
        nextParts.add s
    for k in idx + 1 ..< parts.len:
      nextParts.add parts[k]
    true

  proc resolveStaticFile(
    rootDir: string,
    relativePath: string,
    config: StaticDirConfig
  ): tuple[
    fd: cint,
    size: int64,
    mtime: int64,
    canonical: string,
    relPath: string,
    fdExhausted: bool
  ] {.raises: [].} =
    ## Traverses `relativePath` component-wise from a pinned `rootDir` fd using
    ## `openat`/`O_NOFOLLOW`, rejecting escapes, special files, and disallowed
    ## dotfiles before opening regular files and re-verifying on the descriptor.
    ## `relPath` is the final in-root path (index file and symlink expansion
    ## applied), used to locate precompressed sidecars.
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
      if not config.allowDotfiles and seg[0] == '.':
        # Per-segment check, so a symlink target that expands to a dotfile is
        # rejected even on POSIX targets with no descriptor-path lookup.
        return
      if S_ISLNK(statBuf.st_mode):
        var nextParts: seq[string]
        if not expandSymlink(
          curFd, seg, root, canonicalRoot, dirParts, parts, idx, hopsLeft,
          nextParts
        ):
          return
        if curFd != rootFd:
          closeFd(curFd)
          curFd = rootFd
        dirParts.setLen(0)
        parts = move nextParts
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

    if dirParts.len > 0:
      result.relPath = dirParts.join("/") & "/" & parts[idx]
    else:
      result.relPath = parts[idx]

    when defined(linux) or defined(macosx):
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
      result.canonical = canonical
    else:
      # POSIX without /proc/self/fd or F_GETPATH (FreeBSD, OpenBSD, NetBSD):
      # the component-wise openat(O_NOFOLLOW) walk from the pinned rootFd is
      # already the kernel-enforced containment proof, with dotfiles rejected
      # per segment above, so there is no descriptor path to re-verify.
      result.canonical = ""

    result.fd = fd
    result.size = statBuf.st_size.int64
    result.mtime = statBuf.st_mtim.tv_sec.int64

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
    # An overflowing or non-numeric bound is not "the whole file"; the range
    # is ignored exactly like a malformed one.
    return
  if first >= size:
    return (416, 0'i64, 0'i64)
  result = (206, first, last)

when defined(posix) and not defined(nimdoc):
  proc respondFdExhausted(
    request: Request,
    headers: sink HttpHeaders = emptyHttpHeaders()
  ) {.raises: [], gcsafe.} =
    # Out of descriptors is the server's condition, not a 404.
    if request.impl.server != nil and request.impl.server.config.overloadRetryAfter > 0:
      headers["Retry-After"] = $request.impl.server.config.overloadRetryAfter
    request.respond(503, headers)

  proc serveOpenedFile(
    request: Request,
    fd: cint,
    size: int64,
    mtime: int64,
    filePathForMime: string,
    headers: sink HttpHeaders,
    cacheControl: string,
    enableEtag: bool,
    enableRange: bool,
    etagVariant = ""
  ) {.raises: [], gcsafe.} =
    var fdOwned = true
    defer:
      if fdOwned:
        closeFd(fd)

    if headers["Content-Type"].len == 0:
      headers["Content-Type"] =
        mimeTypeForExt(splitFile(filePathForMime).ext.toLowerAscii)
    if headers["Cache-Control"].len == 0 and cacheControl.len > 0:
      headers["Cache-Control"] = cacheControl
    headers["Accept-Ranges"] = if enableRange: "bytes" else: "none"

    var etag = ""
    if enableEtag:
      etag = weakEtag(size, mtime, etagVariant)
      headers["ETag"] = etag
      headers["Last-Modified"] = formatHttpDate(mtime)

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
        elif ifRange.startsWith("W/") or ifRange.startsWith("\""): false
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
      filePath, headers, defaultCacheControl, enableEtag, enableRange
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
      if request.httpMethod != "GET" and request.httpMethod != "HEAD":
        var allowHeaders: HttpHeaders
        allowHeaders["Allow"] = "GET, HEAD"
        request.respond(405, allowHeaders)
        return
      var path = request.path
      if path.len == 0:
        request.respond(404)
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
      let relative = path.strip(leading = true, trailing = false, chars = {'/'})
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
      if cfg.precompressedBrotli or cfg.precompressedGzip:
        # The representation depends on Accept-Encoding even when this
        # request ends up served identity, so caches must key on it.
        headers["Vary"] = "Accept-Encoding"
        # RFC 9110 byte ranges address the identity representation; a Range
        # request always reads the uncompressed file.
        if request.headers["Range"].len == 0:
          let codings = negotiateEncodings(
            request.headers["Accept-Encoding"],
            cfg.precompressedBrotli,
            cfg.precompressedGzip
          )
          # Sidecars are files, never directories: resolving with the
          # route's indexFile would serve e.g. app.js.br/index.html as br.
          var sidecarCfg = cfg
          sidecarCfg.indexFile = ""
          for coding in codings:
            if coding.len == 0:
              break
            let sidecar = resolveStaticFile(
              root,
              resolved.relPath & (if coding == "br": ".br" else: ".gz"),
              sidecarCfg
            )
            if sidecar.fd < 0:
              if sidecar.fdExhausted:
                closeFd(resolved.fd)
                request.respondFdExhausted(headers)
                return
              continue
            headers["Content-Encoding"] = coding
            request.serveOpenedFile(
              sidecar.fd, sidecar.size, sidecar.mtime, resolved.relPath,
              headers, cfg.cacheControl, cfg.enableEtag, cfg.enableRange,
              coding
            )
            closeFd(resolved.fd)
            return
      let mimePath =
        if resolved.canonical.len > 0: resolved.canonical else: resolved.relPath
      request.serveOpenedFile(
        resolved.fd, resolved.size, resolved.mtime, mimePath,
        headers, cfg.cacheControl, cfg.enableEtag, cfg.enableRange
      )
