## Lifetime gate for detached requests. An answer or a stream write can run on
## any thread after its handler returned, so it must never touch a reactor or
## server that `destroy` has freed. The gate refuses new calls once teardown
## starts and waits for the calls already inside it.

import server_types, std/[atomics, os]

const
  dsPending* = 0 ## Not answered: the first answer or stream start claims it.
  dsResponded* = 1 ## A one-shot answer was claimed; no stream can start.
  dsStreaming* = 2 ## A stream was started; its handle writes from then on.

proc newDetachGate*(): DetachGate {.raises: [], gcsafe.} =
  ## Internal: the gate a server owns for its detached requests; one holder.
  result = createShared(DetachGateObj)
  result.refs.store(1, moRelaxed)

proc enterGate*(gate: DetachGate): bool {.raises: [], gcsafe.} =
  ## True while `gate` is open. Each true result is paired with `leaveGate`.
  if gate == nil: return true
  gate.ops.atomicInc()
  if not gate.closed.load(moSequentiallyConsistent):
    return true
  gate.ops.atomicDec()
  false

proc leaveGate*(gate: DetachGate) {.inline, raises: [], gcsafe.} =
  if gate != nil: gate.ops.atomicDec()

proc closeGate*(gate: DetachGate) {.raises: [], gcsafe.} =
  ## Internal: `destroy` calls this before it frees the reactors. It refuses new
  ## calls, then waits for the calls already inside the gate.
  if gate == nil: return
  gate.closed.store(true, moSequentiallyConsistent)
  while gate.ops.load(moSequentiallyConsistent) != 0:
    sleep(1)

proc enterCell*(handle: DetachedRequest): bool {.inline, raises: [], gcsafe.} =
  ## Internal: `handle` is the one a stream holds, nil for a plain stream.
  if handle.cell == nil: return true
  enterGate(handle.cell.gate)

proc leaveCell*(handle: DetachedRequest) {.inline, raises: [], gcsafe.} =
  if handle.cell != nil: leaveGate(handle.cell.gate)

proc claimCell*(handle: DetachedRequest, next: int): bool {.raises: [], gcsafe.} =
  ## Internal: moves a pending cell to `next` while inside the gate. A true
  ## result is paired with `leaveGate(handle.cell.gate)`.
  if handle.cell == nil or not enterGate(handle.cell.gate): return false
  var expected = dsPending
  if handle.cell.state.compareExchange(expected, next, moAcquireRelease, moAcquire):
    return true
  leaveGate(handle.cell.gate)
  false
