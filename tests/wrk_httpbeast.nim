import httpbeast, std/[asyncdispatch, options, os, strutils], wrk_shared

proc onRequest(req: Request): Future[void] {.async.} =
  if req.httpMethod == some(HttpGet):
    case req.path.get()
    of "/":
      await fdSleep()
      {.gcsafe.}:
        req.send(Http200, responseBody)
    else:
      req.send(Http404)

run(onRequest, initSettings(port = Port(parseInt(getEnv("PORT", "8080")))))
