## Signals are process-wide and the shutdown flag stays set, so one
## SIGTERM closes *every* watching server in the process — the documented
## contract for a supervisor stopping the whole process. Two servers serve
## concurrently here; a single SIGTERM must run both drains and return both
## `serve` calls. POSIX only.

import qummy

when defined(posix):
  import std/[atomics, os, posix]
  from std/posix import kill, getpid

  var returned: array[2, Atomic[bool]]

  proc handler(request: Request) {.gcsafe.} =
    request.respond(200, body = "ok")

  proc serveOne(arg: tuple[server: Server, port: Port, idx: int]) {.thread.} =
    arg.server.serve(arg.port)
    returned[arg.idx].store(true, moRelease)

  proc main() =
    var servers: array[2, Server]
    var threads: array[2, Thread[tuple[server: Server, port: Port, idx: int]]]
    for i in 0 ..< 2:
      var cfg = defaultServerConfig()
      cfg.ioThreads = 1
      cfg.workerThreads = 2
      servers[i] = newServer(
        handler, nil, nil,
        cfg
      )
      createThread(threads[i], serveOne, (servers[i], [Port(8283), Port(8284)][i], i))
    for server in servers:
      server.waitUntilReady()

    doAssert kill(getpid(), SIGTERM) == 0
    var waitedMs = 0
    while waitedMs < 10_000 and
      not (returned[0].load(moAcquire) and returned[1].load(moAcquire)):
      sleep(25)
      inc waitedMs, 25
    doAssert returned[0].load(moAcquire),
      "first server did not close on the shared SIGTERM"
    doAssert returned[1].load(moAcquire),
      "second server did not close on the shared SIGTERM"
    for i in 0 ..< threads.len:
      joinThread(threads[i])

  main()
else:
  echo "Signal-driven shutdown is POSIX-only; skipping"
