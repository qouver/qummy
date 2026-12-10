## `serve` installs SIGTERM/SIGHUP handlers on POSIX, so a
## supervisor's `kill` runs the full `close()` drain instead of terminating
## the process. Each round sends one signal to its own process while a slow
## request is in flight and asserts the response still completes, `serve`
## returns cleanly, and the whole shutdown stays inside
## `shutdownDrainTimeout` plus margin.

import qummy

when defined(posix):
  import ./raw_tcp
  import std/[atomics, monotimes, nativesockets, os, posix, strutils]

  const
    port = Port(8197)
    drainTimeoutSec = 5.0
    # Drain (the in-flight /slow below takes ~400 ms) must finish long
    # before the deadline; the margin absorbs a loaded CI machine.
    marginMs = 3000

  var
    server: Server
    slowStarted: Atomic[bool]
    signalSentAt: Atomic[int64]

  proc handler(request: Request) {.gcsafe.} =
    if request.path == "/slow":
      slowStarted.store(true, moRelease)
      sleep(400)
      request.respond(200, body = "slow-done")
    else:
      request.respond(200, body = "fast")

  proc clientProc(sig: cint) {.thread.} =
    server.waitUntilReady()

    let fast = exchange(port, "GET /fast HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
    doAssert fast.contains("HTTP/1.1 200") and fast.contains("fast"), fast

    # Get /slow in flight, then signal the process: the default disposition
    # would kill this test binary outright, so reaching the asserts below is
    # itself proof the handler intercepted the signal.
    let socket = openTcpSocket(port)
    sendAll(
      socket,
      "GET /slow HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
    )
    while not slowStarted.load(moAcquire):
      sleep(5)
    signalSentAt.store(getMonoTime().ticks, moRelease)
    doAssert posix.kill(getpid(), sig) == 0
    let response = recvUntilClose(socket)
    socket.close()
    doAssert response.contains("HTTP/1.1 200"), response
    doAssert response.contains("slow-done"), response

  proc round(sig: cint, label: string) =
    slowStarted.store(false, moRelease)
    var cfg = defaultServerConfig()
    cfg.ioThreads = 1
    cfg.workerThreads = 2
    cfg.shutdownDrainTimeout = drainTimeoutSec
    server = newServer(
      handler,
      config = cfg
    )
    var client: Thread[cint]
    createThread(client, clientProc, sig)
    server.serve(port) # Returns only via the signal-triggered close().
    joinThread(client)
    let shutdownMs = int(
      (getMonoTime().ticks - signalSentAt.load(moAcquire)) div 1_000_000
    )
    doAssert shutdownMs < int(drainTimeoutSec * 1000) + marginMs,
      label & " shutdown took " & $shutdownMs & " ms"
    echo label & " drained in-flight request and exited in " &
      $shutdownMs & " ms"

  round(SIGTERM, "SIGTERM")
  round(SIGHUP, "SIGHUP")
else:
  echo "SIGTERM handling is POSIX-only (SetConsoleCtrlHandler is out of " &
    "scope); skipping on this target"
