## D1 (BK-03 / DX-1 / DX-3 / DX-7): Router middleware, nested route groups,
## prefix normalization, routeCount(), RFC 9110 §15.5.6 405 Allow header, and
## multi-reactor concurrency verified under Clang TSan.

import qummy, qummy/routers, ./raw_tcp
import std/[atomics, nativesockets, strutils]

# Privacy (BK-03), routeCount(), joinRoutePath(), Middleware identity, and validation.
block:
  static:
    doAssert qummy.Middleware is routers.Middleware
    doAssert qummy.RequestErrorHandler is routers.RequestErrorHandler
  var router: Router
  doAssert router.routeCount() == 0
  doAssert not compiles(router.routes)

  doAssert joinRoutePath("/api/", "/users") == "/api/users"
  doAssert joinRoutePath("/api", "/") == "/api"
  doAssert joinRoutePath("/", "/x") == "/x"
  doAssert joinRoutePath("/", "/") == "/"
  doAssert joinRoutePath("/api///", "/items") == "/api/items"
  doAssert joinRoutePath("/api/", "/") == "/api"

  doAssertRaises QummyError:
    discard joinRoutePath("", "/users")
  doAssertRaises QummyError:
    discard joinRoutePath("api", "/users")
  doAssertRaises QummyError:
    discard joinRoutePath("/api", "")
  doAssertRaises QummyError:
    discard joinRoutePath("/api", "users")

  doAssertRaises QummyError:
    router.use(nil)
  doAssertRaises QummyError:
    router.group("", proc(g: var RouteGroup) = discard)
  doAssertRaises QummyError:
    router.group("no-slash", proc(g: var RouteGroup) = discard)

  proc noop(request: Request) =
    discard

  router.get("/health", noop)
  doAssert router.routeCount() == 1

  router.group("/api/", proc(g: var RouteGroup) =
    doAssertRaises QummyError:
      g.use(nil)
    doAssertRaises QummyError:
      g.group("", proc(sub: var RouteGroup) = discard)
    doAssertRaises QummyError:
      g.group("v1", proc(sub: var RouteGroup) = discard)
    doAssertRaises QummyError:
      g.get("", noop)
    doAssertRaises QummyError:
      g.get("items", noop)

    g.get("/", noop)
    g.post("/items", noop)
    g.group("/v1/", proc(v1: var RouteGroup) =
      v1.get("/users/@id", noop)
      v1.put("/users/@id", noop)
      v1.patch("/users/@id", noop)
      v1.delete("/users/@id", noop)
      v1.head("/users/@id", noop)
      v1.options("/users/@id", noop)
    )
  )
  doAssert router.routeCount() == 9
  echo "  privacy, routeCount, joinRoutePath, validation: ok"

# Unit tests (in-process dispatch): ordering, short-circuit, duplicate next(),
#    nested group isolation, pathParams visibility, and custom 405 allowedMethods().
type
  InProcessState = ref object
    trace: seq[string]
    handlerRuns: int
    seenAllow: string
    seenLocalsOn405: int

proc addInProcessGroupRoutes(router: var Router, st: InProcessState) =
  router.group("/api/", proc(api: var RouteGroup) =
    api.use(proc(request: Request, next: RequestHandler) =
      st.trace.add("api-pre")
      if request.path == "/api/blocked-group":
        request.responseStatus = 401
        st.trace.add("api-short-circuit")
        return
      next(request)
      st.trace.add("api-post")
    )

    api.get("/", proc(request: Request) =
      inc st.handlerRuns
      st.trace.add("api-root")
      request.responseStatus = 200
    )
    api.get("/items", proc(request: Request) =
      inc st.handlerRuns
      st.trace.add("api-items")
      request.responseStatus = 200
    )
    api.get("/blocked-group", proc(request: Request) =
      inc st.handlerRuns
      st.trace.add("should-not-run-group")
      request.responseStatus = 200
    )

    api.group("/v1", proc(v1: var RouteGroup) =
      v1.use(proc(request: Request, next: RequestHandler) =
        let id = request.pathParams["id"]
        st.trace.add("v1-pre:" & id)
        request.locals["seenByGroup"] = id
        next(request)
        next(request) # duplicate next() inside group middleware -> no-op
        st.trace.add("v1-post:" & $request.responseStatus)
      )

      v1.get("/users/@id", proc(request: Request) =
        inc st.handlerRuns
        doAssert request.pathParams["id"] == "42"
        doAssert request.locals["seenByGroup"] == "42"
        st.trace.add("user-handler:" & request.pathParams["id"])
        request.responseStatus = 200
      )
      v1.post("/users/@id", proc(request: Request) =
        inc st.handlerRuns
        request.responseStatus = 201
      )
    )
  )

  # Mixed static + dynamic routes for 405 Allow deduplication & order test.
  router.get("/mix", proc(request: Request) = request.responseStatus = 200)
  router.post("/*", proc(request: Request) = request.responseStatus = 201)
  router.get("/mix", proc(request: Request) = request.responseStatus = 200) # duplicate
  router.patch("/mix", proc(request: Request) = request.responseStatus = 200)

proc addInProcessRoutes(router: var Router, st: InProcessState) =

  router.notFoundHandler = proc(request: Request) =
    st.trace.add("404")
    request.responseStatus = 404
  router.methodNotAllowedHandler = proc(request: Request) =
    st.trace.add("405")
    st.seenAllow = request.allowedMethods()
    st.seenLocalsOn405 = request.locals.len
    request.responseStatus = 405
  router.errorHandler = proc(request: Request, e: ref Exception) =
    doAssert false, "unexpected error: " & e.msg

  # Global middlewares: m1 outermost, m2 second.
  router.use(proc(request: Request, next: RequestHandler) =
    doAssert request.pathParams.len == 0
    st.trace.add("g1-pre")
    next(request)
    st.trace.add("g1-post:" & $request.responseStatus)
  )
  router.use(proc(request: Request, next: RequestHandler) =
    st.trace.add("g2-pre")
    if request.path == "/blocked-global":
      request.responseStatus = 401
      st.trace.add("g2-short-circuit")
      return
    if request.path == "/dup-global":
      next(request)
      next(request) # deterministic no-op
    else:
      next(request)
    st.trace.add("g2-post")
  )

  router.get("/health", proc(request: Request) =
    inc st.handlerRuns
    st.trace.add("health")
    request.responseStatus = 200
  )
  router.get("/dup-global", proc(request: Request) =
    inc st.handlerRuns
    st.trace.add("dup-global")
    request.responseStatus = 200
  )
  router.get("/blocked-global", proc(request: Request) =
    inc st.handlerRuns
    st.trace.add("should-not-run")
    request.responseStatus = 200
  )
  addInProcessGroupRoutes(router, st)

proc checkInProcessMiddlewareExits(h: RequestHandler, req: Request, st: InProcessState) =
  template resetReq(meth, p: string) =
    st.trace.setLen(0)
    st.handlerRuns = 0
    st.seenAllow = ""
    st.seenLocalsOn405 = -1
    req.httpMethod = meth
    req.path = p
    req.responseStatus = 0
    req.pathParams.clear()
    req.locals.clear()

  # Duplicate next() in global middleware runs handler only once.
  resetReq("GET", "/dup-global")
  h(req)
  doAssert st.handlerRuns == 1
  doAssert st.trace == @["g1-pre", "g2-pre", "dup-global", "g2-post", "g1-post:200"]

  # Global short-circuit: downstream handler never runs.
  resetReq("GET", "/blocked-global")
  h(req)
  doAssert st.handlerRuns == 0
  doAssert st.trace == @["g1-pre", "g2-pre", "g2-short-circuit", "g1-post:401"]

  # Group short-circuit: downstream handler never runs.
  resetReq("GET", "/api/blocked-group")
  h(req)
  doAssert st.handlerRuns == 0
  doAssert st.trace == @[
    "g1-pre", "g2-pre", "api-pre", "api-short-circuit", "g2-post", "g1-post:401"
  ]

  # 404 runs global middlewares and reports status 404.
  resetReq("GET", "/does/not/exist")
  h(req)
  doAssert st.handlerRuns == 0
  doAssert st.trace == @["g1-pre", "g2-pre", "404", "g2-post", "g1-post:404"]
  doAssert req.allowedMethods() == ""

  # 405 on dynamic group route: GET, POST in registration order; locals untouched.
  resetReq("DELETE", "/api/v1/users/42")
  h(req)
  doAssert st.handlerRuns == 0
  doAssert st.trace == @["g1-pre", "g2-pre", "405", "g2-post", "g1-post:405"]
  doAssert st.seenAllow == "GET, POST"
  doAssert st.seenLocalsOn405 == 0

  # 405 on mixed static + dynamic routes: GET, POST, PATCH deduplicated in order.
  resetReq("DELETE", "/mix")
  h(req)
  doAssert st.handlerRuns == 0
  doAssert st.seenAllow == "GET, POST, PATCH"
  doAssert st.seenLocalsOn405 == 0

  # Subsequent 200 clears allowMethods.
  resetReq("GET", "/health")
  h(req)
  doAssert req.allowedMethods() == ""

  echo "  in-process ordering, short-circuit, dup next, nested groups, 405 Allow: ok"

proc checkInProcess(h: RequestHandler, req: Request, st: InProcessState) =
  template resetReq(meth, p: string) =
    st.trace.setLen(0)
    st.handlerRuns = 0
    st.seenAllow = ""
    st.seenLocalsOn405 = -1
    req.httpMethod = meth
    req.path = p
    req.responseStatus = 0
    req.pathParams.clear()
    req.locals.clear()

  # Ordering on /health (global only, no group middleware).
  resetReq("GET", "/health")
  h(req)
  doAssert st.handlerRuns == 1
  doAssert st.trace == @["g1-pre", "g2-pre", "health", "g2-post", "g1-post:200"]

  # Prefix normalization: "/api/" + "/" == "/api", "/api/" + "/items" == "/api/items".
  resetReq("GET", "/api")
  h(req)
  doAssert st.handlerRuns == 1
  doAssert st.trace == @[
    "g1-pre", "g2-pre", "api-pre", "api-root", "api-post", "g2-post", "g1-post:200"
  ]

  resetReq("GET", "/api/items")
  h(req)
  doAssert st.handlerRuns == 1
  doAssert st.trace == @[
    "g1-pre", "g2-pre", "api-pre", "api-items", "api-post", "g2-post", "g1-post:200"
  ]

  # Nested groups, pathParams in group middleware, and duplicate next() in group.
  resetReq("GET", "/api/v1/users/42")
  h(req)
  doAssert st.handlerRuns == 1
  doAssert req.pathParams["id"] == "42"
  doAssert st.trace == @[
    "g1-pre", "g2-pre", "api-pre", "v1-pre:42",
    "user-handler:42",
    "v1-post:200", "api-post", "g2-post", "g1-post:200"
  ]
  checkInProcessMiddlewareExits(h, req, st)

proc testInProcessDispatch() =
  var
    router: Router
  let st = InProcessState(handlerRuns: 0, seenAllow: "", seenLocalsOn405: -1)
  addInProcessRoutes(router, st)
  let h = router.toHandler()
  let req = newTestRequest()
  defer: freeTestRequest(req)
  checkInProcess(h, req, st)

testInProcessDispatch()

# End-to-end multi-reactor server test (ioThreads = 2, workerThreads = 4)
#    verifying real HTTP responses, RFC 9110 Allow header on default 405,
#    global middleware observing real responseStatus on 200/401/404/405,
#    duplicate next() DebugLevel logging, and Clang TSan cleanliness.
const serverPort = Port(8313)

var
  testServer: Server
  driverThread: Thread[void]
  driverFailed: Atomic[bool]
  seen200: Atomic[int]
  seen401: Atomic[int]
  seen404: Atomic[int]
  seen405: Atomic[int]
  dupNextLogs: Atomic[int]
  handlerHits: Atomic[int]
  poolLeaks: Atomic[int]

proc serverLogHandler(level: LogLevel, args: varargs[string]) {.gcsafe.} =
  if level == DebugLevel:
    for arg in args:
      if "duplicate next()" in arg:
        discard dupNextLogs.fetchAdd(1, moRelaxed)

proc makeTagMiddleware(key, value: string): Middleware =
  let
    k = key
    v = value
  return proc(request: Request, next: RequestHandler) {.gcsafe.} =
    request.locals[k] = v
    next(request)

proc addLiveGroupRoutes(router: var Router) =
  router.group("/api/", proc(api: var RouteGroup) =
    api.use(proc(request: Request, next: RequestHandler) =
      if request.headers["X-Auth"] != "secret":
        request.respond(401, body = "unauthorized")
        return
      request.locals["authed"] = "yes"
      next(request)
    )

    api.get("/", proc(request: Request) =
      request.respond(200, body = "api-root:" & request.locals["authed"])
    )

    api.group("/v1", proc(v1: var RouteGroup) =
      v1.use(makeTagMiddleware("ver", "v1"))
      v1.use(proc(request: Request, next: RequestHandler) =
        request.locals["groupId"] = request.pathParams["id"]
        next(request)
      )

      v1.get("/users/@id", proc(request: Request) =
        discard handlerHits.fetchAdd(1, moRelaxed)
        request.respond(
          200,
          body = "user:" & request.locals["groupId"] & ":" &
            request.locals["authed"] & ":" &
            request.locals["ver"] & ":" &
            request.locals["env"]
        )
      )
      v1.put("/users/@id", proc(request: Request) =
        request.respond(200, body = "updated")
      )
    )
  )

  # Mixed static + dynamic routes for 405 Allow header on the wire.
  router.get("/mixed", proc(request: Request) =
    request.respond(200, body = "mixed-get")
  )
  router.post("/mix*", proc(request: Request) =
    request.respond(200, body = "mixed-post")
  )
  router.patch("/mixed", proc(request: Request) =
    request.respond(200, body = "mixed-patch")
  )

proc addLiveRoutes(router: var Router) =
  # Global status-observing middleware.
  router.use(proc(request: Request, next: RequestHandler) =
    if request.locals.len != 0 or request.allowedMethods().len != 0 or
       request.responseStatus != 0:
      discard poolLeaks.fetchAdd(1, moRelaxed)
    request.locals["global"] = "1"
    next(request)
    case request.responseStatus
    of 200: discard seen200.fetchAdd(1, moRelaxed)
    of 401: discard seen401.fetchAdd(1, moRelaxed)
    of 404: discard seen404.fetchAdd(1, moRelaxed)
    of 405: discard seen405.fetchAdd(1, moRelaxed)
    else: discard
  )

  # Capturing closure global middleware (non-nil ClE_0) to exercise TSan.
  router.use(makeTagMiddleware("env", "prod"))

  # Global middleware that calls next() twice on /dup-next.
  router.use(proc(request: Request, next: RequestHandler) =
    if request.path == "/dup-next":
      next(request)
      next(request)
    else:
      next(request)
  )

  # Static routes with multiple methods (+ duplicate) for default 405 Allow test.
  router.get("/items", proc(request: Request) =
    discard handlerHits.fetchAdd(1, moRelaxed)
    request.respond(200, body = "items:" & request.locals["global"])
  )
  router.post("/items", proc(request: Request) =
    discard handlerHits.fetchAdd(1, moRelaxed)
    request.respond(200, body = "created")
  )
  router.get("/items", proc(request: Request) =
    request.respond(500, body = "duplicate-should-not-run")
  )

  router.get("/dup-next", proc(request: Request) =
    discard handlerHits.fetchAdd(1, moRelaxed)
    request.respond(200, body = "once")
  )

  # Nested groups with auth short-circuit and pathParams access.
  addLiveGroupRoutes(router)

proc buildLiveRouter(): RequestHandler =
  var router: Router
  addLiveRoutes(router)
  router.toHandler()

type
  ClientArg = object
    workerId: int
    iterations: int

proc clientWorker(arg: ClientArg) {.thread.} =
  for i in 0 ..< arg.iterations:
    block:
      let resp = exchange(
        serverPort,
        "GET /items HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
      )
      doAssert resp.startsWith("HTTP/1.1 200 "), resp
      doAssert bodyOf(resp) == "items:1"

    block:
      let id = $(arg.workerId * 1000 + i)
      let resp = exchange(
        serverPort,
        "GET /api/v1/users/" & id &
        " HTTP/1.1\r\nHost: localhost\r\nX-Auth: secret\r\nConnection: close\r\n\r\n"
      )
      doAssert resp.startsWith("HTTP/1.1 200 "), resp
      doAssert bodyOf(resp) == "user:" & id & ":yes:v1:prod"

    block:
      let resp = exchange(
        serverPort,
        "GET /api/v1/users/99 HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
      )
      doAssert resp.startsWith("HTTP/1.1 401 "), resp
      doAssert bodyOf(resp) == "unauthorized"

    block:
      let resp = exchange(
        serverPort,
        "GET /missing HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
      )
      doAssert resp.startsWith("HTTP/1.1 404 "), resp

    block:
      let resp = exchange(
        serverPort,
        "DELETE /items HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
      )
      doAssert resp.startsWith("HTTP/1.1 405 "), resp
      doAssert headerValue(resp, "Allow") == "GET, POST",
        "unexpected Allow: " & headerValue(resp, "Allow")

    block:
      let resp = exchange(
        serverPort,
        "DELETE /mixed HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
      )
      doAssert resp.startsWith("HTTP/1.1 405 "), resp
      doAssert headerValue(resp, "Allow") == "GET, POST, PATCH",
        "unexpected Allow: " & headerValue(resp, "Allow")

    block:
      let resp = exchange(
        serverPort,
        "DELETE /api/v1/users/7 HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
      )
      doAssert resp.startsWith("HTTP/1.1 405 "), resp
      doAssert headerValue(resp, "Allow") == "GET, PUT",
        "unexpected Allow: " & headerValue(resp, "Allow")

proc driverRunner() {.thread.} =
  try:
    testServer.waitUntilReady()

    # Single-shot checks first: /api root, HEAD 405, and /dup-next.
    block:
      let resp = exchange(
        serverPort,
        "GET /api HTTP/1.1\r\nHost: localhost\r\nX-Auth: secret\r\nConnection: close\r\n\r\n"
      )
      doAssert resp.startsWith("HTTP/1.1 200 "), resp
      doAssert bodyOf(resp) == "api-root:yes"

    block:
      let resp = exchange(
        serverPort,
        "HEAD /items HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
      )
      doAssert resp.startsWith("HTTP/1.1 405 "), resp
      doAssert headerValue(resp, "Allow") == "GET, POST"
      doAssert bodyOf(resp).len == 0

    block:
      let beforeHits = handlerHits.load(moAcquire)
      let resp = exchange(
        serverPort,
        "GET /dup-next HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
      )
      doAssert resp.startsWith("HTTP/1.1 200 "), resp
      doAssert bodyOf(resp) == "once"
      doAssert handlerHits.load(moAcquire) == beforeHits + 1
      doAssert dupNextLogs.load(moAcquire) == 1

    # Concurrent multi-reactor / multi-worker stress (4 clients x 15 rounds x 7 reqs).
    var clients: array[4, Thread[ClientArg]]
    for i in 0 ..< clients.len:
      createThread(clients[i], clientWorker, ClientArg(workerId: i, iterations: 15))
    for i in 0 ..< clients.len:
      joinThread(clients[i])

    let rounds = 4 * 15
    doAssert seen200.load(moAcquire) == rounds * 2 + 2
    doAssert seen401.load(moAcquire) == rounds
    doAssert seen404.load(moAcquire) == rounds
    doAssert seen405.load(moAcquire) == rounds * 3 + 1
    doAssert poolLeaks.load(moAcquire) == 0
  except Exception as e:
    stderr.writeLine("driverRunner failed: ", e.msg)
    driverFailed.store(true, moRelease)
  finally:
    testServer.close()

block:
  var cfg = defaultServerConfig()
  cfg.ioThreads = 2
  cfg.workerThreads = 4
  testServer = newServer(
    buildLiveRouter(),
    logHandler = serverLogHandler,
    config = cfg
  )
  createThread(driverThread, driverRunner)
  testServer.serve(serverPort)
  joinThread(driverThread)
  doAssert not driverFailed.load(moAcquire)

  echo "  multi-reactor live HTTP + RFC 9110 Allow + TSan stress: ok"

# QW-6: mount composes middlewares outer-to-inner as
#    router.global -> group -> subRouter.global -> subRoute(group), in-process.
proc testMountMiddlewareOrder() =
  var
    router: Router
    trace: seq[string]

  router.notFoundHandler = proc(request: Request) =
    trace.add("404")
  router.methodNotAllowedHandler = proc(request: Request) =
    trace.add("405")
  router.errorHandler = proc(request: Request, e: ref Exception) =
    doAssert false, "unexpected error: " & e.msg

  proc tag(name: string): Middleware =
    let n = name
    return proc(request: Request, next: RequestHandler) =
      trace.add(n & "-pre")
      next(request)
      trace.add(n & "-post")

  router.use(tag("g1"))

  var sub: Router
  sub.use(tag("subGlobal"))
  sub.group("/inner", proc(ig: var RouteGroup) =
    ig.use(tag("subGroup"))
    ig.get("/thing", proc(request: Request) =
      trace.add("handler")
      request.responseStatus = 200
    )
  )

  router.group("/api", proc(api: var RouteGroup) =
    api.use(tag("group"))
    api.mount("/v2", sub)
  )

  let h = router.toHandler()
  let req = newTestRequest()
  defer: freeTestRequest(req)

  req.httpMethod = "GET"
  req.path = "/api/v2/inner/thing"
  h(req)
  doAssert req.responseStatus == 200
  doAssert trace == @[
    "g1-pre", "group-pre", "subGlobal-pre", "subGroup-pre",
    "handler",
    "subGroup-post", "subGlobal-post", "group-post", "g1-post"
  ], $trace

  echo "  mount middleware composition order: ok"

testMountMiddlewareOrder()

# QW-6: mounted sub-router and autoHead over live multi-reactor HTTP:
#    wire routing, 405 Allow on mounted paths, HEAD served by GET with the
#    body stripped and Content-Length preserved.
const mountPort = Port(8164)

var
  mountedServer: Server
  mountedDriverThread: Thread[void]
  mountedDriverFailed: Atomic[bool]

proc buildMountedRouter(): RequestHandler =
  var router: Router
  router.autoHead = true

  var users: Router
  users.get("/", proc(request: Request) =
    request.respond(200, body = "users-root")
  )
  users.get("/@id", proc(request: Request) =
    request.respond(200, body = "user:" & request.pathParams["id"])
  )
  users.post("/@id", proc(request: Request) =
    request.respond(201, body = "created")
  )
  router.mount("/users", users)

  router.get("/plain", proc(request: Request) =
    request.respond(200, body = "plain-body-for-head-test")
  )
  router.toHandler()

proc mountedDriverProc() {.thread.} =
  try:
    mountedServer.waitUntilReady()

    block mountedRoutesOnTheWire:
      let root = exchange(mountPort,
        "GET /users HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      doAssert root.startsWith("HTTP/1.1 200 "), root
      doAssert bodyOf(root) == "users-root"

      let one = exchange(mountPort,
        "GET /users/7 HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      doAssert one.startsWith("HTTP/1.1 200 "), one
      doAssert bodyOf(one) == "user:7"

      let created = exchange(mountPort,
        "POST /users/7 HTTP/1.1\r\nHost: localhost\r\n" &
        "Content-Length: 0\r\nConnection: close\r\n\r\n")
      doAssert created.startsWith("HTTP/1.1 201 "), created

      let notAllowed = exchange(mountPort,
        "DELETE /users/7 HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      doAssert notAllowed.startsWith("HTTP/1.1 405 "), notAllowed
      doAssert headerValue(notAllowed, "Allow") == "GET, HEAD, POST",
        "unexpected Allow: " & headerValue(notAllowed, "Allow")

    block autoHeadOnTheWire:
      let get = exchange(mountPort,
        "GET /plain HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      doAssert get.startsWith("HTTP/1.1 200 "), get
      doAssert bodyOf(get) == "plain-body-for-head-test"
      let contentLength = headerValue(get, "Content-Length")
      doAssert contentLength == $len("plain-body-for-head-test"), get

      # HEAD is routed to the GET handler: same headers, no body bytes.
      let head = exchange(mountPort,
        "HEAD /plain HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      doAssert head.startsWith("HTTP/1.1 200 "), head
      doAssert headerValue(head, "Content-Length") == contentLength, head
      doAssert bodyOf(head) == "", repr(head)

      let headParam = exchange(mountPort,
        "HEAD /users/7 HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      doAssert headParam.startsWith("HTTP/1.1 200 "), headParam
      doAssert headerValue(headParam, "Content-Length") == $len("user:7"), headParam
      doAssert bodyOf(headParam) == "", repr(headParam)

      # 405 Allow lists HEAD wherever GET is allowed.
      let notAllowed = exchange(mountPort,
        "DELETE /plain HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      doAssert notAllowed.startsWith("HTTP/1.1 405 "), notAllowed
      doAssert headerValue(notAllowed, "Allow") == "GET, HEAD",
        "unexpected Allow: " & headerValue(notAllowed, "Allow")

      let missing = exchange(mountPort,
        "HEAD /missing HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      doAssert missing.startsWith("HTTP/1.1 404 "), missing
  except Exception as e:
    stderr.writeLine("mountedDriverProc failed: ", e.msg)
    mountedDriverFailed.store(true, moRelease)
  finally:
    mountedServer.close()

block:
  var cfg = defaultServerConfig()
  cfg.ioThreads = 2
  cfg.workerThreads = 2
  mountedServer = newServer(buildMountedRouter(), config = cfg)
  createThread(mountedDriverThread, mountedDriverProc)
  mountedServer.serve(mountPort)
  joinThread(mountedDriverThread)
  doAssert not mountedDriverFailed.load(moAcquire)

  echo "  mounted sub-router + autoHead live HTTP: ok"

echo "test_router_middleware: OK"
