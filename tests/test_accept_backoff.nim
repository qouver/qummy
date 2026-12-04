## SR-06 / AUD-OPS-06: under fd exhaustion the accept path must back off
## instead of spinning a core per reactor, the failure counter must actually
## count, and the server must recover as soon as descriptors free up. The
## test drives real EMFILE by dropping RLIMIT_NOFILE to two descriptors
## above the ones already open: two connections are accepted (consuming
## both), later ones fail. POSIX only.
##
## Platform note: Linux keeps a connection queued across a failed accept
## (and re-reports the listener, which is what spun pre-fix); macOS drops
## it and never re-reports. The backoff handles both — deregister for
## 100ms, then re-register and probe — so the assertions here stick to what
## both kernels guarantee.

import qummy

when defined(posix):
  import ./raw_tcp
  import std/[nativesockets, os, posix]

  const port = Port(8282)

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
    var serverThread: Thread[tuple[server: Server, port: Port]]
    proc serveThread(arg: tuple[server: Server, port: Port]) {.thread.} =
      arg.server.serve(arg.port)
    createThread(serverThread, serveThread, (server, port))
    server.waitUntilReady()

    # Client sockets created before the limit drops: connect() needs no new
    # descriptor, so the client side keeps working while the server's accept
    # is the call that hits EMFILE.
    let ai = getAddrInfo(
      "localhost", port, Domain.AF_INET, SockType.SOCK_STREAM,
      Protocol.IPPROTO_TCP
    )
    var clients: array[9, SocketHandle]
    for client in clients.mitems:
      client = createNativeSocket(
        Domain.AF_INET, SockType.SOCK_STREAM, Protocol.IPPROTO_TCP, false
      )
      doAssert client != osInvalidSocket

    var lim: RLimit
    doAssert getrlimit(RLIMIT_NOFILE, lim) == 0
    let originalSoft = lim.rlim_cur
    lim.rlim_cur = openFdCount() + 2
    doAssert setrlimit(RLIMIT_NOFILE, lim) == 0

    proc connectClient(client: SocketHandle) =
      doAssert client.connect(ai.ai_addr, ai.ai_addrlen.SockLen) == 0,
        osErrorMsg(osLastError())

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
    doAssert recvFor(clients[0], 3000).contains("200")
    sendAll(clients[1], "GET / HTTP/1.1\r\nHost: x\r\n\r\n")
    doAssert recvFor(clients[1], 3000).contains("200")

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
    for i in [0, 1, 2, 3, 4, 5, 6, 7]:
      clients[i].close()
    connectClient(clients[8])
    sendAll(
      clients[8], "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
    )
    let recovered = recvUntilClose(clients[8])
    doAssert recovered.contains("200") and recovered.contains("ok"), recovered

    lim.rlim_cur = originalSoft
    doAssert setrlimit(RLIMIT_NOFILE, lim) == 0
    freeAddrInfo(ai)
    clients[8].close()
    server.close()
    joinThread(serverThread)

  main()
else:
  echo "EMFILE accept backoff is exercised on POSIX targets only; skipping"
