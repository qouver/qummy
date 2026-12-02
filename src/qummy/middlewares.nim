## Opt-in middlewares: CORS, security headers, request IDs, and a thin
## recovery wrapper. Nothing here runs unless a `Router` registers it, and
## routes without middlewares keep their zero-wrapper dispatch.

import ./common, ./server_types, ./routers, ./response_io, ./ratelimit, std/[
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
