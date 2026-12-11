## `recvBuf` doubles whenever it is full and must shrink back once the request
## is parsed. 50 keep-alive connections each carry a 200 KB POST plus one
## pipelined byte, then the resident bytes per connection are checked against a
## budget. RSS is read from the process itself with `ps`.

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
    for _ in 0 ..< 300:
      if server.metrics().activeConnections == 0: break
      sleep(10)
    doAssert server.metrics().activeConnections == 0, "the warm-up connection stayed open"

    let before = rssKb()

    var held: seq[SocketHandle]
    for i in 0 ..< connections:
      let socket = openTcpSocket(port)
      let head = "POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: " &
        $bodyLen & "\r\n\r\n"
      # The body, then one byte that cannot complete a request: that tail is
      # what kept the grown buffer while the connection waited for the rest.
      sendAll(socket, head)
      sendAll(socket, body)
      sendAll(socket, "G")
      # Wait for the 200 response before moving on so every buffer has been
      # reclaimed while all connections remain open on keep-alive, and glibc
      # can reuse freed 256 KB chunks rather than inflating the heap concurrently.
      let response = readUntil(socket, "\r\n\r\nok")
      doAssert "HTTP/1.1 200" in response, repr(response)
      held.add socket

    sleep(300) # lets the server free the last grown buffers before RSS is read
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
var cfg = defaultServerConfig()
cfg.workerThreads = 2
let server = newServer(handler, config = cfg)
activeServer = server
var requesterThread: Thread[void]
createThread(requesterThread, requesterProc)
server.serve(port)
joinThread(requesterThread)

echo "Done"
