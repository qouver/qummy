## RFC 9112 4: the status line is HTTP-version SP status-code SP reason-phrase
## CRLF. The reason phrase may be empty, the second SP may not go with it.

import qummy, ./raw_tcp

const port = Port(8305)

proc handler(request: Request) =
  case request.uri:
  of "/no-content":
    request.respond(204)
  of "/error":
    request.respond(500)
  else:
    request.respond(200, body = "ok")

let server = newServer(handler)

var requesterThread: Thread[void]

proc request(uri: string): string =
  exchange(port,
    "GET " & uri & " HTTP/1.1\r\n" &
    "Host: localhost\r\n" &
    "Connection: close\r\n" &
    "\r\n"
  )

proc requesterProc() =
  server.waitUntilReady()

  for (uri, statusLine) in [
    ("/", "HTTP/1.1 200 "),
    ("/no-content", "HTTP/1.1 204 "),
    ("/error", "HTTP/1.1 500 ")
  ]:
    let response = request(uri)
    doAssert response.startsWith(statusLine & "\r\n"),
      repr(response.splitLines()[0])
    echo "  " & repr(statusLine)

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
