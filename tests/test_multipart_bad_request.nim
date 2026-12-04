## A structurally malformed multipart body — truncated, mis-delimited, or
## posted with the wrong Content-Type — is the client's error, not the
## server's: `decodeMultipart` raises `BadRequestError`, which the worker
## answers with a quiet 400. Before this, the structural errors raised plain
## `QummyError` and became a 500 with a stack-trace log per request, counted
## in `responses5xxTotal` — the metric operators are told to alert on.

import qummy, qummy/multipart, ./raw_tcp

const port = Port(8191)

proc handler(request: Request) =
  if request.httpMethod == "POST" and request.path == "/upload":
    let entries = request.decodeMultipart()
    request.respond(200, body = "parts: " & $entries.len)
    return
  request.respond(404)

let server = newServer(handler)

proc request(contentType, body: string): string =
  "POST /upload HTTP/1.1\r\n" &
  "Host: localhost\r\n" &
  "Connection: close\r\n" &
  "Content-Type: " & contentType & "\r\n" &
  "Content-Length: " & $body.len & "\r\n" &
  "\r\n" &
  body

proc requesterProc() =
  server.waitUntilReady()

  let multipartType = "multipart/form-data; boundary=B"

  block:
    # The part never reaches its closing boundary: truncated body.
    let body = "--B\r\nContent-Disposition: form-data; name=\"p\"\r\n\r\nv\r\n"
    let response = exchange(port, request(multipartType, body))
    doAssert response.startsWith("HTTP/1.1 400"), repr(response)
    doAssert "Connection: close" in response, repr(response)
    echo "  truncated multipart body: 400, Connection: close"

  block:
    # A Content-Disposition that is not form-data is a client error too.
    let body =
      "--B\r\nContent-Disposition: attachment; name=\"p\"\r\n\r\nv\r\n--B--\r\n"
    let response = exchange(port, request(multipartType, body))
    doAssert response.startsWith("HTTP/1.1 400"), repr(response)
    echo "  non-form-data Content-Disposition: 400"

  block:
    # A route that decodes multipart posted a plain body instead.
    let response = exchange(port, request("text/plain", "hello"))
    doAssert response.startsWith("HTTP/1.1 400"), repr(response)
    echo "  wrong Content-Type: 400"

  block:
    # A well-formed form is unaffected.
    let body =
      "--B\r\nContent-Disposition: form-data; name=\"p\"\r\n\r\nv\r\n--B--\r\n"
    let response = exchange(port, request(multipartType, body))
    doAssert response.startsWith("HTTP/1.1 200"), repr(response)
    doAssert "parts: 1" in response, repr(response)
    echo "  valid multipart: 200, one part"

  block:
    # The three malformed requests above are 4xx, never 5xx: the counter
    # operators alert on must not move for a client's broken request.
    let metrics = server.metrics()
    doAssert metrics.responses5xxTotal == 0, $metrics.responses5xxTotal
    doAssert metrics.responses4xxTotal >= 3, $metrics.responses4xxTotal
    echo "  responses5xxTotal: 0, responses4xxTotal: ", metrics.responses4xxTotal

  echo "Done, shut down the server"
  server.close()

var requesterThread: Thread[void]
createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
