## RFC 9112 5.1: one Host

import qummy, ./raw_tcp

const port = Port(8088)

proc handler(request: Request) =
  request.respond(200)

let server = newServer(handler)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  block:
    let response = exchange(port, "GET / HTTP/1.1\r\nConnection: close\r\n\r\n")
    doAssert response.startsWith("HTTP/1.1 400"), response.splitLines()[0]
    echo "  no Host on HTTP/1.1: 400"

  block:
    let response = exchange(port,
      "GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\nConnection: close\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 400"), response.splitLines()[0]
    echo "  two Hosts on HTTP/1.1: 400"

  block:
    # HTTP/1.0 has no Host requirement and no virtual hosting.
    let response = exchange(port, "GET / HTTP/1.0\r\nConnection: close\r\n\r\n")
    doAssert response.startsWith("HTTP/1.1 200"), response.splitLines()[0]
    echo "  no Host on HTTP/1.0: 200"

  block:
    let response = exchange(port,
      "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 200"), response.splitLines()[0]
    echo "  one Host on HTTP/1.1: 200"

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
