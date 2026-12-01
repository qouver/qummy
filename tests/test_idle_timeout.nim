## Stability row 1 & AUD-STB-03: idle silence uses `idleTimeout`, while
## `headerTimeout` and `bodyTimeout` enforce total phase deadlines so 1-byte
## Slowloris/Slow-POST trickles cannot pin connections indefinitely. A normal
## upload that finishes inside `bodyTimeout` still gets 200.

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
  config = serverConfig(
    headerTimeout = 1.0,
    bodyTimeout = 2.0,
    idleTimeout = 1.0
  )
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
    # One megabyte delivered in pieces inside the total bodyTimeout (2.0 s).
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

  block:
    # AUD-STB-03: Slowloris 1-byte header trickle (every 200 ms, well inside
    # headerTimeout = 1.0 s) must still close once total header duration passes.
    let socket = openTcpSocket(port)
    try:
      sendAll(socket, "GET /fast HTTP/1.1\r\nHost: x\r\nX-Slow: ")
      var closed = false
      for _ in 0 ..< 15:
        sleep(200)
        if closedWithin(socket, 10):
          closed = true
          break
        try:
          sendAll(socket, "a")
        except OSError:
          closed = true
          break
      doAssert closed, "1-byte header trickle bypassed headerTimeout"
      echo "  1-byte header trickle: closed by total header deadline"
    finally:
      socket.close()

  block:
    # AUD-STB-03: Slow-POST 1-byte body trickle (every 300 ms, well inside
    # bodyTimeout = 2.0 s) must still close once total body duration passes.
    let socket = openTcpSocket(port)
    try:
      sendAll(socket,
        "POST /upload HTTP/1.1\r\nHost: x\r\nContent-Length: 1000\r\n\r\n"
      )
      var closed = false
      for _ in 0 ..< 15:
        sleep(300)
        if closedWithin(socket, 10):
          closed = true
          break
        try:
          sendAll(socket, "b")
        except OSError:
          closed = true
          break
      doAssert closed, "1-byte body trickle bypassed bodyTimeout"
      echo "  1-byte body trickle: closed by total body deadline"
    finally:
      socket.close()

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
