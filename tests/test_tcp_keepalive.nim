## Accepted TCP sockets carry SO_KEEPALIVE, so a peer that vanishes without
## FIN or RST (NAT timeout, network switch, power loss) is eventually found by
## the kernel instead of holding its connection slot forever.

import qummy, qummy/private/server_types, ./raw_tcp
import std/nativesockets

const port = Port(8347)

proc handler(request: Request) =
  var keepAlive = -1
  try:
    keepAlive = request.impl.clientSocket.getSockOptInt(SOL_SOCKET, SO_KEEPALIVE.int)
  except OSError:
    discard
  request.respond(200, body = $keepAlive)

let server = newServer(handler)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()
  try:
    let response = exchange(
      port, "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 200"), repr(response)
    let keepAlive = response.bodyOf().parseInt()
    doAssert keepAlive > 0,
      "SO_KEEPALIVE on the accepted socket is " & $keepAlive & ", want set"
  finally:
    server.close()

createThread(requesterThread, requesterProc)
server.serve(port)
joinThread(requesterThread)
