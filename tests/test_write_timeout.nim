## AUD-STB-02: a slow HTTP reader whose outgoing buffers make no progress past
## `writeTimeout` is closed instead of pinning its connection slot forever,
## while a reader that drains the response receives the full body.

import qummy, ./raw_tcp
import std/monotimes, std/nativesockets, std/os, std/strutils
when defined(posix):
  import std/posix

const
  port = Port(8140)
  bigBody = 4 * 1024 * 1024

proc handler(request: Request) =
  request.respond(200, body = repeat('x', bigBody))

var cfg = defaultServerConfig()
cfg.headerTimeout = 10.0
cfg.bodyTimeout = 10.0
cfg.idleTimeout = 10.0
cfg.writeTimeout = 0.8
let server = newServer(
  handler,
  config = cfg
)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  block:
    # Slow reader: tiny kernel receive window and never reads until past
    # writeTimeout (0.8 s) + one sweep interval (0.5 s). The server must have
    # closed the connection before the full 4 MB body could be delivered.
    let socket = openTcpSocket(port, receiveBufferBytes = 1024)
    try:
      socket.sendAll("GET /big HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
      sleep(1800)
      let started = getMonoTime().ticks
      let partial = socket.recvUntilClose()
      let drainMs = (getMonoTime().ticks - started) div 1_000_000
      doAssert partial.len < bigBody,
        "slow reader received full 4 MB body; writeTimeout did not fire"
      doAssert drainMs < 2500,
        "socket was still open after writeTimeout (" & $drainMs & "ms)"
      echo "  slow reader: closed by writeTimeout after ", partial.len, " bytes"
    finally:
      socket.close()

  block:
    # Pipelined POST body trickle must not refresh writeTimeout while the client
    # reads zero bytes from a pending large response.
    let socket = openTcpSocket(port, receiveBufferBytes = 1024)
    try:
      when defined(posix) and declared(SO_NOSIGPIPE):
        socket.setSockOptInt(SOL_SOCKET, SO_NOSIGPIPE, 1)
      let sendFlags =
        when defined(posix) and declared(MSG_NOSIGNAL): MSG_NOSIGNAL else: 0'i32
      socket.sendAll(
        "GET /big HTTP/1.1\r\nHost: x\r\n\r\n" &
        "POST /big HTTP/1.1\r\nHost: x\r\nContent-Length: 1000\r\n\r\n"
      )
      for _ in 0 ..< 12:
        sleep(150)
        if socket.send("a".cstring, 1.cint, sendFlags) <= 0:
          break
      let started = getMonoTime().ticks
      let partial = socket.recvUntilClose()
      let drainMs = (getMonoTime().ticks - started) div 1_000_000
      doAssert partial.len < bigBody,
        "trickling slow reader received full 4 MB body; writeTimeout bypassed"
      doAssert drainMs < 2500,
        "socket was still open after writeTimeout (" & $drainMs & "ms)"
      echo "  trickling slow reader: closed by writeTimeout after ",
        partial.len, " bytes"
    finally:
      socket.close()

  block:
    # Guard: a client that reads the response gets 200 and the full 4 MB body.
    let socket = openTcpSocket(port)
    try:
      socket.sendAll("GET /big HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
      let response = socket.recvUntilClose()
      doAssert response.startsWith("HTTP/1.1 200"), response.splitLines()[0]
      doAssert bodyOf(response).len == bigBody,
        "got " & $bodyOf(response).len & " bytes, want " & $bigBody
      echo "  normal reader: 200 with full ", bigBody, " bytes"
    finally:
      socket.close()

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
