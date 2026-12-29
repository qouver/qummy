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
var cfg = defaultServerConfig()
cfg.maxHeadersLen = 16 * 1024
let server = newServer(handler, config = cfg)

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

proc requestWithType(contentType, body: string): string =
  "POST /upload HTTP/1.1\r\n" &
  "Host: localhost\r\n" &
  "Connection: close\r\n" &
  "Content-Type: " & contentType & "\r\n" &
  "Content-Length: " & $body.len & "\r\n" &
  "\r\n" &
  body


# A structurally malformed multipart body (truncated, mis-delimited, or posted
# with the wrong Content-Type) is the client's error: a quiet 400, never a 500.
const multipartType = "multipart/form-data; boundary=B"

proc boundaryLengthLimit() =
  # RFC 2046 5.1.1: the boundary is at most 70 characters. The delimiter is
  # built from it, so a huge one is refused before that happens.
  let boundary = repeat('b', 8192)
  let response = exchange(port, request(boundary, ""))
  doAssert response.startsWith("HTTP/1.1 400"), repr(response)
  doAssert "Connection: close" in response, repr(response)
  echo "  an 8192-character boundary: 400, Connection: close"

proc exactPartLimitAccepted() =
  # Exact part limit (256 parts) succeeds, matching MultipartStreamParser.
  let response = exchange(port, request("B", safeBody("B", 256)))
  doAssert response.startsWith("HTTP/1.1 200"), repr(response)
  let names = bodyOf(response).split(',')
  doAssert names.len == 256 and names[0] == "p0" and names[^1] == "p255", repr(response)
  echo "  256 parts: 200, all parts intact"

proc onePastPartLimitRefused() =
  # One over the part limit (257 parts) raises BadRequestError -> 400.
  let response = exchange(port, request("B", safeBody("B", 257)))
  doAssert response.startsWith("HTTP/1.1 400"), repr(response)
  doAssert "Connection: close" in response, repr(response)
  echo "  257 parts: 400, Connection: close"

proc thousandPartsRefused() =
  # A form has a handful of parts. A thousand is a body built to make the
  # decoder walk every one of them.
  let response = exchange(port, request("B", safeBody("B", 1000)))
  doAssert response.startsWith("HTTP/1.1 400"), repr(response)
  doAssert "Connection: close" in response, repr(response)
  echo "  1,000 parts: 400, Connection: close"

proc tinyHeaderLinesRefused() =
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

proc oversizedHeaderBlockRefused() =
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

proc normalFormDecodes() =
  # Guard: a normal form still decodes, all three parts intact and in order.
  let response = exchange(port, request("B", safeBody("B", 3)))
  doAssert response.startsWith("HTTP/1.1 200"), repr(response)
  doAssert bodyOf(response) == "p0,p1,p2", repr(response)
  echo "  a 3-part form: 200, parts intact"

proc truncatedPartRefused() =
  # The part never reaches its closing boundary: truncated body.
  let body = "--B\r\nContent-Disposition: form-data; name=\"p\"\r\n\r\nv\r\n"
  let response = exchange(port, requestWithType(multipartType, body))
  doAssert response.startsWith("HTTP/1.1 400"), repr(response)
  doAssert "Connection: close" in response, repr(response)
  echo "  truncated multipart body: 400, Connection: close"

proc nonFormDataDispositionRefused() =
  # A Content-Disposition that is not form-data is a client error too.
  let body =
    "--B\r\nContent-Disposition: attachment; name=\"p\"\r\n\r\nv\r\n--B--\r\n"
  let response = exchange(port, requestWithType(multipartType, body))
  doAssert response.startsWith("HTTP/1.1 400"), repr(response)
  echo "  non-form-data Content-Disposition: 400"

proc plainBodyOnMultipartRouteRefused() =
  # A route that decodes multipart posted a plain body instead.
  let response = exchange(port, requestWithType("text/plain", "hello"))
  doAssert response.startsWith("HTTP/1.1 400"), repr(response)
  echo "  wrong Content-Type: 400"

proc wellFormedFormUnaffected() =
  # A well-formed form is unaffected.
  let body =
    "--B\r\nContent-Disposition: form-data; name=\"p\"\r\n\r\nv\r\n--B--\r\n"
  let response = exchange(port, requestWithType(multipartType, body))
  doAssert response.startsWith("HTTP/1.1 200"), repr(response)
  doAssert bodyOf(response) == "p", repr(response)
  echo "  valid multipart: 200, one part"

proc oneFourXxPerMalformedRequest() =
  # One 4xx per malformed request above (8 here), never a 5xx: the counters
  # operators alert on must not move for a client's broken request.
  let metrics = server.metrics()
  doAssert metrics.responses5xxTotal == 0, $metrics.responses5xxTotal
  doAssert metrics.responses4xxTotal == 8, $metrics.responses4xxTotal
  echo "  responses5xxTotal: 0, responses4xxTotal: ", metrics.responses4xxTotal

proc requesterProc() =
  server.waitUntilReady()

  boundaryLengthLimit()
  exactPartLimitAccepted()
  onePastPartLimitRefused()
  thousandPartsRefused()
  tinyHeaderLinesRefused()
  oversizedHeaderBlockRefused()
  normalFormDecodes()

  truncatedPartRefused()

  nonFormDataDispositionRefused()

  plainBodyOnMultipartRouteRefused()

  wellFormedFormUnaffected()

  oneFourXxPerMalformedRequest()

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
