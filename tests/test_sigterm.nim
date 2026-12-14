## `serve` installs SIGTERM/SIGHUP handlers so a signal runs the full `close()` drain: an in-flight
## response completes, `serve` returns cleanly, and shutdown stays within `shutdownDrainTimeout` plus margin.

import qummy, qummy/private/shutdown_signals

proc captureRejected(): bool =
  ## The watch lives in shared memory freed without `=destroy`, so it must
  ## refuse a capturing closure (its env would leak or cross threads).
  var closes = 0
  proc counting(server: Server) {.raises: [], gcsafe.} = inc closes
  var idle: ShutdownSignalWatch = nil
  stopShutdownSignalWatch(idle) # a nil watch is a no-op
  # A top-level proc such as `close` must stay accepted.
  compiles(installShutdownSignalWatch(Server(nil), close)) and
    not compiles(installShutdownSignalWatch(Server(nil), counting))

doAssert captureRejected(), "shutdown watch accepted a capturing closure"

when defined(posix):
  import ./raw_tcp
  import qummy/private/listener
  import std/[atomics, monotimes, nativesockets, os, posix, strutils]

  const
    port = Port(8197)
    multiPorts = [Port(8283), Port(8284)]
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

  var multiReturned: array[2, Atomic[bool]]

  proc okHandler(request: Request) {.gcsafe.} =
    request.respond(200, body = "ok")

  proc smallConfig(): ServerConfig =
    result = defaultServerConfig()
    result.ioThreads = 1
    result.workerThreads = 2

  proc serveOne(arg: tuple[server: Server, port: Port, idx: int]) {.thread.} =
    arg.server.serve(arg.port)
    multiReturned[arg.idx].store(true, moRelease)

  proc multiServerRound() =
    ## Signals are process-wide: one SIGTERM must run both drains and return
    ## both concurrent `serve` calls.
    var servers: array[2, Server]
    var threads: array[2, Thread[tuple[server: Server, port: Port, idx: int]]]
    for i in 0 ..< 2:
      servers[i] = newServer(okHandler, nil, nil, smallConfig())
      createThread(threads[i], serveOne, (servers[i], multiPorts[i], i))
    for server in servers:
      server.waitUntilReady()

    for port in multiPorts:
      doAssert exchange(port, "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n").startsWith("HTTP/1.1 200")
    doAssert kill(getpid(), SIGTERM) == 0
    var waitedMs = 0
    while waitedMs < 10_000 and not (multiReturned[0].load(moAcquire) and
        multiReturned[1].load(moAcquire)):
      sleep(25)
      inc waitedMs, 25
    doAssert multiReturned[0].load(moAcquire),
      "first server did not close on the shared SIGTERM"
    doAssert multiReturned[1].load(moAcquire),
      "second server did not close on the shared SIGTERM"
    for i in 0 ..< threads.len:
      joinThread(threads[i])
    echo "one SIGTERM closed both concurrent servers"

  proc sigactionQuery(sig: cint, act: ptr Sigaction, old: var Sigaction): cint
    {.importc: "sigaction", header: "<signal.h>".}

  proc overlapRound() =
    ## Overlapping `serve` calls share one handler install: closing the first
    ## must leave SIGTERM draining the second (before the fix it restored
    ## SIG_DFL, so this kill terminated the test), and only the last to
    ## return restores the default disposition.
    for flag in multiReturned.mitems:
      flag.store(false, moRelease)
    var servers: array[2, Server]
    var threads: array[2, Thread[tuple[server: Server, port: Port, idx: int]]]
    for i in 0 ..< 2:
      servers[i] = newServer(okHandler, nil, nil, smallConfig())
      createThread(threads[i], serveOne, (servers[i], multiPorts[i], i))
    for server in servers:
      server.waitUntilReady()
    for port in multiPorts:
      doAssert exchange(port, "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n").startsWith("HTTP/1.1 200")
    servers[0].close()
    joinThread(threads[0])
    doAssert kill(getpid(), SIGTERM) == 0
    joinThread(threads[1])
    var current: Sigaction
    doAssert sigactionQuery(SIGTERM, nil, current) == 0
    doAssert current.sa_handler == SIG_DFL,
      "SIGTERM handler not restored after the last serve returned"
    echo "SIGTERM drained the second server after the first closed"

  proc serveUnixThread(arg: tuple[server: Server, path: string]) {.thread.} =
    arg.server.serveUnix(arg.path)

  proc unixAsk(path: string): string =
    ## One request over a fresh AF_UNIX connection. The socket round trip is the
    ## ordering the test needs before it sends the signal: a bare waitUntilReady
    ## followed by kill() gives TSan no happens-before edge to the serve thread's free.
    let socket = posix.socket(AF_UNIX.cint, SOCK_STREAM.cint, 0.cint)
    doAssert socket != osInvalidSocket
    try:
      var address = makeUnixAddr(path)
      doAssert posix.connect(
        socket, cast[ptr SockAddr](addr address), sizeof(Sockaddr_un).SockLen
      ) == 0, "connect failed"
      socket.sendAll("GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
      result = socket.recvUntilClose()
    finally:
      discard posix.close(socket)

  proc unixRound() =
    ## `serveUnix` installs the same watch as `serve`; the owned socket file
    ## is removed on the way out.
    let socketPath =
      "/tmp/qummy_test_unix_sigterm_" & $getCurrentProcessId() & ".sock"
    let server = newServer(okHandler, nil, nil, smallConfig())
    var serverThread: Thread[tuple[server: Server, path: string]]
    createThread(serverThread, serveUnixThread, (server, socketPath))
    server.waitUntilReady()
    doAssert unixAsk(socketPath).startsWith("HTTP/1.1 200")
    doAssert kill(getpid(), SIGTERM) == 0
    joinThread(serverThread)
    doAssert not fileExists(socketPath),
      "owned socket file left behind after the signal-driven drain"
    echo "serveUnix drained on SIGTERM and removed its socket file"

  round(SIGTERM, "SIGTERM")
  round(SIGHUP, "SIGHUP")
  multiServerRound()
  unixRound()
  overlapRound()
else:
  echo "SIGTERM handling is POSIX-only (SetConsoleCtrlHandler is out of " &
    "scope); skipping on this target"
