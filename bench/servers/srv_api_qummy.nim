## API-mix workload server: the same three endpoints as srv_api_go.go and
## srv_api_node.js, byte for byte. The JSON body is a fixed literal so every
## server answers `GET /json` with identical bytes.

import qummy, std/[os, strutils]

const
  helloBody = "abcdefghijklmnopqrstuvwxyz"
  jsonBody = """[{"id":1,"name":"Ada Lovelace","email":"ada.lovelace@example.com","active":true,"score":1137},{"id":2,"name":"Alan Turing","email":"alan.turing@example.com","active":true,"score":1274},{"id":3,"name":"Grace Hopper","email":"grace.hopper@example.com","active":false,"score":1411},{"id":4,"name":"Edsger Dijkstra","email":"edsger.dijkstra@example.com","active":true,"score":1548},{"id":5,"name":"Margaret Hamilton","email":"margaret.hamilton@example.com","active":true,"score":1685},{"id":6,"name":"Donald Knuth","email":"donald.knuth@example.com","active":false,"score":1822},{"id":7,"name":"Frances Allen","email":"frances.allen@example.com","active":true,"score":1959},{"id":8,"name":"John Backus","email":"john.backus@example.com","active":true,"score":2096},{"id":9,"name":"Radia Perlman","email":"radia.perlman@example.com","active":false,"score":2233},{"id":10,"name":"Katherine Johnson","email":"katherine.johnson@example.com","active":true,"score":2370}]"""

proc handler(request: Request) =
  case request.uri:
  of "/":
    if request.httpMethod == "GET":
      var headers: HttpHeaders
      headers["Content-Type"] = "text/plain"
      request.respond(200, headers, helloBody)
    else:
      request.respond(405)
  of "/json":
    if request.httpMethod == "GET":
      var headers: HttpHeaders
      headers["Content-Type"] = "application/json"
      request.respond(200, headers, jsonBody)
    else:
      request.respond(405)
  of "/echo":
    if request.httpMethod == "POST":
      var headers: HttpHeaders
      headers["Content-Type"] = "application/json"
      request.respond(200, headers, request.body)
    else:
      request.respond(405)
  else:
    request.respond(404)

# Three configuration knobs, all env-driven so one binary covers every cell:
# QUMMY_WORKERS (worker pool size), QUMMY_INLINE (1/true = inlineHandler, run
# the handler on the reactor thread), QUMMY_IO_THREADS (reactor count).
let workersEnv = getEnv("QUMMY_WORKERS")
let workers = if workersEnv.len > 0: parseInt(workersEnv) else: 100
if workers < 1:
  raise newException(ValueError, "QUMMY_WORKERS must be >= 1, got " & $workers)
let inlineHandler = getEnv("QUMMY_INLINE").toLowerAscii() in ["1", "true", "yes", "on"]
let ioThreadsEnv = getEnv("QUMMY_IO_THREADS")
let ioThreads = if ioThreadsEnv.len > 0: parseInt(ioThreadsEnv) else: 1
if ioThreads < 1:
  raise newException(ValueError, "QUMMY_IO_THREADS must be >= 1, got " & $ioThreads)
let server = newServer(
  handler,
  config = serverConfig(
    workerThreads = workers, inlineHandler = inlineHandler, ioThreads = ioThreads
  )
)
server.serve(Port(parseInt(getEnv("PORT", "8090"))))
