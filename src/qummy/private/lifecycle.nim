## Internal server lifecycle orchestration: startup, reactor supervision,
## shutdown handoff, and teardown. Kept below `src/qummy.nim` so the public
## facade stays a thin composition root.

import ./common, ./detach_gate, ./internal, ./ip_limits, ./listener, ./reactor,
  ./server_types, ./shutdown_signals, ./workers,
  std/[atomics, locks, monotimes, os]

when defined(linux) and not defined(nimdoc):
  import std/posix

proc destroy*(server: Server, joinThreads: bool) {.raises: [].} =
  ## Internal: marks `server` closed and stops its workers; with `joinThreads`,
  ## also joins the threads and frees every resource.
  server.impl.lifecycleState.store(ssClosed.uint8, moRelease)
  if server.impl.unixSocketOwned:
    # Remove the socket file only while it is still the one this
    # server bound; another server may have replaced it in the meantime.
    server.impl.unixSocketOwned = false
    unlinkUnixSocketIfOwned(
      server.impl.unixSocketPath, server.impl.unixSocketDev,
      server.impl.unixSocketIno
    )
  server.signalWorkerLanesShutdown()
  if joinThreads:
    # Detached answers may still be running on user threads: wait for them first.
    server.impl.detachGate.closeGate()
    server.impl.detachGate.releaseDetachGate()
    server.closeReactorResources()
    if server.impl.peerLimiter != nil:
      destroy(server.impl.peerLimiter)
      server.impl.peerLimiter = nil
    var allWorkersExited = true
    if server.impl.threadsStarted > 0:
      let joinDeadline = getMonoTime().ticks + workerJoinGraceNs
      while server.impl.exitedWorkers.load(moAcquire) < server.impl.threadsStarted:
        if getMonoTime().ticks >= joinDeadline:
          allWorkersExited = false
          break
        sleep(5)
    if not allWorkersExited:
      let stuck = server.impl.threadsStarted - server.impl.exitedWorkers.load(moAcquire)
      server.log(
        ErrorLevel,
        "Shutdown timed out waiting for ", $stuck,
        " stuck worker thread(s); leaving server allocated to avoid use-after-free"
      )
      return
    for i in 0 ..< server.impl.threadsStarted:
      joinThread(server.impl.workerThreads[i])
    server.drainWorkerLanes()
    for r in server.impl.reactors:
      if r == nil:
        continue
      destroyReactor(r)
    server.impl.reactors.setLen(0)
    if server.impl.laneLocksInitialized:
      server.deinitWorkerLanes()
    if server.impl.locksInitialized:
      deinitLock(server.impl.websocketQueuesLock)
    {.gcsafe.}:
      # Nim cannot prove a synthesized `=destroy` on a `ptr` object is gcsafe.
      `=destroy`(server[])
    deallocShared(server)
  elif server.impl.exitedReactors.load(moAcquire) == server.impl.reactorThreadsStarted:
    # Reactor failure, but every reactor thread exited: close the listener
    # and client fds. Memory stays allocated since workers may still run.
    server.closeReactorResources()

proc waitCloseSignaling(server: Server) {.raises: [].} =
  ## Waits for a concurrent `close()` that won `ssServing -> ssClosing` to
  ## finish iterating `server.impl.reactors` before `destroy()` frees them,
  ## then for every `close()` caller still inside `close()` to leave it.
  var expected = ssServing.uint8
  if not server.impl.lifecycleState.compareExchange(
    expected, ssClosed.uint8, moAcquireRelease, moAcquire
  ):
    if expected == ssClosing.uint8:
      while not server.impl.closeSignalingDone.load(moAcquire):
        sleep(1)
  # Residual window: a close() that begins after this sees 0 is the documented
  # invalid use (the handle is invalid once serve returns).
  while server.impl.closesInFlight.load() != 0:
    sleep(1)

proc beginServing*(server: Server) {.raises: [QummyError].} =
  ## Atomically claims `ssInit -> ssServing` before binding a listener.
  var expected = ssInit.uint8
  if not server.impl.lifecycleState.compareExchange(
    expected, ssServing.uint8, moAcquireRelease, moAcquire
  ):
    raise newException(QummyError, "Server already serving or closed")

proc stopStartedReactors(server: Server) {.raises: [].} =
  for i in 1 ..< server.impl.reactorThreadsStarted + 1:
    server.trigger(server.impl.reactors[i].shutdown)
  for i in 0 ..< server.impl.reactorThreadsStarted:
    joinThread(server.impl.reactorThreads[i])

proc startSecondaryReactors*(server: Server) {.raises: [ResourceExhaustedError].} =
  ## Internal: starts IO threads 1 ..< ioThreads (reactor 0 runs in `serve`).
  for i in 1 ..< server.config.ioThreads:
    createThread(
      server.impl.reactorThreads[i - 1],
      reactorProc,
      server.impl.reactors[i]
    )
    inc server.impl.reactorThreadsStarted

proc abortStartup*(server: Server) {.raises: [].} =
  ## Stops secondary reactors spawned before a startup failure and tears down.
  server.stopStartedReactors()
  server.waitCloseSignaling()
  server.destroy(true)

proc runReactors*(
  server: Server,
  signalWatch: var ShutdownSignalWatch
) {.raises: [QummyError].} =
  ## Internal: runs reactor 0 here until shutdown, joins the IO threads, frees `server`.
  when defined(linux) and not defined(nimdoc):
    discard posix.signal(SIGPIPE, SIG_IGN) # Ignore SIGPIPE on closed peer sockets
  server.impl.serving.store(true, moRelease)

  try:
    if injectReactorLoopFailure:
      injectReactorLoopFailure = false
      raise newException(OSError, "injected reactor loop failure")
    server.impl.reactors[0].loopForever()
  except Exception as e:
    server.log(ErrorLevel, e.msg & "\n" & e.getStackTrace())
    server.impl.reactorFailed.store(true, moRelease)
    for i in 1 ..< server.config.ioThreads:
      server.trigger(server.impl.reactors[i].shutdown)
    let joinDeadline = getMonoTime().ticks + workerJoinGraceNs
    while server.impl.exitedReactors.load(moAcquire) < server.impl.reactorThreadsStarted:
      if getMonoTime().ticks >= joinDeadline:
        break
      sleep(5)
    let reactorsJoined =
      server.impl.exitedReactors.load(moAcquire) == server.impl.reactorThreadsStarted
    if reactorsJoined:
      for i in 0 ..< server.impl.reactorThreadsStarted:
        joinThread(server.impl.reactorThreads[i])
    server.waitCloseSignaling()
    # Stop (and join) the watcher before destroying the server it would
    # close, or a signal landing in the gap calls into freed memory.
    stopShutdownSignalWatch(signalWatch)
    # Capture the failure first: teardown may run its own try blocks.
    let failure = currentExceptionAsQummyError()
    # A reactor still running may use the server, so free it only when all joined.
    server.destroy(reactorsJoined)
    raise failure

  for i in 0 ..< server.impl.reactorThreadsStarted:
    joinThread(server.impl.reactorThreads[i])
  server.waitCloseSignaling()
  stopShutdownSignalWatch(signalWatch)
  let failed = server.impl.reactorFailed.load(moAcquire)
  server.destroy(true)
  if failed:
    raise newException(QummyError, "Reactor loop failed")

proc runUntilShutdown*(
  server: Server,
  closeProc: proc (server: Server) {.nimcall, raises: [], gcsafe.}
) {.raises: [QummyError].} =
  ## Internal: installs the shutdown signal watch, then runs the reactors until
  ## shutdown. Both entry points call it once their listener is bound.
  var signalWatch =
    if server.config.installSignalHandlers: installShutdownSignalWatch(server, closeProc)
    else: nil
  defer: stopShutdownSignalWatch(signalWatch)
  server.runReactors(signalWatch)
