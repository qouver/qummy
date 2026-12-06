## TS-04: lane stealing, pinned deterministically.
##
## `ioThreads = 2` with `workerThreads = 2` gives two one-worker lanes. One
## keep-alive connection parks its lane's only worker in a blocking handler.
## Probe requests then arrive on fresh connections; a probe whose
## `request.reactorIdx` equals the parked request's reactor was queued into
## the busy lane, and the only worker that can answer it is the OTHER lane's
## idle worker, through the 25ms steal poll. That probe must arrive while the
## first handler is still parked (stealing removed: it waits behind the parked
## handler and the read times out), on a different worker thread, and within a
## bound far above the poll interval. Which reactor a fresh connection lands
## on is the kernel's choice, so probes repeat until one hits the busy lane;
## exhausting the attempts is an explicit failure, not a pass.

import qummy, qummy/server_types, ./raw_tcp
import std/[atomics, nativesockets, os, times]

const port = Port(8188)

var
  activeServer: Server
  serveThread: Thread[void]
  holdEntered: Atomic[bool]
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
    stderr.writeLine("serveProc failed: ", e.msg)

proc stealingHandler(request: Request) {.gcsafe.} =
  let id = cast[uint](addr threadMarker)
  if request.path == "/hold":
    holdThread.store(id, moRelease)
    holdReactor.store(request.impl.reactorIdx.int, moRelease)
    holdEntered.store(true, moRelease)
    while not holdRelease.load(moAcquire):
      sleep(5)
    request.respond(200, body = "held")
  else:
    probeReactor.store(request.impl.reactorIdx.int, moRelease)
    probeThread.store(id, moRelease)
    discard probeCount.fetchAdd(1, moRelease)
    request.respond(200, body = "probe")

holdEntered.store(false)
holdRelease.store(false)
activeServer = newServer(
  stealingHandler,
  config = serverConfig(
    workerThreads = 2,
    ioThreads = 2,
    shutdownDrainTimeout = 3.0
  )
)
createThread(serveThread, serveProc)
activeServer.waitUntilReady()

let held = openTcpSocket(port)
sendAll(held, "GET /hold HTTP/1.1\r\nHost: x\r\n\r\n")
var deadline = epochTime() + 5
while not holdEntered.load(moAcquire):
  doAssert epochTime() < deadline, "the /hold handler never started"
  sleep(5)

var
  stolenSeen = false
  stolenLatency = 0.0
  attempts = 0
for _ in 0 ..< 40:
  inc attempts
  let socket = openTcpSocket(port)
  let sentAt = epochTime()
  sendAll(socket, "GET /probe HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
  # recvUntilClose fails the test if the probe is never answered, which is
  # exactly what a broken steal does to a probe that landed in the busy lane.
  let response = recvUntilClose(socket)
  socket.close()
  doAssert response.startsWith("HTTP/1.1 200"), repr(response)
  if probeReactor.load(moAcquire) == holdReactor.load(moAcquire):
    stolenSeen = true
    stolenLatency = epochTime() - sentAt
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
