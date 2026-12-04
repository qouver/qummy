## Raw TCP client for the tests that have to see the bytes on the wire, such as
## the response to a request the server rejects before it becomes a Request.
## Not a test file: `nimble test` only runs tests/test*.nim.

import qummy, std/nativesockets, std/os, std/strutils
export strutils

when defined(windows):
  import winlean
elif defined(posix):
  import posix

proc openTcpSocket*(port: Port, receiveBufferBytes = 0): SocketHandle =
  result = createNativeSocket(
    Domain.AF_INET,
    SockType.SOCK_STREAM,
    Protocol.IPPROTO_TCP,
    false
  )
  if result == osInvalidSocket:
    raiseOSError(osLastError())

  when defined(posix):
    # Set before connect: a small window is what makes a peer that never reads
    # keep the server's frames in its own queue.
    if receiveBufferBytes > 0:
      result.setSockOptInt(SOL_SOCKET, SO_RCVBUF, receiveBufferBytes)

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

proc sendAll*(socket: SocketHandle, data: string) =
  ## Sends all of `data`, looping over short writes: one `send` can return
  ## less than asked on a loaded host, and a silently truncated body used to
  ## surface as a confusing timeout further down the test.
  var sent = 0
  while sent < data.len:
    let bytesSent = socket.send(data[sent].addr, (data.len - sent).cint, 0)
    if bytesSent < 0:
      raiseOSError(osLastError())
    if bytesSent == 0:
      raise newException(IOError, "send wrote nothing; failing instead of looping")
    sent += bytesSent

const readTimeoutMs* = 3000

proc recvUntilClose*(socket: SocketHandle): string =
  ## Reads until the server closes the connection, or until readTimeoutMs pass
  ## with nothing more to read. The timeout turns a server that never answers
  ## into a failed assertion on the bytes received, not a test that hangs.
  var buffer = newString(4096)
  while true:
    var readable = @[socket]
    if selectRead(readable, readTimeoutMs) == 0:
      doAssert result.len > 0, "no response within " & $readTimeoutMs & "ms"
      return
    let bytesReceived = socket.recv(buffer[0].addr, buffer.len.cint, 0)
    if bytesReceived <= 0:
      break
    result.add buffer[0 ..< bytesReceived]

proc recvFor*(socket: SocketHandle, ms = readTimeoutMs): string =
  ## Everything that arrives until `ms` pass with nothing more to read. Unlike
  ## recvUntilClose this does not mind an empty answer: it is the assertion for
  ## a case that expects the server to stay silent.
  var buffer = newString(4096)
  while true:
    var readable = @[socket]
    if selectRead(readable, ms) == 0:
      return
    let bytesReceived = socket.recv(buffer[0].addr, buffer.len.cint, 0)
    if bytesReceived <= 0:
      return
    result.add buffer[0 ..< bytesReceived]

proc exchange*(port: Port, request: string): string =
  ## Sends one request and returns everything read back until the server closes.
  let socket = openTcpSocket(port)
  try:
    sendAll(socket, request)
    result = recvUntilClose(socket)
  finally:
    socket.close()

proc responseCount*(responses: string): int =
  ## Number of HTTP responses in a capture, by status line.
  var offset = 0
  while true:
    let found = responses.find("HTTP/1.1 ", start = offset)
    if found < 0:
      return
    inc result
    offset = found + 9

proc bodyOf*(response: string): string =
  ## The body of the first response, taken from the last blank line.
  let splitAt = response.find("\r\n\r\n")
  if splitAt < 0:
    return ""
  response[splitAt + 4 .. ^1]
