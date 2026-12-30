## A response queued while its reactor sleeps with no select timeout must still
## be written when the first wake-up fails. The retry wakes the reactor, which
## then drains the response queue; without the retry the response would wait
## for an event that never comes.

import qummy {.all.}, qummy/private/server_types, ./raw_tcp
import std/[atomics, nativesockets, os, strutils]

const
  port = Port(8325)

var
  started, release: Atomic[bool]

proc handler(request: Request) =
  started.store(true, moRelease)
  while not release.load(moAcquire):
    sleep(5)
  request.respond(200, body = "held-payload")

var cfg = defaultServerConfig()
cfg.workerThreads = 1
cfg.ioThreads = 1
# No timeouts: a timeout sweep would wake the reactor and mask a stuck flag.
cfg.headerTimeout = 0
cfg.bodyTimeout = 0
cfg.idleTimeout = 0
cfg.writeTimeout = 0
cfg.fileTransferTimeout = 0
let server = newServer(handler, config = cfg)
let ioReactor = server.impl.reactors[0]

proc waitUntilBlocked() =
  ## Returns once the reactor is inside its select, with nothing queued.
  for _ in 0 ..< 500:
    if ioReactor.ioInSelect.load(moSequentiallyConsistent): break
    sleep(10)
  sleep(100)

var requesterThread: Thread[void]

proc requesterProc() =
  server.waitUntilReady()
  let socket = openTcpSocket(port)
  try:
    socket.sendAll("GET /hold HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    for _ in 0 ..< 500:
      if started.load(moAcquire): break
      sleep(10)
    doAssert started.load(moAcquire), "the handler did not start"

    # The worker answers only after the reactor has gone back to sleep.
    waitUntilBlocked()
    injectTriggerFailures = 1
    release.store(true, moRelease)
    let response = socket.readUntil("held-payload", 3000)
    doAssert response.contains("held-payload"),
      "the response queued on a sleeping reactor was not written after a failed wake-up"
    echo "  a response survives a failed wake-up on a sleeping reactor"
  finally:
    socket.close()
    server.close()

createThread(requesterThread, requesterProc)
server.serve(port)
joinThread(requesterThread)
echo "Done"
