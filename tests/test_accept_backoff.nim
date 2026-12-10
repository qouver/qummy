## Under fd exhaustion the accept path must back off
## instead of spinning a core per reactor, the failure counter must actually
## count, and the server must recover as soon as descriptors free up. The
## test drives real EMFILE by dropping RLIMIT_NOFILE to two descriptors
## above the ones already open: two connections are accepted (consuming
## both), later ones fail. POSIX only.
##
## The listener is an AF_UNIX socket: the accept/backoff code is the same
## as for TCP, but a private socket path makes the two-descriptor window
## immune to stray connections from other processes on a shared machine
## (observed as flaky failures when a foreign connect consumed a slot).
##
## Platform note: Linux keeps a connection queued across a failed accept
## (and re-reports the listener, which is what spun pre-fix); macOS drops
## it and never re-reports. The backoff handles both — deregister for
## 100ms, then re-register and probe — so the assertions here stick to what
## both kernels guarantee.

import qummy, std/os

when defined(posix):
  import ./raw_tcp
  import std/[nativesockets, os, posix]

  let socketPath = "/tmp/qummy_test_accept_backoff_" & $getCurrentProcessId() & ".sock"

  proc handler(request: Request) {.gcsafe.} =
    request.respond(200, body = "ok")

  proc openFdCount(): int =
    for fd in 0 ..< 4096:
      if fcntl(fd.cint, F_GETFD) != -1:
        inc result

  proc main() =
    let server = newServer(
      handler, nil, nil,
      serverConfig(ioThreads = 1, workerThreads = 2)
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

    proc connectClient(client: SocketHandle) =
      doAssert posix.connect(
        client, cast[ptr SockAddr](addr listenerAddr),
        sizeof(Sockaddr_un).SockLen
      ) == 0, osErrorMsg(osLastError())

    # Two connections fill the two free descriptors; the server holds one
    # accepted socket per connection (keep-alive, nothing closed yet).
    connectClient(clients[0])
    connectClient(clients[1])
    var waitedMs = 0
    while server.activeConnections() < 2 and waitedMs < 5000:
      sleep(25)
      inc waitedMs, 25
    doAssert server.activeConnections() == 2,
      "the two pre-limit connections were not accepted"
    sendAll(clients[0], "GET / HTTP/1.1\r\nHost: x\r\n\r\n")
    doAssert recvFor(clients[0], 3000).contains("HTTP/1.1 200")
    sendAll(clients[1], "GET / HTTP/1.1\r\nHost: x\r\n\r\n")
    doAssert recvFor(clients[1], 3000).contains("HTTP/1.1 200")

    # Every accept while the descriptor table is full fails EMFILE.
    for i in 2 ..< 8:
      connectClient(clients[i])
    sleep(300)
    doAssert server.acceptFailureCount() > 0,
      "accept failure counter did not move under EMFILE"

    # With no new arrivals the failure count must stay near-flat: the
    # backoff retries at 100ms at worst (Linux, where the backlog stays
    # queued); the pre-fix Linux spin retried every pass, thousands per
    # second, pinning a core per reactor.
    let failuresAtStart = server.acceptFailureCount()
    sleep(1200)
    let failuresAfter = server.acceptFailureCount()
    doAssert failuresAfter - failuresAtStart <= 30,
      "accept retried " & $(failuresAfter - failuresAtStart) &
      " times in 1.2s with no arrivals: backoff missing"

    # Free descriptors: the next connection must be served again, through
    # the re-registered listener or the backoff-expiry probe.
    for i in 0 ..< 8:
      clients[i].close()
    clients[7] = posix.socket(AF_UNIX.cint, SOCK_STREAM.cint, 0.cint)
    doAssert clients[7] != osInvalidSocket
    connectClient(clients[7])
    sendAll(
      clients[7], "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
    )
    let recovered = recvUntilClose(clients[7])
    doAssert recovered.contains("HTTP/1.1 200") and recovered.contains("ok"), recovered

    lim.rlim_cur = originalSoft
    doAssert setrlimit(RLIMIT_NOFILE, lim) == 0
    clients[7].close()
    server.close()
    joinThread(serverThread)

  main()
else:
  echo "EMFILE accept backoff is exercised on POSIX targets only; skipping"
