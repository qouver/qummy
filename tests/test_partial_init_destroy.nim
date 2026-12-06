## AUD-STB-06: `destroy(true)` on a partially initialized `ServerObj` /
## `ReactorObj` must not acquire/deinit uninitialized locks, close nil
## SelectEvents, or join unstarted worker thread slots.

include qummy

block:
  # Failure before locks, reactors, or threads are initialized (e.g. EMFILE).
  let server = cast[Server](allocShared0(sizeof(ServerObj)))
  server.impl.workerThreads.setLen(4)
  server.impl.reactors.setLen(2)
  server.destroy(true)
  echo "  partial init before locks/reactors/threads: destroyed cleanly"

block:
  # Failure mid-reactor/thread-spawn: reactor 0 fully locked, reactor 1 half-init,
  # only 1 of 4 workers started.
  let server = cast[Server](allocShared0(sizeof(ServerObj)))
  server.impl.workerThreads.setLen(4)
  server.impl.reactors.setLen(2)

  let r0 = cast[Reactor](allocShared0(sizeof(ReactorObj)))
  r0.server = server
  r0.id = 0
  r0.responseQueued = newSelectEvent()
  initLock(r0.responseQueueLock)
  initLock(r0.sendQueueLock)
  initLock(r0.incomingLock)
  r0.locksInitialized = true
  server.impl.reactors[0] = r0

  let r1 = cast[Reactor](allocShared0(sizeof(ReactorObj)))
  r1.server = server
  r1.id = 1
  r1.responseQueued = newSelectEvent()
  # r1.locksInitialized stays false (simulating failure before initLock).
  server.impl.reactors[1] = r1

  initLock(server.impl.websocketQueuesLock)
  initLock(server.impl.requestPoolLock)
  server.impl.locksInitialized = true
  initWorkerLanes(server, 1)
  createThread(server.impl.workerThreads[0], workerProc, server)
  inc server.impl.threadsStarted
  server.destroy(true)
  echo "  partial init with half-init reactor and 1/4 threads: destroyed cleanly"

echo "Done"
