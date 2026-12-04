## Opt-in middlewares: CORS, security headers, request IDs, access logging,
## per-route body limits, and a thin recovery wrapper. Nothing here runs
## unless a `Router` registers it, and routes without middlewares keep their
## zero-wrapper dispatch.

import ./common, ./server_types, ./routers, ./response_io, ./ratelimit,
  ./trusted_proxy, std/[
  atomics, monotimes, strutils
], webby/httpheaders

export ratelimit

type
  CorsConfig* = object
    ## `allowOrigins` is the only required field: CORS is off until an origin
    ## is listed, and `"*"` echoes any origin unless credentials are allowed.
    allowOrigins*: seq[string]
    allowMethods*: seq[string]
    allowHeaders*: seq[string]
    exposeHeaders*: seq[string]
    allowCredentials*: bool
    maxAge*: int

  SecurityHeadersConfig* = object
    xContentTypeOptions*: string
    xFrameOptions*: string
    referrerPolicy*: string
    contentSecurityPolicy*: string
    strictTransportSecurity*: string

  AccessLogFormat* = enum
    alfText
    alfJson

  AccessLogConfig* = object
    ## Query strings stay out of the log unless `includeQuery` is set: URLs
    ## carry tokens and PII often enough that logging them is opt-in.
    format*: AccessLogFormat = alfText
    level*: LogLevel = InfoLevel
    skipPaths*: seq[string]
      ## Paths that produce no line, e.g. @["/healthz", "/readyz", "/metrics"].
    includeQuery*: bool = false
    includeUserAgent*: bool = false

proc defaultAccessLogConfig*(): AccessLogConfig {.raises: [], gcsafe.} =
  ## Returns the default access log config: text lines at `InfoLevel`, query
  ## strings and User-Agent off, no paths skipped.
  AccessLogConfig(
    format: alfText,
    level: InfoLevel,
    skipPaths: @[],
    includeQuery: false,
    includeUserAgent: false
  )

proc defaultCorsConfig*(): CorsConfig {.raises: [], gcsafe.} =
  ## Returns a CORS config with no allowed origin, so nothing is sent until a
  ## caller names the origins it serves.
  CorsConfig(
    allowOrigins: @[],
    allowMethods: @["GET", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"],
    allowHeaders: @["Content-Type", "Authorization"],
    exposeHeaders: @[],
    allowCredentials: false,
    maxAge: 600
  )

proc defaultSecurityHeadersConfig*(): SecurityHeadersConfig {.raises: [], gcsafe.} =
  ## Returns the three headers that are safe for any site. CSP and HSTS stay
  ## empty: both depend on a deployment's own policy and TLS termination.
  SecurityHeadersConfig(
    xContentTypeOptions: "nosniff",
    xFrameOptions: "DENY",
    referrerPolicy: "strict-origin-when-cross-origin",
    contentSecurityPolicy: "",
    strictTransportSecurity: ""
  )

proc addVaryOrigin(request: Request) {.raises: [], gcsafe.} =
  ## RFC 9110 12.5.5: the response differs per `Origin`, cached or not, so
  ## `Vary` is set even when the origin was rejected or absent.
  var headers: HttpHeaders
  headers["Vary"] = "Origin"
  mergeResponseHeaders(request.responseHeaders, headers)

proc corsMiddleware*(
  config: CorsConfig
): Middleware {.raises: [QummyError].} =
  ## Answers CORS preflights and adds the CORS headers to real responses.
  ## `"*"` with `allowCredentials` is rejected: RFC 9110 forbids echoing a
  ## wildcard when the response carries credentials.
  if config.allowCredentials and "*" in config.allowOrigins:
    raise newException(
      QummyError,
      "CORS: allowCredentials cannot be combined with a \"*\" origin"
    )
  if config.allowOrigins.len == 0:
    return proc(request: Request, next: RequestHandler) {.gcsafe.} =
      next(request)
  let
    cfg = config
    wildcard = "*" in cfg.allowOrigins
    methods = cfg.allowMethods.join(", ")
    allowHeaders = cfg.allowHeaders.join(", ")
    exposeHeaders = cfg.exposeHeaders.join(", ")

  result = proc(request: Request, next: RequestHandler) {.gcsafe.} =
    let
      origin = request.headers["Origin"]
      isPreflight =
        request.httpMethod == "OPTIONS" and
        origin.len > 0 and
        request.headers["Access-Control-Request-Method"].len > 0
      allowed =
        origin.len > 0 and (wildcard or origin in cfg.allowOrigins)

    if not wildcard:
      request.addVaryOrigin()

    if isPreflight:
      if not allowed:
        request.respond(403)
        return
      var headers: HttpHeaders
      headers["Access-Control-Allow-Origin"] =
        if wildcard: "*" else: origin
      if cfg.allowCredentials:
        headers["Access-Control-Allow-Credentials"] = "true"
      if methods.len > 0:
        headers["Access-Control-Allow-Methods"] = methods
      if allowHeaders.len > 0:
        headers["Access-Control-Allow-Headers"] = allowHeaders
      if cfg.maxAge >= 0:
        headers["Access-Control-Max-Age"] = $cfg.maxAge
      request.respond(204, headers)
      return

    if wildcard or allowed:
      var headers: HttpHeaders
      headers["Access-Control-Allow-Origin"] =
        if wildcard: "*" else: origin
      if cfg.allowCredentials:
        headers["Access-Control-Allow-Credentials"] = "true"
      if exposeHeaders.len > 0:
        headers["Access-Control-Expose-Headers"] = exposeHeaders
      mergeResponseHeaders(request.responseHeaders, headers)

    next(request)

proc securityHeadersMiddleware*(
  config: SecurityHeadersConfig = defaultSecurityHeadersConfig()
): Middleware {.raises: [], gcsafe.} =
  ## Adds the configured security headers to every response the router writes.
  result = proc(request: Request, next: RequestHandler) {.gcsafe.} =
    var headers: HttpHeaders
    if config.xContentTypeOptions.len > 0:
      headers["X-Content-Type-Options"] = config.xContentTypeOptions
    if config.xFrameOptions.len > 0:
      headers["X-Frame-Options"] = config.xFrameOptions
    if config.referrerPolicy.len > 0:
      headers["Referrer-Policy"] = config.referrerPolicy
    if config.contentSecurityPolicy.len > 0:
      headers["Content-Security-Policy"] = config.contentSecurityPolicy
    if config.strictTransportSecurity.len > 0:
      headers["Strict-Transport-Security"] = config.strictTransportSecurity
    mergeResponseHeaders(request.responseHeaders, headers)
    next(request)

var requestIdCounter: Atomic[uint64]

proc isValidRequestId(id: string): bool {.raises: [], gcsafe.} =
  if id.len == 0 or id.len > 128:
    return false
  for c in id:
    if c notin {'0'..'9', 'a'..'z', 'A'..'Z', '-', '_', '.'}:
      return false
  true

proc nextRequestId(): string {.raises: [], gcsafe.} =
  ## Mixes monotonic ticks with a process-wide atomic sequence counter so
  ## concurrent worker threads never collide on generated request IDs.
  let ticks = uint64(getMonoTime().ticks)
  var seqNum: uint64
  {.gcsafe.}:
    seqNum = requestIdCounter.fetchAdd(1'u64, moRelaxed)
  toHex(ticks) & "-" & toHex(seqNum)

proc requestIdMiddleware*(
  headerName = "X-Request-Id",
  localKey = "requestId"
): Middleware {.raises: [], gcsafe.} =
  ## Takes the caller's request ID when valid (`[0-9A-Za-z._-]{1,128}`),
  ## otherwise generates a unique one, stores it in `request.locals`, and
  ## echoes it back in `headerName`.
  result = proc(request: Request, next: RequestHandler) {.gcsafe.} =
    var id = request.headers[headerName]
    if not isValidRequestId(id):
      id = nextRequestId()
    request.locals[localKey] = id
    var headers: HttpHeaders
    headers[headerName] = id
    mergeResponseHeaders(request.responseHeaders, headers)
    next(request)

proc recoveryMiddleware*(
  onError: RequestErrorHandler = nil
): Middleware {.raises: [], gcsafe.} =
  ## Catches a `CatchableError` that reached the middleware chain, while
  ## letting protocol-level client errors (`BadRequestError`,
  ## `WebSocketVersionError`) propagate to Qummy's 400/426 mapping. It answers
  ## 500 only while the response is still untouched; once a response or stream
  ## is committed the error is logged and the bytes already promised stand.
  result = proc(request: Request, next: RequestHandler) {.gcsafe.} =
    try:
      next(request)
    except WebSocketVersionError as e:
      raise e
    except BadRequestError as e:
      raise e
    except CatchableError as e:
      if request.responseState == rsFresh:
        if onError != nil:
          onError(request, e)
        elif request.server != nil:
          request.server.log(ErrorLevel, "Recovered handler error: " & e.msg)
          request.respond(500)
      elif request.server != nil:
        request.server.log(
          ErrorLevel,
          "Handler error after the response was committed: " & e.msg
        )


proc utf8SeqLen(text: string, i: int): int {.raises: [], gcsafe.} =
  ## Length of the valid UTF-8 sequence starting at `i`, or 0 when the lead or
  ## continuation bytes break RFC 3629 (overlong forms, surrogates, > U+10FFFF).
  let b0 = text[i].uint8
  template cont(j: int, lo = 0x80'u8, hi = 0xBF'u8): bool =
    i + j < text.len and text[i + j].uint8 >= lo and text[i + j].uint8 <= hi
  if b0 >= 0xC2 and b0 <= 0xDF:
    if cont(1): 2 else: 0
  elif b0 == 0xE0:
    if cont(1, 0xA0) and cont(2): 3 else: 0
  elif b0 == 0xED:
    if cont(1, 0x80, 0x9F) and cont(2): 3 else: 0
  elif b0 >= 0xE1 and b0 <= 0xEF:
    if cont(1) and cont(2): 3 else: 0
  elif b0 == 0xF0:
    if cont(1, 0x90) and cont(2) and cont(3): 4 else: 0
  elif b0 == 0xF4:
    if cont(1, 0x80, 0x8F) and cont(2) and cont(3): 4 else: 0
  elif b0 >= 0xF1 and b0 <= 0xF3:
    if cont(1) and cont(2) and cont(3): 4 else: 0
  else:
    0

proc utf8SeqCp(text: string, i, n: int): uint32 {.raises: [], gcsafe.} =
  ## Code point of the valid UTF-8 sequence of length `n` starting at `i`.
  result =
    case n
    of 2: uint32(text[i].uint8 and 0x1F)
    of 3: uint32(text[i].uint8 and 0x0F)
    else: uint32(text[i].uint8 and 0x07)
  for j in 1 ..< n:
    result = (result shl 6) or uint32(text[i + j].uint8 and 0x3F)

proc escapeControlChars(text: string): string {.raises: [], gcsafe.} =
  ## Renders C0 controls, DEL, C1 controls (U+0080..U+009F), and any byte
  ## that is not valid UTF-8 as `\xNN`, so a crafted path, User-Agent, or
  ## request ID cannot forge extra log lines or smuggle terminal escapes.
  ## Valid printable non-ASCII (>= U+00A0) passes through unchanged, so
  ## international paths stay readable.
  const hex = "0123456789abcdef"
  result = newStringOfCap(text.len)
  var i = 0
  while i < text.len:
    let b = text[i].uint8
    if b < 0x20 or b == 0x7F:
      result.add "\\x"
      result.add hex[b shr 4]
      result.add hex[b and 0x0F]
      inc i
    elif b < 0x80:
      result.add char(b)
      inc i
    else:
      let n = utf8SeqLen(text, i)
      if n == 0:
        result.add "\\x"
        result.add hex[b shr 4]
        result.add hex[b and 0x0F]
        inc i
      else:
        let cp = utf8SeqCp(text, i, n)
        if cp >= 0x80'u32 and cp <= 0x9F'u32:
          for j in i ..< i + n:
            let cb = text[j].uint8
            result.add "\\x"
            result.add hex[cb shr 4]
            result.add hex[cb and 0x0F]
        else:
          result.add text[i ..< i + n]
        i += n

proc jsonEscape(text: string): string {.raises: [], gcsafe.} =
  ## Escapes one string for an RFC 8259 object, matching `fileloggers.nim`: a
  ## byte that is not valid UTF-8 becomes U+FFFD, so one bad byte from a
  ## client cannot turn the log line into invalid JSON. DEL and C1 controls
  ## (U+0080..U+009F) become `\u00XX` for the same reason `escapeControlChars`
  ## escapes them: a terminal tailing the log must not execute them.
  const hex = "0123456789abcdef"
  result = newStringOfCap(text.len + 8)
  var i = 0
  while i < text.len:
    let b = text[i].uint8
    if b == 0x22:
      result.add "\\\""
      inc i
    elif b == 0x5C:
      result.add "\\\\"
      inc i
    elif b < 0x20:
      result.add "\\u00"
      result.add hex[b shr 4]
      result.add hex[b and 0x0F]
      inc i
    elif b == 0x7F:
      result.add "\\u007f"
      inc i
    elif b < 0x80:
      result.add char(b)
      inc i
    else:
      let n = utf8SeqLen(text, i)
      if n == 0:
        result.add "\\ufffd"
        inc i
      else:
        let cp = utf8SeqCp(text, i, n)
        if cp >= 0x80'u32 and cp <= 0x9F'u32:
          result.add "\\u00"
          result.add hex[cp shr 4]
          result.add hex[cp and 0x0F]
        else:
          result.add text[i ..< i + n]
        i += n

proc accessLogMiddleware*(
  config: AccessLogConfig = defaultAccessLogConfig()
): Middleware {.raises: [], gcsafe.} =
  ## Logs one line per request through `request.server.log` (a no-op when the
  ## request has no server), timed with the monotonic clock. The log runs in a
  ## `finally`, so a raised exception is still recorded with
  ## `request.responseStatus`, or 500 when the handler raised before
  ## committing (protocol-error mapping to 400/426 happens later, outside the
  ## middleware's reach). The query string is logged only when `includeQuery`
  ## is set; path, User-Agent, and request ID are control-char escaped so a
  ## client cannot forge log lines.
  let cfg = config
  result = proc(request: Request, next: RequestHandler) {.gcsafe.} =
    if request.path in cfg.skipPaths:
      next(request)
      return
    let start = getMonoTime()
    try:
      next(request)
    finally:
      if request.server != nil:
        let
          status =
            if request.responseStatus == 0: 500 else: request.responseStatus
          latencyMs = float64(getMonoTime().ticks - start.ticks) / 1e6
        var target = request.path
        if cfg.includeQuery:
          let q = request.uri.find('?')
          if q >= 0:
            target = request.path & request.uri[q .. ^1]
        var requestId = request.responseHeaders["X-Request-Id"]
        if requestId.len == 0:
          requestId = request.headers["X-Request-Id"]
        case cfg.format
        of alfText:
          var line = "method=" & escapeControlChars(request.httpMethod) &
            " path=" & escapeControlChars(target) &
            " status=" & $status &
            " latency_ms=" & formatFloat(latencyMs, ffDecimal, 2) &
            " client_ip=" & request.clientIp()
          if requestId.len > 0:
            line.add " request_id=" & escapeControlChars(requestId)
          if cfg.includeUserAgent:
            line.add " user_agent=" &
              escapeControlChars(request.headers["User-Agent"])
          request.server.log(cfg.level, line)
        of alfJson:
          var line = "{\"method\":\"" & jsonEscape(request.httpMethod) &
            "\",\"path\":\"" & jsonEscape(target) &
            "\",\"status\":" & $status &
            ",\"latency_ms\":" & formatFloat(latencyMs, ffDecimal, 2) &
            ",\"client_ip\":\"" & jsonEscape(request.clientIp()) & "\""
          if requestId.len > 0:
            line.add ",\"request_id\":\"" & jsonEscape(requestId) & "\""
          if cfg.includeUserAgent:
            line.add ",\"user_agent\":\"" &
              jsonEscape(request.headers["User-Agent"]) & "\""
          line.add "}"
          request.server.log(cfg.level, line)

proc bodyLimitMiddleware*(
  maxBytes: int
): Middleware {.raises: [ValueError], gcsafe.} =
  ## Rejects a request whose body exceeds `maxBytes` with a 413 (empty body,
  ## matching the parser's own `maxBodyLen` rejection) before `next` runs.
  ## The parser-level `serverConfig(maxBodyLen = ...)` still bounds
  ## socket-level buffering before dispatch; this enforces tighter per-route
  ## ceilings on top (a 10 MiB global for `/upload`, 64 KiB on `/api/*`).
  if maxBytes < 0:
    raise newException(ValueError, "bodyLimitMiddleware: maxBytes must be >= 0")
  result = proc(request: Request, next: RequestHandler) {.gcsafe.} =
    if request.body.len > maxBytes:
      request.respond(413)
      return
    next(request)
