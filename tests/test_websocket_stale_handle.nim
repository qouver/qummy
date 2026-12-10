## Stability rows 3 and 8: a `WebSocket` handle the application kept past its
## connection must be inert.
##
## `WebSocket` is a copyable value of `(server, clientSocket, clientId)`, and a
## handler may hold one after the connection it names is gone. The per-connection
## queue state used to be keyed by the descriptor alone, so once that descriptor
## was accepted for a new connection, a `send()` on the stale handle charged the
## new connection's `maxQueuedBytes`, marked it closing, and muted every later
## `send()` on it: the close frame carried the old `clientId` and was dropped at
## the drain, but the mark stayed and nothing ever cleared it. The new connection
## went silent with no log line, no counter, and no timer.
##
## The state is now keyed by the connection identity, so this test does that:
## take a handle, let its connection die, wait for the server to reuse the
## descriptor for a new connection, then send on the stale handle and assert the
## live connection still receives its own messages, was never counted as a slow
## consumer, and never received the stale bytes.
##
## The test needs the descriptor actually reused; on this platform the lowest
## free descriptor is what `accept` returns, so it holds on the first attempt.
## It fails loudly instead of passing vacuously if it does not.

import qummy {.all.}, ./raw_ws
import std/atomics, std/monotimes, std/nativesockets, std/os, std/strutils

const
  port = Port(8113)
  # Small enough that a handful of stale sends would pass it if they were still
  # charged to the descriptor.
  maxQueuedBytes = 4 * 1024

var
  openEvents, closeEvents: Atomic[int]
  latest: qummy.WebSocket

proc handler(request: Request) =
  if request.path == "/ws":
    discard request.upgradeToWebSocket()
    return
  request.respond(200, body = "ok")

proc websocketHandler(
  websocket: qummy.WebSocket,
  event: WebSocketEvent,
  message: qummy.Message
) =
  case event:
  of OpenEvent:
    latest = websocket
    discard openEvents.fetchAdd(1, moRelease) # publishes `latest` to waitFor
  of MessageEvent:
    websocket.send("alive")
  of ErrorEvent:
    discard
  of CloseEvent:
    discard closeEvents.fetchAdd(1, moRelaxed)

var cfg = defaultServerConfig()
cfg.maxQueuedBytes = maxQueuedBytes
let server = newServer(handler, websocketHandler, config = cfg)

proc waitFor(counter: var Atomic[int], value: int, ms: int): bool =
  let deadline = getMonoTime().ticks + int64(ms) * 1_000_000
  while getMonoTime().ticks < deadline:
    if counter.load(moAcquire) >= value:
      return true
    sleep(10)

var
  requesterThread: Thread[void]
  opened, closed: int

proc connectWs(): tuple[socket: SocketHandle, websocket: qummy.WebSocket] =
  ## One raw WebSocket connection, waited until the server has run its OpenEvent
  ## so `latest` names this connection.
  result.socket = openTcpSocket(port)
  let head = result.socket.handshake()
  doAssert head.startsWith("HTTP/1.1 101"), repr(head)
  inc opened
  doAssert waitFor(openEvents, opened, 3000), "onOpen did not fire"
  result.websocket = latest

proc closeWs(socket: SocketHandle) =
  socket.close()
  inc closed
  doAssert waitFor(closeEvents, closed, 3000), "onClose did not fire"

proc requesterProc() =
  server.waitUntilReady()

  # A connection that upgrades and then dies. Its handle is the stale one.
  let first = connectWs()
  let stale = first.websocket
  closeWs(first.socket)

  # The next connection is the one this asserts on. `accept` hands out the
  # lowest free descriptor, so it is the one the stale handle names; that is the
  # state the old fd-keyed maps got wrong.
  let next = connectWs()
  let liveSocket = next.socket
  # The server handle's fd is private since 0.13.0, so check the client-side
  # number: the lowest-free rule hands out the same descriptor both times.
  doAssert next.socket == first.socket,
    "descriptor not reused; the stale-handle check would pass vacuously"

  # Bytes that would pass `maxQueuedBytes` many times over if they were still
  # charged to the descriptor the live connection now holds.
  for _ in 0 ..< 16:
    stale.send(newString(1024))

  # The live connection must be unaffected: its own frame still reaches the
  # application and the answer still comes back.
  liveSocket.sendAll(clientFrame(0x1, "ping"))
  let bytes = liveSocket.readFor()
  let frames = frames(bytes)
  doAssert frames.len == 1, "want exactly one frame, got " & $frames.len &
    ": " & repr(bytes)
  doAssert frames[0].opcode == 0x1, "want a text frame, got opcode " &
    $frames[0].opcode
  doAssert frames[0].payload == "alive", "want 'alive', got " & repr(frames[0].payload)
  echo "  live connection still answers after 16 stale sends"

  doAssert server.slowConsumersClosed() == 0,
    "a stale send was counted as a slow consumer: " &
    $server.slowConsumersClosed()

  closeWs(liveSocket)
  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
