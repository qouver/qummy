## A close-on-exec setting that does not take must fail the Unix listener and
## the accepted connection, not leave a socket that children inherit. The
## failure is forced through the injectInheritableFailure seam.

import qummy {.all.}, qummy/private/[listener, reactor {.all.}, server_types]
import std/[atomics, nativesockets, os, selectors, sets]
import ./raw_tcp
when defined(posix):
  import std/posix

proc noop(request: Request) {.gcsafe.} =
  request.respond(200)

when not defined(posix):
  echo "test_cloexec_results: skipped (posix only)"
else:
  block unixListener:
    let path = getTempDir() / "qummy-cloexec-" & $getCurrentProcessId() & ".sock"
    removeFile(path)
    var raised = false
    var listener = osInvalidSocket
    injectInheritableFailure = true
    try:
      listener = createUnixListenerSocket(path, 0o600)
    except QummyError:
      raised = true
    injectInheritableFailure = false
    if listener != osInvalidSocket:
      nativesockets.close(listener)
    removeFile(path)
    doAssert raised, "a failed close-on-exec setting did not fail the Unix listener"
    echo "  Unix listener with a failed close-on-exec setting raises QummyError"

  # On Linux accept4 sets close-on-exec itself, so the reactor only clears it
  # on the other platforms.
  when not defined(linux):
    block acceptedConnection:
      const port = Port(8432)
      var cfg = defaultServerConfig()
      cfg.workerThreads = 1
      cfg.ioThreads = 1
      let server = newServer(noop, config = cfg)
      let ioReactor = server.impl.reactors[0]
      let listener = createListenerSocket("127.0.0.1", port, false)
      let client = openTcpSocket(port) # queued on the listener until accepted
      ioReactor.socket = listener
      ioReactor.selector.registerHandle2(
        listener, {Read}, DataEntry(kind: ServerSocketEntry)
      )
      let savedState = server.impl.lifecycleState.load(moRelaxed)
      server.impl.lifecycleState.store(ssServing.uint8, moRelaxed)
      injectInheritableFailure = true
      ioReactor.acceptPending(1_000_000_000'i64)
      injectInheritableFailure = false
      server.impl.lifecycleState.store(savedState, moRelaxed)

      doAssert ioReactor.clientSockets.len == 0,
        "an accepted socket stayed open after its close-on-exec setting failed"
      # The server closed its end, so the client reads end of stream.
      doAssert recvFor(client, 2000).len == 0
      ioReactor.selector.unregister(listener)
      ioReactor.socket = osInvalidSocket
      nativesockets.close(listener)
      nativesockets.close(client)
      server.close()
      echo "  accepted connection with a failed close-on-exec setting is closed"
  echo "Done"
