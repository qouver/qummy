## Internal worker pool, RequestObj pooling, task dispatch, and inline execution.

import common, response_io, server_types, stream_registry, std/[
  atomics, deques, locks, monotimes, nativesockets, options, sets, tables
], webby/httpheaders

when defined(windows):
  proc sleepConditionVariableCS(
    cond: var Cond, lock: var Lock, ms: int32
  ): int32 {.stdcall, noSideEffect, dynlib: "kernel32",
    importc: "SleepConditionVariableCS".}
elif defined(macosx):
  from std/posix import Pthread_cond, Pthread_mutex, Timespec

  proc pthread_cond_timedwait_relative_np(
    cond: ptr Pthread_cond,
    mutex: ptr Pthread_mutex,
    relTimeout: ptr Timespec
  ): cint {.importc, header: "<pthread.h>".}
    ## macOS has no pthread_condattr_setclock, but this relative timed wait
    ## needs no clock at all, so a wall-clock step cannot stretch the poll.
elif defined(posix):
  from std/posix import
    CLOCK_MONOTONIC, CLOCK_REALTIME, Pthread_cond, Pthread_condattr,
    Pthread_mutex, Timespec, clock_gettime, pthread_cond_init,
    pthread_cond_timedwait, pthread_condattr_destroy, pthread_condattr_init,
    pthread_condattr_setclock

when defined(posix) and not defined(macosx):
  var laneCondRealtimeFallback: Atomic[bool]
    ## Set when a lane condvar could not be created on CLOCK_MONOTONIC (not
    ## observed on any supported platform); `waitTimed` then computes its
    ## deadline from CLOCK_REALTIME to match the condvar's clock.

const workerStealPollMs = 25
  ## Bounded condvar wait for an idle worker whose own lane is empty. The
  ## timeout is the steal poll: a task queued into a lane whose workers are
  ## all busy is picked up by an idle worker of another lane within this
  ## window, which is what keeps blocking capacity global across lanes.

const
  workerStealPollMaxMs = 250
    ## Ceiling for the idle backoff of the steal poll. When the enqueue epoch
    ## has not moved for `stealPollBackoffAfter` consecutive polls the server
    ## has been quiet, so the poll doubles toward this ceiling; any enqueue
    ## bumps the epoch and the next wake resets the poll to
    ## `workerStealPollMs`. Steal latency under load stays at the 25ms poll;
    ## only a server that has been quiet pays up to 250ms on the first steal
    ## after idle, while its idle wake cost drops by an order of magnitude.
  stealPollBackoffAfter = 8
    ## Consecutive unchanged-epoch polls before the backoff engages.

proc waitTimed(
  cond: var Cond,
  lock: var Lock,
  ms: int
) {.raises: [].} =
  ## `wait` with a bounded timeout; std/locks has no timed wait, so this
  ## calls the platform primitive directly. The lock is held on return
  ## whether the wait was signalled or timed out. The timeout never depends
  ## on the wall clock: Windows and macOS take a relative timeout, elsewhere
  ## the deadline is computed from CLOCK_MONOTONIC, matching the lane
  ## condvars (`initLaneCond`), so a wall-clock step cannot stretch or
  ## shrink the steal poll.
  when defined(windows):
    discard sleepConditionVariableCS(cond, lock, ms.int32)
  elif defined(macosx):
    var rel: Timespec
    rel.tv_sec = cast[typeof(rel.tv_sec)](ms div 1000)
    rel.tv_nsec = cast[typeof(rel.tv_nsec)]((ms mod 1000) * 1_000_000)
    discard pthread_cond_timedwait_relative_np(
      cast[ptr Pthread_cond](addr cond),
      cast[ptr Pthread_mutex](addr lock),
      addr rel
    )
  elif defined(posix):
    var deadline: Timespec
    let clock =
      if laneCondRealtimeFallback.load(moRelaxed): CLOCK_REALTIME
      else: CLOCK_MONOTONIC
    if clock_gettime(clock, deadline) == 0:
      var nsec = deadline.tv_nsec + (ms mod 1000) * 1_000_000
      var secInc = ms div 1000
      if nsec >= 1_000_000_000:
        nsec -= 1_000_000_000
        inc secInc
      deadline.tv_nsec = nsec
      deadline.tv_sec = cast[typeof(deadline.tv_sec)](
        cast[int64](deadline.tv_sec) + secInc.int64
      )
      discard pthread_cond_timedwait(
        cast[ptr Pthread_cond](addr cond),
        cast[ptr Pthread_mutex](addr lock),
        addr deadline
      )
    else:
      wait(cond, lock)
  else:
    wait(cond, lock)

proc dropQueuedEvents*(
  server: Server,
  websocket: WebSocket
) {.raises: [].} =
  ## Deletes whatever is left of one connection's queued events and returns
  ## their payload bytes to the total. `websocketQueuesLock` must be held.
  let bytes = server.impl.queuedEventBytes.getOrDefault(websocket)
  if bytes > 0:
    discard server.impl.retainedEventBytes.fetchSub(bytes, moRelaxed)
  server.impl.queuedEventBytes.del(websocket)
  server.impl.websocketQueues.del(websocket)
  server.impl.websocketClaimed.del(websocket)
  server.impl.websocketsAwaitingDispatch.del(websocket)
  server.impl.awaitingDispatchPending.store(
    server.impl.websocketsAwaitingDispatch.len, moRelaxed
  )
  server.impl.websocketGoneSince.del(websocket)

proc subtractQueuedEventBytes*(
  server: Server,
  websocket: WebSocket,
  bytes: int
) {.raises: [].} =
  ## One event left the queue for a handler. `websocketQueuesLock` must be
  ## held, and `bytes` is what was counted when it was queued.
  if bytes <= 0:
    return
  let
    current = server.impl.queuedEventBytes.getOrDefault(websocket)
    subtracted = min(current, bytes)
    left = current - subtracted
  if left > 0:
    server.impl.queuedEventBytes[websocket] = left
  else:
    server.impl.queuedEventBytes.del(websocket)
  if subtracted > 0:
    discard server.impl.retainedEventBytes.fetchSub(subtracted, moRelaxed)

proc countDroppedEventBytes*(
  server: Server,
  bytes: int,
  reason: string
) {.raises: [].} =
  ## Counts event bytes dropped instead of delivered and logs at most one line
  ## per interval, so a peer that keeps sending cannot fill the log.
  if bytes <= 0:
    return
  let total = server.impl.eventBytesDropped.fetchAdd(bytes, moRelaxed) + bytes
  let now = getMonoTime().ticks
  if shouldLogRateLimited(server.impl.lastEventDropLogAt, now):
    server.log(
      DebugLevel,
      "Dropped WebSocket events, ", reason, " (", $total,
      " bytes dropped so far)"
    )

proc executeHttpRequest*(server: Server, request: Request) {.raises: [], gcsafe.} =
  ## Runs the HTTP request handler with Qummy's standard error-to-status mapping
  ## (426 / 400 / 500) and unresponded-handler guard. Shared by worker threads
  ## and the opt-in inline fast path so both paths behave identically.
  try:
    server.impl.handler(request)
  except WebSocketVersionError:
    # RFC 6455 4.2.2: name the version we speak instead of a 500. A
    # deliberate rejection is not a server error, so no stack trace.
    if request.impl.responseState == rsFresh:
      var headers: HttpHeaders
      headers["Sec-WebSocket-Version"] = "13"
      headers["Connection"] = "close"
      request.respond(426, headers)
  except BadRequestError:
    # A request the library refused as malformed, answered 400 for the same
    # reason: no stack trace for a client's mistake. Nothing more is read
    # from it, so the connection closes with the response.
    if request.impl.responseState == rsFresh:
      var headers: HttpHeaders
      headers["Connection"] = "close"
      request.respond(400, headers)
  except Exception as e:
    # A Defect from a caller's handler is caught here on purpose: a bug in
    # one handler answers 500 for that request instead of killing the
    # thread and every connection it serves. This is why the 500 is
    # kept for Defects as well as CatchableError.
    server.log(
      ErrorLevel,
      "Handler exception: " & e.msg & " " & e.getStackTrace()
    )
    if request.impl.responseState == rsFresh:
      request.respond(500)
  if request.impl.responseState == rsStreaming:
    # A handler called `startStream()` and returned (or raised) without calling
    # `finish()`. Terminate the stream and close so `requestCounter` never leaks.
    var fallback = initResponseStream(ResponseStreamInternalObj(
      server: request.impl.server,
      clientSocket: request.impl.clientSocket,
      clientId: request.impl.clientId,
      reactorIdx: request.impl.reactorIdx,
      serial: request.impl.streamSerial,
      requestGeneration: request.impl.requestGeneration,
      request: request,
      inlineDataEntry: request.impl.inlineDataEntry,
      inlineNeedsClose: request.impl.inlineNeedsClose,
      closeConnection: true,
      isHead: request.httpMethod == "HEAD",
      closed: false
    ))
    fallback.finish()
  elif request.impl.responseState == rsFresh:
    # A handler that returns without responding would otherwise leave
    # `requestCounter` incremented forever, bypassing `idleTimeout` and
    # holding `close()` until `shutdownDrainTimeout`.
    server.log(ErrorLevel, "Handler returned without responding")
    var headers: HttpHeaders
    headers["Connection"] = "close"
    request.respond(500, headers)

proc workerProc*(server: Server) {.raises: [].} =
  # The worker threads run their lane's task queue here, stealing from the
  # other lanes when their own is empty so blocking capacity stays global.
  let server = server
  defer:
    discard server.impl.exitedWorkers.fetchAdd(1, moRelease)

  if server.impl.lanes.len == 0:
    # A hand-built partially initialized server (see test_partial_init_destroy):
    # no lane storage exists, so there is nothing this thread could pop.
    return
  let laneIdx =
    server.impl.laneAssignCounter.fetchAdd(1, moRelaxed) mod server.impl.lanes.len
  let lane = addr server.impl.lanes[laneIdx]

  proc runTask(task: WorkerTask): Request =
    if task.request != nil:
      server.executeHttpRequest(task.request)
      task.request.invalidateRequest()
      {.gcsafe.}:
        `=destroy`(task.request[])
      return task.request
    else: # WebSocket
      withLock server.impl.websocketQueuesLock:
        if server.impl.websocketClaimed.getOrDefault(task.websocket, true):
          # If this websocket has been claimed or if it is not present in
          # the table (which indicates it has been closed), skip this task
          return
        server.impl.websocketClaimed[task.websocket] = true

      while true:
        var update: Option[WebSocketUpdate]
        withLock server.impl.websocketQueuesLock:
          try:
            if server.impl.websocketQueues[task.websocket].len > 0:
              update = some(server.impl.websocketQueues[task.websocket].popFirst())
              server.subtractQueuedEventBytes(
                task.websocket,
                update.get.countedBytes
              )
              if update.get.event == CloseEvent:
                server.dropQueuedEvents(task.websocket)
            else:
              server.impl.websocketClaimed[task.websocket] = false
          except KeyError:
            # The connection left these tables under this lock between the
            # queue lookup and the claim (a teardown runs in the select loop),
            # so there is no queue left to deliver from and nothing to claim.
            discard

        if not update.isSome:
          break

        try:
          server.impl.websocketHandler(
            task.websocket,
            update.get.event,
            move update.get.message
          )
        except Exception as e:
          # Same as the request handler: a Defect in a caller's handler must
          # not take the worker down with it.
          server.log(
            ErrorLevel,
            "WebSocket exception: " & e.msg & " " & e.getStackTrace()
          )

        if update.get.event == CloseEvent:
          break

  when defined(qummyCheck22398):
    var loggedExceptionLeak: bool

  var finishedRequest: Request = nil
  var stealCursor = laneIdx
  var scannedEpoch = 0
  var
    idlePolls = 0
    pollMs = workerStealPollMs
  while true:
    if finishedRequest != nil:
      var pooled = false
      withLock server.impl.requestPoolLock:
        if server.impl.requestPoolLen < server.impl.requestPool.len:
          server.impl.requestPool[server.impl.requestPoolLen] = finishedRequest
          inc server.impl.requestPoolLen
          pooled = true
      if pooled:
        finishedRequest = nil

    var task: WorkerTask
    var haveTask = false
    acquire(lane.lock)
    while not haveTask:
      if lane.destroyCalled:
        # Shutdown was signalled: no further handler calls are dispatched,
        # even for tasks already queued (`close()`'s documented contract).
        # Whatever is still in the lanes is freed unrun by drainWorkerLanes
        # after the workers join. A task already popped keeps running: the
        # graceful drain waits for in-flight work before destroy is reached.
        release(lane.lock)
        if finishedRequest != nil:
          deallocShared(finishedRequest)
        return
      if lane.queue.len > 0:
        task = lane.queue.popFirst()
        release(lane.lock)
        haveTask = true
        break
      # The own lane is empty. Blocking capacity is global, not per lane:
      # a request must never wait behind this lane's busy workers while
      # another lane's worker sits idle, so steal before sleeping. The
      # scan takes lanes.len - 1 foreign locks, so it runs only when the
      # enqueue epoch moved since this worker's last scan: an idle worker
      # re-woken by the 25ms poll on a quiet server re-sleeps after one
      # atomic load (C01-3).
      release(lane.lock)
      if finishedRequest != nil:
        deallocShared(finishedRequest)
        finishedRequest = nil
      let epochNow = server.impl.enqueueEpoch.load(moAcquire)
      if epochNow != scannedEpoch:
        # Snapshot before scanning: an enqueue landing mid-scan bumps the
        # epoch again, so the next wake rescans instead of skipping it.
        scannedEpoch = epochNow
        idlePolls = 0
        pollMs = workerStealPollMs
        var probed = 0
        while probed < server.impl.lanes.len - 1 and not haveTask:
          inc stealCursor
          let victimIdx = stealCursor mod server.impl.lanes.len
          if victimIdx == laneIdx:
            # The own lane was already checked under its lock above; it does
            # not count as a probe. Skipping without counting keeps every
            # scan covering all lanes.len - 1 foreign lanes, which the epoch
            # gate relies on: a scan that consumed the epoch but skipped a
            # foreign lane would strand that lane's tasks until the next
            # enqueue anywhere.
            continue
          inc probed
          let victim = addr server.impl.lanes[victimIdx]
          if tryAcquire(victim.lock):
            # A shutdown-signalled lane keeps its queue for drainWorkerLanes:
            # stealing from it would dispatch a handler past close().
            if victim.queue.len > 0 and not victim.destroyCalled:
              task = victim.queue.popFirst()
              haveTask = true
            release(victim.lock)
      else:
        # The epoch has not moved, so this wake found nothing by construction.
        # Consecutive empty polls back off toward workerStealPollMaxMs.
        inc idlePolls
        if idlePolls > stealPollBackoffAfter:
          pollMs = min(pollMs * 2, workerStealPollMaxMs)
      if haveTask:
        break
      # Nothing to steal. Sleep on the own lane's condvar: enqueues into
      # this lane signal it directly, and the bounded timeout is the steal
      # poll, so a task queued into a lane whose workers are all busy is
      # still picked up within `pollMs` (25ms under load; up to
      # `workerStealPollMaxMs` only after the server has been quiet). With
      # a single lane every enqueue signals this condvar, so no poll is
      # needed. The shutdown broadcast wakes every lane condvar, so exit
      # never waits for the timeout.
      acquire(lane.lock)
      if lane.queue.len == 0 and not lane.destroyCalled:
        inc lane.waitingWorkers
        if server.impl.lanes.len > 1:
          waitTimed(lane.cond, lane.lock, pollMs)
        else:
          wait(lane.cond, lane.lock)
        dec lane.waitingWorkers
    discard server.impl.queuedTasks.fetchSub(1, moRelaxed)

    if finishedRequest != nil:
      deallocShared(finishedRequest)
      finishedRequest = nil

    discard server.impl.busyWorkers.fetchAdd(1, moRelaxed)
    finishedRequest = runTask(task)
    discard server.impl.busyWorkers.fetchSub(1, moRelaxed)

    when defined(qummyCheck22398):
      # https://github.com/nim-lang/Nim/issues/22398
      if not loggedExceptionLeak and getCurrentExceptionMsg() != "":
        echo "Detected leaked exception: ", getCurrentExceptionMsg()
        loggedExceptionLeak = true

proc reserveQueuedTask*(server: Server): bool {.inline, raises: [].} =
  ## Atomically reserves one slot against `maxQueuedTasks` across all lanes,
  ## keeping the 503 bound exact now that no single lock covers every queue.
  ## The reservation is released by the worker's `fetchSub` when it pops.
  if server.config.maxQueuedTasks <= 0:
    discard server.impl.queuedTasks.fetchAdd(1, moRelaxed)
    return true
  var cur = server.impl.queuedTasks.load(moRelaxed)
  while true:
    if cur >= server.config.maxQueuedTasks:
      return false
    if server.impl.queuedTasks.compareExchange(
      cur, cur + 1, moAcquireRelease, moRelaxed
    ):
      return true

proc postTask*(server: Server, task: WorkerTask): bool {.raises: [].} =
  ## Queues a task for a worker thread on the lane of the reactor that owns
  ## the connection. Returns false, and queues nothing, when the queues
  ## already hold `maxQueuedTasks`, so the caller can answer 503 instead of
  ## growing the queue: 5,000 queued requests held 94MB.
  if server.impl.lanes.len == 0:
    return false
  if not server.reserveQueuedTask():
    return false
  let ownerIdx =
    if task.request != nil: task.request.impl.reactorIdx
    else: task.websocket.impl.reactorIdx
  let lane = addr server.impl.lanes[ownerIdx.int mod server.impl.lanes.len]
  var shouldSignal = false
  withLock lane.lock:
    lane.queue.addLast(task)
    shouldSignal = lane.waitingWorkers > 0
  discard server.impl.enqueueEpoch.fetchAdd(1, moRelease)
  if shouldSignal:
    signal(lane.cond)
  true

proc rejectForCapacity*(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  counter: var Atomic[int],
  reason: string
) {.raises: [], gcsafe.} =
  ## Answers 503 and counts the rejection. The log line is rate limited to one
  ## per `rejectionLogInterval`, so a client that retries in a loop cannot fill
  ## the log; the running total is in the line that does get written.
  let server = reactor.server
  let count = counter.fetchAdd(1, moRelaxed) + 1
  let now = getMonoTime().ticks
  if shouldLogRateLimited(server.impl.lastRejectedLogAt, now):
    server.log(
      DebugLevel,
      "Answered 503, ", reason, " (", $count, " rejected so far)"
    )
  discard reactor.rejectHttp(clientSocket, dataEntry, 503)

proc postWebSocketUpdate*(
  websocket: WebSocket,
  update: sink WebSocketUpdate
) {.raises: [].} =
  let server = websocket.impl.server
  if server.impl.websocketHandler == nil:
    server.log(DebugLevel, "WebSocket event but no WebSocket handler")
    return

  var
    needsTask: bool
    overCap: bool
    overCapDroppedBytes: int

  withLock server.impl.websocketQueuesLock:
    if websocket notin server.impl.websocketQueues:
      return

    let bytes = update.countedBytes
    if bytes > 0 and server.config.maxQueuedEventBytes > 0 and
      server.impl.queuedEventBytes.getOrDefault(websocket) + bytes >
        server.config.maxQueuedEventBytes:
      # This connection does not get a worker, so its events are not going to
      # leave the queue by themselves, and the peer keeps sending. Holding all
      # of it is what grew the server to 160 MB and kept it there. The events
      # are dropped and the connection is closed with a close frame instead;
      # the terminal Error/Close then has nowhere to go, which is the same
      # trade `maxAwaitingDispatch` already makes.
      overCap = true
      overCapDroppedBytes =
        server.impl.queuedEventBytes.getOrDefault(websocket) + bytes
      server.dropQueuedEvents(websocket)
      update = WebSocketUpdate()
    else:
      try:
        server.impl.websocketQueues[websocket].addLast(move update)
        if bytes > 0:
          server.impl.queuedEventBytes[websocket] =
            server.impl.queuedEventBytes.getOrDefault(websocket) + bytes
          discard server.impl.retainedEventBytes.fetchAdd(bytes, moRelaxed)
        if not server.impl.websocketClaimed[websocket]:
          needsTask = true
      except KeyError:
        # The connection left the tables between the check above and this add
        # (a teardown under the same lock). Its events are already dropped.
        discard

  if overCap:
    server.countDroppedEventBytes(
      overCapDroppedBytes,
      "inbound events past maxQueuedEventBytes " &
        $server.config.maxQueuedEventBytes
    )
    # Counted like the send-queue close: the connection is dropped because its
    # peer kept sending into a queue no worker can drain. The byte total above
    # is the log line; one per connection here would be noise.
    discard server.impl.slowConsumerCloses.fetchAdd(1, moRelaxed)
    discard websocket.enqueueClose(webSocketOverloadedCloseCode)
    return

  if needsTask:
    if server.postTask(WorkerTask(websocket: websocket)):
      return
    # The task queue is at its bound. A WebSocket has no HTTP response to
    # answer, so it is closed with a close frame instead of holding events that
    # cannot be dispatched; 503 is for HTTP.
    #
    # The entry in `websocketQueues` is deliberately kept: a worker still has
    # to deliver the terminal Error/Close for this connection, and deleting the
    # entry here is why onClose never fired for a queue-full close (stability
    # row 8). The update stays in that connection's queue, and the select loop
    # retries the dispatch, so it is delivered as soon as a worker slot frees.
    # Past `maxAwaitingDispatch` the connection is forgotten instead, so a task
    # queue that stays full under churn cannot retain one entry per dead socket
    # forever: bounded memory wins over an onClose nobody will see.
    var
      retained: bool
      droppedBytes: int
    withLock server.impl.websocketQueuesLock:
      if websocket in server.impl.websocketsAwaitingDispatch or
        server.impl.websocketsAwaitingDispatch.len <
          server.config.maxAwaitingDispatch:
        retained = true
        if websocket notin server.impl.websocketsAwaitingDispatch:
          # Monotonic seconds, matching the retry-deadline check in
          # dispatchPendingWebSockets.
          server.impl.websocketsAwaitingDispatch[websocket] =
            float64(getMonoTime().ticks) / 1e9
          server.impl.awaitingDispatchPending.store(
            server.impl.websocketsAwaitingDispatch.len, moRelaxed
          )
      else:
        droppedBytes = server.impl.queuedEventBytes.getOrDefault(websocket)
        server.dropQueuedEvents(websocket)

    if not retained:
      let count = server.impl.websocketsDropped.fetchAdd(1, moRelaxed) + 1
      let now = getMonoTime().ticks
      if shouldLogRateLimited(server.impl.lastDroppedLogAt, now):
        server.log(
          DebugLevel,
          "Dropped WebSocket events, too many awaiting dispatch (", $count,
          " dropped so far)"
        )
      server.countDroppedEventBytes(
        droppedBytes,
        "too many awaiting dispatch"
      )

    var firstClose: bool
    let reactor = server.owningReactor(websocket.impl.reactorIdx)
    withLock reactor.sendQueueLock:
      firstClose = websocket notin reactor.closingWebSockets

    if firstClose:
      let count = server.impl.rejectedTasks.fetchAdd(1, moRelaxed) + 1
      let now = getMonoTime().ticks
      if shouldLogRateLimited(server.impl.lastRejectedLogAt, now):
        server.log(
          DebugLevel,
          "Closed WebSocket, task queue full (", $count,
          " tasks rejected so far)"
        )
      discard websocket.enqueueClose(webSocketOverloadedCloseCode)


proc forgetAwaitingDispatch*(server: Server, websocket: WebSocket) {.raises: [].} =
  ## Drops a retained WebSocket and whatever is left of its event queue. Its
  ## socket is gone or its events have waited past the retry deadline, so no
  ## worker can deliver them: keeping them is memory nobody will read. Counted
  ## and logged because a vanished onClose is a behaviour change, not housework.
  var
    dropped = false
    droppedBytes: int
  withLock server.impl.websocketQueuesLock:
    if websocket in server.impl.websocketsAwaitingDispatch:
      dropped = true
    droppedBytes = server.impl.queuedEventBytes.getOrDefault(websocket)
    server.dropQueuedEvents(websocket)
  if dropped:
    server.countDroppedEventBytes(droppedBytes, "awaiting dispatch retry deadline")
    let count = server.impl.websocketsDropped.fetchAdd(1, moRelaxed) + 1
    let now = getMonoTime().ticks
    if shouldLogRateLimited(server.impl.lastDroppedLogAt, now):
      server.log(
        DebugLevel,
        "Dropped WebSocket events, too many awaiting dispatch (", $count,
        " dropped so far)"
      )


proc acquireRequest*(reactor: Reactor): Request {.inline, raises: [], gcsafe.} =
  let server = reactor.server
  if reactor.ioRequestPool.len == 0 and not server.config.inlineHandler:
    withLock server.impl.requestPoolLock:
      let take = min(server.impl.requestPoolLen, 64)
      for _ in 0 ..< take:
        dec server.impl.requestPoolLen
        reactor.ioRequestPool.add(server.impl.requestPool[server.impl.requestPoolLen])
  if reactor.ioRequestPool.len > 0:
    result = reactor.ioRequestPool[^1]
    reactor.ioRequestPool.setLen(reactor.ioRequestPool.len - 1)
    zeroMem(result, sizeof(RequestObj))
  else:
    result = cast[Request](allocShared0(sizeof(RequestObj)))

proc releaseRequest*(
  reactor: Reactor,
  request: Request
) {.inline, raises: [], gcsafe.} =
  ## Destroys all request-scoped fields and returns the slot to the IO-local
  ## pool (or deallocates when the pool is full).
  {.gcsafe.}:
    `=destroy`(request[])
  if reactor.ioRequestPool.len < requestPoolCap:
    reactor.ioRequestPool.add(request)
  else:
    deallocShared(request)

proc executeInlineRequest*(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  request: Request
): bool {.inline, raises: [], gcsafe.} =
  ## Runs a parsed HTTP request directly on the owning reactor thread,
  ## bypassing the task queue, response queue, and SelectEvent wakeup.
  discard reactor.server.impl.totalRequests.fetchAdd(1, moRelaxed)
  var needsClose = false
  dataEntry.inInlineHandler = true
  reactor.beginInlineRequest(dataEntry, request, addr needsClose)
  reactor.server.executeHttpRequest(request)
  reactor.endInlineRequest(request)
  dataEntry.inInlineHandler = false
  reactor.releaseRequest(request)
  needsClose


proc rejectTaskRequest*(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  request: Request
) {.raises: [], gcsafe.} =
  let server = reactor.server
  reactor.rejectForCapacity(
    clientSocket,
    dataEntry,
    server.impl.rejectedTasks,
    "task queue full (maxQueuedTasks " & $server.config.maxQueuedTasks & ")"
  )
  {.gcsafe.}:
    # `=destroy` on a `ptr` object whose fields came from the select loop's own
    # buffers: every string in it was moved out of a DataEntry on this same
    # thread, so freeing it here touches no other thread's GC state. 2.2.6
    # cannot prove that and refuses to infer gcsafe, which is what this asserts.
    `=destroy`(request[])
  deallocShared(request)

proc dispatch*(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  request: Request
) {.raises: [], gcsafe.} =
  ## Hands a parsed request to a worker thread, or answers 503 and closes when
  ## the task queue is full. The request is freed either way: a rejected one
  ## never reaches a handler, so nothing else would free it.
  if reactor.server.postTask(WorkerTask(request: request)):
    discard reactor.server.impl.totalRequests.fetchAdd(1, moRelaxed)
    return
  reactor.rejectTaskRequest(clientSocket, dataEntry, request)

proc flushPendingTasks*(
  reactor: Reactor,
  pendingTasks: var seq[PendingRequest]
) {.raises: [], gcsafe.} =
  ## Enqueues all parsed requests collected in this select pass into the
  ## reactor's own lane under a single lane-lock acquire, rejecting any excess
  ## past the global `maxQueuedTasks` with 503 and refilling `ioRequestPool`
  ## under the pool lock. One compare-exchange reserves the batch's slots on
  ## the shared `queuedTasks` counter, so the 503 bound stays exact across
  ## lanes without a lock every reactor contends on.
  if pendingTasks.len == 0:
    return
  let server = reactor.server
  let lane = addr server.impl.lanes[reactor.id.int mod server.impl.lanes.len]
  var admitted = pendingTasks.len
  if server.config.maxQueuedTasks > 0:
    var cur = server.impl.queuedTasks.load(moRelaxed)
    while true:
      admitted = min(server.config.maxQueuedTasks - cur, pendingTasks.len)
      if admitted <= 0:
        admitted = 0
        break
      if server.impl.queuedTasks.compareExchange(
        cur, cur + admitted, moAcquireRelease, moRelaxed
      ):
        break
  else:
    discard server.impl.queuedTasks.fetchAdd(pendingTasks.len, moRelaxed)
  var
    toSignal = 0
    wakeAllWaiting = false
  withLock lane.lock:
    for i in 0 ..< admitted:
      lane.queue.addLast(WorkerTask(request: pendingTasks[i].request))
    if admitted > 0 and lane.waitingWorkers > 0:
      toSignal = min(admitted, lane.waitingWorkers)
      wakeAllWaiting = toSignal == lane.waitingWorkers
  if admitted > 0:
    discard server.impl.totalRequests.fetchAdd(admitted, moRelaxed)
    discard server.impl.enqueueEpoch.fetchAdd(admitted, moRelease)
  if toSignal == 1:
    signal(lane.cond)
  elif toSignal > 1:
    if wakeAllWaiting:
      broadcast(lane.cond)
    else:
      for _ in 0 ..< toSignal:
        signal(lane.cond)
  if reactor.ioRequestPool.len < 64:
    withLock server.impl.requestPoolLock:
      if server.impl.requestPoolLen > 0:
        let take = min(server.impl.requestPoolLen, 64 - reactor.ioRequestPool.len)
        for _ in 0 ..< take:
          dec server.impl.requestPoolLen
          reactor.ioRequestPool.add(server.impl.requestPool[server.impl.requestPoolLen])
  for i in admitted ..< pendingTasks.len:
    reactor.rejectTaskRequest(
      pendingTasks[i].clientSocket,
      pendingTasks[i].dataEntry,
      pendingTasks[i].request
    )
  pendingTasks.setLen(0)


proc initLaneCond(cond: var Cond) {.raises: [].} =
  ## Initializes a lane condvar whose timed wait cannot be stretched by a
  ## wall-clock step (C01-4): a backward NTP or VM-resume step on a
  ## CLOCK_REALTIME condvar would extend every in-flight 25ms steal poll by
  ## the step size and stall cross-lane stealing. Where POSIX allows a
  ## condvar clock (pthread_condattr_setclock), the condvar is created on
  ## CLOCK_MONOTONIC via a direct `pthread_cond_init` (std/locks offers no
  ## clock choice); if the platform refuses it, the condvar falls back to
  ## the default realtime clock and `waitTimed` matches it via
  ## `laneCondRealtimeFallback`. macOS has no condattr clock but `waitTimed`
  ## uses its relative timed wait, and Windows' SleepConditionVariableCS is
  ## already relative, so both keep the plain std/locks condvar.
  when defined(posix) and not defined(macosx):
    var attr {.noinit.}: Pthread_condattr
    if pthread_condattr_init(addr attr) == 0:
      if pthread_condattr_setclock(addr attr, CLOCK_MONOTONIC) == 0 and
        pthread_cond_init(cast[ptr Pthread_cond](addr cond), addr attr) == 0:
        discard pthread_condattr_destroy(addr attr)
        return
      discard pthread_condattr_destroy(addr attr)
    laneCondRealtimeFallback.store(true, moRelaxed)
    initCond(cond)
  else:
    initCond(cond)

proc initWorkerLanes*(server: Server, laneCount: int) {.raises: [].} =
  ## Allocates and initializes the per-reactor worker lanes. Called once from
  ## `newServer` before any worker thread starts; the seq is never resized
  ## afterwards, so lane pointers stay stable.
  server.impl.lanes.setLen(laneCount)
  for lane in server.impl.lanes.mitems:
    initLock(lane.lock)
    initLaneCond(lane.cond)
  server.impl.laneLocksInitialized = true

proc signalWorkerLanesShutdown*(server: Server) {.raises: [].} =
  ## Marks every lane destroyed and wakes its workers. Each flag is written
  ## under its own lane lock, so a worker reading it under that lock is
  ## synchronized without a lock every lane shares.
  if not server.impl.laneLocksInitialized:
    return
  for lane in server.impl.lanes.mitems:
    withLock lane.lock:
      lane.destroyCalled = true
    broadcast(lane.cond)

proc drainWorkerLanes*(server: Server) {.raises: [].} =
  ## Frees every request still queued in any lane. Runs after the workers
  ## have joined, so no lock is needed.
  for lane in server.impl.lanes.mitems:
    while lane.queue.len > 0:
      let task = lane.queue.popFirst()
      if task.request != nil:
        {.gcsafe.}:
          `=destroy`(task.request[])
        deallocShared(task.request)
  server.impl.queuedTasks.store(0, moRelaxed)

proc deinitWorkerLanes*(server: Server) {.raises: [].} =
  if not server.impl.laneLocksInitialized:
    return
  for lane in server.impl.lanes.mitems:
    deinitLock(lane.lock)
    deinitCond(lane.cond)
  server.impl.laneLocksInitialized = false
