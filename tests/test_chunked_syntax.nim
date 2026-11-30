## RFC 9112 7.1: chunk-size is 1*HEXDIG, so leading zeros are legal; a
## chunk-ext may follow the size after ';'; and the trailer-section after the
## last-chunk belongs to the request, not to the next one.

import qummy, ./raw_tcp

const port = Port(8089)

proc handler(request: Request) =
  request.respond(200, body = request.body)

let server = newServer(handler)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  proc post(body: string): string =
    exchange(port,
      "POST / HTTP/1.1\r\n" &
      "Host: localhost\r\n" &
      "Transfer-Encoding: chunked\r\n" &
      "Connection: close\r\n" &
      "\r\n" &
      body
    )

  block:
    let response = post("0A\r\n0123456789\r\n0\r\n\r\n")
    doAssert response.startsWith("HTTP/1.1 200"), response.splitLines()[0]
    doAssert bodyOf(response) == "0123456789", bodyOf(response)
    echo "  leading zero in a two digit chunk size: 200, body intact"

  block:
    let response = post("0005\r\nhello\r\n0\r\n\r\n")
    doAssert response.startsWith("HTTP/1.1 200"), response.splitLines()[0]
    doAssert bodyOf(response) == "hello", bodyOf(response)
    echo "  leading zeroes in chunk size: 200, body intact"

  block:
    let response = post("5;a=b\r\nhello\r\n0\r\n\r\n")
    doAssert response.startsWith("HTTP/1.1 200"), response.splitLines()[0]
    doAssert bodyOf(response) == "hello", bodyOf(response)
    echo "  chunk extension on a data chunk: 200, body intact"

  block:
    let response = post("5\r\nhello\r\n0;last\r\n\r\n")
    doAssert response.startsWith("HTTP/1.1 200"), response.splitLines()[0]
    doAssert bodyOf(response) == "hello", bodyOf(response)
    echo "  chunk extension on the last-chunk: 200, body intact"

  block:
    # The trailer field must not be served as a request of its own.
    let response = post("5\r\nhello\r\n0\r\nX-Trailer: 1\r\n\r\n")
    doAssert response.startsWith("HTTP/1.1 200"), response.splitLines()[0]
    doAssert bodyOf(response) == "hello", bodyOf(response)
    doAssert responseCount(response) == 1, response
    echo "  trailer field: 200, one response"

  block:
    let response = post("5\r\nhello\r\n0\r\n\r\n")
    doAssert response.startsWith("HTTP/1.1 200"), response.splitLines()[0]
    doAssert bodyOf(response) == "hello", bodyOf(response)
    echo "  plain chunked body: 200, body intact"

  block:
    let response = post("5 ;ext=1\r\nhello\r\n0\t ;last\r\n\r\n")
    doAssert response.startsWith("HTTP/1.1 200"), response.splitLines()[0]
    doAssert bodyOf(response) == "hello", bodyOf(response)
    echo "  chunk extension with BWS before ';': 200, body intact"

  block:
    let response = exchange(port,
      "POST / HTTP/1.1\r\n" &
      "Host: localhost\r\n" &
      "Content-Length: 05\r\n" &
      "Connection: close\r\n" &
      "\r\n" &
      "hello"
    )
    doAssert response.startsWith("HTTP/1.1 200"), response.splitLines()[0]
    doAssert bodyOf(response) == "hello", bodyOf(response)
    echo "  Content-Length with leading zero (05): 200, body intact"

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
