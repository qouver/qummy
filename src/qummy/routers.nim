import ../qummy, std/[strutils, tables], webby/urls

export queryparams

type
  Router* = object
    ## Routes HTTP requests. See `addRoute` for more info.
    notFoundHandler*: RequestHandler
      ## Called when no routes match the request URI
    methodNotAllowedHandler*: RequestHandler
      ## Called when the HTTP method is not registered for the route
    errorHandler*: RequestErrorHandler
      ## Called when the route request handler raises an Exception
    routes*: seq[Route]

  RequestErrorHandler* = proc(request: Request, e: ref Exception) {.gcsafe.}

  Route = object
    httpMethod: string
    parts: seq[string]
    handler: RequestHandler

proc addRoute*(
  router: var Router,
  httpMethod, route: string | static string,
  handler: RequestHandler
) =
  ## Adds a route to the router. Routes are a path string and an HTTP method.
  ## When a request comes in, it is tested against the routes in the order
  ## they were added. The handler for the first matching route is called.
  ## The route path can have `*` and `**` wildcards.
  ## The `*` wildcard represents 0 or more characters, excluding `/`.
  ## Valid uses are:
  ##   "/*"              (wildcard path segment)
  ##   "/*.json"         (wildcard prefix)
  ##   "/page_*"         (wildcard suffix)
  ##   "/*_something_*"  (wildcard prefix and suffix)
  ## The `**` wildcard represents 1 or more path segments delimited by `/`.
  ## Valid uses are:
  ##   "/**"             (wildcard path)
  ##   "/**/thing"       (wildcard path with suffix)
  ##   "/thing/**         (wildcard path with prefix)
  ## See tests/test_routers.nim for more complex routing examples.

  when route is static string:
    when route == "":
      {.error: "Invalid empty route".}
    when route[0] != '/':
      {.error: "Routes must begin with /".}
  else:
    if route == "":
      raise newException(QummyError, "Invalid empty route")
    elif route[0] != '/':
      raise newException(QummyError, "Routes must begin with /")

  var parts = route.split('/')
  parts.delete(0)

  var i: int
  while i < parts.len - 1:
    if parts[i] == "**":
      var j = i + 1
      if (
        parts[j] == "*" or
        parts[j] == "**" or
        (parts[j].len >= 2 and parts[j].startsWith('@'))
      ):
        raise newException(
          QummyError,
          "Route ** followed by another *, ** or named param is not supported"
        )
    inc i

  router.routes.add(Route(
    httpMethod: httpMethod,
    parts: move parts,
    handler: handler
  ))

proc get*(
  router: var Router,
  route: string | static string,
  handler: RequestHandler
) =
  ## Adds a route for GET requests. See `addRoute` for more info.
  router.addRoute("GET", route, handler)

proc head*(
  router: var Router,
  route: string | static string,
  handler: RequestHandler
) =
  ## Adds a route for HEAD requests. See `addRoute` for more info.
  router.addRoute("HEAD", route, handler)

proc post*(
  router: var Router,
  route: string | static string,
  handler: RequestHandler
) =
  ## Adds a route for POST requests. See `addRoute` for more info.
  router.addRoute("POST", route, handler)

proc put*(
  router: var Router,
  route: string | static string,
  handler: RequestHandler
) =
  ## Adds a route for PUT requests. See `addRoute` for more info.
  router.addRoute("PUT", route, handler)

proc delete*(
  router: var Router,
  route: string | static string,
  handler: RequestHandler
) =
  ## Adds a route for DELETE requests. See `addRoute` for more info.
  router.addRoute("DELETE", route, handler)

proc options*(
  router: var Router,
  route: string | static string,
  handler: RequestHandler
) =
  ## Adds a route for OPTIONS requests. See `addRoute` for more info.
  router.addRoute("OPTIONS", route, handler)

proc patch*(
  router: var Router,
  route: string | static string,
  handler: RequestHandler
) =
  ## Adds a route for PATCH requests. See `addRoute` for more info.
  router.addRoute("PATCH", route, handler)

proc defaultNotFoundHandler(request: Request) =
  const body = "<h1>Not Found</h1>"

  var headers: HttpHeaders
  headers["Content-Type"] = "text/html"

  if request.httpMethod == "HEAD":
    headers["Content-Length"] = $body.len
    request.respond(404, headers)
  else:
    request.respond(404, headers, body)

proc defaultMethodNotAllowedHandler(request: Request) =
  const body = "<h1>Method Not Allowed</h1>"

  var headers: HttpHeaders
  headers["Content-Type"] = "text/html"

  if request.httpMethod == "HEAD":
    headers["Content-Length"] = $body.len
    request.respond(405, headers)
  else:
    request.respond(405, headers, body)

const maxStackSegments = 32

type
  PartKind = enum
    pkLiteral
    pkWildcard
    pkMultiWildcard
    pkParam
    pkWildPrefix
    pkWildSuffix
    pkWildBoth

  CompiledPart = object
    kind: PartKind
    literal: string

  CompiledRoute = object
    httpMethod: string
    parts: seq[CompiledPart]
    handler: RequestHandler
    hasMultiWildcard: bool

  StaticEntry = object
    handlers: seq[(string, RequestHandler)]
    hasLaterFallback: bool

  PathSegment = object
    start: int
    len: int

proc isPartialWildcard(test: string): bool {.inline.} =
  test.len >= 2 and (test.startsWith('*') or test.endsWith('*'))

proc isStaticRoute(parts: seq[string]): bool =
  for part in parts:
    if part == "*" or
       part == "**" or
       (part.len >= 2 and part[0] == '@') or
       isPartialWildcard(part):
      return false
  true

proc compilePart(part: string): CompiledPart =
  if part == "*":
    CompiledPart(kind: pkWildcard)
  elif part.len >= 2 and part[0] == '@':
    CompiledPart(kind: pkParam, literal: part[1 .. ^1])
  elif part == "**":
    CompiledPart(kind: pkMultiWildcard)
  elif isPartialWildcard(part):
    let
      wildcardPrefix = part[0] == '*'
      wildcardSuffix = part[^1] == '*'
    if wildcardPrefix and not wildcardSuffix:
      CompiledPart(kind: pkWildPrefix, literal: part[1 .. ^1])
    elif wildcardSuffix and not wildcardPrefix:
      CompiledPart(kind: pkWildSuffix, literal: part[0 .. ^2])
    else:
      CompiledPart(kind: pkWildBoth, literal: part[1 .. ^2])
  else:
    CompiledPart(kind: pkLiteral, literal: part)

proc compileRoute(route: Route): CompiledRoute =
  result.httpMethod = route.httpMethod
  result.handler = route.handler
  result.parts = newSeqOfCap[CompiledPart](route.parts.len)
  for part in route.parts:
    let compiled = compilePart(part)
    if compiled.kind == pkMultiWildcard:
      result.hasMultiWildcard = true
    result.parts.add(compiled)

proc collectPathSegments(
  path: string,
  stackSegs: var array[maxStackSegments, PathSegment],
  heapSegs: var seq[PathSegment]
): int {.inline.} =
  var pos = 1
  while true:
    var nextSlash = pos
    while nextSlash < path.len and path[nextSlash] != '/':
      inc nextSlash
    let seg = PathSegment(start: pos, len: nextSlash - pos)
    if heapSegs.len > 0:
      heapSegs.add(seg)
    elif result < maxStackSegments:
      stackSegs[result] = seg
      inc result
    else:
      heapSegs = newSeqOfCap[PathSegment](maxStackSegments * 2)
      for k in 0 ..< maxStackSegments:
        heapSegs.add(stackSegs[k])
      heapSegs.add(seg)
    if nextSlash >= path.len:
      break
    pos = nextSlash + 1

proc partMatchesSegment(
  part: CompiledPart,
  path: string,
  seg: PathSegment
): bool {.inline.} =
  case part.kind
  of pkLiteral:
    part.literal.len == seg.len and
      (seg.len == 0 or equalMem(part.literal[0].unsafeAddr, path[seg.start].unsafeAddr, seg.len))
  of pkWildPrefix:
    part.literal.len <= seg.len and
      equalMem(
        part.literal[0].unsafeAddr,
        path[seg.start + seg.len - part.literal.len].unsafeAddr,
        part.literal.len
      )
  of pkWildSuffix:
    part.literal.len <= seg.len and
      equalMem(
        part.literal[0].unsafeAddr,
        path[seg.start].unsafeAddr,
        part.literal.len
      )
  of pkWildBoth:
    part.literal.len <= seg.len and
      find(path, part.literal, seg.start, seg.start + seg.len - 1) >= 0
  of pkWildcard, pkParam, pkMultiWildcard:
    true

proc matchCompiledRoute(
  route: CompiledRoute,
  path: string,
  segs: openArray[PathSegment],
  captureParams: static bool,
  request: Request = nil
): bool =
  if route.hasMultiWildcard:
    if route.parts.len > segs.len:
      return false
  else:
    if route.parts.len != segs.len:
      return false

  when captureParams:
    if request.pathParams.len > 0:
      request.pathParams.setLen(0)

  var
    i = 0
    atLeastOneMultiWildcardMatch = false
  for j in 0 ..< segs.len:
    if i >= route.parts.len:
      return false

    let seg = segs[j]
    case route.parts[i].kind
    of pkWildcard:
      inc i
    of pkParam:
      when captureParams:
        request.pathParams.add((
          route.parts[i].literal,
          path[seg.start ..< seg.start + seg.len]
        ))
      inc i
    of pkMultiWildcard:
      if i + 1 < route.parts.len and atLeastOneMultiWildcardMatch:
        if partMatchesSegment(route.parts[i + 1], path, seg):
          i += 2
          atLeastOneMultiWildcardMatch = false
        elif j == segs.high:
          return false
      else:
        atLeastOneMultiWildcardMatch = true
    of pkLiteral, pkWildPrefix, pkWildSuffix, pkWildBoth:
      if not partMatchesSegment(route.parts[i], path, seg):
        return false
      inc i

  i == route.parts.len or
    (i == route.parts.len - 1 and
     route.parts[i].kind == pkMultiWildcard and
     atLeastOneMultiWildcardMatch)

proc routeMatchesStaticPath(route: CompiledRoute, path: string): bool =
  var
    stackSegs: array[maxStackSegments, PathSegment]
    heapSegs: seq[PathSegment]
  let segCount = collectPathSegments(path, stackSegs, heapSegs)
  if heapSegs.len > 0:
    matchCompiledRoute(route, path, heapSegs, captureParams = false)
  else:
    matchCompiledRoute(
      route,
      path,
      stackSegs.toOpenArray(0, segCount - 1),
      captureParams = false
    )

proc toHandler*(router: Router): RequestHandler =
  var
    staticRoutes = initTable[string, StaticEntry]()
    fallbackRoutes: seq[CompiledRoute]
    seenDynamics: seq[CompiledRoute]

  for route in router.routes:
    if isStaticRoute(route.parts):
      let path = "/" & route.parts.join("/")
      var shadowed = false
      for dyn in seenDynamics:
        if routeMatchesStaticPath(dyn, path):
          shadowed = true
          break
      if shadowed:
        fallbackRoutes.add(compileRoute(route))
      else:
        staticRoutes.withValue(path, entry):
          var exists = false
          for pair in entry.handlers:
            if pair[0] == route.httpMethod:
              exists = true
              break
          if not exists:
            entry.handlers.add((route.httpMethod, route.handler))
        do:
          staticRoutes[path] = StaticEntry(
            handlers: @[(route.httpMethod, route.handler)],
            hasLaterFallback: false
          )
    else:
      let compiled = compileRoute(route)
      fallbackRoutes.add(compiled)
      seenDynamics.add(compiled)
      # Static routes registered before a matching dynamic route still win for
      # their own methods, but a method miss must fall through to later routes.
      for path, entry in staticRoutes.mpairs:
        if not entry.hasLaterFallback and routeMatchesStaticPath(compiled, path):
          entry.hasLaterFallback = true

  let
    compiledStatic = move staticRoutes
    compiledFallback = move fallbackRoutes
    notFoundHandler = router.notFoundHandler
    methodNotAllowedHandler = router.methodNotAllowedHandler
    errorHandler = router.errorHandler

  return proc(request: Request) {.gcsafe.} =
    ## All requests arrive here to be routed

    template notFound() =
      if request.pathParams.len > 0:
        request.pathParams.setLen(0)
      if notFoundHandler != nil:
        notFoundHandler(request)
      else:
        defaultNotFoundHandler(request)

    template methodNotAllowed() =
      if request.pathParams.len > 0:
        request.pathParams.setLen(0)
      if methodNotAllowedHandler != nil:
        methodNotAllowedHandler(request)
      else:
        defaultMethodNotAllowedHandler(request)

    if request.path.len == 0 or request.path[0] != '/':
      notFound()
      return

    try:
      var matchedSomeRoute = false

      if compiledStatic.len > 0:
        compiledStatic.withValue(request.path, entry):
          for pair in entry.handlers:
            if request.httpMethod == pair[0]:
              if request.pathParams.len > 0:
                request.pathParams.setLen(0)
              pair[1](request)
              return
          matchedSomeRoute = true
          if not entry.hasLaterFallback:
            methodNotAllowed()
            return

      if compiledFallback.len > 0:
        var
          stackSegs: array[maxStackSegments, PathSegment]
          heapSegs: seq[PathSegment]
        let segCount = collectPathSegments(request.path, stackSegs, heapSegs)
        for route in compiledFallback:
          let matched =
            if heapSegs.len > 0:
              matchCompiledRoute(route, request.path, heapSegs, captureParams = true, request)
            else:
              matchCompiledRoute(
                route,
                request.path,
                stackSegs.toOpenArray(0, segCount - 1),
                captureParams = true,
                request
              )
          if matched:
            matchedSomeRoute = true
            if request.httpMethod == route.httpMethod:
              route.handler(request)
              return

      if matchedSomeRoute: # We matched a route but not the HTTP method
        methodNotAllowed()
      else:
        notFound()
    except Exception as e:
      if errorHandler != nil:
        errorHandler(request, e)
      else:
        raise e

converter convertToHandler*(router: Router): RequestHandler =
  router.toHandler()
