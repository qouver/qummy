## AUD-STB-06: `destroy(true)` on a partially initialized `ServerObj` must not
## acquire/deinit uninitialized locks, close nil SelectEvents, or join unstarted
## worker thread slots.

include qummy

block:
  # Failure before locks or threads are initialized (e.g. newSelectEvent/newSelector EMFILE).
  let server = cast[Server](allocShared0(sizeof(ServerObj)))
  server.workerThreads.setLen(4)
  server.destroy(true)
  echo "  partial init before locks/threads: destroyed cleanly"

block:
  # Failure mid-thread-spawn (locks initialized, only 1 of 4 workers started).
  let server = cast[Server](allocShared0(sizeof(ServerObj)))
  server.workerThreads.setLen(4)
  server.responseQueued = newSelectEvent()
  initLock(server.taskQueueLock)
  initCond(server.taskQueueCond)
  initLock(server.responseQueueLock)
  initLock(server.sendQueueLock)
  initLock(server.websocketQueuesLock)
  server.locksInitialized = true
  createThread(server.workerThreads[0], workerProc, server)
  inc server.threadsStarted
  server.destroy(true)
  echo "  partial init with 1/4 threads started: destroyed cleanly"

echo "Done"
