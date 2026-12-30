## Under fd exhaustion (EMFILE) the accept path backs off instead of spinning, counts each failure,
## and recovers once descriptors free up. POSIX only.

import qummy, std/os

when defined(posix):
  import ./raw_tcp
  import std/[atomics, nativesockets, os, posix, strutils]

  let socketPath = "/tmp/qummy_test_accept_backoff_" & $getCurrentProcessId() & ".sock"

  proc handler(request: Request) {.gcsafe.} =
    request.respond(200, body = "ok")

  proc openFdCount(): int =
    for fd in 0 ..< 4096:
      if fcntl(fd.cint, F_GETFD) != -1:
        inc result

  proc connectClient(client: SocketHandle, target: var Sockaddr_un) =
    doAssert posix.connect(
      client, cast[ptr SockAddr](addr target),
      sizeof(Sockaddr_un).SockLen
    ) == 0, osErrorMsg(osLastError())

  proc emfileBackoffPhase(server: Server, clients: array[8, SocketHandle], listenerAddr: var Sockaddr_un) =
    # Two connections fill the two free descriptors; the server holds one
    # accepted socket per connection (keep-alive, nothing closed yet).
    connectClient(clients[0], listenerAddr)
    connectClient(clients[1], listenerAddr)
    var waitedMs = 0
    while server.metrics().activeConnections < 2 and waitedMs < 5000:
      sleep(25)
      inc waitedMs, 25
    doAssert server.metrics().activeConnections == 2,
      "the two pre-limit connections were not accepted"
    sendAll(clients[0], "GET / HTTP/1.1\r\nHost: x\r\n\r\n")
    doAssert recvFor(clients[0], 3000).contains("HTTP/1.1 200")
    sendAll(clients[1], "GET / HTTP/1.1\r\nHost: x\r\n\r\n")
    doAssert recvFor(clients[1], 3000).contains("HTTP/1.1 200")

    # Every accept while the descriptor table is full fails EMFILE.
    for i in 2 ..< 8:
      connectClient(clients[i], listenerAddr)
    # Poll: a fixed sleep fails whenever the reactor thread is descheduled.
    var failureWaitMs = 0
    while server.metrics().acceptFailuresTotal == 0 and failureWaitMs < 5000:
      sleep(25)
      inc failureWaitMs, 25
    doAssert server.metrics().acceptFailuresTotal > 0,
      "accept failure counter did not move under EMFILE"

    # With no new arrivals the failure count must stay near-flat: the
    # backoff retries at 100ms at worst (Linux, where the backlog stays
    # queued); a spin would retry thousands of times per second.
    let failuresAtStart = server.metrics().acceptFailuresTotal
    sleep(1200)
    let failuresAfter = server.metrics().acceptFailuresTotal
    doAssert failuresAfter - failuresAtStart <= 30,
      "accept retried " & $(failuresAfter - failuresAtStart) &
      " times in 1.2s with no arrivals: backoff missing"

  proc main() =
    var cfg = defaultServerConfig()
    cfg.ioThreads = 1
    cfg.workerThreads = 2
    let server = newServer(
      handler, nil, nil,
      cfg
    )
    var serverThread: Thread[tuple[server: Server, path: string]]
    proc serveThread(arg: tuple[server: Server, path: string]) {.thread.} =
      arg.server.serveUnix(arg.path)
    createThread(serverThread, serveThread, (server, socketPath))
    server.waitUntilReady()

    # Client sockets created before the limit drops: connect() needs no new
    # descriptor, so the client side keeps working while the server's accept
    # is the call that hits EMFILE.
    var listenerAddr = makeUnixAddr(socketPath)
    var clients: array[8, SocketHandle]
    for client in clients.mitems:
      client = posix.socket(AF_UNIX.cint, SOCK_STREAM.cint, 0.cint)
      doAssert client != osInvalidSocket

    var lim: RLimit
    doAssert getrlimit(RLIMIT_NOFILE, lim) == 0
    let originalSoft = lim.rlim_cur
    lim.rlim_cur = openFdCount() + 2
    doAssert setrlimit(RLIMIT_NOFILE, lim) == 0

    emfileBackoffPhase(server, clients, listenerAddr)

    # Free descriptors: the next connection must be served again, through
    # the re-registered listener or the backoff-expiry probe.
    for i in 0 ..< 8:
      clients[i].close()
    let recoveredSock = posix.socket(AF_UNIX.cint, SOCK_STREAM.cint, 0.cint)
    doAssert recoveredSock != osInvalidSocket
    connectClient(recoveredSock, listenerAddr)
    sendAll(
      recoveredSock, "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
    )
    let recovered = recvUntilClose(recoveredSock)
    doAssert recovered.contains("HTTP/1.1 200") and recovered.contains("ok"), recovered

    lim.rlim_cur = originalSoft
    doAssert setrlimit(RLIMIT_NOFILE, lim) == 0
    recoveredSock.close()
    server.close()
    joinThread(serverThread)

  var unregisterFailed: Atomic[bool]

  proc watchLogger(level: LogLevel, args: varargs[string]) {.gcsafe.} =
    for arg in args:
      if "Error unregistering server socket" in arg:
        unregisterFailed.store(true)

  proc closeDuringBackoff() =
    ## Closing while the backoff has the listener deregistered must not
    ## unregister it a second time (a selector assertion).
    let path = socketPath & ".drain"
    var cfg = defaultServerConfig()
    cfg.ioThreads = 1
    cfg.workerThreads = 1
    let server = newServer(handler, nil, watchLogger, cfg)
    var serverThread: Thread[tuple[server: Server, path: string]]
    proc serveThread(arg: tuple[server: Server, path: string]) {.thread.} =
      arg.server.serveUnix(arg.path)
    createThread(serverThread, serveThread, (server, path))
    server.waitUntilReady()
    var listenerAddr = makeUnixAddr(path)
    var clients: array[4, SocketHandle]
    for client in clients.mitems:
      client = posix.socket(AF_UNIX.cint, SOCK_STREAM.cint, 0.cint)
      doAssert client != osInvalidSocket
    var lim: RLimit
    doAssert getrlimit(RLIMIT_NOFILE, lim) == 0
    let originalSoft = lim.rlim_cur
    lim.rlim_cur = openFdCount()
    doAssert setrlimit(RLIMIT_NOFILE, lim) == 0
    for client in clients:
      doAssert posix.connect(
        client, cast[ptr SockAddr](addr listenerAddr),
        sizeof(Sockaddr_un).SockLen
      ) == 0, osErrorMsg(osLastError())
    var waitedMs = 0
    while server.metrics().acceptFailuresTotal == 0 and waitedMs < 5000:
      sleep(25)
      inc waitedMs, 25
    doAssert server.metrics().acceptFailuresTotal > 0, "accept never hit EMFILE"
    server.close()
    joinThread(serverThread)
    lim.rlim_cur = originalSoft
    doAssert setrlimit(RLIMIT_NOFILE, lim) == 0
    for client in clients:
      client.close()
    doAssert not unregisterFailed.load(),
      "close during the accept backoff unregistered the listener twice"

  main()
  closeDuringBackoff()
else:
  echo "EMFILE accept backoff is exercised on POSIX targets only; skipping"
