import qummy, std/[nativesockets, strutils], ./raw_ws

const
  port = Port(8302)
  # Request bodies longer than the request header block, all sent in the same
  # write as the headers, so the receive buffer is shifted down over itself
  # when the parsed header block is removed.
  contentLengthSizes = [1, 63, 200, 400, 5_000, 200_000]
  chunkedSizes = [400, 5_000, 200_000]
  chunkSize = 200
  # Pipelined pair: the second request is much larger than the first body, so
  # removing the first body from the receive buffer shifts the second request
  # down over itself instead of moving it to a disjoint region.
  pipelinedFirstSize = 200
  pipelinedSecondSize = 5_000
  # Two client frames in a single write: the second frame is much larger than
  # the first, so removing the first frame shifts the second down over itself.
  websocketFirstSize = 1
  websocketSecondSize = 300
  websocketPath = "/ws"

proc pattern(length: int): string =
  let unit = "0123456789"
  result = newStringOfCap(length)
  while result.len < length:
    result.add(unit)
  result.setLen(length)

proc noLeadingZerosHex(length: int): string =
  ## Shortest hex form; leading zeros are legal (RFC 9112 7.1) and accepted.
  result = toHex(length).strip(leading = true, chars = {'0'})
  if result.len == 0:
    result = "0"

proc checksum(data: string): int =
  for c in data:
    result = (result + c.ord) and 0xFF

proc replyFor(length: int): string =
  ## Written by the WebSocket handler, compared by the client.
  "len=" & $length & " sum=" & $checksum(pattern(length))

proc handler(request: Request) {.gcsafe.} =
  if request.path == websocketPath:
    discard request.upgradeToWebSocket()
    return

  # The path carries the expected body length, so a corrupted body is caught
  # rather than answered with a 200.
  # A path that is not a number raises here: a 500, never a silent 200.
  let expected = parseInt(request.path[1 ..^ 1])

  if request.body == pattern(expected):
    request.respond(200, body = "ok")
  else:
    request.respond(500, body = "unexpected body of " & $request.body.len &
      " bytes, expected " & $expected)

proc websocketHandler(
  websocket: qummy.WebSocket,
  event: WebSocketEvent,
  message: qummy.Message
) {.gcsafe.} =
  if event == MessageEvent:
    case message.kind
    of TextMessage:
      websocket.send(replyFor(message.data.len))
    of Ping:
      websocket.send("ping=" & message.data)
    else:
      discard

let server = newServer(handler, websocketHandler)

var requesterThread: Thread[void]

proc recvFrames(socket: SocketHandle, count: int): seq[ServerFrame] =
  ## Reads until `count` complete server frames arrived or the peer is silent.
  var received: string
  for _ in 0 ..< 30:
    received.add recvFor(socket, 100)
    result = frames(received)
    if result.len >= count:
      return

proc contentLengthRequest(bodyLen: int, keepAlive: bool): string =
  result = "POST /" & $bodyLen & " HTTP/1.1\r\n" &
    "Host: localhost\r\n" &
    "Content-Length: " & $bodyLen & "\r\n" &
    (if keepAlive: "Connection: keep-alive\r\n" else: "Connection: close\r\n") &
    "\r\n"
  if bodyLen > 0:
    result.add(pattern(bodyLen))

proc contentLengthBodiesAccepted() =
  for size in contentLengthSizes:
    let response = exchange(port, contentLengthRequest(size, false))
    doAssert response.startsWith("HTTP/1.1 200"), response.splitLines()[0]
    echo "  content-length body of ", size, " bytes: ok"

proc chunkedBodiesAccepted() =
  for size in chunkedSizes:
    let body = pattern(size)
    var request = "POST /" & $size & " HTTP/1.1\r\n" &
      "Host: localhost\r\n" &
      "Transfer-Encoding: chunked\r\n" &
      "Connection: close\r\n\r\n"

    var offset = 0
    while offset < size:
      let length = min(chunkSize, size - offset)
      request.add(noLeadingZerosHex(length))
      request.add("\r\n")
      request.add(body[offset ..< offset + length])
      request.add("\r\n")
      offset += length

    request.add("0\r\n\r\n")

    let response = exchange(port, request)
    doAssert response.startsWith("HTTP/1.1 200"), response.splitLines()[0]
    echo "  chunked body of ", size, " bytes: ok"

proc pipelinedContentLengthLargerSecondRequest() =
  # Two pipelined content-length requests where the second is larger than the
  # first body. The second request's headers and part of its body arrive in
  # the same write as the first request, so removing the first body from the
  # receive buffer shifts the second request down over itself.
  let
    socket = openTcpSocket(port)
    first = contentLengthRequest(pipelinedFirstSize, true)
    second = contentLengthRequest(pipelinedSecondSize, false)
    splitAt = second.len div 2

  try:
    sendAll(socket, first & second[0 ..< splitAt])

    let firstResponse = readUntil(socket, "\r\n\r\nok")
    doAssert firstResponse.startsWith("HTTP/1.1 200"), firstResponse.splitLines()[0]

    sendAll(socket, second[splitAt ..^ 1])

    let secondResponse = readUntil(socket, "\r\n\r\nok")
    doAssert secondResponse.startsWith("HTTP/1.1 200"), secondResponse.splitLines()[0]
  finally:
    socket.close()

  echo "  pipelined content-length bodies of ", pipelinedFirstSize, " and ",
    pipelinedSecondSize, " bytes: ok"

proc chunkedTrailersThenLargerPipelinedRequest() =
  # Chunked request with trailers followed in the same write by a larger
  # pipelined request: shifting past the zero-chunk line, each trailer line,
  # and the terminating empty line must overlap the trailing pipelined bytes.
  let
    socket = openTcpSocket(port)
    firstBody = pattern(pipelinedFirstSize)
    first =
      "POST /" & $pipelinedFirstSize & " HTTP/1.1\r\n" &
      "Host: localhost\r\n" &
      "Transfer-Encoding: chunked\r\n" &
      "Connection: keep-alive\r\n\r\n" &
      noLeadingZerosHex(pipelinedFirstSize) & "\r\n" &
      firstBody & "\r\n" &
      "0\r\n" &
      "X-Trailer-A: one\r\n" &
      "X-Trailer-B: two\r\n" &
      "\r\n"
    second = contentLengthRequest(pipelinedSecondSize, false)
    splitAt = second.len div 2

  try:
    sendAll(socket, first & second[0 ..< splitAt])

    let firstResponse = readUntil(socket, "\r\n\r\nok")
    doAssert firstResponse.startsWith("HTTP/1.1 200"), firstResponse.splitLines()[0]

    sendAll(socket, second[splitAt ..^ 1])

    let secondResponse = readUntil(socket, "\r\n\r\nok")
    doAssert secondResponse.startsWith("HTTP/1.1 200"), secondResponse.splitLines()[0]
  finally:
    socket.close()

  echo "  chunked trailer + pipelined body of ", pipelinedSecondSize, " bytes: ok"

proc zeroChunkThenLargerPipelinedRequest() =
  # Zero-chunk request (no trailers) followed in the same write by a larger
  # pipelined request: removing the `0\r\n` line overlaps the buffered
  # pipelined request bytes.
  let
    socket = openTcpSocket(port)
    first =
      "POST /0 HTTP/1.1\r\n" &
      "Host: localhost\r\n" &
      "Transfer-Encoding: chunked\r\n" &
      "Connection: keep-alive\r\n\r\n" &
      "0\r\n\r\n"
    second = contentLengthRequest(pipelinedSecondSize, false)
    splitAt = second.len div 2

  try:
    sendAll(socket, first & second[0 ..< splitAt])

    let firstResponse = readUntil(socket, "\r\n\r\nok")
    doAssert firstResponse.startsWith("HTTP/1.1 200"), firstResponse.splitLines()[0]

    sendAll(socket, second[splitAt ..^ 1])

    let secondResponse = readUntil(socket, "\r\n\r\nok")
    doAssert secondResponse.startsWith("HTTP/1.1 200"), secondResponse.splitLines()[0]
  finally:
    socket.close()

  echo "  zero-chunk + pipelined body of ", pipelinedSecondSize, " bytes: ok"

proc twoClientFramesLargerSecondFrame() =
  # Two client frames in a single write where the second is much larger than
  # the first, so removing the first frame from the receive buffer shifts the
  # second frame down over itself.
  let socket = openTcpSocket(port)

  try:
    let upgradeResponse = socket.handshake()
    doAssert upgradeResponse.startsWith("HTTP/1.1 101"),
      upgradeResponse.splitLines()[0]

    sendAll(socket,
      clientFrame(0x1, pattern(websocketFirstSize)) &
      clientFrame(0x1, pattern(websocketSecondSize))
    )

    let
      replies = recvFrames(socket, 2)
      firstReply = replyFor(websocketFirstSize)
      secondReply = replyFor(websocketSecondSize)
    doAssert replies.len == 2, "expected 2 replies, got " & $replies.len
    doAssert replies[0].payload == firstReply,
      "first frame corrupted: " & replies[0].payload
    doAssert replies[1].payload == secondReply,
      "second frame corrupted: " & replies[1].payload

    # Coalesced control frame (Ping) followed immediately by a much larger
    # Text frame in one write so removing the control frame overlaps the
    # remaining Text frame in recvBuf.
    sendAll(socket,
      clientFrame(0x9, "p") &
      clientFrame(0x1, pattern(websocketSecondSize))
    )

    # The library answers the Ping with a Pong first, then the handler's reply.
    let controlFrames = recvFrames(socket, 3)
    doAssert controlFrames.len == 3,
      "expected a Pong and 2 replies, got " & $controlFrames.len
    doAssert controlFrames[0].opcode == 0xA and controlFrames[0].payload == "p",
      "coalesced ping not answered: " & controlFrames[0].payload
    doAssert controlFrames[1].payload == "ping=p",
      "coalesced ping corrupted: " & controlFrames[1].payload
    doAssert controlFrames[2].payload == secondReply,
      "frame after coalesced ping corrupted: " & controlFrames[2].payload
  finally:
    socket.close()

  echo "  websocket frames of ", websocketFirstSize, " and ",
    websocketSecondSize, " bytes in one write (plus coalesced ping): ok"

proc requesterProc() =
  server.waitUntilReady()



  contentLengthBodiesAccepted()

  chunkedBodiesAccepted()

  pipelinedContentLengthLargerSecondRequest()

  chunkedTrailersThenLargerPipelinedRequest()

  zeroChunkThenLargerPipelinedRequest()

  twoClientFramesLargerSecondFrame()

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
