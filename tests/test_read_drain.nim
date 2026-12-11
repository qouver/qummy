## A request larger than the initial receive buffer completes in one readiness
## event: the reactor drains what the kernel holds, bounded by
## `maxReadDrainPerEvent`. Covers bodies spanning the initial buffer, bodies past
## the drain cap, pipelined bytes drained together, and a half-close after the body.

import qummy, qummy/private/server_types, ./raw_tcp
import std/[monotimes, nativesockets]
when defined(posix):
  import std/posix

const
  port = Port(8186)
  # Past maxReadDrainPerEvent (1 MiB) so the drain stops mid-body once and
  # the rest arrives on the next readiness event; under the 4 MiB maxBodyLen.
  bigBodyLen = 1536 * 1024

proc patternBody(len: int): string =
  result = newString(len)
  for i in 0 ..< len:
    result[i] = char(int('a') + i mod 26)

proc handler(request: Request) {.gcsafe.} =
  if request.httpMethod == "POST":
    var intact = true
    for i, c in request.body:
      if c != char(int('a') + i mod 26):
        intact = false
        break
    request.respond(
      200,
      body = (if intact: "[ok " else: "[bad ") & $request.body.len & "]"
    )
  else:
    request.respond(200, body = "[get " & request.path & "]")

var cfg = defaultServerConfig()
cfg.maxBodyLen = 4 * 1024 * 1024
let server = newServer(handler, config = cfg)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  block: # body + headers in one write, past the initial receive buffer
    let body = patternBody(initialRecvBufLen + 1)
    let socket = openTcpSocket(port)
    defer: socket.close()
    sendAll(socket,
      "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: " & $body.len &
        "\r\nConnection: close\r\n\r\n" & body
    )
    let responses = recvUntilClose(socket)
    doAssert responseCount(responses) == 1, repr(responses)
    doAssert ("[ok " & $body.len & "]") in responses, repr(responses)
    echo "  ", body.len, "-byte POST in one write: echoed intact"

  block: # body past the per-event drain cap completes across events
    let body = patternBody(bigBodyLen)
    let socket = openTcpSocket(port)
    defer: socket.close()
    sendAll(socket,
      "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: " & $body.len &
        "\r\nConnection: close\r\n\r\n" & body
    )
    let responses = recvUntilClose(socket)
    doAssert responseCount(responses) == 1, "no response for a " &
      $bigBodyLen & " byte body"
    doAssert ("[ok " & $bigBodyLen & "]") in responses,
      "a " & $bigBodyLen & " byte body did not come back intact"
    echo "  1.5 MiB POST, past the drain cap: echoed intact"

  block: # a pipelined request drained with the body is still answered
    let body = patternBody(8192)
    let socket = openTcpSocket(port)
    defer: socket.close()
    sendAll(socket,
      "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: " & $body.len &
        "\r\n\r\n" & body &
      "GET /after HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
    )
    let responses = recvUntilClose(socket)
    doAssert responseCount(responses) == 2, repr(responses)
    doAssert "[ok 8192]" in responses, repr(responses)
    doAssert "[get /after]" in responses, repr(responses)
    echo "  8 KiB POST plus pipelined GET in one write: two responses"

  when defined(posix):
    block: # half-close right after a body that spans the initial buffer
      let body = patternBody(8192)
      let socket = openTcpSocket(port)
      defer: socket.close()
      sendAll(socket,
        "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: " & $body.len &
          "\r\n\r\n" & body
      )
      doAssert shutdown(socket, SHUT_WR) == 0
      let
        closeStart = getMonoTime().ticks
        responses = recvUntilClose(socket)
      doAssert responseCount(responses) == 1, repr(responses)
      doAssert "[ok 8192]" in responses, repr(responses)
      # The close must come from the re-reported EOF, not from recvUntilClose
      # giving up after its 3 s silence timeout; a soft pin here would let a
      # lost deferred-EOF regression pass.
      doAssert getMonoTime().ticks - closeStart < 2_500_000_000,
        "close came from the read timeout, not the re-reported EOF"
      echo "  8 KiB POST then shutdown(SHUT_WR): answered, then closed"

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
