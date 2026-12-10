import std/os, qummy, std/atomics, std/httpclient

var
  requestCounter: Atomic[int]
  doneCounter: Atomic[int]
  releaseWorkers: Atomic[bool]

proc handler(request: Request) =
  discard requestCounter.fetchAdd(1, moRelaxed)
  request.respond(200)
  # Hold the worker until the test lets go, so it is still busy at the asserts.
  while not releaseWorkers.load(moAcquire):
    sleep(10)
  discard doneCounter.fetchAdd(1, moRelaxed)

var cfg = defaultServerConfig()
cfg.workerThreads = 10
let server = newServer(handler, config = cfg)

var serverThread: Thread[void]

proc serverProc() =
  {.gcsafe.}:
    server.serve(Port(8080))

createThread(serverThread, serverProc)

server.waitUntilReady()

for i in 0 ..< 10:
  block:
    let client = newHttpClient()
    defer: client.close()
    discard client.getContent("http://localhost:8080/")

doAssert requestCounter.exchange(0, moRelaxed) == 10
doAssert doneCounter.exchange(0, moRelaxed) == 0

echo "Done, shut down the server"
releaseWorkers.store(true, moRelease)
server.close()
joinThread(serverThread)
