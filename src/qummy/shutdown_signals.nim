## SIGTERM/SIGHUP graceful shutdown for `serve` (POSIX only).
##
## `serve` installs handlers for SIGTERM and SIGHUP so `docker stop`,
## `systemctl stop`, and a bare `kill` run the same drain `close()` performs
## instead of terminating the process outright. The handler itself only sets
## an atomic flag — the one operation that is safe in a signal context — and
## a watcher thread performs the actual `close()` call, which is documented
## safe to call concurrently while the server is running. The previously
## installed handlers are restored when `serve` returns. Signals are
## process-wide and the flag stays set, so one SIGTERM closes *every*
## watching server in the process — the right behavior for a supervisor
## stopping the whole process. There is still no config reload — restart
## is the reload story.
##
## On Windows this module is empty: the equivalent (`SetConsoleCtrlHandler`)
## is out of scope for now, and `close()` from application code remains the
## only graceful path there.

when defined(posix) and not defined(nimdoc):
  import ./server_types
  import std/[atomics, os, posix]

  type
    ShutdownSignalWatch* = ptr ShutdownSignalWatchObj
      ## Handle for the SIGTERM/SIGHUP watcher `serve` runs while serving.
    ShutdownSignalWatchObj = object
      server: Server
      closeProc: proc (server: Server) {.raises: [], gcsafe.}
      done: Atomic[bool]
      installed, threadStarted: bool
      oldTerm, oldHup: Sigaction
      thread: Thread[ShutdownSignalWatch]

  var shutdownSignalSeen {.global.}: Atomic[bool]

  proc onShutdownSignal(sig: cint) {.noconv.} =
    # Async-signal-safe by construction: a single atomic store, nothing else.
    shutdownSignalSeen.store(true, moRelaxed)

  proc watchLoop(watch: ShutdownSignalWatch) {.thread.} =
    while not watch.done.load(moAcquire):
      if shutdownSignalSeen.load(moAcquire):
        watch.closeProc(watch.server)
        return
      sleep(25)

  proc installShutdownSignalWatch*(
    server: Server,
    closeProc: proc (server: Server) {.raises: [], gcsafe.}
  ): ShutdownSignalWatch {.raises: [], gcsafe.} =
    ## Installs the SIGTERM/SIGHUP handlers and starts the watcher thread
    ## that turns a signal into `closeProc(server)` — `serve` passes the
    ## public `close()`, so a signal runs the full shutdown drain. Returns
    ## nil when the watcher thread could not start; serving then proceeds
    ## without graceful-signal support, exactly as before.
    shutdownSignalSeen.store(false, moRelease)
    result = cast[ShutdownSignalWatch](
      allocShared0(sizeof(ShutdownSignalWatchObj))
    )
    result.server = server
    result.closeProc = closeProc
    var action: Sigaction
    action.sa_handler = onShutdownSignal
    action.sa_flags = SA_RESTART
    discard sigemptyset(action.sa_mask) # cannot fail on a zeroed Sigaction
    let
      termOk = sigaction(SIGTERM, action, result.oldTerm) == 0
      hupOk = sigaction(SIGHUP, action, result.oldHup) == 0
    result.installed = termOk and hupOk
    if not result.installed:
      # Roll back a partial install; a failed sigaction here is unactionable.
      if termOk:
        discard sigaction(SIGTERM, result.oldTerm, nil) # best-effort rollback
      if hupOk:
        discard sigaction(SIGHUP, result.oldHup, nil) # best-effort rollback
    try:
      createThread(result.thread, watchLoop, result)
      result.threadStarted = true
    except ResourceExhaustedError:
      if result.installed:
        discard sigaction(SIGTERM, result.oldTerm, nil) # unactionable here
        discard sigaction(SIGHUP, result.oldHup, nil) # unactionable here
      deallocShared(result)
      return nil

  proc stopShutdownSignalWatch*(
    watch: var ShutdownSignalWatch
  ) {.raises: [], gcsafe.} =
    ## Stops the watcher thread and restores the previously installed signal
    ## handlers, then nils the handle so a second call is a no-op. `serve`
    ## stops the watch before the server is destroyed (and defers a stop for
    ## the error paths), so the watcher can never call `close()` on a freed
    ## server; a nil watch is a no-op.
    if watch == nil:
      return
    watch.done.store(true, moRelease)
    if watch.threadStarted:
      joinThread(watch.thread)
    if watch.installed:
      discard sigaction(SIGTERM, watch.oldTerm, nil) # restore is best-effort
      discard sigaction(SIGHUP, watch.oldHup, nil) # restore is best-effort
    deallocShared(watch)
    watch = nil

else:
  # Non-POSIX targets (and nimdoc) get inert stubs so `serve`/`serveUnix`
  # can run the same install/stop sequence on every platform.
  import ./server_types

  type
    ShutdownSignalWatch* = ptr ShutdownSignalWatchObj
      ## Inert stand-in for the POSIX watcher; always nil.
    ShutdownSignalWatchObj = object

  proc installShutdownSignalWatch*(
    server: Server,
    closeProc: proc (server: Server) {.raises: [], gcsafe.}
  ): ShutdownSignalWatch {.raises: [], gcsafe.} =
    ## Stub: no signal watch exists on this target. Returns nil.
    nil

  proc stopShutdownSignalWatch*(
    watch: var ShutdownSignalWatch
  ) {.raises: [], gcsafe.} =
    ## Stub: no-op.
    watch = nil
