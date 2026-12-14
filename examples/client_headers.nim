import qummy, qummy/routers, qummy/helpers, std/strutils

## This example shows how to access client request headers.

proc indexHandler(request: Request) =
  # Access one request header by name
  let host = request.headers["Host"]

  # Access every request header through the iterator
  var lines = @["Host: " & host]
  for (key, value) in request.headers:
    lines.add key & " = " & value

  # Send the headers back to the client as text. Client input is never echoed
  # to stdout from a worker thread.
  request.respondText(200, lines.join("\n"))

var router: Router
router.get("/", indexHandler)

let server = newServer(router)
echo "Serving on http://localhost:8080"
server.serve(Port(8080))
