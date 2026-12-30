## A failed wake-up must not leave the send queue armed. An armed flag with no
## event in flight suppresses every later wake-up, and a reactor blocked with no
## select timeout would never drain the queue. One failed wake-up is retried, so
## the queued frame is delivered; when every attempt fails the flag is cleared,
## so the next send wakes the reactor again.

import qummy {.all.}, qummy/private/server_types, ./raw_ws, ./raw_tcp
import std/[atomics, locks, nativesockets, os, strutils]

const
  port = Port(8314)

var
  wsRef: qummy.WebSocket
  openEvents: Atomic[int]

proc handler(request: Request) =
  if request.path == "/ws":
    discard request.upgradeToWebSocket()
    return
  request.respond(200)

proc websocketHandler(
  websocket: qummy.WebSocket,
  event: WebSocketEvent,
  message: qummy.Message
) =
  case event:
  of OpenEvent:
    wsRef = websocket
    discard openEvents.fetchAdd(1, moRelease)
  of MessageEvent, ErrorEvent, CloseEvent:
    discard

var cfg = defaultServerConfig()
cfg.workerThreads = 1
cfg.ioThreads = 1
# No timeouts: a timeout sweep would wake the reactor and mask a stuck flag.
cfg.headerTimeout = 0
cfg.bodyTimeout = 0
cfg.idleTimeout = 0
cfg.writeTimeout = 0
cfg.fileTransferTimeout = 0
let server = newServer(handler, websocketHandler, config = cfg)
let ioReactor = server.impl.reactors[0]

proc waitUntilBlocked() =
  ## Returns once the reactor is inside its select. With no timeouts configured
  ## that select blocks until an event arrives, so only a wake-up can end it.
  for _ in 0 ..< 500:
    if ioReactor.ioInSelect.load(moSequentiallyConsistent): break
    sleep(10)
  sleep(100)

proc sendArmed(): bool =
  withLock ioReactor.sendQueueLock:
    result = ioReactor.sendEventArmed

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()
  let socket = openWebSocket(port)
  try:
    doAssert waitFor(openEvents, 1, 3000), "onOpen did not fire"

    # One failed wake-up: the retry must still wake the blocked reactor.
    waitUntilBlocked()
    injectTriggerFailures = 1
    wsRef.send("payload-one")
    injectTriggerFailures = 0
    let first = socket.recvFor(1000)
    doAssert first.contains("payload-one"),
      "the queued frame was not delivered after a failed wake-up"

    # Every attempt fails: the flag must be cleared, not left armed.
    waitUntilBlocked()
    injectTriggerFailures = 100
    wsRef.send("payload-two")
    injectTriggerFailures = 0
    doAssert not sendArmed(),
      "every wake-up failed but the send queue stayed armed"

    # The next send wakes the reactor, which delivers both queued frames.
    wsRef.send("payload-three")
    let second = socket.recvFor(1000)
    doAssert second.contains("payload-two") and second.contains("payload-three"),
      "frames queued after failed wake-ups were not delivered"
    echo "  a failed wake-up still delivers the queued frame"
  finally:
    socket.close()
    server.close()

createThread(requesterThread, requesterProc)
server.serve(port)
joinThread(requesterThread)
echo "Done"
