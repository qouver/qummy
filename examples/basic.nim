import qummy

## This example shows a minimal server with one handler that answers GET /.
## Run: nim c -r --threads:on --mm:orc examples/basic.nim

proc handler(request: Request) =
  case request.path:
  of "/":
    if request.httpMethod == "GET":
      var headers: HttpHeaders
      headers["Content-Type"] = "text/plain"
      request.respond(200, headers, "Hello, World!")
    else:
      request.respond(405)
  else:
    request.respond(404)

let server = newServer(handler)
echo "Serving on http://localhost:8080"
server.serve(Port(8080))
