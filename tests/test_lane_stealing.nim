## TS-04: with two one-worker lanes, a probe queued behind a parked worker is answered by the
## other lane's idle worker while the first handler is still parked.

import qummy, qummy/private/server_types, ./raw_tcp
import std/[atomics, monotimes, nativesockets, os, times]

const port = Port(8188)

var
  activeServer: Server
  serveThread: Thread[void]
  holdEntered: Atomic[int]
  holdRelease: Atomic[bool]
  holdReactor: Atomic[int]
  holdThread: Atomic[uint]
  probeReactor: Atomic[int]
  probeThread: Atomic[uint]
  probeCount: Atomic[int]
  threadMarker {.threadvar.}: int

proc serveProc() {.thread.} =
  try:
    activeServer.serve(port)
  except Exception as e:
    raise e

proc stealingHandler(request: Request) {.gcsafe.} =
  let id = cast[uint](addr threadMarker)
  if request.path == "/hold":
    holdThread.store(id, moRelease)
    holdReactor.store(request.impl.reactorIdx.int, moRelease)
    holdEntered.store(1, moRelease)
    while not holdRelease.load(moAcquire):
      sleep(5)
    request.respond(200, body = "held")
  else:
    probeReactor.store(request.impl.reactorIdx.int, moRelease)
    probeThread.store(id, moRelease)
    discard probeCount.fetchAdd(1, moRelease)
    request.respond(200, body = "probe")

holdEntered.store(0)
holdRelease.store(false)
var cfg = defaultServerConfig()
cfg.workerThreads = 2
cfg.ioThreads = 2
cfg.shutdownDrainTimeout = 3.0
activeServer = newServer(stealingHandler, config = cfg)
createThread(serveThread, serveProc)
activeServer.waitUntilReady()

let held = openTcpSocket(port)
sendAll(held, "GET /hold HTTP/1.1\r\nHost: x\r\n\r\n")
doAssert waitFor(holdEntered, 1, 5000), "the /hold handler never started"

var
  stolenSeen = false
  stolenLatency = 0.0
  attempts = 0
for _ in 0 ..< 40:
  inc attempts
  let socket = openTcpSocket(port)
  let sentAt = getMonoTime()
  sendAll(socket, "GET /probe HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
  # recvUntilClose fails the test if the probe is never answered, which is
  # exactly what a broken steal does to a probe that landed in the busy lane.
  let response = recvUntilClose(socket)
  socket.close()
  doAssert response.startsWith("HTTP/1.1 200"), repr(response)
  if probeReactor.load(moAcquire) == holdReactor.load(moAcquire):
    stolenSeen = true
    stolenLatency = float((getMonoTime() - sentAt).inMicroseconds) / 1e6
    break

doAssert stolenSeen,
  "no probe landed on the busy lane in " & $attempts &
    " attempts; this is not the race"
doAssert probeThread.load(moAcquire) != holdThread.load(moAcquire),
  "the probe queued behind the busy lane ran on its parked worker thread"
# Expected pickup is one 25ms poll. The bound is generous for loaded and
# TSan-instrumented runners but still catches a poll stretched to seconds.
doAssert stolenLatency < 1.0,
  "the stolen probe took " & $stolenLatency & "s; the steal poll is broken"
doAssert probeCount.load(moAcquire) == attempts
echo "  steal: request queued in the busy lane answered by the idle lane's ",
  "worker in ", (stolenLatency * 1000).int, "ms (attempt ", attempts, ")"

holdRelease.store(true, moRelease)
sleep(100) # let the /hold response flush before the socket goes away
held.close()
activeServer.close()
joinThread(serveThread)

echo "Done"
