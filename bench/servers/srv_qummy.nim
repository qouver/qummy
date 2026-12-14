import qummy, std/[os, strutils], ./bench_shared, ./qummy_bench_config

proc handler(request: Request) =
  case request.path:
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

let server = newServer(handler, config = benchQummyConfig())
server.serve(Port(parseInt(getEnv("PORT", "8080"))))
