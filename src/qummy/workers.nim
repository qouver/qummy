## Internal worker pool, RequestObj pooling, task dispatch, and inline execution.

import common, response_io, server_types, std/[
  atomics, deques, locks, monotimes, nativesockets, options, sets, tables, times
], webby/httpheaders

proc dropQueuedEvents*(
  server: Server,
  websocket: WebSocket
) {.raises: [].} =
  ## Deletes whatever is left of one connection's queued events and returns
  ## their payload bytes to the total. `websocketQueuesLock` must be held.
  let bytes = server.queuedEventBytes.getOrDefault(websocket)
  if bytes > 0:
    discard server.retainedEventBytes.fetchSub(bytes, moRelaxed)
  server.queuedEventBytes.del(websocket)
  server.websocketQueues.del(websocket)
  server.websocketClaimed.del(websocket)
  server.websocketsAwaitingDispatch.del(websocket)
  server.awaitingDispatchPending.store(
    server.websocketsAwaitingDispatch.len, moRelaxed
  )
  server.websocketGoneSince.del(websocket)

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
    current = server.queuedEventBytes.getOrDefault(websocket)
    subtracted = min(current, bytes)
    left = current - subtracted
  if left > 0:
    server.queuedEventBytes[websocket] = left
  else:
    server.queuedEventBytes.del(websocket)
  if subtracted > 0:
    discard server.retainedEventBytes.fetchSub(subtracted, moRelaxed)

proc countDroppedEventBytes*(
  server: Server,
  bytes: int,
  reason: string
) {.raises: [].} =
  ## Counts event bytes dropped instead of delivered and logs at most one line
  ## per interval, so a peer that keeps sending cannot fill the log.
  if bytes <= 0:
    return
  let total = server.eventBytesDropped.fetchAdd(bytes, moRelaxed) + bytes
  let now = getMonoTime().ticks
  if shouldLogRateLimited(server.lastEventDropLogAt, now):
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
    server.handler(request)
  except WebSocketVersionError:
    # RFC 6455 4.2.2: name the version we speak instead of a 500. A
    # deliberate rejection is not a server error, so no stack trace.
    if request.responseState == rsFresh:
      var headers: HttpHeaders
      headers["Sec-WebSocket-Version"] = "13"
      headers["Connection"] = "close"
      request.respond(426, headers)
  except BadRequestError:
    # A request the library refused as malformed, answered 400 for the same
    # reason: no stack trace for a client's mistake. Nothing more is read
    # from it, so the connection closes with the response.
    if request.responseState == rsFresh:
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
    if request.responseState == rsFresh:
      request.respond(500)
  if request.responseState == rsStreaming:
    # A handler called `startStream()` and returned (or raised) without calling
    # `finish()`. Terminate the stream and close so `requestCounter` never leaks.
    var fallback = ResponseStream(
      server: request.server,
      clientSocket: request.clientSocket,
      clientId: request.clientId,
      reactorIdx: request.reactorIdx,
      request: request,
      inlineDataEntry: request.inlineDataEntry,
      inlineNeedsClose: request.inlineNeedsClose,
      closeConnection: true,
      isHead: request.httpMethod == "HEAD",
      closed: false
    )
    fallback.finish()
  elif request.responseState == rsFresh:
    # A handler that returns without responding would otherwise leave
    # `requestCounter` incremented forever, bypassing `idleTimeout` and
    # holding `close()` until `shutdownDrainTimeout`.
    server.log(ErrorLevel, "Handler returned without responding")
    var headers: HttpHeaders
    headers["Connection"] = "close"
    request.respond(500, headers)

proc workerProc*(server: Server) {.raises: [].} =
  # The worker threads run the task queue here
  let server = server
  defer:
    discard server.exitedWorkers.fetchAdd(1, moRelease)

  proc runTask(task: WorkerTask): Request =
    if task.request != nil:
      server.executeHttpRequest(task.request)
      {.gcsafe.}:
        `=destroy`(task.request[])
      return task.request
    else: # WebSocket
      withLock server.websocketQueuesLock:
        if server.websocketClaimed.getOrDefault(task.websocket, true):
          # If this websocket has been claimed or if it is not present in
          # the table (which indicates it has been closed), skip this task
          return
        # Claim this websocket
        server.websocketClaimed[task.websocket] = true

      while true: # Process the entire websocket queue
        var update: Option[WebSocketUpdate]
        withLock server.websocketQueuesLock:
          try:
            if server.websocketQueues[task.websocket].len > 0:
              update = some(server.websocketQueues[task.websocket].popFirst())
              server.subtractQueuedEventBytes(
                task.websocket,
                update.get.countedBytes
              )
              if update.get.event == CloseEvent:
                server.dropQueuedEvents(task.websocket)
            else:
              server.websocketClaimed[task.websocket] = false
          except KeyError:
            # The connection left these tables under this lock between the
            # queue lookup and the claim (a teardown runs in the select loop),
            # so there is no queue left to deliver from and nothing to claim.
            discard

        if not update.isSome:
          break

        try:
          server.websocketHandler(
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
  while true:
    acquire(server.taskQueueLock)
    if finishedRequest != nil:
      if server.requestPoolLen < server.requestPool.len:
        server.requestPool[server.requestPoolLen] = finishedRequest
        inc server.requestPoolLen
        finishedRequest = nil

    while server.taskQueue.len == 0 and not server.destroyCalled:
      if finishedRequest != nil:
        release(server.taskQueueLock)
        deallocShared(finishedRequest)
        finishedRequest = nil
        acquire(server.taskQueueLock)
        continue
      inc server.waitingWorkers
      wait(server.taskQueueCond, server.taskQueueLock)
      dec server.waitingWorkers

    if server.destroyCalled:
      release(server.taskQueueLock)
      if finishedRequest != nil:
        deallocShared(finishedRequest)
      return

    let task = server.taskQueue.popFirst()
    server.queuedTasks.store(server.taskQueue.len, moRelaxed)
    release(server.taskQueueLock)

    if finishedRequest != nil:
      deallocShared(finishedRequest)
      finishedRequest = nil

    discard server.busyWorkers.fetchAdd(1, moRelaxed)
    finishedRequest = runTask(task)
    discard server.busyWorkers.fetchSub(1, moRelaxed)

    when defined(qummyCheck22398):
      # https://github.com/nim-lang/Nim/issues/22398
      if not loggedExceptionLeak and getCurrentExceptionMsg() != "":
        echo "Detected leaked exception: ", getCurrentExceptionMsg()
        loggedExceptionLeak = true

proc postTask*(server: Server, task: WorkerTask): bool {.raises: [].} =
  ## Queues a task for a worker thread. Returns false, and queues nothing, when
  ## the queue already holds `maxQueuedTasks`, so the caller can answer 503
  ## instead of growing the queue: 5,000 queued requests held 94MB.
  var shouldSignal = false
  withLock server.taskQueueLock:
    result = server.maxQueuedTasks <= 0 or
      server.taskQueue.len < server.maxQueuedTasks
    if result:
      server.taskQueue.addLast(task)
      server.queuedTasks.store(server.taskQueue.len, moRelaxed)
      shouldSignal = server.waitingWorkers > 0
  if shouldSignal:
    signal(server.taskQueueCond)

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
  if shouldLogRateLimited(server.lastRejectedLogAt, now):
    server.log(
      DebugLevel,
      "Answered 503, ", reason, " (", $count, " rejected so far)"
    )
  discard reactor.rejectHttp(clientSocket, dataEntry, 503)

proc postWebSocketUpdate*(
  websocket: WebSocket,
  update: sink WebSocketUpdate
) {.raises: [].} =
  if websocket.server.websocketHandler == nil:
    websocket.server.log(DebugLevel, "WebSocket event but no WebSocket handler")
    return

  var
    needsTask: bool
    overCap: bool
    overCapDroppedBytes: int

  withLock websocket.server.websocketQueuesLock:
    if websocket notin websocket.server.websocketQueues:
      return

    let bytes = update.countedBytes
    if bytes > 0 and websocket.server.maxQueuedEventBytes > 0 and
      websocket.server.queuedEventBytes.getOrDefault(websocket) + bytes >
        websocket.server.maxQueuedEventBytes:
      # This connection does not get a worker, so its events are not going to
      # leave the queue by themselves, and the peer keeps sending. Holding all
      # of it is what grew the server to 160 MB and kept it there. The events
      # are dropped and the connection is closed with a close frame instead;
      # the terminal Error/Close then has nowhere to go, which is the same
      # trade `maxAwaitingDispatch` already makes.
      overCap = true
      overCapDroppedBytes =
        websocket.server.queuedEventBytes.getOrDefault(websocket) + bytes
      websocket.server.dropQueuedEvents(websocket)
      update = WebSocketUpdate()
    else:
      try:
        websocket.server.websocketQueues[websocket].addLast(move update)
        if bytes > 0:
          websocket.server.queuedEventBytes[websocket] =
            websocket.server.queuedEventBytes.getOrDefault(websocket) + bytes
          discard websocket.server.retainedEventBytes.fetchAdd(bytes, moRelaxed)
        if not websocket.server.websocketClaimed[websocket]:
          needsTask = true
      except KeyError:
        # The connection left the tables between the check above and this add
        # (a teardown under the same lock). Its events are already dropped.
        discard

  if overCap:
    websocket.server.countDroppedEventBytes(
      overCapDroppedBytes,
      "inbound events past maxQueuedEventBytes " &
        $websocket.server.maxQueuedEventBytes
    )
    # Counted like the send-queue close: the connection is dropped because its
    # peer kept sending into a queue no worker can drain. The byte total above
    # is the log line; one per connection here would be noise.
    discard websocket.server.slowConsumerCloses.fetchAdd(1, moRelaxed)
    discard websocket.enqueueClose(webSocketOverloadedCloseCode)
    return

  if needsTask:
    if websocket.server.postTask(WorkerTask(websocket: websocket)):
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
    withLock websocket.server.websocketQueuesLock:
      if websocket in websocket.server.websocketsAwaitingDispatch or
        websocket.server.websocketsAwaitingDispatch.len <
          websocket.server.maxAwaitingDispatch:
        retained = true
        if websocket notin websocket.server.websocketsAwaitingDispatch:
          websocket.server.websocketsAwaitingDispatch[websocket] = epochTime()
          websocket.server.awaitingDispatchPending.store(
            websocket.server.websocketsAwaitingDispatch.len, moRelaxed
          )
      else:
        droppedBytes = websocket.server.queuedEventBytes.getOrDefault(websocket)
        websocket.server.dropQueuedEvents(websocket)

    if not retained:
      let count = websocket.server.websocketsDropped.fetchAdd(1, moRelaxed) + 1
      let now = getMonoTime().ticks
      if shouldLogRateLimited(websocket.server.lastDroppedLogAt, now):
        websocket.server.log(
          DebugLevel,
          "Dropped WebSocket events, too many awaiting dispatch (", $count,
          " dropped so far)"
        )
      websocket.server.countDroppedEventBytes(
        droppedBytes,
        "too many awaiting dispatch"
      )

    var firstClose: bool
    let reactor = websocket.server.owningReactor(websocket.reactorIdx)
    withLock reactor.sendQueueLock:
      firstClose = websocket notin reactor.closingWebSockets

    if firstClose:
      let count = websocket.server.rejectedTasks.fetchAdd(1, moRelaxed) + 1
      let now = getMonoTime().ticks
      if shouldLogRateLimited(websocket.server.lastRejectedLogAt, now):
        websocket.server.log(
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
  withLock server.websocketQueuesLock:
    if websocket in server.websocketsAwaitingDispatch:
      dropped = true
    droppedBytes = server.queuedEventBytes.getOrDefault(websocket)
    server.dropQueuedEvents(websocket)
  if dropped:
    server.countDroppedEventBytes(droppedBytes, "awaiting dispatch retry deadline")
    let count = server.websocketsDropped.fetchAdd(1, moRelaxed) + 1
    let now = getMonoTime().ticks
    if shouldLogRateLimited(server.lastDroppedLogAt, now):
      server.log(
        DebugLevel,
        "Dropped WebSocket events, too many awaiting dispatch (", $count,
        " dropped so far)"
      )


proc acquireRequest*(reactor: Reactor): Request {.inline, raises: [], gcsafe.} =
  let server = reactor.server
  if reactor.ioRequestPool.len == 0 and not server.inlineHandler:
    withLock server.taskQueueLock:
      let take = min(server.requestPoolLen, 64)
      for _ in 0 ..< take:
        dec server.requestPoolLen
        reactor.ioRequestPool.add(server.requestPool[server.requestPoolLen])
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
  discard reactor.server.totalRequests.fetchAdd(1, moRelaxed)
  var needsClose = false
  dataEntry.inInlineHandler = true
  request.inlineDataEntry = dataEntry
  request.inlineNeedsClose = addr needsClose
  reactor.server.executeHttpRequest(request)
  dataEntry.inInlineHandler = false
  request.inlineDataEntry = nil
  request.inlineNeedsClose = nil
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
    server.rejectedTasks,
    "task queue full (maxQueuedTasks " & $server.maxQueuedTasks & ")"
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
    discard reactor.server.totalRequests.fetchAdd(1, moRelaxed)
    return
  reactor.rejectTaskRequest(clientSocket, dataEntry, request)

proc flushPendingTasks*(
  reactor: Reactor,
  pendingTasks: var seq[PendingRequest]
) {.raises: [], gcsafe.} =
  ## Enqueues all parsed requests collected in this select pass under a single
  ## `taskQueueLock` acquire, rejecting any excess past `maxQueuedTasks` with
  ## 503 and refilling `ioRequestPool` under the same lock.
  if pendingTasks.len == 0:
    return
  let server = reactor.server
  var
    enqueued = 0
    toSignal = 0
    wakeAllWaiting = false
    rejectedStart = pendingTasks.len
  withLock server.taskQueueLock:
    for i in 0 ..< pendingTasks.len:
      if server.maxQueuedTasks <= 0 or
        server.taskQueue.len < server.maxQueuedTasks:
        server.taskQueue.addLast(WorkerTask(request: pendingTasks[i].request))
        inc enqueued
      else:
        rejectedStart = i
        break
    if enqueued > 0:
      server.queuedTasks.store(server.taskQueue.len, moRelaxed)
    if enqueued > 0 and server.waitingWorkers > 0:
      toSignal = min(enqueued, server.waitingWorkers)
      wakeAllWaiting = toSignal == server.waitingWorkers
    if reactor.ioRequestPool.len < 64 and server.requestPoolLen > 0:
      let take = min(server.requestPoolLen, 64 - reactor.ioRequestPool.len)
      for _ in 0 ..< take:
        dec server.requestPoolLen
        reactor.ioRequestPool.add(server.requestPool[server.requestPoolLen])
  if enqueued > 0:
    discard server.totalRequests.fetchAdd(enqueued, moRelaxed)
  if toSignal == 1:
    signal(server.taskQueueCond)
  elif toSignal > 1:
    if wakeAllWaiting:
      broadcast(server.taskQueueCond)
    else:
      for _ in 0 ..< toSignal:
        signal(server.taskQueueCond)
  for i in rejectedStart ..< pendingTasks.len:
    reactor.rejectTaskRequest(
      pendingTasks[i].clientSocket,
      pendingTasks[i].dataEntry,
      pendingTasks[i].request
    )
  pendingTasks.setLen(0)

