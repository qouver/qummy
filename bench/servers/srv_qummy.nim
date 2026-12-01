import qummy, std/[os, strutils], ./bench_shared

proc handler(request: Request) =
  case request.uri:
  of "/":
    if request.httpMethod == "GET":
      when defined(sleep10):
        {.gcsafe.}:
          sleep(10)
      request.respond(200, body = responseBody)
    else:
      request.respond(405)
  else:
    request.respond(404)

# 100 worker threads in both workloads by default (overridable via
# QUMMY_WORKERS), so sleep10 keeps 100 requests in flight and plain uses the
# same pool unless swept.
let workersEnv = getEnv("QUMMY_WORKERS")
let workers = if workersEnv.len > 0: parseInt(workersEnv) else: 100
if workers < 1:
  raise newException(ValueError, "QUMMY_WORKERS must be >= 1, got " & $workers)
let server = newServer(handler, config = serverConfig(workerThreads = workers))
server.serve(Port(parseInt(getEnv("PORT", "8080"))))
