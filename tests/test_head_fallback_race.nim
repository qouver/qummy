## BP-001: with autoHead on and a later fallback route matching the same path,
## HEAD defers to the static GET handler. Many workers take that path at once
## against one shared closure environment, so the dispatch must not touch the
## environment's reference count. Run under ThreadSanitizer to see a race.

import qummy, qummy/routers, ./raw_tcp

const
  port = Port(8321)
  clientThreads = 8
  requestsPerThread = 500

proc makeGetHandler(): RequestHandler =
  # Captures a local so the closure has a heap environment shared by workers.
  let payload = "ok"
  result = proc(request: Request) {.gcsafe.} =
    request.respond(200, body = payload)

var router: Router
router.autoHead = true
router.get("/x", makeGetHandler())
# A later dynamic route matching /x sets hasLaterFallback on the static entry.
router.post("/*", proc(request: Request) = request.respond(201))

var config = defaultServerConfig()
config.workerThreads = 8
let server = newServer(router.toHandler(), config = config)

proc clientProc() {.thread.} =
  {.cast(gcsafe).}:
    for _ in 0 ..< requestsPerThread:
      let response = exchange(port,
        "HEAD /x HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      doAssert response.startsWith("HTTP/1.1 200"), response

var
  requesterThread: Thread[void]
  clients: array[clientThreads, Thread[void]]

proc requesterProc() =
  server.waitUntilReady()
  for i in 0 ..< clientThreads:
    createThread(clients[i], clientProc)
  joinThreads(clients)
  echo "  ", clientThreads * requestsPerThread, " HEAD /x answered 200"
  server.close()

createThread(requesterThread, requesterProc)
server.serve(port)
joinThread(requesterThread)
