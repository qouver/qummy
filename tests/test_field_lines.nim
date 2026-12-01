## RFC 9112 5.1: no whitespace is allowed between a field name and the colon.
## Accepting it lets the parser and a front-end that rejects it disagree about
## where the field line ends, and with it where the body starts.

import qummy, ./raw_tcp

const port = Port(8086)

proc handler(request: Request) =
  request.respond(200)

let server = newServer(handler)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  block:
    let response = exchange(port,
      "POST / HTTP/1.1\r\n" &
      "Host: localhost\r\n" &
      "Content-Length : 5\r\n" &
      "\r\n" &
      "hello"
    )
    doAssert response.startsWith("HTTP/1.1 400"), response.splitLines()[0]
    echo "  whitespace before the colon: 400"

  block:
    # A tab before the colon is the same deviation as a space.
    let response = exchange(port,
      "POST / HTTP/1.1\r\n" &
      "Host: localhost\r\n" &
      "Content-Length:\t5\r\n" &
      "Connection: close\r\n" &
      "\r\n" &
      "hello"
    )
    doAssert response.startsWith("HTTP/1.1 200"), response.splitLines()[0]
    doAssert bodyOf(response) == "", bodyOf(response)
    echo "  whitespace after the colon: 200"

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
