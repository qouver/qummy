## RFC 2046 5.1.1 caps a boundary at 70 characters, and a form has a bounded
## number of parts and bounded headers per part. Oversized boundaries, excessive
## parts, and excessive per-part header lines or bytes are refused with 400,
## before unbounded allocations happen. A normal three-part form still decodes.

import qummy, qummy/multipart, ./raw_tcp

const port = Port(8123)

proc handler(request: Request) =
  if request.httpMethod == "POST" and request.path == "/upload":
    let entries = request.decodeMultipart()
    var names: seq[string]
    for entry in entries:
      names.add(entry.name)
    request.respond(200, body = names.join(","))
    return
  request.respond(200)

# The 8,192-character boundary only reaches the multipart decoder if the header
# parser is allowed to hold the header line first; the default is 8 KB total.
let server = newServer(handler, config = serverConfig(maxHeadersLen = 16 * 1024))

var requesterThread: Thread[void]

proc request(boundary, body: string): string =
  "POST /upload HTTP/1.1\r\n" &
  "Host: localhost\r\n" &
  "Connection: close\r\n" &
  "Content-Type: multipart/form-data; boundary=" & boundary & "\r\n" &
  "Content-Length: " & $body.len & "\r\n" &
  "\r\n" &
  body

proc safeBody(boundary: string, parts: int): string =
  for i in 0 ..< parts:
    result &= "--" & boundary & "\r\n"
    result &= "Content-Disposition: form-data; name=\"p" & $i & "\"\r\n"
    result &= "\r\n"
    result &= "v" & $i & "\r\n"
  result &= "--" & boundary & "--\r\n"

proc requesterProc() =
  server.waitUntilReady()

  block:
    # RFC 2046 5.1.1: the boundary is at most 70 characters. The delimiter is
    # built from it, so a huge one is refused before that happens.
    let boundary = repeat('b', 8192)
    let response = exchange(port, request(boundary, ""))
    doAssert response.startsWith("HTTP/1.1 400"), repr(response)
    doAssert "Connection: close" in response, repr(response)
    echo "  an 8192-character boundary: 400, Connection: close"
  block:
    # Exact part limit (256 parts) succeeds, matching MultipartStreamParser.
    let response = exchange(port, request("B", safeBody("B", 256)))
    doAssert response.startsWith("HTTP/1.1 200"), repr(response)
    let names = bodyOf(response).split(',')
    doAssert names.len == 256 and names[0] == "p0" and names[^1] == "p255", repr(response)
    echo "  256 parts: 200, all parts intact"
  block:
    # One over the part limit (257 parts) raises BadRequestError -> 400.
    let response = exchange(port, request("B", safeBody("B", 257)))
    doAssert response.startsWith("HTTP/1.1 400"), repr(response)
    doAssert "Connection: close" in response, repr(response)
    echo "  257 parts: 400, Connection: close"
  block:
    # A form has a handful of parts. A thousand is a body built to make the
    # decoder walk every one of them.
    let response = exchange(port, request("B", safeBody("B", 1000)))
    doAssert response.startsWith("HTTP/1.1 400"), repr(response)
    doAssert "Connection: close" in response, repr(response)
    echo "  1,000 parts: 400, Connection: close"
  block:
    # A single part packed with hundreds of tiny header lines triggers header
    # allocation amplification unless per-part header lines are capped.
    var body = "--B\r\nContent-Disposition: form-data; name=\"p\"\r\n"
    for i in 0 ..< 1000:
      body &= "X: 1\r\n"
    body &= "\r\nv\r\n--B--\r\n"
    let response = exchange(port, request("B", body))
    doAssert response.startsWith("HTTP/1.1 400"), repr(response)
    doAssert "Connection: close" in response, repr(response)
    echo "  1,001 per-part headers: 400, Connection: close"
  block:
    # A single part with an oversized header block is also refused with 400.
    let body =
      "--B\r\n" &
      "Content-Disposition: form-data; name=\"p\"\r\n" &
      "X-Pad: " & repeat('a', 10 * 1024) & "\r\n" &
      "\r\nv\r\n--B--\r\n"
    let response = exchange(port, request("B", body))
    doAssert response.startsWith("HTTP/1.1 400"), repr(response)
    doAssert "Connection: close" in response, repr(response)
    echo "  10 KB per-part headers: 400, Connection: close"
  block:
    # Guard: a normal form still decodes, all three parts intact and in order.
    let response = exchange(port, request("B", safeBody("B", 3)))
    doAssert response.startsWith("HTTP/1.1 200"), repr(response)
    doAssert bodyOf(response) == "p0,p1,p2", repr(response)
    echo "  a 3-part form: 200, parts intact"

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
