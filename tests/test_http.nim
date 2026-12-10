import httpclient, qummy, zippy, std/strutils

proc compressedPayload(): string =
  ## The body `/compressed` serves before any encoding.
  for i in 0 ..< 100:
    result &= "abcdefghijklmnopqrstuvwxyz"

proc handler(request: Request) =
  echo request
  doAssert request.uri == request.path
  case request.uri:
  of "/":
    if request.httpMethod == "GET":
      var headers: qummy.HttpHeaders
      headers["Content-Type"] = "text/plain"
      request.respond(200, headers, "Hello, World!")
    else:
      request.respond(405)
  of "/compressed":
    if request.httpMethod == "GET":
      var headers: qummy.HttpHeaders
      headers["Content-Type"] = "text/plain"
      var body: string
      for i in 0 ..< 100:
        body &= "abcdefghijklmnopqrstuvwxyz"
      request.respond(200, headers, body)
    else:
      request.respond(405)
  of "/raise":
    if request.httpMethod == "GET":
      raise newException(ValueError, "Expected /raise exception")
    else:
      request.respond(405)
  else:
    request.respond(404)
  doAssert request.responded == true

let server = newServer(handler)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  block:
    let client = newHttpClient()
    defer: client.close()
    doAssert client.getContent("http://localhost:8081/") == "Hello, World!"

  block:
    let client = newHttpClient()
    defer: client.close()
    doAssert client.post("http://localhost:8081/", "").status.strip() == "405"

  block:
    let client = newHttpClient()
    defer: client.close()
    client.headers = newHttpHeaders({"Accept-Encoding": "gzip"})
    let response = client.request("http://localhost:8081/compressed")
    doAssert response.headers["Content-Encoding"] == "gzip"
    doAssert uncompress(response.body, dfGzip) == compressedPayload()

  block:
    let client = newHttpClient()
    defer: client.close()
    client.headers = newHttpHeaders({"Accept-Encoding": "deflate"})
    let response = client.request("http://localhost:8081/compressed")
    doAssert response.headers["Content-Encoding"] == "deflate"
    doAssert uncompress(response.body, dfZlib) == compressedPayload()

  block:
    let client = newHttpClient()
    defer: client.close()
    doAssert client.get("http://localhost:8081/raise").status.strip() == "500"

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

# Start the server
server.serve(Port(8081))
joinThread(requesterThread)
