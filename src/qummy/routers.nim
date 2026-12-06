import ./common, ./server_types, ./response_io, std/[strutils, tables],
  webby/[httpheaders, queryparams]

export queryparams, allowedMethods

type
  Middleware* = proc(request: Request, next: RequestHandler) {.gcsafe.}
    ## Intercepts HTTP request handling. Call `next(request)` to continue down
    ## the chain, or write a response and return to short-circuit. Calling
    ## `next(request)` more than once is a deterministic no-op.

  RequestErrorHandler* = proc(request: Request, e: ref Exception) {.gcsafe.}

  Router* = object
    ## See `addRoute` for the routing rules.
    notFoundHandler*: RequestHandler
      ## Called when no routes match the request URI
    methodNotAllowedHandler*: RequestHandler
      ## Called when the HTTP method is not registered for the route
    errorHandler*: RequestErrorHandler
      ## Called when the route request handler raises an Exception
    autoHead*: bool
      ## When true, a `HEAD` request that matches no explicit `HEAD` route is
      ## answered by the matching `GET` handler (RFC 9110 9.3.2: same headers
      ## as `GET`, no body), and `405 Allow` lists `HEAD` wherever `GET` is
      ## allowed. Off by default, so 0.9.x routers keep answering `405` to
      ## `HEAD` on `GET`-only routes.
    routes: seq[Route]
    middlewares: seq[Middleware]

  RouteGroup* = object
    ## Lightweight builder for registering routes under a shared path prefix
    ## and group-scoped middlewares. Created via `group` and valid only
    ## inside its `body` callback: the group borrows the owning `Router` by
    ## pointer, so it must never outlive it.
    router: ptr Router
    prefix: string
    middlewares: seq[Middleware]

  Route = object
    httpMethod: string
    parts: seq[string]
    handler: RequestHandler
    middlewares: seq[Middleware]

proc routeCount*(router: Router): int {.inline, raises: [], gcsafe.} =
  router.routes.len

proc normalizePrefix(prefix: string): string {.raises: [QummyError], gcsafe.} =
  if prefix.len == 0:
    raise newException(QummyError, "Invalid empty route prefix")
  if prefix[0] != '/':
    raise newException(QummyError, "Route prefix must begin with /")
  var endIdx = prefix.len
  while endIdx > 1 and prefix[endIdx - 1] == '/':
    dec endIdx
  if endIdx == prefix.len:
    prefix
  else:
    prefix[0 ..< endIdx]

proc joinRoutePath*(prefix, route: string): string {.raises: [QummyError], gcsafe.} =
  ## Joins a group prefix and route path, normalizing boundary slashes.
  let cleanPrefix = normalizePrefix(prefix)
  if route.len == 0:
    raise newException(QummyError, "Invalid empty route")
  if route[0] != '/':
    raise newException(QummyError, "Routes must begin with /")
  if cleanPrefix == "/":
    route
  elif route == "/":
    cleanPrefix
  else:
    cleanPrefix & route

proc addRouteInternal(
  router: var Router,
  httpMethod, route: string,
  handler: RequestHandler,
  middlewares: seq[Middleware]
) =
  if handler == nil:
    raise newException(QummyError, "Route handler must not be nil")
  if route == "":
    raise newException(QummyError, "Invalid empty route")
  elif route[0] != '/':
    raise newException(QummyError, "Routes must begin with /")

  var parts = route.split('/')
  parts.delete(0)

  var i: int
  while i < parts.len - 1:
    if parts[i] == "**":
      let j = i + 1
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
    handler: handler,
    middlewares: middlewares
  ))

proc use*(router: var Router, middleware: Middleware) =
  ## Registers a global middleware on `router`. Global middlewares wrap the
  ## entire router dispatch (including 200, 404, and 405 responses) in
  ## registration order.
  if middleware == nil:
    raise newException(QummyError, "Middleware must not be nil")
  router.middlewares.add(middleware)

proc use*(group: var RouteGroup, middleware: Middleware) =
  ## Registers a group-scoped middleware on `group`. Group middlewares wrap
  ## only routes registered inside `group` (and its nested subgroups) after
  ## route matching, so matched `request.pathParams` are already populated.
  if middleware == nil:
    raise newException(QummyError, "Middleware must not be nil")
  group.middlewares.add(middleware)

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
  ##   "/thing/**"       (wildcard path with prefix)
  ## See tests/test_routers.nim for more complex routing examples.
  when route is static string:
    when route == "":
      {.error: "Invalid empty route".}
    when route[0] != '/':
      {.error: "Routes must begin with /".}

  router.addRouteInternal(httpMethod, route, handler, @[])

proc addRoute*(
  group: var RouteGroup,
  httpMethod, route: string,
  handler: RequestHandler
) =
  ## Adds a route to the owning router under `group`'s prefix and current
  ## group middleware stack.
  if group.router == nil:
    raise newException(QummyError, "RouteGroup is not attached to a Router")
  let fullPath = joinRoutePath(group.prefix, route)
  group.router[].addRouteInternal(
    httpMethod,
    fullPath,
    handler,
    group.middlewares
  )

proc group*(
  router: var Router,
  prefix: string,
  body: proc(g: var RouteGroup)
) =
  ## Creates a route group rooted at `prefix` on `router` and invokes `body`.
  ## The compiler rejects capturing the callback's group by reference, and
  ## the group is detached when `body` returns; a plain copy taken out of
  ## `body` keeps working only while `router` is alive, so it must not
  ## outlive it (a dangling `ptr Router` cannot be detected).
  let cleanPrefix = normalizePrefix(prefix)
  var child = RouteGroup(
    router: addr router,
    prefix: cleanPrefix,
    middlewares: @[]
  )
  if body != nil:
    body(child)
  child.router = nil

proc group*(
  parent: var RouteGroup,
  prefix: string,
  body: proc(g: var RouteGroup)
) =
  ## Creates a nested route group inheriting `parent`'s prefix and
  ## middlewares. Same lifetime contract as `group`: the child is detached
  ## when `body` returns.
  if parent.router == nil:
    raise newException(QummyError, "RouteGroup is not attached to a Router")
  let
    cleanSubPrefix = normalizePrefix(prefix)
    fullPrefix = joinRoutePath(parent.prefix, cleanSubPrefix)
  var child = RouteGroup(
    router: parent.router,
    prefix: fullPrefix,
    middlewares: parent.middlewares
  )
  if body != nil:
    body(child)
  child.router = nil

proc mountRoutes(
  router: var Router,
  fullPrefix: string,
  groupMiddlewares: seq[Middleware],
  subRouter: Router
) =
  for route in subRouter.routes:
    let subPath = "/" & route.parts.join("/")
    router.addRouteInternal(
      route.httpMethod,
      joinRoutePath(fullPrefix, subPath),
      route.handler,
      groupMiddlewares & subRouter.middlewares & route.middlewares
    )

proc mount*(
  router: var Router,
  prefix: string,
  subRouter: Router
) {.raises: [ValueError].} =
  ## Copies every route of `subRouter` into `router` under `prefix`, like Chi
  ## `r.Mount` or Axum `Router::nest`. The copy is a snapshot: routes added to
  ## `subRouter` afterwards do not appear in `router`. Middlewares compose
  ## outer-to-inner: `router`'s global middlewares (which wrap dispatch as
  ## usual), then `subRouter`'s global middlewares, then each mounted route's
  ## own middlewares.
  if prefix.len == 0 or prefix[0] != '/':
    raise newException(ValueError, "Mount prefix must begin with /")
  try:
    router.mountRoutes(normalizePrefix(prefix), @[], subRouter)
  except QummyError as e:
    raise newException(ValueError, e.msg)

proc mount*(
  group: var RouteGroup,
  prefix: string,
  subRouter: Router
) {.raises: [ValueError].} =
  ## Copies every route of `subRouter` into the owning router under `prefix`
  ## joined to `group`'s prefix. Same snapshot and middleware composition
  ## rules as `router.mount`, with the group's middlewares wrapping the
  ## sub-router's.
  if group.router == nil:
    raise newException(ValueError, "RouteGroup is not attached to a Router")
  if prefix.len == 0 or prefix[0] != '/':
    raise newException(ValueError, "Mount prefix must begin with /")
  try:
    group.router[].mountRoutes(
      joinRoutePath(group.prefix, normalizePrefix(prefix)),
      group.middlewares,
      subRouter
    )
  except QummyError as e:
    raise newException(ValueError, e.msg)

template defineHttpVerb(procName: untyped, httpMethodName: static string) =
  proc procName*(
    router: var Router,
    route: string | static string,
    handler: RequestHandler
  ) =
    ## Adds a route for the corresponding HTTP method. See `addRoute` for more info.
    router.addRoute(httpMethodName, route, handler)

  proc procName*(
    group: var RouteGroup,
    route: string,
    handler: RequestHandler
  ) =
    ## Adds a route to `group` for the corresponding HTTP method.
    ## See `addRoute` for more info.
    group.addRoute(httpMethodName, route, handler)

defineHttpVerb(get, "GET")
defineHttpVerb(head, "HEAD")
defineHttpVerb(post, "POST")
defineHttpVerb(put, "PUT")
defineHttpVerb(delete, "DELETE")
defineHttpVerb(options, "OPTIONS")
defineHttpVerb(patch, "PATCH")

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
  let allow = request.allowedMethods()
  if allow.len > 0:
    headers["Allow"] = allow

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
    allowHeader: string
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

proc compileRoute(route: Route, handler: RequestHandler): CompiledRoute =
  result.httpMethod = route.httpMethod
  result.handler = handler
  result.parts = newSeqOfCap[CompiledPart](route.parts.len)
  for part in route.parts:
    let compiled = compilePart(part)
    if compiled.kind == pkMultiWildcard:
      result.hasMultiWildcard = true
    result.parts.add(compiled)

proc dispatchMiddlewareStep(
  chain: ptr seq[Middleware],
  target: ptr RequestHandler,
  idx: int,
  request: Request
) {.gcsafe.} =
  ## Runs middleware `chain[][idx]` with an at-most-once `next` callback.
  ## Takes raw pointers to the immutable compiled chain/target so per-request
  ## `next` closures never touch shared ARC/ORC refcounts across worker threads.
  if idx >= chain[].len:
    target[](request)
    return
  var nextCalled = false
  let nextProc: RequestHandler = proc(r: Request) {.gcsafe.} =
    if nextCalled:
      if r != nil and r.impl.server != nil:
        r.impl.server.log(
          DebugLevel,
          "Ignoring duplicate next() call in middleware"
        )
      return
    nextCalled = true
    dispatchMiddlewareStep(chain, target, idx + 1, r)
  chain[][idx](request, nextProc)

proc wrapMiddlewares(
  handler: sink RequestHandler,
  middlewares: seq[Middleware]
): RequestHandler =
  ## Wraps `handler` with `middlewares` in registration order (`middlewares[0]`
  ## outermost). Returns `handler` directly with zero wrapper overhead when
  ## `middlewares` is empty.
  if middlewares.len == 0:
    return handler
  let
    chain = middlewares
    target = move handler
  return proc(request: Request) {.gcsafe.} =
    dispatchMiddlewareStep(chain.unsafeAddr, target.unsafeAddr, 0, request)

proc addUniqueMethod(methods: var seq[string], httpMethod: string) {.inline.} =
  for existing in methods:
    if existing == httpMethod:
      return
  methods.add(httpMethod)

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
    j = 0
    starPartIdx = -1
    starMatchSegIdx = 0
  when captureParams:
    var savedParamsLen = 0

  while j < segs.len:
    if i < route.parts.len and route.parts[i].kind == pkMultiWildcard:
      if i == route.parts.high:
        return true
      inc j
      starPartIdx = i
      starMatchSegIdx = j
      when captureParams:
        savedParamsLen = request.pathParams.len
      inc i
    elif i < route.parts.len and partMatchesSegment(route.parts[i], path, segs[j]):
      if route.parts[i].kind == pkParam:
        when captureParams:
          let seg = segs[j]
          request.pathParams.add((
            route.parts[i].literal,
            path[seg.start ..< seg.start + seg.len]
          ))
      inc i
      inc j
    elif starPartIdx != -1:
      inc starMatchSegIdx
      j = starMatchSegIdx
      i = starPartIdx + 1
      when captureParams:
        request.pathParams.setLen(savedParamsLen)
    else:
      when captureParams:
        if request.pathParams.len > 0:
          request.pathParams.setLen(0)
      return false

  let matched = i == route.parts.len
  when captureParams:
    if not matched and request.pathParams.len > 0:
      request.pathParams.setLen(0)
  matched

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

proc compileRoutes(
  router: Router,
  staticRoutes: var Table[string, StaticEntry],
  fallbackRoutes: var seq[CompiledRoute]
) =
  var seenDynamicIndices: seq[int]
  for route in router.routes:
    let routeHandler = wrapMiddlewares(route.handler, route.middlewares)
    if isStaticRoute(route.parts):
      let path = "/" & route.parts.join("/")
      var shadowed = false
      for dynIdx in seenDynamicIndices:
        if routeMatchesStaticPath(fallbackRoutes[dynIdx], path):
          shadowed = true
          break
      if shadowed:
        fallbackRoutes.add(compileRoute(route, routeHandler))
      else:
        staticRoutes.withValue(path, entry):
          var exists = false
          for pair in entry.handlers:
            if pair[0] == route.httpMethod:
              exists = true
              break
          if not exists:
            entry.handlers.add((route.httpMethod, routeHandler))
        do:
          staticRoutes[path] = StaticEntry(
            handlers: @[(route.httpMethod, routeHandler)],
            hasLaterFallback: false
          )
    else:
      let compiled = compileRoute(route, routeHandler)
      let dynIdx = fallbackRoutes.len
      fallbackRoutes.add(compiled)
      seenDynamicIndices.add(dynIdx)
      # Static routes registered before a matching dynamic route still win for
      # their own methods, but a method miss must fall through to later routes.
      for path, entry in staticRoutes.mpairs:
        if not entry.hasLaterFallback and
           routeMatchesStaticPath(fallbackRoutes[dynIdx], path):
          entry.hasLaterFallback = true

  for _, entry in staticRoutes.mpairs:
    if entry.handlers.len == 1 and
      not (router.autoHead and entry.handlers[0][0] == "GET"):
      entry.allowHeader = entry.handlers[0][0]
    else:
      var methods = newSeqOfCap[string](entry.handlers.len + 1)
      for pair in entry.handlers:
        methods.add(pair[0])
      if router.autoHead and "HEAD" notin methods:
        # autoHead serves HEAD from the GET handler, so Allow lists it.
        let getIdx = methods.find("GET")
        if getIdx >= 0:
          methods.insert("HEAD", getIdx + 1)
      entry.allowHeader = methods.join(", ")

proc toHandler*(router: Router): RequestHandler =
  var
    staticRoutes = initTable[string, StaticEntry]()
    fallbackRoutes: seq[CompiledRoute]
  compileRoutes(router, staticRoutes, fallbackRoutes)

  let
    compiledStatic = move staticRoutes
    compiledFallback = move fallbackRoutes
    autoHead = router.autoHead
    notFoundHandler = router.notFoundHandler
    methodNotAllowedHandler = router.methodNotAllowedHandler
    errorHandler = router.errorHandler

  let dispatchHandler: RequestHandler = proc(request: Request) {.gcsafe.} =
    ## All requests arrive here to be routed
    if request.impl.allowMethods.len > 0:
      request.impl.allowMethods.setLen(0)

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

    try:
      if request.path.len == 0 or request.path[0] != '/':
        notFound()
        return

      var
        matchedSomeRoute = false
        allowed: seq[string]
        autoHeadGet: RequestHandler

      if compiledStatic.len > 0:
        compiledStatic.withValue(request.path, entry):
          for pair in entry.handlers:
            if request.httpMethod == pair[0]:
              if request.pathParams.len > 0:
                request.pathParams.setLen(0)
              pair[1](request)
              return
          if autoHead and request.httpMethod == "HEAD":
            # No explicit HEAD handler: answer from the GET handler; the
            # response writer strips the body and keeps Content-Length.
            # A later fallback route may still match HEAD explicitly and
            # must win, so defer the GET answer until fallbacks ran.
            for pair in entry.handlers:
              if pair[0] == "GET":
                if entry.hasLaterFallback:
                  autoHeadGet = pair[1]
                else:
                  if request.pathParams.len > 0:
                    request.pathParams.setLen(0)
                  pair[1](request)
                  return
                break
          matchedSomeRoute = true
          if not entry.hasLaterFallback:
            request.impl.allowMethods = entry.allowHeader
            methodNotAllowed()
            return
          for pair in entry.handlers:
            addUniqueMethod(allowed, pair[0])
            if autoHead and pair[0] == "GET":
              addUniqueMethod(allowed, "HEAD")

      if compiledFallback.len > 0:
        var
          stackSegs: array[maxStackSegments, PathSegment]
          heapSegs: seq[PathSegment]
        let segCount = collectPathSegments(request.path, stackSegs, heapSegs)

        template matchSegs(route: CompiledRoute, capture: static bool): bool =
          if heapSegs.len > 0:
            when capture:
              matchCompiledRoute(
                route, request.path, heapSegs, captureParams = true, request
              )
            else:
              matchCompiledRoute(
                route, request.path, heapSegs, captureParams = false
              )
          else:
            when capture:
              matchCompiledRoute(
                route,
                request.path,
                stackSegs.toOpenArray(0, segCount - 1),
                captureParams = true,
                request
              )
            else:
              matchCompiledRoute(
                route,
                request.path,
                stackSegs.toOpenArray(0, segCount - 1),
                captureParams = false
              )

        for route in compiledFallback:
          let sameMethod = request.httpMethod == route.httpMethod
          let matched =
            if sameMethod: matchSegs(route, true)
            else: matchSegs(route, false)
          if matched:
            matchedSomeRoute = true
            if sameMethod:
              route.handler(request)
              return
            addUniqueMethod(allowed, route.httpMethod)
            if autoHead and route.httpMethod == "GET":
              addUniqueMethod(allowed, "HEAD")

        if autoHeadGet != nil:
          # No explicit HEAD route matched in the fallbacks; the static
          # entry's GET now answers, ahead of any fallback GET retry to
          # match the static-before-fallback precedence of GET dispatch.
          if request.pathParams.len > 0:
            request.pathParams.setLen(0)
          autoHeadGet(request)
          return

        if autoHead and request.httpMethod == "HEAD":
          # No explicit HEAD route matched; retry the path as GET.
          for route in compiledFallback:
            if route.httpMethod == "GET" and matchSegs(route, true):
              route.handler(request)
              return

      if matchedSomeRoute:
        request.impl.allowMethods = allowed.join(", ")
        methodNotAllowed()
      else:
        notFound()
    except Exception as e:
      if errorHandler != nil:
        errorHandler(request, e)
      else:
        raise e

  wrapMiddlewares(dispatchHandler, router.middlewares)

converter convertToHandler*(router: Router): RequestHandler =
  router.toHandler()
