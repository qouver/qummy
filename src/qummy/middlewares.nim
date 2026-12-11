## Opt-in middlewares: CORS, security headers, request IDs, access logging,
## per-route body limits, and a thin recovery wrapper. Nothing here runs
## unless a `Router` registers it, and routes without middlewares keep their
## zero-wrapper dispatch.

import ./private/[common, server_types, response_io, log_escape], ./ratelimit,
  ./trusted_proxy, std/[
  atomics, monotimes, strutils
], webby/httpheaders

export ratelimit

type
  CorsConfig* = object
    ## `allowOrigins` is the only required field. CORS stays off until you list
    ## an origin. `"*"` sends `"*"` unless `allowCredentials` is true.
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

  RequestIdConfig* = object
    ## Options for `requestIdMiddleware`; the defaults match its parameters.
    headerName*: string = "X-Request-Id"
    localKey*: string = "requestId"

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
  AccessLogConfig()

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
    wildcard = "*" in config.allowOrigins
    methods = config.allowMethods.join(", ")
    allowHeaders = config.allowHeaders.join(", ")
    exposeHeaders = config.exposeHeaders.join(", ")

  result = proc(request: Request, next: RequestHandler) {.gcsafe.} =
    let
      origin = request.headers["Origin"]
      isPreflight =
        request.httpMethod == "OPTIONS" and
        origin.len > 0 and
        request.headers["Access-Control-Request-Method"].len > 0
      allowed =
        origin.len > 0 and (wildcard or origin in config.allowOrigins)

    if not wildcard:
      request.addVaryOrigin()

    if isPreflight:
      if not allowed:
        request.respond(403)
        return
      var headers: HttpHeaders
      headers["Access-Control-Allow-Origin"] =
        if wildcard: "*" else: origin
      if config.allowCredentials:
        headers["Access-Control-Allow-Credentials"] = "true"
      if methods.len > 0:
        headers["Access-Control-Allow-Methods"] = methods
      if allowHeaders.len > 0:
        headers["Access-Control-Allow-Headers"] = allowHeaders
      if config.maxAge >= 0:
        headers["Access-Control-Max-Age"] = $config.maxAge
      request.respond(204, headers)
      return

    if wildcard or allowed:
      var headers: HttpHeaders
      headers["Access-Control-Allow-Origin"] =
        if wildcard: "*" else: origin
      if config.allowCredentials:
        headers["Access-Control-Allow-Credentials"] = "true"
      if exposeHeaders.len > 0:
        headers["Access-Control-Expose-Headers"] = exposeHeaders
      mergeResponseHeaders(request.responseHeaders, headers)

    next(request)

proc securityHeadersMiddleware*(
  config: SecurityHeadersConfig = defaultSecurityHeadersConfig()
): Middleware {.raises: [], gcsafe.} =
  ## Adds the configured security headers to every response the router writes.
  var staticHeaders: HttpHeaders
  if config.xContentTypeOptions.len > 0:
    staticHeaders["X-Content-Type-Options"] = config.xContentTypeOptions
  if config.xFrameOptions.len > 0:
    staticHeaders["X-Frame-Options"] = config.xFrameOptions
  if config.referrerPolicy.len > 0:
    staticHeaders["Referrer-Policy"] = config.referrerPolicy
  if config.contentSecurityPolicy.len > 0:
    staticHeaders["Content-Security-Policy"] = config.contentSecurityPolicy
  if config.strictTransportSecurity.len > 0:
    staticHeaders["Strict-Transport-Security"] = config.strictTransportSecurity
  let headers = staticHeaders
  result = proc(request: Request, next: RequestHandler) {.gcsafe.} =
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
    if not request.responseHeaders.contains(headerName):
      request.responseHeaders[headerName] = id
    next(request)

proc requestIdMiddleware*(
  config: RequestIdConfig
): Middleware {.raises: [], gcsafe.} =
  ## `requestIdMiddleware` with its options taken from `config`.
  requestIdMiddleware(config.headerName, config.localKey)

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
      if request.impl.responseState == rsFresh:
        if onError != nil:
          onError(request, e)
        else:
          request.impl.server.log(ErrorLevel, "Recovered handler error: " & e.msg)
          request.respond(500)
      else:
        request.impl.server.log(
          ErrorLevel,
          "Handler error after the response was committed: " & e.msg
        )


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
  result = proc(request: Request, next: RequestHandler) {.gcsafe.} =
    if request.path in config.skipPaths:
      next(request)
      return
    let start = getMonoTime()
    try:
      next(request)
    finally:
      if request.impl.server != nil:
        let
          status =
            if request.responseStatus == 0: 500 else: request.responseStatus
          latencyMs = float64(getMonoTime().ticks - start.ticks) / 1e6
        var target = request.path
        if config.includeQuery:
          let q = request.uri.find('?')
          if q >= 0:
            target = request.path & request.uri[q .. ^1]
        var requestId = request.responseHeaders["X-Request-Id"]
        if requestId.len == 0:
          requestId = request.headers["X-Request-Id"]
        case config.format
        of alfText:
          var line = newStringOfCap(128 + target.len)
          line.add "method="
          line.add escapeControlChars(request.httpMethod)
          line.add " path="
          line.add escapeControlChars(target)
          line.add " status="
          line.addInt status
          line.add " latency_ms="
          line.add formatFloat(latencyMs, ffDecimal, 2)
          line.add " client_ip="
          line.add request.clientIp()
          if requestId.len > 0:
            line.add " request_id="
            line.add escapeControlChars(requestId)
          if config.includeUserAgent:
            line.add " user_agent="
            line.add escapeControlChars(request.headers["User-Agent"])
          request.impl.server.log(config.level, line)
        of alfJson:
          var line = newStringOfCap(160 + target.len)
          line.add "{\"method\":\""
          line.add jsonEscape(request.httpMethod)
          line.add "\",\"path\":\""
          line.add jsonEscape(target)
          line.add "\",\"status\":"
          line.addInt status
          line.add ",\"latency_ms\":"
          line.add formatFloat(latencyMs, ffDecimal, 2)
          line.add ",\"client_ip\":\""
          line.add jsonEscape(request.clientIp())
          line.add '\"'
          if requestId.len > 0:
            line.add ",\"request_id\":\""
            line.add jsonEscape(requestId)
            line.add '\"'
          if config.includeUserAgent:
            line.add ",\"user_agent\":\""
            line.add jsonEscape(request.headers["User-Agent"])
            line.add '\"'
          line.add '}'
          request.impl.server.log(config.level, line)

proc bodyLimitMiddleware*(
  maxBytes: int
): Middleware {.raises: [QummyError], gcsafe.} =
  ## Rejects a request whose body exceeds `maxBytes` with a 413 (empty body,
  ## matching the parser's own `maxBodyLen` rejection) before `next` runs.
  ## The parser-level `ServerConfig.maxBodyLen` still bounds
  ## socket-level buffering before dispatch; this enforces tighter per-route
  ## ceilings on top (a 10 MiB global for `/upload`, 64 KiB on `/api/*`).
  if maxBytes < 0:
    raise newException(QummyError, "bodyLimitMiddleware: maxBytes must be >= 0")
  result = proc(request: Request, next: RequestHandler) {.gcsafe.} =
    if request.body.len > maxBytes:
      request.respond(413)
      return
    next(request)
