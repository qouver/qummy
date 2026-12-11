## Socket-free checks on what `respond` puts on the wire, through the internal
## `deliverResponse` delivery port: framing headers (RFC 9112 6.1).

import qummy/private/common, qummy/private/response_io,
  qummy/private/server_types, std/strutils, webby/httpheaders

var captured {.global.}: seq[OutgoingBuffer]

proc captureDelivery(
  request: Request,
  encodedResponse: sink OutgoingBuffer
) {.raises: [], gcsafe.} =
  {.gcsafe.}:
    captured.add(move encodedResponse)

proc newTestRequest(version = Http11): Request =
  result = cast[Request](allocShared0(sizeof(RequestObj)))
  result.httpVersion = version
  result.httpMethod = "GET"
  result.uri = "/"
  result.path = "/"
  result.impl.deliverResponse = captureDelivery

proc freeTestRequest(req: Request) =
  `=destroy`(req[])
  deallocShared(req)

proc wire(i: int): string =
  captured[i].buffer1 & captured[i].buffer2

block callerTransferEncodingIsStripped:
  # RFC 9112 6.1: Content-Length never travels with Transfer-Encoding.
  captured.setLen(0)
  let req = newTestRequest()
  defer: freeTestRequest(req)
  var headers: HttpHeaders
  headers["Transfer-Encoding"] = "chunked"
  req.respond(200, headers, "hello")
  doAssert captured.len == 1
  let w = wire(0)
  doAssert "transfer-encoding" notin w.toLowerAscii, w
  doAssert "Content-Length: 5\r\n" in w, w
  doAssert w.endsWith("\r\n\r\nhello"), w

echo "test_response_framing: OK"
