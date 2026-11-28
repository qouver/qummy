import std/[asyncdispatch, asynchttpserver, os, strutils]

const body = "abcdefghijklmnopqrstuvwxyz"

proc main {.async.} =
  let server = newAsyncHttpServer()

  proc cb(request: Request) {.async.} =
    if request.url.path == "/" and request.reqMethod == HttpGet:
      await request.respond(Http200, body)

  server.listen(Port(parseInt(getEnv("PORT", "8080"))))
  while true:
    if server.shouldAcceptRequest():
      await server.acceptRequest(cb)
    else:
      await sleepAsync(500)

waitFor main()
