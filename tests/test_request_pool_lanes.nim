## Finished request slots pool per worker lane, not in one global
## pool. A slot returned on a lane is reused by that lane's reactor only, and
## every lane together never pools more than `requestPoolCap` slots.

include qummy

let server = cast[Server](allocShared0(sizeof(ServerObj)))
initWorkerLanes(server, 2)
var reactors: array[2, Reactor]
for i in 0 ..< 2:
  reactors[i] = cast[Reactor](allocShared0(sizeof(ReactorObj)))
  reactors[i].server = server
  reactors[i].id = i.uint16

block sameLaneReuse:
  let slot = cast[Request](allocShared0(sizeof(RequestObj)))
  let lane1 = addr server.impl.lanes[1]
  withLock lane1.lock:
    doAssert lane1.returnToLanePool(slot)
  # Reactor 0 refills from lane 0, which is empty: it allocates fresh.
  let fresh = reactors[0].acquireRequest()
  doAssert fresh != slot
  # Reactor 1 refills from lane 1 and gets the slot back.
  let reused = reactors[1].acquireRequest()
  doAssert reused == slot
  doAssert lane1.pool.len == 0
  deallocShared(fresh)
  deallocShared(reused)
  echo "  slot released on lane 1 reused by lane 1's reactor only"

block capBound:
  var total = 0
  for i in 0 ..< 2:
    let lane = addr server.impl.lanes[i]
    withLock lane.lock:
      for _ in 0 ..< requestPoolCap:
        let slot = cast[Request](allocShared0(sizeof(RequestObj)))
        if not lane.returnToLanePool(slot):
          deallocShared(slot)
      doAssert lane.pool.len == requestPoolCap div 2
      total += lane.pool.len
  doAssert total <= requestPoolCap
  echo "  pooled ", total, " slots across 2 lanes (cap ", requestPoolCap, ")"

server.drainWorkerLanes()
for lane in server.impl.lanes:
  doAssert lane.pool.len == 0
server.deinitWorkerLanes()
for r in reactors:
  doAssert r.ioRequestPool.len == 0
  `=destroy`(r[])
  deallocShared(r)
`=destroy`(server[])
deallocShared(server)
echo "Done"
