## The 10 ms sleep the `sleep10` workload adds behind `-d:sleep10`, for the
## async servers. Kept out of `bench_shared` so servers that do not use async
## do not link asyncdispatch.

import std/asyncdispatch

proc fdSleep*(): Future[void] =
  var res = newFuture[void]()
  addTimer(10, true, proc (fd: AsyncFD): bool = res.complete(); return true)
  return res
