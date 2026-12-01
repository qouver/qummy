import qummy, std/nativesockets, std/os, std/strutils

when defined(windows):
  import winlean
elif defined(posix):
  import posix

const
  port = Port(8081)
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
  websocketPath = "/websocket"

proc pattern(length: int): string =
  let unit = "0123456789"
  result = newStringOfCap(length)
  while result.len < length:
    result.add(unit)
  result.setLen(length)

proc noLeadingZerosHex(length: int): string =
  ## strictParseHex rejects chunk lengths with leading zeros.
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
  var expected = request.body.len
  try:
    expected = parseInt(request.path[1 ..^ 1])
  except ValueError:
    discard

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

proc requesterProc() =
  server.waitUntilReady()

  proc openTcpSocket(): SocketHandle =
    result = createNativeSocket(
      Domain.AF_INET,
      SockType.SOCK_STREAM,
      Protocol.IPPROTO_TCP,
      false
    )
    if result == osInvalidSocket:
      raiseOSError(osLastError())

    let ai = getAddrInfo(
      "localhost",
      port,
      Domain.AF_INET,
      SockType.SOCK_STREAM,
      Protocol.IPPROTO_TCP,
    )
    try:
      if result.connect(ai.ai_addr, ai.ai_addrlen.SockLen) < 0:
        raiseOSError(osLastError())
    finally:
      freeAddrInfo(ai)

  proc sendAll(socket: SocketHandle, data: string) =
    var sent = 0
    while sent < data.len:
      let bytesSent = socket.send(data[sent].addr, (data.len - sent).cint, 0)
      if bytesSent < 0:
        raiseOSError(osLastError())
      sent += bytesSent

  proc recvMore(socket: SocketHandle, buffer: var string) =
    var chunk = newString(4_096)
    let bytesReceived = socket.recv(chunk[0].addr, chunk.len.cint, 0)
    if bytesReceived <= 0:
      raise newException(IOError, "connection closed while receiving")
    buffer.add(chunk[0 ..< bytesReceived])

  proc recvUntil(socket: SocketHandle, marker: string): string =
    while not result.contains(marker):
      recvMore(socket, result)

  proc postOnce(request: string): string =
    let socket = openTcpSocket()

    sendAll(socket, request)

    var recvBuf = newString(4_096)
    while true:
      let bytesReceived = socket.recv(recvBuf[0].addr, recvBuf.len.cint, 0)
      if bytesReceived <= 0:
        break
      result.add(recvBuf[0 ..< bytesReceived])

    socket.close()

  proc contentLengthRequest(bodyLen: int, keepAlive: bool): string =
    result = "POST /" & $bodyLen & " HTTP/1.1\r\n" &
      "Host: localhost\r\n" &
      "Content-Length: " & $bodyLen & "\r\n" &
      (if keepAlive: "Connection: keep-alive\r\n" else: "Connection: close\r\n") &
      "\r\n"
    if bodyLen > 0:
      result.add(pattern(bodyLen))

  proc maskedFrame(opcode: uint8, payload: string): string =
    const mask = [0x12'u8, 0x34, 0x56, 0x78]
    result.add char(0x80'u8 or opcode)
    if payload.len <= 125:
      result.add char(0x80'u8 or payload.len.uint8)
    elif payload.len <= 0xFFFF:
      result.add char(0x80'u8 or 126'u8)
      result.add char((payload.len shr 8).uint8)
      result.add char(payload.len.uint8)
    else:
      raise newException(ValueError, "test frame is too large")
    for b in mask:
      result.add char(b)
    for i, c in payload:
      result.add char(c.uint8 xor mask[i mod 4])

  proc serverFrames(received: string): seq[string] =
    ## Parses unmasked server frames, stops at the first incomplete one.
    var offset = 0
    while offset + 2 <= received.len:
      let
        b1 = received[offset + 1].uint8
        payloadLen = (b1 and 0b01111111).int
        headerLen = if payloadLen == 126: 4 elif payloadLen == 127: 10 else: 2
      if (b1 and 0b10000000) != 0:
        raise newException(IOError, "server sent a masked frame")
      if offset + headerLen > received.len:
        break
      var length = payloadLen
      if payloadLen == 126:
        if offset + 4 > received.len:
          break
        length = (received[offset + 2].ord shl 8) or received[offset + 3].ord
      elif payloadLen == 127:
        raise newException(ValueError, "unexpected 64 bit frame length")
      if offset + headerLen + length > received.len:
        break
      result.add received[offset + headerLen ..< offset + headerLen + length]
      offset += headerLen + length

  block:
    for size in contentLengthSizes:
      let response = postOnce(contentLengthRequest(size, false))
      doAssert response.startsWith("HTTP/1.1 200"), response.splitLines()[0]
      echo "  content-length body of ", size, " bytes: ok"

  block:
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

      let response = postOnce(request)
      doAssert response.startsWith("HTTP/1.1 200"), response.splitLines()[0]
      echo "  chunked body of ", size, " bytes: ok"

  block:
    # Two pipelined content-length requests where the second is larger than the
    # first body. The second request's headers and part of its body arrive in
    # the same write as the first request, so removing the first body from the
    # receive buffer shifts the second request down over itself.
    let
      socket = openTcpSocket()
      first = contentLengthRequest(pipelinedFirstSize, true)
      second = contentLengthRequest(pipelinedSecondSize, false)
      splitAt = second.len div 2

    try:
      sendAll(socket, first & second[0 ..< splitAt])

      let firstResponse = recvUntil(socket, "\r\n\r\nok")
      doAssert firstResponse.startsWith("HTTP/1.1 200"), firstResponse.splitLines()[0]

      sendAll(socket, second[splitAt ..^ 1])

      let secondResponse = recvUntil(socket, "\r\n\r\nok")
      doAssert secondResponse.startsWith("HTTP/1.1 200"), secondResponse.splitLines()[0]
    finally:
      socket.close()

    echo "  pipelined content-length bodies of ", pipelinedFirstSize, " and ",
      pipelinedSecondSize, " bytes: ok"

  block:
    # Chunked request with trailers followed in the same write by a larger
    # pipelined request: shifting past the zero-chunk line, each trailer line,
    # and the terminating empty line must overlap the trailing pipelined bytes.
    let
      socket = openTcpSocket()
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

      let firstResponse = recvUntil(socket, "\r\n\r\nok")
      doAssert firstResponse.startsWith("HTTP/1.1 200"), firstResponse.splitLines()[0]

      sendAll(socket, second[splitAt ..^ 1])

      let secondResponse = recvUntil(socket, "\r\n\r\nok")
      doAssert secondResponse.startsWith("HTTP/1.1 200"), secondResponse.splitLines()[0]
    finally:
      socket.close()

    echo "  chunked trailer + pipelined body of ", pipelinedSecondSize, " bytes: ok"

  block:
    # Zero-chunk request (no trailers) followed in the same write by a larger
    # pipelined request: removing the `0\r\n` line overlaps the buffered
    # pipelined request bytes.
    let
      socket = openTcpSocket()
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

      let firstResponse = recvUntil(socket, "\r\n\r\nok")
      doAssert firstResponse.startsWith("HTTP/1.1 200"), firstResponse.splitLines()[0]

      sendAll(socket, second[splitAt ..^ 1])

      let secondResponse = recvUntil(socket, "\r\n\r\nok")
      doAssert secondResponse.startsWith("HTTP/1.1 200"), secondResponse.splitLines()[0]
    finally:
      socket.close()

    echo "  zero-chunk + pipelined body of ", pipelinedSecondSize, " bytes: ok"

  block:
    # Two client frames in a single write where the second is much larger than
    # the first, so removing the first frame from the receive buffer shifts the
    # second frame down over itself.
    let socket = openTcpSocket()

    try:
      sendAll(socket,
        "GET " & websocketPath & " HTTP/1.1\r\n" &
        "Host: localhost\r\n" &
        "Upgrade: websocket\r\n" &
        "Connection: Upgrade\r\n" &
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" &
        "Sec-WebSocket-Version: 13\r\n\r\n"
      )

      let upgradeResponse = recvUntil(socket, "\r\n\r\n")
      doAssert upgradeResponse.startsWith("HTTP/1.1 101"),
        upgradeResponse.splitLines()[0]

      sendAll(socket,
        maskedFrame(0x1, pattern(websocketFirstSize)) &
        maskedFrame(0x1, pattern(websocketSecondSize))
      )

      var received: string
      while serverFrames(received).len < 2:
        recvMore(socket, received)

      let
        frames = serverFrames(received)
        firstReply = replyFor(websocketFirstSize)
        secondReply = replyFor(websocketSecondSize)
      doAssert frames.len == 2, "expected 2 replies, got " & $frames.len
      doAssert frames[0] == firstReply, "first frame corrupted: " & frames[0]
      doAssert frames[1] == secondReply, "second frame corrupted: " & frames[1]

      # Coalesced control frame (Ping) followed immediately by a much larger
      # Text frame in one write so removing the control frame overlaps the
      # remaining Text frame in recvBuf.
      sendAll(socket,
        maskedFrame(0x9, "p") &
        maskedFrame(0x1, pattern(websocketSecondSize))
      )

      var controlReceived: string
      while serverFrames(controlReceived).len < 2:
        recvMore(socket, controlReceived)

      let controlFrames = serverFrames(controlReceived)
      doAssert controlFrames.len == 2,
        "expected 2 coalesced replies, got " & $controlFrames.len
      doAssert controlFrames[0] == "ping=p",
        "coalesced ping corrupted: " & controlFrames[0]
      doAssert controlFrames[1] == secondReply,
        "frame after coalesced ping corrupted: " & controlFrames[1]
    finally:
      socket.close()

    echo "  websocket frames of ", websocketFirstSize, " and ",
      websocketSecondSize, " bytes in one write (plus coalesced ping): ok"

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

# Start the server
server.serve(port)
joinThread(requesterThread)
