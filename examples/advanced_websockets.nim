import qummy, qummy/routers, std/locks, std/sets, std/tables, std/selectors, ready, std/hashes

## This is a more complex example of using Qummy as a websocket server.
##
## WebSocket clients subscribe to a channel based on the url, eg /<channel_name>.
## Those clients will then receive any messages published to <channel_name>.
##
## Redis is used as the messaging hub so that multiple instances can run and
## messages can be published from other servers. To enable this, Redis PubSub
## is used. (Check out the Redis docs on that to learn more.)
##
## This server sends a heartbeat message to websocket clients at least every 30
## seconds. This keeps the connection open and active in a way websocket
## clients can check (for example, websocket Ping/Pong is not visible to JS).

const
  workerThreads = 4
  port = 8123
  heartbeatMessage = """{"type":"heartbeat"}"""

# shortcut: the receive thread reads this connection without a lock while senders
# write under pubsubLock; use one connection per direction before adding more senders.
let pubsubRedis = newRedisConn()

var
  lock: Lock # Guards all globals below; one lock is enough here.
  pubsubLock: Lock # Orders Redis writes: taken under `lock`, released after the send.
  clientToChannel: Table[WebSocket, string]
  channels: Table[string, HashSet[WebSocket]]
  heartbeatBuckets: array[30, HashSet[WebSocket]]

initLock(lock)
initLock(pubsubLock)

# HTTP handler for /<channel>: upgrades the request to a websocket.
proc upgradeHandler(request: Request) =
  let channel = request.pathParams["channel"]

  # The lock stays held across the upgrade: OpenEvent takes the same lock and must
  # see the channel stored here. The upgrade only queues the handshake, so the hold is brief.
  {.gcsafe.}:
    withLock lock:
      let websocket = request.upgradeToWebSocket()
      clientToChannel[websocket] = channel

# Dedicated thread: blocks on the Redis PubSub connection and fans messages out.
proc receiveThreadProc() =
  try:
    while true:
      let
        reply = pubsubRedis.receive()
        event = reply[0].to(string)
      case event:
      of "subscribe", "unsubscribe":
        discard
      of "message":
        let
          channel = reply[1].to(string)
          message = reply[2].to(string)
        # Copy the subscriber set under the lock, send after releasing it.
        var clients: HashSet[WebSocket]
        {.gcsafe.}:
          withLock lock:
            if channel in channels:
              clients = channels[channel]
        if clients.len > 0:
          for websocket in clients:
            websocket.send(message, TextMessage)
        else:
          echo "Dropped message to channel without clients"
      else:
        echo "Unexpected Redis PubSub event: ", event
  except CatchableError:
    echo "Fatal error in receive thread: ", getCurrentExceptionMsg()
    quit(1)

var receiveThread: Thread[void]
createThread(receiveThread, receiveThreadProc)

# Dedicated thread: sends one heartbeat bucket per second.
proc heartbeatThreadProc() =
  try:
    # A selector timer wakes this thread every second. Unlike sleep(1000), the
    # interval does not drift by the time spent sending.
    let heartbeatRateSelector = newSelector[int]()
    defer: heartbeatRateSelector.close()
    discard registerTimer(heartbeatRateSelector, 1 * 1000, false, 0)
    var
      readyKeys: array[1, ReadyKey]
      bucket: int
    while true:
      discard heartbeatRateSelector.selectInto(-1, readyKeys)
      # 30 buckets, one per second, so each socket gets a heartbeat every 30s.
      # Spreading sockets across buckets avoids bursts: with 300k clients this
      # sends 10k messages per second instead of 300k at once.
      var clients: HashSet[WebSocket]
      {.gcsafe.}:
        withLock lock:
          clients = heartbeatBuckets[bucket]
      for websocket in clients:
        websocket.send(heartbeatMessage)
      bucket = (bucket + 1) mod heartbeatBuckets.len
  except CatchableError:
    echo "Fatal error in heartbeat thread: ", getCurrentExceptionMsg()
    quit(1)

var heartbeatThread: Thread[void]
createThread(heartbeatThread, heartbeatThreadProc)

# The heartbeat bucket for a socket. Unsigned modulo: abs(hash) overflows on the minimum Hash.
proc heartbeatBucket(websocket: WebSocket): int =
  int(cast[uint](websocket.hash()) mod uint(heartbeatBuckets.len))

# WebSocket events are received by this handler.
proc websocketHandler(
  websocket: WebSocket,
  event: WebSocketEvent,
  message: Message
) =
  case event:
  of OpenEvent:
    websocket.send(heartbeatMessage)

    var
      channel: string
      needsSubscribe: bool

    {.gcsafe.}:
      withLock lock:
        if websocket in clientToChannel:
          channel = clientToChannel[websocket]
          if channel notin channels:
            channels[channel] = initHashSet[WebSocket]()
            needsSubscribe = true
          channels[channel].incl(websocket)
          heartbeatBuckets[heartbeatBucket(websocket)].incl(websocket)
        else:
          echo "No clientToChannel entry at websocket open"
        # Take the Redis slot before `lock` is released, so SUBSCRIBE and
        # UNSUBSCRIBE reach Redis in the order the channel set changed.
        if needsSubscribe:
          pubsubLock.acquire()

    # Send after `lock` is released. A concurrent channel change still waits on
    # `pubsubLock` for this write, so the gain is latency, not independence.
    if needsSubscribe:
      try:
        pubsubRedis.send("SUBSCRIBE", channel)
      finally:
        pubsubLock.release()

  of MessageEvent:
    # Pings are answered by the library, so there is nothing to send here.
    discard

  of ErrorEvent:
    discard

  of CloseEvent:
    var
      channel: string
      needsUnsubscribe: bool

    {.gcsafe.}:
      withLock lock:
        if websocket in clientToChannel:
          channel = clientToChannel[websocket]
          clientToChannel.del(websocket)
          if channel in channels:
            channels[channel].excl(websocket)
            heartbeatBuckets[heartbeatBucket(websocket)].excl(websocket)
            if channels[channel].len == 0:
              channels.del(channel)
              needsUnsubscribe = true
          else:
            echo "No channels entry for channel at websocket close"
        else:
          echo "No clientToChannel entry at websocket close"
        # Same hand-over as OpenEvent: take the Redis slot before `lock` is released.
        if needsUnsubscribe:
          pubsubLock.acquire()

    # No subscribers left: release `lock` first, then tell Redis and free the slot.
    if needsUnsubscribe:
      try:
        pubsubRedis.send("UNSUBSCRIBE", channel)
      finally:
        pubsubLock.release()

# Only /<channel> with one path segment upgrades; the router matches that segment.
var router: Router
router.get("/@channel", upgradeHandler)

var config = defaultServerConfig()
config.workerThreads = workerThreads
let server = newServer(router, websocketHandler, config = config)
echo "Serving on localhost port ", port
server.serve(Port(port))
