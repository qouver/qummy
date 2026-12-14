## Regression tests for P0-03, P1-10, P2-07:
## - 0-byte WebSocket frames charge `sizeof(WebSocketUpdate)` against `maxQueuedEventBytes`
## - Post-Close frames are never dispatched to handlers
## - Non-minimal 16-bit and 64-bit WebSocket payload length encodings are rejected

import qummy, ./raw_ws
import std/[atomics, monotimes, nativesockets, os]

const
  port = Port(8174)
  maxQueuedEventBytes = 4096

var
  openCount, slowStarted, releaseWorker, msgCount: Atomic[int]

proc handler(request: Request) {.gcsafe.} =
  case request.path
  of "/ws":
    discard request.upgradeToWebSocket()
  of "/slow":
    discard slowStarted.fetchAdd(1, moRelaxed)
    for _ in 0 ..< 400:
      if releaseWorker.load(moAcquire) > 0:
        break
      sleep(20)
    request.respond(200, body = "done")
  else:
    request.respond(200, body = "ok")

proc wsHandler(
  websocket: WebSocket,
  event: WebSocketEvent,
  message: Message
) {.gcsafe.} =
  case event
  of OpenEvent:
    discard openCount.fetchAdd(1, moRelaxed)
  of MessageEvent:
    discard msgCount.fetchAdd(1, moRelaxed)
    websocket.send("echo:" & message.data)
  else:
    discard

var cfg = defaultServerConfig()
cfg.workerThreads = 1
cfg.maxQueuedTasks = 1
cfg.maxQueuedEventBytes = maxQueuedEventBytes
let server = newServer(
  handler,
  wsHandler,
  config = cfg
)

proc nonMinimal16Frame(opcode: uint8, payload: string): string =
  ## Encodes a masked client frame using the 126 (16-bit) length form even when
  ## `payload.len < 126`.
  let mask = [0x11'u8, 0x22'u8, 0x33'u8, 0x44'u8]
  result.add char(0x80'u8 or opcode)
  result.add char(0x80'u8 or 126'u8)
  result.add char((payload.len shr 8) and 0xFF)
  result.add char(payload.len and 0xFF)
  for m in mask:
    result.add char(m)
  for i, c in payload:
    result.add char(c.uint8 xor mask[i and 3])

var serveThread: Thread[void]
proc serveProc() {.thread.} =
  server.serve(port)

createThread(serveThread, serveProc)
server.waitUntilReady()

try:
  # 1. P2-07: non-minimal 16-bit and 64-bit payload length encodings rejected.
  block:
    let before = msgCount.load(moAcquire)
    for (label, frame) in [
      ("16-bit len=0", nonMinimal16Frame(0x1, "")),
      ("16-bit len=5", nonMinimal16Frame(0x1, "hello")),
      ("16-bit len=125", nonMinimal16Frame(0x2, repeat('a', 125))),
      ("64-bit len=0", clientFrameDeclaring(0x1, 0'u64, "")),
      ("64-bit len=5", clientFrameDeclaring(0x1, 5'u64, "hello")),
      ("64-bit len=65535", clientFrameDeclaring(0x2, 65535'u64, repeat('b', 65535))),
    ]:
      let sock = openWebSocket(port)
      try:
        sock.sendAll(frame)
        doAssert sock.closedWithin(2000), label & " was not closed"
      finally:
        sock.close()
    sleep(50)
    doAssert msgCount.load(moAcquire) == before,
      "non-minimal length frame reached handler"
    echo "  non-minimal 16-bit and 64-bit lengths rejected: ok"

  # 2. P1-10: post-Close frames never dispatched. The post-invalid-UTF-8 case
  # lives in test_rfc6455_5_6_utf8.nim, which also asserts the socket closes.
  block:
    let before = msgCount.load(moAcquire)
    # Close followed immediately by Text frames (coalesced + second segment).
    let s1 = openWebSocket(port)
    try:
      let closePayload = "\x03\xe8" # 1000
      s1.sendAll(clientFrame(0x8, closePayload) & clientFrame(0x1, "after-close-1"))
      sleep(15)
      try:
        s1.sendAll(clientFrame(0x1, "after-close-2"))
      except CatchableError:
        discard
      let raw = s1.recvFor(500)
      let parsed = frames(raw)
      doAssert parsed.len >= 1 and parsed[0].opcode == 0x8, repr(parsed)
    finally:
      s1.close()

    sleep(80)
    doAssert msgCount.load(moAcquire) == before,
      "post-close frame reached websocketHandler: " & $(msgCount.load(moAcquire) - before)
    echo "  post-Close reads halted: ok"

  # Block 2 leaves its close task on the single worker's queue. Wait for the
  # server to go idle, or the next handshake can be answered 503 by the full
  # queue (maxQueuedTasks is 1) before it is ever upgraded.
  var idleChecks = 0
  while server.metrics().queuedTasks > 0 or server.metrics().busyWorkers > 0:
    inc idleChecks
    doAssert idleChecks <= 600, "server did not go idle after the close block"
    sleep(5)

  # 3. P0-03: 0-byte frames count against maxQueuedEventBytes and trigger 1013 close.
  block:
    let wsSock = openTcpSocket(port)
    let busy = openTcpSocket(port)
    let waiting = openTcpSocket(port)
    try:
      let opensBefore = openCount.load(moAcquire)
      doAssert wsSock.handshake().startsWith("HTTP/1.1 101")
      doAssert waitFor(openCount, opensBefore + 1), "OpenEvent did not fire"

      # Pin the single worker and fill the task queue so WS frames stay queued.
      busy.sendAll("GET /slow HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      doAssert waitFor(slowStarted, 1), "slow handler did not start"
      waiting.sendAll("GET /slow HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      sleep(50)

      # Blast 300 0-byte frames (empty Text + empty Ping): each charges sizeof(WebSocketUpdate),
      # quickly exceeding maxQueuedEventBytes (4096).
      var batch = ""
      for i in 0 ..< 300:
        batch.add clientFrame(if (i and 1) == 0: 0x1'u8 else: 0x9'u8, "")
      wsSock.sendAll(batch)

      let deadline = getMonoTime().ticks + 3_000_000_000'i64
      while getMonoTime().ticks < deadline and server.metrics().slowConsumersClosedTotal == 0:
        sleep(20)
      doAssert server.metrics().slowConsumersClosedTotal >= 1,
        "0-byte frames bypassed maxQueuedEventBytes (retained=" &
        $server.metrics().retainedEventBytes & ")"
      doAssert server.metrics().eventBytesDroppedTotal > 0, "expected dropped event bytes"
      echo "  0-byte frame queue bounded (dropped=", server.metrics().eventBytesDroppedTotal,
        ", closed=", server.metrics().slowConsumersClosedTotal, "): ok"
    finally:
      wsSock.close()
      busy.close()
      waiting.close()
      discard releaseWorker.fetchAdd(1, moRelease)

  let drainDeadline = getMonoTime().ticks + 3_000_000_000'i64
  while getMonoTime().ticks < drainDeadline and server.metrics().retainedEventBytes > 0:
    sleep(20)
  doAssert server.metrics().retainedEventBytes == 0,
    "retainedEventBytes leaked: " & $server.metrics().retainedEventBytes
finally:
  discard releaseWorker.fetchAdd(1, moRelease)
  server.close()
  joinThread(serveThread)
echo "Done"
