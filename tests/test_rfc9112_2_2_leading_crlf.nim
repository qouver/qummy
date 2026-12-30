## RFC 9112 2.2: a server may ignore empty lines received before a request-line.
## Up to four leading CRLF pairs are skipped, a lone CR waits for its LF, and a
## longer run of CRLF pairs still gets 400.

import qummy, ./raw_tcp
import std/[atomics, nativesockets]

const port = Port(8403)

var handlerCalls: Atomic[int]

proc handler(request: Request) =
  discard handlerCalls.fetchAdd(1, moRelaxed)
  request.respond(200, body = request.path)

let server = newServer(handler)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  const get = "GET /ok HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"

  block:
    let response = exchange(port, "\r\n" & get)
    doAssert response.startsWith("HTTP/1.1 200"), repr(response)
    doAssert bodyOf(response) == "/ok", repr(response)
    echo "  one leading CRLF pair: 200"

  block:
    let response = exchange(port, repeat("\r\n", 4) & get)
    doAssert response.startsWith("HTTP/1.1 200"), repr(response)
    echo "  four leading CRLF pairs, at the bound: 200"

  block:
    let before = handlerCalls.load(moRelaxed)
    let response = exchange(port, repeat("\r\n", 5) & get)
    doAssert response.startsWith("HTTP/1.1 400"), repr(response)
    doAssert handlerCalls.load(moRelaxed) == before,
      "CRLF flood reached handler"
    echo "  five leading CRLF pairs, over the bound: 400, handler not called"

  block:
    # A lone CR is not yet a CRLF pair: the server waits for the LF.
    let socket = openTcpSocket(port)
    try:
      sendAll(socket, "\r")
      doAssert recvFor(socket, 200).len == 0, "answered a lone CR"
      sendAll(socket, "\n" & get)
      let response = recvUntilClose(socket)
      doAssert response.startsWith("HTTP/1.1 200"), repr(response)
    finally:
      socket.close()
    echo "  lone CR, then LF and request: waits, then 200"

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
