## SIGTERM/SIGHUP graceful shutdown for `serve` (POSIX only).
##
## `serve` installs handlers for SIGTERM and SIGHUP so `docker stop`,
## `systemctl stop`, and a bare `kill` run the same drain `close()` performs
## instead of terminating the process outright. The handler sets an atomic
## flag (the one operation safe in a signal context), and a watcher thread
## calls `close()`, which is safe to call concurrently while the server
## runs. The last `serve` to return restores the previous handlers. Signals
## are process-wide and the flag stays set while any watch is active, so one
## SIGTERM closes every watching server in the process, matching a
## supervisor stopping the whole process.
## There is no config reload; restart the process to reload configuration.
##
## On Windows this module is empty: the equivalent (`SetConsoleCtrlHandler`)
## is out of scope for now, and `close()` from application code remains the
## only graceful path there.

when defined(posix) and not defined(nimdoc):
  import ./common, ./server_types
  import std/[atomics, locks, os, posix]

  type
    ShutdownSignalWatch* = ptr ShutdownSignalWatchObj
      ## Handle for the SIGTERM/SIGHUP watcher `serve` runs while serving.
    ShutdownSignalWatchObj = object
      server: Server
      closeProc: proc (server: Server) {.nimcall, raises: [], gcsafe.}
        ## nimcall: no closure env, so `deallocShared` needs no `=destroy`.
      done: Atomic[bool]
      thread: Thread[ShutdownSignalWatch]

  var
    shutdownSignalSeen {.global.}: Atomic[bool]
    forceWatchInstallFailure {.global.}: bool
      ## Test hook: makes the next install fail without touching any signal.
    watchLock: Lock
    activeWatches {.guard: watchLock.}: int
      ## Concurrent `serve` calls share one install: the first saves the
      ## previous handlers, the last restores them (out-of-order restores
      ## would leave SIG_DFL under a live server).
    savedTerm {.guard: watchLock.}, savedHup {.guard: watchLock.}: Sigaction
  initLock(watchLock)

  proc onShutdownSignal(sig: cint) {.noconv.} =
    # Async-signal-safe: performs one atomic store.
    shutdownSignalSeen.store(true, moRelaxed)

  proc watchLoop(watch: ShutdownSignalWatch) {.thread.} =
    while not watch.done.load(moAcquire):
      if shutdownSignalSeen.load(moAcquire):
        watch.closeProc(watch.server)
        return
      sleep(25)

  proc acquireHandlers(): bool {.raises: [], gcsafe.} =
    ## Counts one more watch; the first installs the handlers and saves the
    ## previous ones. The flag is cleared only then, so a signal pending for
    ## an already running watch is never lost.
    withLock watchLock:
      if activeWatches == 0:
        shutdownSignalSeen.store(false, moRelease)
        var action: Sigaction
        action.sa_handler = onShutdownSignal
        action.sa_flags = SA_RESTART
        discard sigemptyset(action.sa_mask) # cannot fail on a zeroed Sigaction
        let
          termOk = sigaction(SIGTERM, action, savedTerm) == 0
          hupOk = sigaction(SIGHUP, action, savedHup) == 0
        if not (termOk and hupOk):
          # Roll back a partial install; a failed sigaction is unactionable.
          if termOk:
            discard sigaction(SIGTERM, savedTerm, nil) # best-effort rollback
          if hupOk:
            discard sigaction(SIGHUP, savedHup, nil) # best-effort rollback
          return false
      inc activeWatches
      result = true

  proc releaseHandlers() {.raises: [], gcsafe.} =
    ## Drops one watch; the last restores the handlers the first one saved.
    withLock watchLock:
      dec activeWatches
      if activeWatches == 0:
        discard sigaction(SIGTERM, savedTerm, nil) # restore is best-effort
        discard sigaction(SIGHUP, savedHup, nil) # restore is best-effort

  const watchStartFailed =
    "Signal handling is not installed: SIGTERM will not drain"

  proc installShutdownSignalWatch*(
    server: Server,
    closeProc: proc (server: Server) {.nimcall, raises: [], gcsafe.}
  ): ShutdownSignalWatch {.raises: [], gcsafe.} =
    ## Installs the SIGTERM/SIGHUP handlers and starts the watcher thread
    ## that turns a signal into `closeProc(server)`. `serve` passes the public
    ## `close()`, so a signal runs the full shutdown drain. Returns nil if
    ## signal installation or watcher thread startup fails, after one error
    ## log line; serving then proceeds without signal handling.
    if forceWatchInstallFailure or not acquireHandlers():
      server.log(ErrorLevel, watchStartFailed)
      return nil
    result = cast[ShutdownSignalWatch](
      allocShared0(sizeof(ShutdownSignalWatchObj))
    )
    result.server = server
    result.closeProc = closeProc
    try:
      createThread(result.thread, watchLoop, result)
    except ResourceExhaustedError:
      releaseHandlers()
      deallocShared(result)
      server.log(ErrorLevel, watchStartFailed)
      return nil

  proc stopShutdownSignalWatch*(
    watch: var ShutdownSignalWatch
  ) {.raises: [], gcsafe.} =
    ## Stops the watcher thread, restores the previous signal handlers once
    ## no other watch is active, then nils the handle so a second call is a
    ## no-op. `serve` stops the watch before the server is destroyed (and
    ## defers a stop for the error paths), so the watcher can never call
    ## `close()` on a freed server; a nil watch is a no-op.
    if watch == nil:
      return
    watch.done.store(true, moRelease)
    joinThread(watch.thread)
    releaseHandlers()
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
    closeProc: proc (server: Server) {.nimcall, raises: [], gcsafe.}
  ): ShutdownSignalWatch {.raises: [], gcsafe.} =
    ## Stub: no signal watch exists on this target. Returns nil.
    nil

  proc stopShutdownSignalWatch*(
    watch: var ShutdownSignalWatch
  ) {.raises: [], gcsafe.} =
    ## Stub: no-op.
    watch = nil
