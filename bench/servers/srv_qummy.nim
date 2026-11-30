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

# 100 worker threads in both workloads, so the sleep10 row is 100 requests in
# flight and the plain row is measured with the same pool.
let server = newServer(handler, workerThreads = 100)
server.serve(Port(parseInt(getEnv("PORT", "8080"))))
