# Concurrency protocol and invariants

Qummy combines thread-per-core IO reactors (`ReactorObj`), partitioned worker
lanes with work stealing (`WorkerLaneObj`), and an opt-in `inlineHandler` mode
that runs HTTP handlers directly on the owning reactor thread.

Changes to locks, atomics, queue handoffs, or field ownership must preserve
every invariant below.

## Lock hierarchy

Only one nested lock acquisition is permitted across the library:

```
reactor.responseQueueLock -> reactor.sendQueueLock
```

That single nesting lives in `dispatchStream` (`src/qummy/private/stream_registry.nim`).
All other locks are leaf locks and must never acquire another lock while held:

- `reactor.sendQueueLock`
- `reactor.incomingLock`
- `lanes[i].lock`
- `server.websocketQueuesLock`
- `server.peerLimiter` shard locks

Work stealing never holds two lane locks: a worker releases its own `lane.lock`
before probing foreign lanes with `tryAcquire(victim.lock)`.

`nim r tests/lock_order_lint.nim` enforces this order and pins the
acquisition site count of each queue lock; its output prints the current
counts.

## Invariants (I1 to I15)

### I1. Reactor confinement
Only the owning reactor thread accesses its `selector`, `clientSockets`,
`DataEntry` state, `outgoingBuffers`, `ioRequestPool`, `recvBufPool`,
`pipelinedPending`, `liveWebSocketCount`, `closeDancesPending`, and
`goneEventQueuesPending` (`src/qummy/private/reactor.nim`). Cross-thread traffic enters
a reactor only through its locked MPSC queues (`responseQueue`, `sendQueue`,
`incomingQueue`).

### I2. No lost wakeup (Dekker SeqCst handshake)
If a producer enqueues into `responseQueue`, `sendQueue`, or `incomingQueue`
while the owning reactor is entering or blocked in `selectInto`, the reactor
either observes the non-empty flag before sleeping or receives the wakeup event.

- Producer (`enqueueResponse`, `markSendQueued`, `enqueueIncoming`,
  `dispatchStream`): under the queue lock, appends the item, stores
  `*QueueNonEmpty = true` with `moSequentiallyConsistent`, loads `ioInSelect`
  with `moSequentiallyConsistent`, and triggers the queue's `SelectEvent` if
  `ioInSelect` is true and `*EventArmed` was false.
- Consumer (`loopForever` in `src/qummy/private/reactor.nim`): stores
  `ioInSelect = true` with `moSequentiallyConsistent`, then re-loads every
  `*QueueNonEmpty` flag with `moSequentiallyConsistent`. If any flag is true,
  it clears `ioInSelect` and forces `selectTimeout = 0`; otherwise it enters
  `selectInto` and clears `ioInSelect` on return.

`ioInSelect` and each `*QueueNonEmpty` atomic occupy separate 128-byte padded
slots in `ReactorObj`.

### I3. Wakeup coalescing
At most one `SelectEvent` token is armed per reactor queue at a time.
`responseEventArmed`, `sendEventArmed`, and `incomingEventArmed` are read and
mutated only under their corresponding queue locks and cleared when the reactor
drains the triggered event. A failed wake-up is retried a bounded number of
times (`wakeQueued`); when every attempt fails the flag is cleared under the
lock, so the next enqueue triggers again.

### I4. Global task bound
Total tasks across all lanes never exceed `maxQueuedTasks`. Producers reserve
slots via compare-exchange on the shared `server.queuedTasks` atomic
(`reserveQueuedTask`, `flushPendingTasks` in `src/qummy/private/workers.nim`) before
acquiring a lane lock; workers release one slot via `fetchSub(1)` after popping.

### I5. Steal liveness and latency bound
A task queued into lane `L` is popped within `workerStealPollMs` (25 ms under
load; up to `workerStealPollMaxMs` = 250 ms after `stealPollBackoffAfter` = 8
consecutive quiet polls, at least 200 ms of server silence) whenever any worker
is idle. This bound depends on three legs in `src/qummy/private/workers.nim`:

1. Every enqueue increments `server.enqueueEpoch` with `moRelease` after adding
   the task under `lane.lock` (`postTask`, `flushPendingTasks`).
2. When `enqueueEpoch.load(moAcquire)` differs from a worker's `scannedEpoch`,
   the worker snapshots the new epoch before scanning and probes all
   `lanes.len - 1` foreign lanes (`victimIdx == laneIdx` does not consume a
   probe). Any enqueue landing mid-scan bumps the epoch again so the next wake
   rescans.
3. Before sleeping in `waitTimed`, the worker re-acquires its own `lane.lock`
   and re-checks `lane.queue.len == 0 and not lane.destroyCalled`.

### I6. No dispatch after shutdown
Workers check `lane.destroyCalled` under `lane.lock` before popping, check
`not victim.destroyCalled` when stealing (`workerProc`), and check it before
each WebSocket event (`runWebSocketClaim`). Shutdown across
`src/qummy.nim` (`close`) and `src/qummy/private/lifecycle.nim` (`destroy`,
`waitCloseSignaling`, `runReactors`) follows a strict sequence:

1. Store `drainingFlag = true` (`moRelease`) so readiness probes fail closed.
2. Transition `lifecycleState` via CAS (`ssServing -> ssClosing`), trigger each
   reactor's `shutdown` event, and set `closeSignalingDone = true`.
3. Reactors stop accepting, drain in-flight work up to `shutdownDrainTimeout`,
   exit, and join; `waitCloseSignaling()` waits for any concurrent `close()`
   to finish iterating `server.reactors`, and `stopShutdownSignalWatch()` stops
   the signal watcher before `destroy(true)`.
4. `destroy(true)` calls `signalWorkerLanesShutdown()`, then
   `closeReactorResources()`.
5. Wait for workers to exit and join (up to `workerJoinGraceNs`; if any worker
   is stuck past grace, `destroy` returns early to avoid use-after-free), then
   call `drainWorkerLanes()` to free unrun queued requests.

### I7. RequestObj pool lifetime
In dispatched mode, a `RequestObj` follows one linear ownership path
(`src/qummy/private/workers.nim`):

1. Owning reactor allocates via `allocShared0` or refills `ioRequestPool` from
   its own lane's `lane.pool` under `lane.lock`, calling `zeroMem` on reuse.
2. Reactor hands the pointer to a worker through `lane.queue` under `lane.lock`.
3. Worker runs `executeHttpRequest`, runs `=destroy(task.request[])` on the
   worker thread, and returns the raw pointer to its own lane's `lane.pool`
   under `lane.lock` (or frees it with `deallocShared` if the lane holds
   `requestPoolCap div lanes.len` slots already or is shutting down).

Cross-thread destruction is sound only because `=destroy` completes before the
pointer is published under `lane.lock` and no caller holds a live
reference past handler return.

In inline mode (`executeInlineRequest`), allocation, handler execution,
`=destroy`, and return to `ioRequestPool` happen on the same reactor thread.
`inlineDataEntry` and `inlineNeedsClose` point into reactor state only while
`executeHttpRequest` is active and are cleared before `releaseRequest`.
Each materialized `Request` carries a per-reactor `requestGeneration` stamped
by `stampRequest` (`src/qummy/private/stream_registry.nim`); `beginInlineRequest` and
`endInlineRequest` mirror it in `reactor.activeInlineRequestGen`, and
`invalidateRequest` zeroes it before pool return so `isRequestLive` rejects
retained copies past handler return.

### I8. Response and send identity
Every `OutgoingBuffer` carries `(clientSocket, clientId, requestGeneration)`.
Before writing, the reactor checks that `clientSocket` is still in `selector`,
`clientId == dataEntry.clientId` (`loopForever` in `src/qummy/private/reactor.nim`),
and any non-zero `requestGeneration` matches `dataEntry.activeRequestGen`
(`deliverResponse`). Mismatched buffers from descriptor reuse or stale retained
requests are dropped, releasing any `countedBytes` and closing any attached
file descriptor.

### I9. Stream liveness and byte accounting
Active HTTP streams are keyed by `(clientSocket, clientId) -> serial` (and
generation in `activeStreamGens`) in `reactor.activeStreamSerials` under
`responseQueueLock` (`src/qummy/private/stream_registry.nim`). A `ResponseStream`
handle is live only when its `serial` matches the stored entry. In
`dispatchStream`, the serial check runs before accounting chunk bytes against
`maxQueuedBytes` under `sendQueueLock` for both dispatched and inline paths, so
a finish or teardown race cannot charge bytes to a later stream on the same
keep-alive connection.

### I10. Global lock order
See [Lock hierarchy](#lock-hierarchy): `responseQueueLock -> sendQueueLock` is
the only permitted nesting; all other locks are leaves.

### I11. Mirror-atomic rule
`reactor.activeStreamsLen`, `reactor.activeWebSocketsLen`, and
`server.awaitingDispatchPending` mirror container lengths so fast paths can
skip locking when empty. A mirror atomic may gate only whether to acquire the
lock; correctness and state-transition decisions must always inspect the
authoritative table or set under its lock.

### I12. WebSocket close-dance accounting
`noteCloseQueued` (`src/qummy/private/ws_conn.nim`) increments
`reactor.closeDancesPending` once per connection (`dataEntry.closeDanceCounted`)
when a Close frame enters `outgoingBuffers` (before any bytes are written).
Connection teardown decrements it (`src/qummy/private/reactor.nim`), keeping the
selector timeout bounded by `webSocketCloseDeadline` even if the peer stops
reading.

### I13. Connection slot exactness
Every acquired `activeConnections` slot (and `peerLimiter` slot) pairs with one
release across all five exit paths in `src/qummy/private/reactor.nim`:

1. Per-peer limit rejection on accept (`acceptPending`)
2. Selector registration failure (`registerAcceptedClient`)
3. Normal connection teardown (`loopForever`)
4. `incomingQueue` drop during drain (`loopForever`)
5. Shutdown cleanup (`closeReactorResources`)

### I14. Handler thread ownership
In dispatched mode, HTTP and WebSocket handlers run only on worker threads and
never touch reactor-local state directly. In `inlineHandler = true` mode, HTTP
handlers run exclusively on the owning reactor thread (preserving I1 by
confinement; any blocking call stalls that reactor), while WebSocket events
still dispatch to worker threads.

### I15. WebSocket event-byte conservation
Every byte added to `server.queuedEventBytes` and `server.retainedEventBytes`
under `websocketQueuesLock` is subtracted once on event pop
(`subtractQueuedEventBytes`), retention drop, teardown (`dropQueuedEvents`),
or byte-cap overflow (`clearQueuedEvents`), all in
`src/qummy/private/workers.nim`. The terminal `CloseEvent` queued on overflow
carries no bytes.

### I16. Detached request answers
`detach` (`src/qummy/private/detached.nim`) copies the request into a
`DetachedRequest` (`src/qummy/private/server_types.nim`), so the copy outlives
the handler. The handle's refcount is atomic rather than ORC's, because the
reactor and user threads both hold it. An answer or stream write may run on any
thread. It first enters the server's `DetachGate`
(`src/qummy/private/detach_gate.nim`), which counts the calls inside and refuses
new ones once `destroy` closes it, and `destroy` waits for the calls inside
before it frees a reactor. The answer then moves `state` from `dsPending` with
one compare-and-swap, so exactly one answer or stream start wins. The response
is encoded from the copy and queued on the owning reactor, which drops it when
`clientId` or `activeRequestGen` no longer matches (I8). Timed requests sit in
`reactor.detachCells` under `responseQueueLock`, a leaf acquisition, and
`sweepDetached` answers them 503 once `detachTimeout` passes.

## Verification

- `bash tests/tsan_suite.sh` runs the ThreadSanitizer suite covering lanes,
  stealing, Dekker wakeups, streaming lifetimes, inline handlers, WebSocket
  upgrade races, and shutdown drain:
  - I2: `test_handoff_wakeup_stress`
  - I4: `test_max_queued_tasks`
  - I5: `test_lane_stealing`
  - I6: `test_worker_lanes`, `test_close_drain`
  - I7, I8, I14: `test_http`, `test_inline_handler`, `test_stream_lifetime`, `test_request_lifetime`
  - I9: `test_stream_lifetime`, `test_inline_stream_backpressure`
  - I12, I15: `test_websocket_never_reads`, `test_websocket_upgrade_race`
  - I13: `test_max_connections`, `test_per_peer_limit`, `test_metrics`
  - I16: `test_detached`, `test_detached_server`
- `nim r tests/lock_order_lint.nim` checks I10 statically across `src/`.
