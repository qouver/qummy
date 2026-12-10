## `serveUnix` installs the same SIGTERM/SIGHUP watch as `serve`,
## so a unix-socket deployment under a supervisor gets the graceful drain
## `docker stop` was the motivation for. One SIGTERM must run the drain and
## let `serveUnix` return; the owned socket file is removed on the way out.

import qummy, std/os

when defined(posix):
  import std/[posix, os]
  from std/posix import kill, getpid

  let socketPath = "/tmp/qummy_test_unix_sigterm_" & $getCurrentProcessId() & ".sock"

  proc handler(request: Request) {.gcsafe.} =
    request.respond(200, body = "ok")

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

    # The default disposition would kill this test binary outright, so
    # reaching the line after serveUnix returning is itself the proof.
    doAssert kill(getpid(), SIGTERM) == 0
    joinThread(serverThread)
    doAssert not fileExists(socketPath),
      "owned socket file left behind after the signal-driven drain"

  main()
else:
  echo "serveUnix and its signal watch are POSIX-only; skipping"
