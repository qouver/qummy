## RFC 9110 6.6.1: Date is required on every response except 1xx and 5xx, and
## a 400 the parser writes before a Request exists is a 4xx like any other.

import qummy, ./raw_tcp

const port = Port(8099)

proc handler(request: Request) =
  request.respond(200)

proc dateValues(response: string): seq[string] =
  for line in response.splitLines():
    if line.startsWith("Date: "):
      result.add line["Date: ".len .. ^1]

proc assertHttpDate(value: string) =
  doAssert value.len == 29, repr(value)
  doAssert value[3] == ',' and value[25 .. ^1] == " GMT", repr(value)
  doAssert value[0 .. 2] in
    ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"], repr(value)

let server = newServer(handler)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  block:
    # No Host on HTTP/1.1 is rejected while parsing, so this 400 is written
    # without a Request to respond() from. The 400 comes from the previous
    # row; the Date on it is this row's.
    let response = exchange(port,
      "GET / HTTP/1.1\r\n" &
      "Connection: close\r\n" &
      "\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 400"), response.splitLines()[0]
    let dates = dateValues(response)
    doAssert dates.len == 1, $dates
    assertHttpDate(dates[0])
    echo "  parser-rejected 400: one Date, " & dates[0]

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
