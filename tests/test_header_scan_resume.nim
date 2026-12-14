## The header terminator search resumes where the previous partial recv left
## off instead of rescanning from byte 0. Every split point of a request, and a
## byte-at-a-time feed, must still find `\r\n\r\n` and parse the same request.

import qummy {.all.}, qummy/private/[http_conn, server_types, workers]
import std/nativesockets

const raw = "GET /p?q=1 HTTP/1.1\r\nHost: h\r\nX-A: b\r\n\r\n"

proc noop(request: Request) {.gcsafe.} =
  request.respond(200)

var cfg = defaultServerConfig()
cfg.workerThreads = 1
let server = newServer(noop, config = cfg)
let reactor = server.impl.reactors[0]

proc feed(dataEntry: DataEntry, upTo: int, request: var Request): ParseResult =
  for i in dataEntry.bytesReceived ..< upTo:
    dataEntry.recvBuf[i] = raw[i]
  dataEntry.bytesReceived = upTo
  reactor.parseRequests(SocketHandle(1), dataEntry, request)

proc checkParsed(request: Request) =
  doAssert request.httpMethod == "GET"
  doAssert request.path == "/p"
  doAssert request.headers.len == 2
  doAssert request.headers["X-A"] == "b"
  reactor.releaseRequest(request)

# Two recvs, split at every offset (covers each boundary inside "\r\n\r\n").
for split in 1 ..< raw.len:
  let dataEntry = DataEntry(kind: ClientSocketEntry)
  dataEntry.recvBuf = newString(raw.len)
  var request: Request
  doAssert dataEntry.feed(split, request) == prWaitForData, $split
  doAssert dataEntry.requestState.headerScanFrom == max(0, split - 3),
    "split " & $split & ": scan resumes at " &
    $dataEntry.requestState.headerScanFrom & ", want " & $max(0, split - 3)
  doAssert dataEntry.feed(raw.len, request) == prDispatched, $split
  checkParsed(request)
echo "  two recvs, split at each of ", raw.len - 1, " offsets: parsed"

# One byte per recv: the scan position advances with the data.
block:
  let dataEntry = DataEntry(kind: ClientSocketEntry)
  dataEntry.recvBuf = newString(raw.len)
  var request: Request
  for n in 1 ..< raw.len:
    doAssert dataEntry.feed(n, request) == prWaitForData, $n
    doAssert dataEntry.requestState.headerScanFrom == max(0, n - 3), $n
  doAssert dataEntry.feed(raw.len, request) == prDispatched
  doAssert dataEntry.requestState.headerScanFrom == 0
  checkParsed(request)
echo "  one byte per recv: parsed, scan position reset after the request"

server.close()
echo "Done"
