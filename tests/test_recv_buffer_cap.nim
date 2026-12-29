## A connection's receive buffer never holds more than its cap. An HTTP body
## phase may hold maxHeadersLen + maxBodyLen bytes, plus one byte so a head one
## byte past maxHeadersLen still reaches the parser. A WebSocket connection may
## hold maxMessageLen plus the 14-byte frame header. The reader stops at the cap
## and leaves the rest in the socket.

import qummy {.all.}, qummy/private/[reactor {.all.}, server_types]
import std/[nativesockets, posix, sets]

proc noop(request: Request) {.gcsafe.} =
  request.respond(200)

proc socketPair(): (SocketHandle, SocketHandle) =
  var fds: array[2, cint]
  doAssert socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0
  result = (SocketHandle(fds[0]), SocketHandle(fds[1]))
  result[0].setBlocking(false)
  result[1].setBlocking(false)

proc fillToCap(reactor: Reactor, peer, ours: SocketHandle, dataEntry: DataEntry,
    payload: string, cap: int) =
  ## Sends `payload` as the socket takes it and reads after each send. Every
  ## pass checks the bound; the buffer must stop exactly at `cap`.
  var
    sent = 0
    receivedFrom: seq[SocketHandle]
    needClosing: HashSet[SocketHandle]
  for _ in 0 ..< 10_000:
    if sent < payload.len:
      let n = peer.send(payload[sent].unsafeAddr, (payload.len - sent).cint, 0)
      if n > 0:
        sent += n
    doAssert not reactor.handleClientRead(ours, dataEntry, 0, receivedFrom, needClosing)
    receivedFrom.setLen(0)
    doAssert dataEntry.bytesReceived <= cap,
      "buffer holds " & $dataEntry.bytesReceived & " bytes, cap is " & $cap
    doAssert dataEntry.recvBuf.len <= cap,
      "receive buffer grew to " & $dataEntry.recvBuf.len & " bytes, cap is " & $cap
    if dataEntry.bytesReceived == cap:
      break
  doAssert dataEntry.bytesReceived == cap,
    "buffer stopped at " & $dataEntry.bytesReceived & " bytes, cap is " & $cap
  doAssert dataEntry.recvBuf[0 ..< cap] == payload[0 ..< cap],
    "bytes up to the cap were not kept intact"

  # At the cap, another pass reads nothing and the buffer does not grow.
  doAssert not reactor.handleClientRead(ours, dataEntry, 0, receivedFrom, needClosing)
  doAssert dataEntry.bytesReceived == cap and dataEntry.recvBuf.len == cap,
    "a full buffer grew or read on to " & $dataEntry.bytesReceived

proc patternedPayload(length: int): string =
  result = newString(length)
  for i in 0 ..< length:
    result[i] = char(i mod 251)

var cfg = defaultServerConfig()
cfg.workerThreads = 1
cfg.maxBodyLen = 20 * 1024
let server = newServer(noop, config = cfg)
let ioReactor = server.impl.reactors[0]

block httpBodyPhase:
  let cap = cfg.maxHeadersLen + cfg.maxBodyLen + 1
  let (peer, ours) = socketPair()
  let dataEntry = DataEntry(kind: ClientSocketEntry)
  dataEntry.requestState.headersParsed = true
  ioReactor.fillToCap(peer, ours, dataEntry, patternedPayload(cap + 4096), cap)
  peer.close()
  ours.close()
  echo "  HTTP body phase held at ", cap, " bytes"

block webSocketFrames:
  let cap = cfg.maxMessageLen + 14
  let (peer, ours) = socketPair()
  let dataEntry = DataEntry(kind: ClientSocketEntry)
  dataEntry.upgradedToWebSocket = true
  ioReactor.fillToCap(peer, ours, dataEntry, patternedPayload(cap + 4096), cap)
  peer.close()
  ours.close()
  echo "  WebSocket frames held at ", cap, " bytes"

server.close()
echo "Done"
