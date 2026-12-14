import qummy, std/[asyncdispatch, atomics, os, strutils], whisky

proc handler(request: Request) =
  case request.uri:
  of "/":
    if request.httpMethod == "GET":
      let websocket = request.upgradeToWebSocket()
      websocket.send("First")
    else:
      request.respond(405)
  else:
    request.respond(404)

var n: int
# The handler runs on a worker thread, where a failed doAssert is caught and
# logged by the server. Results are published here and asserted on the main
# thread instead.
var
  closedObserved: Atomic[bool]
  closedAtCount: Atomic[int]
  errorObserved: Atomic[bool]

proc websocketHandler(
  websocket: qummy.WebSocket,
  event: WebSocketEvent,
  message: qummy.Message
) =
  case event:
  of OpenEvent:
    doAssert n == 0
    n += 1
    websocket.send("Second")
  of MessageEvent:
    case message.kind:
    of qummy.TextMessage:
      doAssert n == 1
      doAssert message.data == "Third"
      n += 1
    of qummy.BinaryMessage:
      doAssert n == 2
      doAssert message.data == "Fourth"
      n += 1
    of qummy.Ping:
      doAssert n == 3
      doAssert message.data == ""
      n += 1
    of qummy.Pong:
      doAssert false
    var fifth: string
    for i in 0 ..< 0xffff + 1:
      fifth.add 'a'
    websocket.send(fifth, qummy.BinaryMessage)
    if n == 4:
      # The server starts the closing handshake, so the peer's later TCP close
      # is not an error.
      websocket.close()
  of ErrorEvent:
    errorObserved.store(true)
  of CloseEvent:
    closedAtCount.store(n)
    closedObserved.store(true)
    echo "Closed websocket connection"

let server = newServer(handler, websocketHandler)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()

  let ws = newWebSocket("ws://127.0.0.1:8304")
  doAssert ws.receiveMessage() ==
    some(whisky.Message(kind: whisky.TextMessage, data: "First"))
  doAssert ws.receiveMessage() ==
    some(whisky.Message(kind: whisky.TextMessage, data: "Second"))
  ws.send("Third")
  ws.send("Fourth", whisky.BinaryMessage)
  ws.send("", whisky.Ping)
  # One reply per message the server received: Third, Fourth and the Ping.
  for i in 0 ..< 3:
    let fifth = ws.receiveMessage()
    doAssert fifth.isSome, "reply " & $i & " missing"
    doAssert fifth.get.kind == whisky.BinaryMessage
    doAssert fifth.get.data == 'a'.repeat(0xffff + 1)
  # Then the server's Close frame, which whisky reports by raising.
  doAssertRaises(CatchableError):
    discard ws.receiveMessage()
  ws.close()

  # Close the server only after the CloseEvent ran: a shutdown racing the
  # peer's close may never dispatch it.
  var waitedMs = 0
  while not closedObserved.load() and waitedMs < 5000:
    sleep(10)
    waitedMs += 10

  echo "Done, shut down the server"
  server.close()

createThread(requesterThread, requesterProc)

# Start the server
server.serve(Port(8304))
joinThread(requesterThread)

doAssert closedObserved.load(), "the CloseEvent never reached the handler"
doAssert closedAtCount.load() == 4,
  "CloseEvent after " & $closedAtCount.load() & " events, expected 4"
doAssert not errorObserved.load(), "an ErrorEvent reached the handler"
