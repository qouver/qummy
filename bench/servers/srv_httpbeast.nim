import httpbeast, std/[asyncdispatch, options, os, strutils]

const body = "abcdefghijklmnopqrstuvwxyz"

proc onRequest(req: Request): Future[void] {.async.} =
  if req.httpMethod == some(HttpGet):
    case req.path.get()
    of "/":
      req.send(Http200, body)
    else:
      req.send(Http404)

run(onRequest)
