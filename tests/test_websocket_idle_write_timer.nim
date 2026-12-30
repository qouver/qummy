## The write timer of a WebSocket that sat idle starts when a frame is queued.
## When the first frame after idle cannot be written at once, its write timer
## runs from the queue time, not from the last write made before the idle.

import qummy {.all.}, qummy/private/[reactor {.all.}, server_types]
import std/[locks, nativesockets, posix, selectors, sets]

proc noop(request: Request) {.gcsafe.} =
  request.respond(200)

var cfg = defaultServerConfig()
cfg.workerThreads = 1
cfg.ioThreads = 1
let server = newServer(noop, config = cfg)
let ioReactor = server.impl.reactors[0]

var fds: array[2, cint]
doAssert socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0
let (peer, ours) = (SocketHandle(fds[0]), SocketHandle(fds[1]))
peer.setBlocking(false)
ours.setBlocking(false)

# The peer never reads, so the send buffer fills and the next frame cannot be
# written at once.
var chunk = newString(4096)
while ours.send(chunk[0].unsafeAddr, chunk.len.cint, 0) > 0:
  discard

let dataEntry = DataEntry(kind: ClientSocketEntry)
dataEntry.upgradedToWebSocket = true
dataEntry.clientId = 7
dataEntry.lastActivityAt = 1
dataEntry.lastWriteAt = 1
ioReactor.selector.registerHandle2(ours, {Read}, dataEntry)

# Ten seconds after the last write, the connection gets a frame.
let passNow = 10_000_000_000'i64
withLock ioReactor.sendQueueLock:
  ioReactor.sendQueue.add OutgoingBuffer(clientSocket: ours, clientId: 7, buffer1: "frame")
var frames: seq[OutgoingBuffer]
var needClosing: HashSet[SocketHandle]
ioReactor.drainSendQueue(false, passNow, frames, needClosing)
doAssert ours notin needClosing
doAssert dataEntry.lastWriteAt == passNow,
  "the write timer still runs from the last write: " & $dataEntry.lastWriteAt

ioReactor.selector.unregister(ours)
ours.close()
peer.close()
server.close()
echo "  frame queued after idle starts the write timer at queue time"
echo "Done"
