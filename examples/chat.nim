import qummy, qummy/routers, std/locks, std/sets

## This example shows a basic chat server over WebSocket.
##
## To try the example, run the server (nim c --threads:on --mm:orc -r examples/chat.nim)
## then open a few tabs to http://localhost:8080
##
## Each tab can send messages and they'll be received by all tabs.
##
## This file includes the HTML being sent to the client as a string. In a real
## web app, you'd probably have this in a file or served some other way.
## The example is a single file, so there is no project layout to set up.

var
  lock: Lock
  clients: HashSet[WebSocket]

initLock(lock)

proc indexHandler(request: Request) =
  var headers: HttpHeaders
  headers["Content-Type"] = "text/html; charset=utf-8"
  request.respond(200, headers, """
  <!DOCTYPE html>
  <html lang="en">
  <head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Qummy chat example</title>
  <script>
    var ws = new WebSocket("ws://localhost:8080/chat")
    ws.onmessage = function(event) {
      var div = document.createElement('div')
      div.textContent = event.data
      document.body.appendChild(div)
    }
    ws.onerror = function(event) {
      var div = document.createElement('div')
      div.textContent = "! WebSocket error"
      document.body.appendChild(div)
    }
    var send = function() {
      ws.send(document.getElementById('msg').value)
    }
  </script>
  </head>
  <body>
  <label>Message <input id="msg" type="text"></label>
  <input type="button" onclick="send()" value="Send">
  <div>Messages received:</div>
  </body>
  </html>
  """)

proc upgradeHandler(request: Request) =
  let websocket = request.upgradeToWebSocket()
  websocket.send("Hello from WebSocket server!")

proc websocketHandler(
  websocket: WebSocket,
  event: WebSocketEvent,
  message: Message
) =
  case event:
  of OpenEvent:
    echo "Client connected"
    # Qummy uses threads so we need to lock the global memory
    # before we modify it.
    {.gcsafe.}:
      withLock lock:
        clients.incl(websocket)
  of MessageEvent:
    echo "Message received from client"
    if message.kind == Ping:
      websocket.send("", Pong)
    elif message.kind in {TextMessage, BinaryMessage}:
      # Copy the set under the lock and send after releasing it, so one slow
      # client cannot hold up every other open, close, or broadcast.
      var targets: seq[WebSocket]
      {.gcsafe.}:
        withLock lock:
          for client in clients:
            targets.add client
      for client in targets:
        client.send(message.data, message.kind)
  of ErrorEvent:
    discard
  of CloseEvent:
    echo "Client disconnected"
    {.gcsafe.}:
      withLock lock:
        clients.excl(websocket)

var router: Router
router.get("/", indexHandler)
router.get("/chat", upgradeHandler)

let server = newServer(router, websocketHandler)
echo "Serving on http://localhost:8080"
server.serve(Port(8080))
