## Stability row 1: a connection silent past its deadline is closed, and a slow
## but legitimate upload that stays inside the body deadline still gets 200.
## The deadlines are per-connection silence, not a total request budget.

import qummy, ./raw_tcp, std/monotimes, std/nativesockets, std/os, std/strutils

const
  port = Port(8098)
  megabyte = 1024 * 1024
  chunkSize = 128 * 1024

proc handler(request: Request) =
  if request.path == "/upload":
    request.respond(200, body = $request.body.len)
  else:
    request.respond(200, body = "fast")

let server = newServer(
  handler,
  headerTimeout = 1.0,
  bodyTimeout = 2.0,
  idleTimeout = 1.0
)

proc closedWithin(socket: SocketHandle, ms: int): bool =
  ## True when the server closes the connection within `ms`.
  let deadline = getMonoTime().ticks + int64(ms) * 1_000_000
  var buffer = newString(64)
  while getMonoTime().ticks < deadline:
    var readable = @[socket]
    if selectRead(readable, 50) > 0:
      if socket.recv(buffer[0].addr, buffer.len.cint, 0) <= 0:
        return true

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  block:
    # Opened and left silent: no request ever starts.
    let socket = openTcpSocket(port)
    try:
      doAssert closedWithin(socket, 3000),
        "silent connection not closed within the idle deadline"
      echo "  silent connection: closed by the idle deadline"
    finally:
      socket.close()

  block:
    # A request that stops partway through its headers.
    let socket = openTcpSocket(port)
    try:
      sendAll(socket, "GET /fast HTTP/1.1\r\nHost: x\r\n")
      doAssert closedWithin(socket, 3000),
        "half-sent header block not closed within the header deadline"
      echo "  request stopped mid-header: closed by the header deadline"
    finally:
      socket.close()

  block:
    # A body that stops partway through the length it declared.
    let socket = openTcpSocket(port)
    try:
      sendAll(socket,
        "POST /upload HTTP/1.1\r\nHost: x\r\nContent-Length: 1000\r\n\r\n" &
        "123456789"
      )
      doAssert closedWithin(socket, 5000),
        "stalled body not closed within the body deadline"
      echo "  body stopped mid-length: closed by the body deadline"
    finally:
      socket.close()

  block:
    # One megabyte delivered in pieces, each gap far inside bodyTimeout. The
    # whole upload takes longer than bodyTimeout, which is the point: only
    # silence counts.
    let socket = openTcpSocket(port)
    try:
      sendAll(socket,
        "POST /upload HTTP/1.1\r\nHost: x\r\nContent-Length: " & $megabyte &
        "\r\nConnection: close\r\n\r\n"
      )
      var sent = 0
      while sent < megabyte:
        let len = min(chunkSize, megabyte - sent)
        sendAll(socket, repeat('a', len))
        inc sent, len
        sleep(120)
      let response = recvUntilClose(socket)
      doAssert response.startsWith("HTTP/1.1 200"), response.splitLines()[0]
      doAssert bodyOf(response) == $megabyte, repr(bodyOf(response))
      echo "  1 MB upload inside the body deadline: 200 with " & $megabyte
    finally:
      socket.close()

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
