## Shared by the benchmark servers in this directory: the body every one of
## them answers with, and the 10 ms sleep the `sleep10` workload adds behind
## `-d:sleep10`. One source per server serves both workloads; nothing here is
## a test program, `nimble test` only picks up `tests/t*.nim`.

import std/asyncdispatch

const responseBody* = "abcdefghijklmnopqrstuvwxyz"

proc fdSleep*(): Future[void] =
  var res = newFuture[void]()
  addTimer(10, true, proc (fd: AsyncFD): bool = res.complete(); return true)
  return res
