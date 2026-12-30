## A listener that cannot be re-registered after accept backoff is logged at
## ErrorLevel and counted as an accept failure. The default logger drops
## DebugLevel, so a DebugLevel line leaves no sign that the server stopped
## accepting connections.

import qummy {.all.}, qummy/private/[listener, reactor {.all.}, server_types]
import std/[atomics, nativesockets, strutils]

proc noop(request: Request) {.gcsafe.} =
  request.respond(200)

var logLines: seq[tuple[level: LogLevel, text: string]]

proc captureLog(level: LogLevel, args: varargs[string]) {.gcsafe.} =
  var line = ""
  for a in args:
    line.add a
  {.cast(gcsafe).}:
    logLines.add (level, line)

var cfg = defaultServerConfig()
cfg.workerThreads = 1
let server = newServer(noop, config = cfg, logHandler = captureLog)
let ioReactor = server.impl.reactors[0]

# A real socket for the listener slot; the seam fails the registration before
# the selector sees it, so the socket is only closed afterwards.
let listenerSocket = createNativeSocket()
let savedState = server.impl.lifecycleState.load(moRelaxed)
ioReactor.socket = listenerSocket
ioReactor.acceptRetryAt = 1
server.impl.lifecycleState.store(ssServing.uint8, moRelaxed)

injectListenerRegisterFailure = true
ioReactor.retryAccept(2)
injectListenerRegisterFailure = false

server.impl.lifecycleState.store(savedState, moRelaxed)
ioReactor.socket = osInvalidSocket
nativesockets.close(listenerSocket)

var found = false
for (level, text) in logLines:
  if text.contains("re-registering the listener"):
    found = true
    doAssert level == ErrorLevel,
      "listener re-registration failure logged at " & $level
doAssert found, "no log line for the failed listener re-registration"
doAssert server.impl.acceptFailures.load(moRelaxed) == 1,
  "the failed re-registration was not counted as an accept failure"
server.close()
echo "  listener re-registration failure logged at ErrorLevel"
echo "Done"
