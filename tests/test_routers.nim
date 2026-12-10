import std/[atomics, strutils], qummy, qummy/routers, webby/urls

# Raised by the 404 handler so a site names the one miss it expects;
# any other AssertionDefect from the router still fails the test.
type NotFoundHit = object of CatchableError

proc handler(request: Request) =
  discard

block:
  var router: Router
  router.notFoundHandler = proc(request: Request) =
    raise newException(NotFoundHit, request.path)
  router.methodNotAllowedHandler = proc(request: Request) =
    doAssert false
  router.errorHandler = proc(request: Request, e: ref Exception) =
    raise e

  router.get("/", handler)
  router.get("/page.html", handler)
  router.get("/*.js", handler)
  router.get("/*/index.html", handler)
  router.get("/styles/*.css", handler)
  router.get("/partial/*", handler)
  router.get("/literal*", handler)
  router.get("/*double*", handler)
  router.get("/質問/日本語のURLはどうする", handler)

  doAssertRaises QummyError:
    router.get("/**/*", handler)

  doAssertRaises QummyError:
    router.get("/**/**", handler)

  doAssertRaises QummyError:
    router.get("/**/bad/**/**", handler)

  doAssertRaises QummyError:
    let s = ""
    router.get(s, handler)

  doAssertRaises QummyError:
    let s = "abc"
    router.get(s, handler)

  let routerHandler = router.toHandler()

  let request = cast[Request](allocShared0(sizeof(RequestObj)))
  request.httpMethod = "GET"

  request.path = ""
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "page.html"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/"
  routerHandler(request)

  request.path = "/a"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/page.html"
  routerHandler(request)

  request.path = "/script.js"
  routerHandler(request)

  request.path = "/.js"
  routerHandler(request)

  request.path = "/script.j"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/script.html"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/script"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/min.js"
  routerHandler(request)

  request.path = "/index.html"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/a/index.html"
  routerHandler(request)

  request.path = "/b/index.html"
  routerHandler(request)

  request.path = "/a/b/index.html"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/styles/index.css"
  routerHandler(request)

  request.path = "/styles/2/index.css"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/styles/script.js"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/partial"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/partial/something"
  routerHandler(request)

  request.path = "/partial/more/here"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/literal*"
  routerHandler(request)

  request.path = "/literal*asdf&asdf"
  routerHandler(request)

  request.path = "/literalasdf"
  routerHandler(request)

  request.path = "/adoubleb"
  routerHandler(request)

  request.path = "/longerdoubleevenmore"
  routerHandler(request)

  request.path = "/doubleb"
  routerHandler(request)

  request.path = "/adouble"
  routerHandler(request)

  request.path = "/double"
  routerHandler(request)

  request.path = "/doubl"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  block:
    let url = parseUrl("/%E8%B3%AA%E5%95%8F/%E6%97%A5%E6%9C%AC%E8%AA%9E%E3%81%AEURL%E3%81%AF%E3%81%A9%E3%81%86%E3%81%99%E3%82%8B")
    request.path = url.path
    routerHandler(request)

  deallocShared(request)

block:
  var router: Router
  router.notFoundHandler = proc(request: Request) =
    raise newException(NotFoundHit, request.path)
  router.methodNotAllowedHandler = proc(request: Request) =
    doAssert false
  router.errorHandler = proc(request: Request, e: ref Exception) =
    raise e

  proc badHandler(request: Request) =
    doAssert false

  router.get("/**", handler)
  router.get("/**", badHandler)

  let routerHandler = router.toHandler()

  let request = cast[Request](allocShared0(sizeof(RequestObj)))
  request.httpMethod = "GET"

  request.path = "/"
  routerHandler(request)

  request.path = "/index.html"
  routerHandler(request)

  request.path = "/path"
  routerHandler(request)

  request.path = "/path/to/thing.html"
  routerHandler(request)

  request.path = "/a/b/c/d/e/f/g/h.txt"
  routerHandler(request)

block:
  var router: Router
  router.notFoundHandler = proc(request: Request) =
    raise newException(NotFoundHit, request.path)
  router.methodNotAllowedHandler = proc(request: Request) =
    doAssert false
  router.errorHandler = proc(request: Request, e: ref Exception) =
    raise e

  router.get("/**/TEST/**", handler)

  let routerHandler = router.toHandler()

  let request = cast[Request](allocShared0(sizeof(RequestObj)))
  request.httpMethod = "GET"

  request.path = "/"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/TEST/page.html"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/TEST/a/b/c/d.html"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/a/TEST/b.html"
  routerHandler(request)

block:
  var router: Router
  router.notFoundHandler = proc(request: Request) =
    raise newException(NotFoundHit, request.path)
  router.methodNotAllowedHandler = proc(request: Request) =
    doAssert false
  router.errorHandler = proc(request: Request, e: ref Exception) =
    raise e

  router.get("/**/TEST/**/TEST2/**", handler)

  let routerHandler = router.toHandler()

  let request = cast[Request](allocShared0(sizeof(RequestObj)))
  request.httpMethod = "GET"

  request.path = "/"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/index.html"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/path"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/path/to/thing.html"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/a/b/c/d/e/f/g/h.txt"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/a/b/TEST/d/f/g.html"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/a/TEST/page.html"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/a/b/TEST/d/f/g/TEST2/page.html"
  routerHandler(request)

  request.path = "/a/TEST/b/TEST2/page.html"
  routerHandler(request)

  request.path = "/TEST/page.html&3"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/TEST/TEST2/"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/TEST/TEST2/page.html"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/a/TEST/TEST2/"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/a/TEST/TEST2/page.html"
  doAssertRaises NotFoundHit:
    routerHandler(request)

block:
  var router: Router
  router.notFoundHandler = proc(request: Request) =
    raise newException(NotFoundHit, request.path)
  router.methodNotAllowedHandler = proc(request: Request) =
    doAssert false
  router.errorHandler = proc(request: Request, e: ref Exception) =
    raise e

  router.get("/*page/**/*.html", handler)

  let routerHandler = router.toHandler()

  let request = cast[Request](allocShared0(sizeof(RequestObj)))
  request.httpMethod = "GET"

  request.path = "/"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/page/thing/do.html"
  routerHandler(request)

  request.path = "/2page/thing/do.html"
  routerHandler(request)

  request.path = "/wowpage/do.html"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/wowpage/a/do.htm"
  doAssertRaises NotFoundHit:
    routerHandler(request)

block:
  var router: Router
  router.notFoundHandler = proc(request: Request) =
    raise newException(NotFoundHit, request.path)
  router.methodNotAllowedHandler = proc(request: Request) =
    doAssert false
  router.errorHandler = proc(request: Request, e: ref Exception) =
    raise e

  router.get("/*a", handler)

  let routerHandler = router.toHandler()

  let request = cast[Request](allocShared0(sizeof(RequestObj)))
  request.httpMethod = "GET"

  request.path = "/a"
  routerHandler(request)

  request.path = "/aa"
  routerHandler(request)

  request.path = "/somethinga"
  routerHandler(request)

  request.path = "/a/"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/something"
  doAssertRaises NotFoundHit:
    routerHandler(request)

block:
  var router: Router
  router.notFoundHandler = proc(request: Request) =
    raise newException(NotFoundHit, request.path)
  router.methodNotAllowedHandler = proc(request: Request) =
    doAssert false
  router.errorHandler = proc(request: Request, e: ref Exception) =
    raise e

  router.get("/*something*", handler)

  let routerHandler = router.toHandler()

  let request = cast[Request](allocShared0(sizeof(RequestObj)))
  request.httpMethod = "GET"

  request.path = "/something"
  routerHandler(request)

  request.path = "/asomething"
  routerHandler(request)

  request.path = "/somethingb"
  routerHandler(request)

  request.path = "/asomethingb"
  routerHandler(request)

  request.path = "/something/"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/something/else"
  doAssertRaises NotFoundHit:
    routerHandler(request)

block:
  var router: Router
  router.notFoundHandler = proc(request: Request) =
    raise newException(NotFoundHit, request.path)
  router.methodNotAllowedHandler = proc(request: Request) =
    doAssert false
  router.errorHandler = proc(request: Request, e: ref Exception) =
    raise e

  router.get("/a*b", handler) # Not a wildcard here

  let routerHandler = router.toHandler()

  let request = cast[Request](allocShared0(sizeof(RequestObj)))
  request.httpMethod = "GET"

  request.path = "/a"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/ab"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/asomethingb"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/a*b"
  routerHandler(request)

block:
  var router: Router
  router.notFoundHandler = proc(request: Request) =
    raise newException(NotFoundHit, request.path)
  router.methodNotAllowedHandler = proc(request: Request) =
    doAssert false
  router.errorHandler = proc(request: Request, e: ref Exception) =
    raise e

  router.get("/**z", handler) # Not a wildcard here
  router.get("/a**b", handler) # Not a wildcard here

  let routerHandler = router.toHandler()

  let request = cast[Request](allocShared0(sizeof(RequestObj)))
  request.httpMethod = "GET"

  request.path = "/a"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/ab"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/asomethingb"
  doAssertRaises NotFoundHit:
    routerHandler(request)

  request.path = "/a**b"
  routerHandler(request)

block:
  var pathParams: PathParams
  doAssert "foo" notin pathParams
  pathParams["foo"] = "bar"
  doAssert "foo" in pathParams
  doAssert pathParams.len == 1
  doAssert pathParams["foo"] == "bar"

block:
  var router: Router
  router.notFoundHandler = proc(request: Request) =
    raise newException(NotFoundHit, request.path)
  router.methodNotAllowedHandler = proc(request: Request) =
    doAssert false
  router.errorHandler = proc(request: Request, e: ref Exception) =
    raise e

  proc routeHandler1(request: Request) =
    doAssert "id" in request.pathParams
    doAssert request.pathParams.len == 1
    doAssert request.pathParams["id"] == "123"

  router.get("/@id", routeHandler1)

  proc routeHandler2(request: Request) =
    doAssert "name" in request.pathParams
    doAssert "id" in request.pathParams
    doAssert request.pathParams.len == 2
    doAssert request.pathParams["name"] == "abc"
    doAssert request.pathParams["id"] == "123"

  router.get("/@name/@id", routeHandler2)

  proc routeHandler3(request: Request) =
    doAssert "first" in request.pathParams
    doAssert "second" in request.pathParams
    doAssert request.pathParams.len == 2
    doAssert request.pathParams["first"] == "a"
    doAssert request.pathParams["second"] == "b"

  router.get("/@first/zzz/@second", routeHandler3)

  proc routeHandler4(request: Request) =
    doAssert "first" in request.pathParams
    doAssert "second" in request.pathParams
    doAssert request.pathParams.len == 2
    doAssert request.pathParams["first"] == "a"
    doAssert request.pathParams["second"] == "b"

  router.get("/@first/*/@second", routeHandler4)

  proc routeHandler5(request: Request) =
    doAssert "name" in request.pathParams
    doAssert request.pathParams.len == 1
    doAssert request.pathParams["name"] == "bob"

  router.get("/a/**/literal/@name", routeHandler5)

  let routerHandler = router.toHandler()

  let request = cast[Request](allocShared0(sizeof(RequestObj)))
  request.httpMethod = "GET"

  request.path = "/123"
  routerHandler(request)

  request.path = "/abc/123"
  routerHandler(request)

  request.path = "/a/zzz/b"
  routerHandler(request)

  request.path = "/a/wild/b"
  routerHandler(request)

  request.path = "/a/b/c/d/literal/bob"
  routerHandler(request)

  deallocShared(request)

proc testWildcardBeforeStatic() =
  # Wildcard / dynamic before static preserves registration-order precedence.
  var
    router: Router
    hit = 0

  router.notFoundHandler = proc(request: Request) =
    hit = 404
  router.methodNotAllowedHandler = proc(request: Request) =
    hit = 405
  router.errorHandler = proc(request: Request, e: ref Exception) =
    raise e

  router.get("/*", proc(request: Request) = hit = 1)
  router.get("/health", proc(request: Request) = hit = 2)
  router.get("/api/*.json", proc(request: Request) = hit = 3)
  router.get("/api/data.json", proc(request: Request) = hit = 4)
  router.get("/api/data.txt", proc(request: Request) = hit = 5)
  router.get("/deep/**", proc(request: Request) = hit = 6)
  router.get("/deep/a/b", proc(request: Request) = hit = 7)

  let routerHandler = router.toHandler()
  let request = cast[Request](allocShared0(sizeof(RequestObj)))
  request.httpMethod = "GET"

  request.path = "/health"
  routerHandler(request)
  doAssert hit == 1

  request.path = "/api/data.json"
  routerHandler(request)
  doAssert hit == 3

  request.path = "/api/data.txt"
  routerHandler(request)
  doAssert hit == 5

  request.path = "/deep/a/b"
  routerHandler(request)
  doAssert hit == 6

  request.httpMethod = "POST"
  request.path = "/api/data.txt"
  routerHandler(request)
  doAssert hit == 405

  deallocShared(request)

testWildcardBeforeStatic()

proc testMethodMismatchPrecedence() =
  # Method mismatch across dynamic and static routes in both orders.
  var
    router: Router
    hit = 0
    captured = ""

  router.notFoundHandler = proc(request: Request) =
    hit = 404
  router.methodNotAllowedHandler = proc(request: Request) =
    hit = 405
  router.errorHandler = proc(request: Request, e: ref Exception) =
    raise e

  # Dynamic before static with different method
  router.get("/items/@id", proc(request: Request) =
    hit = 1
    captured = request.pathParams["id"]
  )
  router.post("/items/new", proc(request: Request) =
    hit = 2
    doAssert request.pathParams.len == 0
  )

  # Static before dynamic with different method, then shadowed static after
  router.get("/health", proc(request: Request) =
    hit = 3
    doAssert request.pathParams.len == 0
  )
  router.post("/*", proc(request: Request) = hit = 4)
  router.delete("/health", proc(request: Request) =
    hit = 5
    doAssert request.pathParams.len == 0
  )

  # Unshadowed static with multiple methods around an unrelated dynamic route
  router.get("/sub/static", proc(request: Request) =
    hit = 6
    doAssert request.pathParams.len == 0
  )
  router.get("/sub/static", proc(request: Request) = hit = 99) # Duplicate shadowed by first
  router.post("/other/@slug", proc(request: Request) =
    hit = 7
    captured = request.pathParams["slug"]
  )
  router.post("/sub/static", proc(request: Request) =
    hit = 8
    doAssert request.pathParams.len == 0
  )

  let routerHandler = router.toHandler()
  let request = cast[Request](allocShared0(sizeof(RequestObj)))

  request.httpMethod = "GET"
  request.path = "/items/new"
  routerHandler(request)
  doAssert hit == 1 and captured == "new"

  request.httpMethod = "POST"
  request.path = "/items/new"
  routerHandler(request)
  doAssert hit == 2

  request.httpMethod = "DELETE"
  request.path = "/items/new"
  routerHandler(request)
  doAssert hit == 405

  # Stale pathParams must be cleared when a static route matches next
  request.httpMethod = "GET"
  request.path = "/items/42"
  routerHandler(request)
  doAssert hit == 1 and request.pathParams["id"] == "42"

  request.httpMethod = "GET"
  request.path = "/sub/static"
  routerHandler(request)
  doAssert hit == 6 and request.pathParams.len == 0

  request.httpMethod = "POST"
  request.path = "/sub/static"
  routerHandler(request)
  doAssert hit == 8

  request.httpMethod = "DELETE"
  request.path = "/sub/static"
  routerHandler(request)
  doAssert hit == 405

  request.httpMethod = "GET"
  request.path = "/health"
  routerHandler(request)
  doAssert hit == 3

  request.httpMethod = "POST"
  request.path = "/health"
  routerHandler(request)
  doAssert hit == 4

  request.httpMethod = "DELETE"
  request.path = "/health"
  routerHandler(request)
  doAssert hit == 5

  request.httpMethod = "PUT"
  request.path = "/health"
  routerHandler(request)
  doAssert hit == 405

  request.httpMethod = "POST"
  request.path = "/other/hello"
  routerHandler(request)
  doAssert hit == 7 and captured == "hello"

  deallocShared(request)

testMethodMismatchPrecedence()

proc testThousandStaticRoutes() =
  # 1,000 static routes: first, middle, last, 405, and 404.
  var
    router: Router
    hit = 0

  router.notFoundHandler = proc(request: Request) =
    hit = -404
  router.methodNotAllowedHandler = proc(request: Request) =
    hit = -405
  router.errorHandler = proc(request: Request, e: ref Exception) =
    raise e

  proc makeHandler(idx: int, hitPtr: ptr int): RequestHandler =
    return proc(request: Request) =
      hitPtr[] = idx

  for i in 1 .. 1000:
    router.get("/api/v1/res/" & $i, makeHandler(i, addr hit))

  let routerHandler = router.toHandler()
  let request = cast[Request](allocShared0(sizeof(RequestObj)))
  request.httpMethod = "GET"

  for target in [1, 500, 1000]:
    request.path = "/api/v1/res/" & $target
    routerHandler(request)
    doAssert hit == target

  request.httpMethod = "POST"
  request.path = "/api/v1/res/1000"
  routerHandler(request)
  doAssert hit == -405

  request.httpMethod = "GET"
  request.path = "/api/v1/res/1001"
  routerHandler(request)
  doAssert hit == -404

  deallocShared(request)

testThousandStaticRoutes()

proc testDynamicEdgeCases() =
  # Edge cases: empty @param segments, literal "@", "***", *mid* segment bounds,
  # partial wildcard after **, and >32-segment paths spilling past stack buffer.
  var
    router: Router
    hit = 0
    captured = ""

  router.notFoundHandler = proc(request: Request) =
    hit = 404
  router.methodNotAllowedHandler = proc(request: Request) =
    hit = 405
  router.errorHandler = proc(request: Request, e: ref Exception) =
    raise e

  router.get("/@", proc(request: Request) = hit = 1)
  router.get("/files/**/*.tar.gz", proc(request: Request) = hit = 2)
  router.get("/*mid*", proc(request: Request) = hit = 3)
  router.get("/***", proc(request: Request) = hit = 4)
  router.get("/a/@empty", proc(request: Request) =
    hit = 5
    captured = request.pathParams["empty"]
  )
  router.get("/@rootParam", proc(request: Request) =
    hit = 6
    captured = request.pathParams["rootParam"]
  )

  let deepPrefix = "/" & repeat("s/", 39)
  router.get(deepPrefix & "@tail", proc(request: Request) =
    hit = 7
    captured = request.pathParams["tail"]
  )

  let routerHandler = router.toHandler()
  let request = cast[Request](allocShared0(sizeof(RequestObj)))
  request.httpMethod = "GET"

  request.path = "/@"
  routerHandler(request)
  doAssert hit == 1

  request.path = "/files/a/b/archive.tar.gz"
  routerHandler(request)
  doAssert hit == 2

  request.path = "/files/archive.tar.gz"
  routerHandler(request)
  doAssert hit == 404

  request.path = "/files/a/b/archive.zip"
  routerHandler(request)
  doAssert hit == 404

  # *mid* must not match across '/'
  request.path = "/x/mid"
  routerHandler(request)
  doAssert hit == 404

  request.path = "/a*b"
  routerHandler(request)
  doAssert hit == 4

  request.path = "/a/"
  routerHandler(request)
  doAssert hit == 5 and captured == ""

  request.path = "/"
  routerHandler(request)
  doAssert hit == 6 and captured == ""

  request.path = deepPrefix & "leaf"
  routerHandler(request)
  doAssert hit == 7 and captured == "leaf"

  deallocShared(request)

testDynamicEdgeCases()

proc testConcurrentDispatch() =
  # Concurrent multi-threaded dispatch exercises compiled static + fallback paths
  # under ThreadSanitizer.
  type
    WorkerArg = object
      handler: ptr RequestHandler
      hits: ptr Atomic[int]

  let hits = createShared(Atomic[int])
  hits[].store(0)

  var router: Router
  router.notFoundHandler = proc(request: Request) =
    discard hits[].fetchAdd(1)
  router.methodNotAllowedHandler = proc(request: Request) =
    discard hits[].fetchAdd(1)
  router.errorHandler = proc(request: Request, e: ref Exception) =
    raise e

  for i in 1 .. 64:
    router.get("/static/" & $i, proc(request: Request) =
      discard hits[].fetchAdd(1)
    )
  router.get("/users/@id/files/*.txt", proc(request: Request) =
    doAssert request.pathParams["id"] == "42"
    discard hits[].fetchAdd(1)
  )
  router.get("/tree/**/leaf", proc(request: Request) =
    discard hits[].fetchAdd(1)
  )

  var routerHandler = router.toHandler()

  proc worker(arg: WorkerArg) {.thread.} =
    let request = cast[Request](allocShared0(sizeof(RequestObj)))
    for iter in 0 ..< 200:
      request.httpMethod = "GET"
      request.path = "/static/" & $((iter mod 64) + 1)
      arg.handler[](request)

      request.path = "/users/42/files/readme.txt"
      arg.handler[](request)

      request.path = "/tree/a/b/c/leaf"
      arg.handler[](request)

      request.httpMethod = "POST"
      request.path = "/static/1"
      arg.handler[](request)

      request.httpMethod = "GET"
      request.path = "/missing/path"
      arg.handler[](request)
    deallocShared(request)

  var threads: array[4, Thread[WorkerArg]]
  let arg = WorkerArg(handler: addr routerHandler, hits: hits)
  for i in 0 ..< threads.len:
    createThread(threads[i], worker, arg)
  for i in 0 ..< threads.len:
    joinThread(threads[i])

  doAssert hits[].load() == 4 * 200 * 5
  freeShared(hits)

testConcurrentDispatch()

proc testMultiWildcardAndParamReset() =
  var
    router: Router
    hit = 0
    seenParamsLen = -1
    capturedId = ""

  router.notFoundHandler = proc(request: Request) =
    hit = 404
    seenParamsLen = request.pathParams.len
  router.methodNotAllowedHandler = proc(request: Request) =
    hit = 405
    seenParamsLen = request.pathParams.len
  router.errorHandler = proc(request: Request, e: ref Exception) =
    raise e

  router.get("/**/a/b", proc(request: Request) = hit = 1)
  router.get("/x/y/a", proc(request: Request) = hit = 2)
  router.get("/prefix/**/mid/**", proc(request: Request) = hit = 3)
  router.get("/@id/only-get", proc(request: Request) =
    hit = 4
    capturedId = request.pathParams["id"]
  )

  let routerHandler = router.toHandler()
  let request = cast[Request](allocShared0(sizeof(RequestObj)))
  request.httpMethod = "GET"

  # /**/a/b must not match /x/y/a (nor shadow the later static /x/y/a route)
  request.path = "/x/y/a"
  routerHandler(request)
  doAssert hit == 2

  request.path = "/z/y/a"
  routerHandler(request)
  doAssert hit == 404 and seenParamsLen == 0

  request.path = "/a/b"
  routerHandler(request)
  doAssert hit == 404 and seenParamsLen == 0

  request.path = "/x/a/b"
  routerHandler(request)
  doAssert hit == 1

  request.path = "/x/y/a/b"
  routerHandler(request)
  doAssert hit == 1

  # /prefix/**/mid/** must require >= 1 segment for the trailing **
  request.path = "/prefix/one/two/mid"
  routerHandler(request)
  doAssert hit == 404 and seenParamsLen == 0

  request.path = "/prefix/mid/tail"
  routerHandler(request)
  doAssert hit == 404 and seenParamsLen == 0

  request.path = "/prefix/one/mid/tail"
  routerHandler(request)
  doAssert hit == 3

  request.path = "/prefix/one/two/mid/tail/more"
  routerHandler(request)
  doAssert hit == 3

  # Failed dynamic route must not leak partial pathParams to 404 or 405
  request.httpMethod = "GET"
  request.path = "/123/other"
  routerHandler(request)
  doAssert hit == 404 and seenParamsLen == 0 and request.pathParams.len == 0

  request.httpMethod = "POST"
  request.path = "/123/only-get"
  routerHandler(request)
  doAssert hit == 405 and seenParamsLen == 0 and request.pathParams.len == 0

  request.httpMethod = "GET"
  request.path = "/123/only-get"
  routerHandler(request)
  doAssert hit == 4 and capturedId == "123"

  # Invalid path after a dynamic match must also clear stale pathParams
  request.path = ""
  routerHandler(request)
  doAssert hit == 404 and seenParamsLen == 0 and request.pathParams.len == 0

  deallocShared(request)

testMultiWildcardAndParamReset()

proc testMultiWildcardBacktracking() =
  # P1-12: ** backtracking on repeated segments, partial-wildcard suffixes,
  # param rollback, static shadowing, and 405 fallback detection.
  var
    router: Router
    hit = 0
    capturedId = ""
    seenAllow = ""

  router.notFoundHandler = proc(request: Request) =
    hit = 404
  router.methodNotAllowedHandler = proc(request: Request) =
    hit = 405
    seenAllow = request.allowedMethods()
  router.errorHandler = proc(request: Request, e: ref Exception) =
    raise e

  router.get("/**/thing", proc(request: Request) = hit = 1)
  router.get("/**/a/b", proc(request: Request) = hit = 2)
  # Shadowed static route after /**/a/b must respect registration order
  router.get("/x/a/a/b", proc(request: Request) = hit = 99)
  router.get("/files/**/*.tar.gz", proc(request: Request) = hit = 3)
  router.get("/p/**/k/@id/end", proc(request: Request) =
    hit = 4
    capturedId = request.pathParams["id"]
  )

  # Static GET before dynamic POST /**/m/n must fall through instead of 405
  router.get("/x/m/m/n", proc(request: Request) = hit = 5)
  router.post("/**/m/n", proc(request: Request) = hit = 6)

  let routerHandler = router.toHandler()
  let request = cast[Request](allocShared0(sizeof(RequestObj)))

  request.httpMethod = "GET"
  request.path = "/a/thing/thing"
  routerHandler(request)
  doAssert hit == 1, "/**/thing must match /a/thing/thing, got " & $hit

  request.path = "/a/thing/b/thing"
  routerHandler(request)
  doAssert hit == 1

  request.path = "/x/a/a/b"
  routerHandler(request)
  doAssert hit == 2, "/**/a/b must shadow later static /x/a/a/b, got " & $hit

  request.path = "/files/a/v1.tar.gz/v2.tar.gz"
  routerHandler(request)
  doAssert hit == 3, "/files/**/*.tar.gz must backtrack across v1.tar.gz, got " & $hit

  # Parameter capture rollback on backtrack
  request.path = "/p/x/k/first/k/second/end"
  routerHandler(request)
  doAssert hit == 4 and capturedId == "second" and request.pathParams.len == 1,
    "expected id=second, got hit=" & $hit & " id=" & capturedId & " len=" & $request.pathParams.len

  # Static GET + later POST /**/m/n
  request.httpMethod = "GET"
  request.path = "/x/m/m/n"
  routerHandler(request)
  doAssert hit == 5

  request.httpMethod = "POST"
  request.path = "/x/m/m/n"
  routerHandler(request)
  doAssert hit == 6, "POST /x/m/m/n must hit later POST /**/m/n instead of 405, got " & $hit

  request.httpMethod = "DELETE"
  request.path = "/x/m/m/n"
  routerHandler(request)
  doAssert hit == 405 and seenAllow == "GET, POST",
    "expected 405 Allow: GET, POST, got hit=" & $hit & " allow=" & seenAllow

  deallocShared(request)

testMultiWildcardBacktracking()

proc testMount() =
  # QW-6: router.mount / group.mount snapshot copies, prefix validation,
  # path params, and 405 Allow on mounted paths.
  var
    router: Router
    hit = 0
    captured = ""
    seenAllow = ""

  router.notFoundHandler = proc(request: Request) =
    hit = 404
  router.methodNotAllowedHandler = proc(request: Request) =
    hit = 405
    seenAllow = request.allowedMethods()
  router.errorHandler = proc(request: Request, e: ref Exception) =
    raise e

  var users: Router
  users.get("/", proc(request: Request) = hit = 1)
  users.get("/@id", proc(request: Request) =
    hit = 2
    captured = request.pathParams["id"]
  )
  users.post("/@id", proc(request: Request) = hit = 3)

  router.mount("/users", users)
  doAssert router.routeCount() == 3

  # Snapshot semantics: routes added after mount do not appear.
  users.get("/late", proc(request: Request) = hit = 99)
  doAssert router.routeCount() == 3

  # Nested mount through a group.
  var admin: Router
  admin.get("/stats", proc(request: Request) = hit = 4)
  router.group("/api", proc(g: var RouteGroup) =
    g.mount("/v1", admin)
  )
  doAssert router.routeCount() == 4

  # Mounting at the root keeps the sub-router paths unchanged.
  var rootSub: Router
  rootSub.get("/rooted", proc(request: Request) = hit = 5)
  router.mount("/", rootSub)

  # Mounting an empty router is a no-op.
  var empty: Router
  router.mount("/empty", empty)

  let routerHandler = router.toHandler()
  let request = cast[Request](allocShared0(sizeof(RequestObj)))
  request.httpMethod = "GET"

  request.path = "/users"
  routerHandler(request)
  doAssert hit == 1

  request.path = "/users/42"
  routerHandler(request)
  doAssert hit == 2 and captured == "42"

  request.path = "/users/late"
  routerHandler(request)
  # The /@id pattern matches one segment, so "late" resolves to it; the
  # post-mount /late route itself was never copied (routeCount above).
  doAssert hit == 2 and captured == "late"

  request.path = "/api/v1/stats"
  routerHandler(request)
  doAssert hit == 4

  request.path = "/rooted"
  routerHandler(request)
  doAssert hit == 5

  # 405 Allow on a mounted path lists every mounted method.
  request.httpMethod = "DELETE"
  request.path = "/users/42"
  routerHandler(request)
  doAssert hit == 405 and seenAllow == "GET, POST", seenAllow

  deallocShared(request)

  # Prefix validation raises QummyError (unified with joinRoutePath / addRoute).
  var other: Router
  doAssertRaises QummyError:
    router.mount("", other)
  doAssertRaises QummyError:
    router.mount("api", other)
  router.group("/g", proc(g: var RouteGroup) =
    doAssertRaises QummyError:
      g.mount("v1", other)
  )

testMount()

proc testAutoHead() =
  # QW-6: autoHead is opt-in; when enabled, HEAD falls back to the GET
  # handler and 405 Allow lists HEAD next to GET.
  block defaultOff:
    var router: Router
    var hit = 0
    router.notFoundHandler = proc(request: Request) = hit = 404
    router.methodNotAllowedHandler = proc(request: Request) = hit = 405
    router.errorHandler = proc(request: Request, e: ref Exception) =
      doAssert false
    router.get("/items", proc(request: Request) = hit = 1)
    router.post("/items", proc(request: Request) = hit = 2)

    let h = router.toHandler()
    let request = cast[Request](allocShared0(sizeof(RequestObj)))
    request.httpMethod = "HEAD"
    request.path = "/items"
    h(request)
    doAssert hit == 405 # 0.9.x behavior preserved by default
    deallocShared(request)

  block optIn:
    var router: Router
    router.autoHead = true
    var
      hit = 0
      captured = ""
      seenAllow = ""
    router.notFoundHandler = proc(request: Request) = hit = 404
    router.methodNotAllowedHandler = proc(request: Request) =
      hit = 405
      seenAllow = request.allowedMethods()
    router.errorHandler = proc(request: Request, e: ref Exception) =
      doAssert false
    router.get("/items", proc(request: Request) = hit = 1)
    router.post("/items", proc(request: Request) = hit = 2)
    router.get("/users/@id", proc(request: Request) =
      hit = 3
      captured = request.pathParams["id"]
    )
    router.get("/explicit", proc(request: Request) = hit = 4)
    router.head("/explicit", proc(request: Request) = hit = 5)

    let h = router.toHandler()
    let request = cast[Request](allocShared0(sizeof(RequestObj)))

    # Static route: HEAD is served by the GET handler.
    request.httpMethod = "HEAD"
    request.path = "/items"
    h(request)
    doAssert hit == 1

    # Dynamic route: HEAD is served by GET with params captured.
    request.path = "/users/42"
    h(request)
    doAssert hit == 3 and captured == "42"

    # An explicit HEAD route always wins over the GET fallback.
    request.path = "/explicit"
    h(request)
    doAssert hit == 5

    # 405 Allow includes HEAD wherever GET is allowed, static and dynamic.
    request.httpMethod = "DELETE"
    request.path = "/items"
    h(request)
    doAssert hit == 405 and seenAllow == "GET, HEAD, POST", seenAllow

    request.path = "/users/9"
    h(request)
    doAssert hit == 405 and seenAllow == "GET, HEAD", seenAllow

    # GET dispatch itself is unchanged.
    request.httpMethod = "GET"
    request.path = "/items"
    h(request)
    doAssert hit == 1

    deallocShared(request)

testAutoHead()

proc testAutoHeadShadowing() =
  # With autoHead on, an explicit HEAD route must win over the GET fallback
  # no matter the registration order; autoHead only answers HEAD when no
  # explicit HEAD route matches the path.
  block dynamicHeadAfterStaticGet:
    var router: Router
    router.autoHead = true
    var hit = 0
    router.notFoundHandler = proc(request: Request) = hit = 404
    router.methodNotAllowedHandler = proc(request: Request) = hit = 405
    router.errorHandler = proc(request: Request, e: ref Exception) =
      doAssert false
    router.get("/x", proc(request: Request) = hit = 1)
    router.head("/*", proc(request: Request) = hit = 2)

    let h = router.toHandler()
    let request = cast[Request](allocShared0(sizeof(RequestObj)))
    request.httpMethod = "HEAD"
    request.path = "/x"
    h(request)
    doAssert hit == 2 # explicit dynamic HEAD beats the autoHead GET fallback

    request.httpMethod = "GET"
    h(request)
    doAssert hit == 1 # GET dispatch is unaffected
    deallocShared(request)

  block dynamicHeadBeforeStaticGet:
    var router: Router
    router.autoHead = true
    var hit = 0
    router.notFoundHandler = proc(request: Request) = hit = 404
    router.methodNotAllowedHandler = proc(request: Request) = hit = 405
    router.errorHandler = proc(request: Request, e: ref Exception) =
      doAssert false
    router.head("/*", proc(request: Request) = hit = 2)
    router.get("/x", proc(request: Request) = hit = 1)

    let h = router.toHandler()
    let request = cast[Request](allocShared0(sizeof(RequestObj)))
    request.httpMethod = "HEAD"
    request.path = "/x"
    h(request)
    doAssert hit == 2 # explicit HEAD registered first still wins
    deallocShared(request)

  block autoHeadWhenFallbackCannotMatchHead:
    # A later fallback route matching the path but not HEAD must not stop
    # the static GET from answering HEAD, and 405 Allow still lists HEAD.
    var router: Router
    router.autoHead = true
    var
      hit = 0
      seenAllow = ""
    router.notFoundHandler = proc(request: Request) = hit = 404
    router.methodNotAllowedHandler = proc(request: Request) =
      hit = 405
      seenAllow = request.allowedMethods()
    router.errorHandler = proc(request: Request, e: ref Exception) =
      doAssert false
    router.get("/x", proc(request: Request) = hit = 1)
    router.post("/*", proc(request: Request) = hit = 3)

    let h = router.toHandler()
    let request = cast[Request](allocShared0(sizeof(RequestObj)))
    request.httpMethod = "HEAD"
    request.path = "/x"
    h(request)
    doAssert hit == 1 # no explicit HEAD anywhere: the GET handler answers

    request.httpMethod = "DELETE"
    h(request)
    doAssert hit == 405 and seenAllow == "GET, HEAD, POST", seenAllow
    deallocShared(request)

testAutoHeadShadowing()
