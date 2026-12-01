## Plan-performance row 5: `recvBuf` doubles whenever it is full and used to be
## reset to its initial length only on a new connection, so a keep-alive
## connection that carried one 200 KB POST kept the grown buffer for its whole
## life. This is the row's own probe: 50 connections, a 200 KB POST plus one
## pipelined byte each, and the resident bytes each connection holds afterwards.
## RSS is read from the process itself with `ps`, the same way the row measured
## 300.8 KB per connection, so the before and after numbers are comparable.

import qummy, ./raw_tcp
import std/[nativesockets, os, strutils]
when not defined(linux):
  import std/osproc

const
  port = Port(8130)
  connections = 50
  bodyLen = 200 * 1024
  maxKbPerConnection = 60

var activeServer: Server
var body: string

proc handler(request: Request) =
  request.respond(200, body = "ok")

proc rssKb(): int =
  when defined(linux):
    for line in readFile("/proc/self/status").splitLines():
      if line.startsWith("VmRSS:"):
        let parts = line.splitWhitespace()
        if parts.len >= 2:
          return parseInt(parts[1])
    raise newException(ValueError, "VmRSS not found in /proc/self/status")
  else:
    let (output, _) = execCmdEx("ps -o rss= -p " & $getCurrentProcessId())
    parseInt(output.strip())

proc recvResponse(socket: SocketHandle): string =
  ## Reads one keep-alive HTTP response (`\r\n\r\nok`) without waiting for the
  ## server to close the connection or hit `headerTimeout`.
  var buffer = newString(4096)
  while "\r\n\r\nok" notin result:
    var readable = @[socket]
    if selectRead(readable, 3000) == 0:
      break
    let bytesReceived = socket.recv(buffer[0].addr, buffer.len.cint, 0)
    if bytesReceived <= 0:
      break
    result.add buffer[0 ..< bytesReceived]

proc requesterProc() {.thread.} =
  let server = activeServer
  server.waitUntilReady()
  {.cast(gcsafe).}:
    # One connection first, closed, so the process has taken whatever it needs
    # for a connection before the baseline is read.
    let warm = exchange(
      port, "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
    )
    doAssert "HTTP/1.1 200" in warm, repr(warm)
    sleep(200)

    let before = rssKb()

    var held: seq[SocketHandle]
    for i in 0 ..< connections:
      let socket = openTcpSocket(port)
      let head = "POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: " &
        $bodyLen & "\r\n\r\n"
      # The body, then one byte that cannot complete a request: that tail is
      # what kept the grown buffer while the connection waited for the rest.
      doAssert socket.send(head.cstring, head.len.cint, 0) == head.len.cint
      var sent = 0
      while sent < body.len:
        let n = socket.send(body[sent].addr, (body.len - sent).cint, 0)
        doAssert n > 0, "send failed"
        sent += n
      doAssert socket.send("G".cstring, 1.cint, 0) == 1
      # Wait for the 200 response before moving on so every buffer has been
      # reclaimed while all connections remain open on keep-alive, and glibc
      # can reuse freed 256 KB chunks rather than inflating the heap concurrently.
      let response = recvResponse(socket)
      doAssert "HTTP/1.1 200" in response, repr(response)
      held.add socket

    sleep(300)
    let after = rssKb()
    let perConnection = max(after - before, 0) div connections
    echo "  200 KB POST + 1 byte, " & $connections & " keep-alive connections: " &
      $perConnection & " KB per connection after the body"
    doAssert perConnection <= maxKbPerConnection,
      "a connection keeps " & $perConnection & " KB after a large body, budget " &
      $maxKbPerConnection & " KB"

    for socket in held:
      socket.close()
    server.close()

body = repeat('x', bodyLen)
let server = newServer(handler, config = serverConfig(workerThreads = 2))
activeServer = server
var requesterThread: Thread[void]
createThread(requesterThread, requesterProc)
server.serve(port)
joinThread(requesterThread)

echo "Done"
