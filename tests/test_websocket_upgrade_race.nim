## FIX 1: a peer that upgrades and leaves cannot leak an `activeWebSockets` key.
##
## `upgradeToWebSocket` adds the connection to `activeWebSockets` on the handler
## thread; the select loop removes it at teardown. A client that sends a valid
## upgrade request and closes immediately is torn down in the pass after its
## request, while the handler is still busy. The handler then reaches the `incl`
## with the socket already gone, and nothing else ever removes that key.
##
## The test makes that ordering deterministic: the handler sleeps before it
## upgrades, so teardown happens first, and the leftover entry is observed
## (count 1) before the sweep heals it (count 0). At `f0835cb` the count stays
## 1 forever: there is no sweep for this set.

import qummy, ./raw_ws
import std/monotimes, std/nativesockets, std/os
when defined(posix):
  import std/posix

const
  port = Port(8117)
  handlerSleepMs = 750

var server: Server

proc handler(request: Request) =
  if request.path != "/ws":
    request.respond(200, body = "ok")
    return
  # Long enough that the client's close is seen and the socket torn down in the
  # select loop before this handler gets to the upgrade.
  sleep(handlerSleepMs)
  discard request.upgradeToWebSocket()

let noHandler = proc(
  websocket: qummy.WebSocket,
  event: WebSocketEvent,
  message: qummy.Message
) =
  discard

proc waitForCount(value: int, ms: int): bool =
  let deadline = getMonoTime().ticks + int64(ms) * 1_000_000
  while getMonoTime().ticks < deadline:
    if server.activeWebSocketCount() == value:
      return true
    sleep(10)

var requesterThread: Thread[void]

proc abortClose(peer: SocketHandle) =
  ## Reset instead of a clean FIN. A clean close is the rows-5 half-close case
  ## now: the server still writes the response and only then tears down, which
  ## is after the handler's upgrade. The leak this test pins needs the socket
  ## destroyed while the handler is still sleeping, which is a reset.
  when defined(posix):
    var linger = TLinger(l_onoff: 1, l_linger: 0)
    discard setsockopt(
      peer, SOL_SOCKET, SO_LINGER, addr linger, SockLen(sizeof(linger))
    )

proc requesterProc() =
  server.waitUntilReady()

  # The leak only exists between the handler's `incl` and the next 500 ms sweep,
  # so a poll can miss the window when the sweep happens to land right after the
  # add. Each attempt is independent: a missed window leaves the set empty again.
  var observed = false
  for attempt in 0 ..< 8:
    let peer = openTcpSocket(port)
    try:
      peer.abortClose()
      peer.sendAll(handshakeRequest())
      # The request has been sent; closing here lands the teardown while the
      # handler is still inside its sleep.
      sleep(50)
    finally:
      peer.close()
    if waitForCount(1, 2000):
      observed = true
      break
  doAssert observed,
    "the late upgrade never registered an entry in 8 attempts, so this is not " &
    "the race"
  echo "  stale activeWebSocket entry observed: count 1"

  doAssert waitForCount(0, 3000),
    "activeWebSockets never released the entry: count " &
    $server.activeWebSocketCount()
  echo "  release healed within the sweep window: count 0"

  # The healing must not have taken a live connection with it.
  let live = openTcpSocket(port)
  var accepted = false
  try:
    accepted = live.handshake().startsWith("HTTP/1.1 101")
  finally:
    live.close()
  doAssert accepted, "a fresh upgrade was not served after the heal"
  echo "  a fresh upgrade is served after the heal"

  echo "Done, shut down the server"
  server.close()

server = newServer(handler, noHandler)

createThread(requesterThread, requesterProc)

server.serve(port)
joinThread(requesterThread)
