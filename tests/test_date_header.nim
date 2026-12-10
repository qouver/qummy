## RFC 9110 6.6.1: an origin server with a clock sends Date on every response
## except 1xx and 5xx. RFC 9110 5.6.7 fixes the format to IMF-fixdate.

import qummy, ./raw_tcp

const
  port = Port(8097)
  fixedDate = "Sun, 06 Nov 1994 08:49:37 GMT"

proc handler(request: Request) =
  case request.uri:
  of "/moved":
    var headers: HttpHeaders
    headers["Location"] = "/"
    request.respond(302, headers)
  of "/gone":
    request.respond(404)
  of "/caller-date":
    var headers: HttpHeaders
    headers["Date"] = fixedDate
    request.respond(200, headers)
  else:
    request.respond(200, body = "ok")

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

  for (uri, status) in [("/", "200"), ("/moved", "302"), ("/gone", "404")]:
    let response = exchange(port,
      "GET " & uri & " HTTP/1.1\r\n" &
      "Host: localhost\r\n" &
      "Connection: close\r\n" &
      "\r\n"
    )
    doAssert response.startsWith("HTTP/1.1 " & status), response.splitLines()[0]
    let dates = dateValues(response)
    doAssert dates.len == 1, $dates
    assertHttpDate(dates[0])
    echo "  " & status & ": one Date, " & dates[0]

  block:
    # A caller who sets Date keeps it; the server does not add a second one.
    let response = exchange(port,
      "GET /caller-date HTTP/1.1\r\n" &
      "Host: localhost\r\n" &
      "Connection: close\r\n" &
      "\r\n"
    )
    let dates = dateValues(response)
    doAssert dates == @[fixedDate], $dates
    echo "  caller-set Date: kept, not duplicated"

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
