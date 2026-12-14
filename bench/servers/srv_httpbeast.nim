import httpbeast, std/[asyncdispatch, options, os, strutils], ./bench_shared, ./bench_async

proc onRequest(req: Request): Future[void] {.async.} =
  if req.httpMethod == some(HttpGet):
    case req.path.get("")
    of "/":
      when defined(sleep10):
        await fdSleep()
      req.send(Http200, responseBody)
    else:
      req.send(Http404)
  else:
    req.send(Http405)

run(onRequest, initSettings(port = Port(parseInt(getEnv("PORT", "8080"))), bindAddr = "127.0.0.1"))
