## A 4 KiB POST (the echo bench body) plus its headers fits the initial receive
## buffer: one recv, no realloc of the pooled buffer.

import qummy {.all.}, qummy/private/[reactor {.all.}, server_types]
import std/[nativesockets, posix, sets, strutils]

proc noop(request: Request) {.gcsafe.} =
  request.respond(200)

var cfg = defaultServerConfig()
cfg.workerThreads = 1
let server = newServer(noop, config = cfg)
let ioReactor = server.impl.reactors[0]

var fds: array[2, cint]
doAssert socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0
let (peer, ours) = (SocketHandle(fds[0]), SocketHandle(fds[1]))
ours.setBlocking(false)

let body = repeat('x', 4096)
let raw = "POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 4096\r\n\r\n" & body
doAssert peer.send(raw[0].unsafeAddr, raw.len.cint, 0) == raw.len

let dataEntry = DataEntry(kind: ClientSocketEntry)
var receivedFrom: seq[SocketHandle]
var needClosing: HashSet[SocketHandle]
doAssert not ioReactor.handleClientRead(ours, dataEntry, 0, receivedFrom, needClosing)
doAssert dataEntry.bytesReceived == raw.len, $dataEntry.bytesReceived
doAssert dataEntry.recvBuf.len == initialRecvBufLen,
  "a " & $raw.len & "-byte request grew the receive buffer to " &
  $dataEntry.recvBuf.len & " bytes"
doAssert dataEntry.recvBuf[0 ..< raw.len] == raw
echo "  ", raw.len, "-byte POST read into the ", initialRecvBufLen, "-byte buffer"

peer.close()
ours.close()
server.close()
echo "Done"
