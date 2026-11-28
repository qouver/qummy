import qummy, std/[os, strutils]

const body = "abcdefghijklmnopqrstuvwxyz"

proc handler(request: Request) =
  case request.uri:
  of "/":
    if request.httpMethod == "GET":
      request.respond(200, body = body)
    else:
      request.respond(405)
  else:
    request.respond(404)

let server = newServer(handler, workerThreads = 100)
server.serve(Port(parseInt(getEnv("PORT", "8080"))))
