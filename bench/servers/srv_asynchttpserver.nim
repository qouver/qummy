import std/[asyncdispatch, asynchttpserver, os, strutils], ./bench_shared

proc main {.async.} =
  let server = newAsyncHttpServer()

  proc cb(request: Request) {.async.} =
    if request.url.path != "/":
      await request.respond(Http404, "")
    elif request.reqMethod != HttpGet:
      await request.respond(Http405, "")
    else:
      when defined(sleep10):
        await sleepAsync(10)
      await request.respond(Http200, responseBody)

  server.listen(Port(parseInt(getEnv("PORT", "8080"))), "127.0.0.1")
  while true:
    if server.shouldAcceptRequest():
      await server.acceptRequest(cb)
    else:
      await sleepAsync(500)

waitFor main()
