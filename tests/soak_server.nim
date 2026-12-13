# Probe server for tests/soak.nim, which builds and runs it. Not a test: it has
# no pass/fail verdict, and `nimble test` only discovers tests/test_*.nim.
#
# Routes:
#   /fast   200 "fast"
#   /big    200 with a 200KB body
#   /file   200 with a 4MB body served by `respondFile` (sendfile), or 404
#           when QSOAK_FILE is unset
#   /slow   sleeps 1s, then 200 "slow"
#   /ws     WebSocket upgrade; on open the handler queues 1000 x 64KB frames,
#           which is the payload a client that never reads has to absorb
#
# Env:
#   QSOAK_ARM_MS  when set, the first /slow request arms close() that many
#                 milliseconds later from the watcher thread. That is the
#                 shutdown-drain probe: the response to /slow is in flight when
#                 close() is called.
#   QSOAK_WORKERS overrides the worker thread count (the accept-cap probe runs
#                 the server under a 48 fd limit, where 80 threads is wasteful).
#   QSOAK_MAX_CONN, QSOAK_MAX_QUEUE
#                 override maxConnections and maxQueuedTasks, so the accept-cap
#                 and task-queue probes can reach the bound from a few hundred
#                 clients instead of a few thousand.
#   QSOAK_NO_TIMEOUTS=1
#                 sets headerTimeout, bodyTimeout and idleTimeout to 0, so a
#                 connection that sends nothing is not swept. The sweep-scale
#                 probe needs that: it holds thousands of idle sockets while it
#                 measures throughput, and the sweep itself is still the code
#                 under measurement.
#   QSOAK_FILE    path served on /file. The chaos and sendfile phases point it
#                 at a generated 4MB file so the sendfile path, not the
#                 in-memory body path, is what those phases churn.
import qummy, qummy/static_files, std/os, std/strutils, std/atomics

var
  server: Server
  armRequested: Atomic[bool]
  watcher: Thread[void]
  # A GC'ed global cannot be read from a gcsafe handler, and the handler needs
  # the path. A fixed char buffer is not GC'd, so it can.
  filePathBuf: array[4096, char]

proc watchForArm() {.thread.} =
  while not armRequested.load(moRelaxed):
    sleep(10)
  # Delays close() so the /slow response is still in flight when it runs.
  sleep(parseInt(getEnv("QSOAK_ARM_MS", "300")))
  server.close()

proc handler(request: Request) {.gcsafe.} =
  if request.headers["Upgrade"].toLowerAscii().contains("websocket"):
    discard request.upgradeToWebSocket()
  elif request.path == "/big":
    request.respond(200, body = repeat('x', 200_000))
  elif request.path == "/file":
    if filePathBuf[0] == '\0':
      request.respond(404)
    else:
      request.respondFile($cast[cstring](unsafeAddr filePathBuf[0]))
  elif request.path == "/slow":
    # The watcher thread performs the close, never the handler.
    armRequested.store(true, moRelaxed)
    sleep(1000) # the in-flight response the shutdown-drain probe closes on
    request.respond(200, body = "slow")
  else:
    request.respond(200, body = "fast")

proc wsHandler(
  websocket: WebSocket,
  event: WebSocketEvent,
  message: Message
) {.gcsafe.} =
  if event == OpenEvent:
    for i in 0 ..< 1000:
      websocket.send(repeat('a', 64 * 1024))

block:
  let configured = getEnv("QSOAK_FILE", "")
  if configured.len >= filePathBuf.len:
    quit("QSOAK_FILE is too long for the probe buffer", 2)
  for i, c in configured:
    filePathBuf[i] = c
let
  workers = parseInt(getEnv("QSOAK_WORKERS", "0"))
  maxConnections = parseInt(getEnv("QSOAK_MAX_CONN", "4096"))
  maxQueuedTasks = parseInt(getEnv("QSOAK_MAX_QUEUE", "4096"))
  # The soak baselines were all recorded single-reactor, and the accept-cap
  # phase runs under a 48-fd rlimit that a per-core reactor default (about
  # 3 fds each for selector and wakeup pipe) would exhaust before the first
  # connection. Pin ioThreads = 1 so the phases keep measuring what they
  # always measured; QSOAK_IO overrides for multi-reactor soak runs.
  ioThreads = parseInt(getEnv("QSOAK_IO", "1"))
  # A held idle socket must not be swept, otherwise the population the sweep
  # scale phase measures against disappears inside its own measurement window.
  noTimeouts = parseInt(getEnv("QSOAK_NO_TIMEOUTS", "0"))
var cfg = defaultServerConfig()
if workers > 0:
  cfg.workerThreads = workers
cfg.ioThreads = ioThreads
cfg.maxConnections = maxConnections
cfg.maxQueuedTasks = maxQueuedTasks
if noTimeouts > 0:
  cfg.headerTimeout = 0.0
  cfg.bodyTimeout = 0.0
  cfg.idleTimeout = 0.0
# Per-refusal 503 lines are DebugLevel, and the default logger drops them
# (BP-003). The accept-cap probe sets QSOAK_DEBUG_LOG=1 to count them.
proc printAllLevels(level: LogLevel, args: varargs[string]) {.gcsafe.} =
  echo $level, ": ", args.join("")

let logHandler = if getEnv("QSOAK_DEBUG_LOG") == "1": printAllLevels else: nil
server = newServer(handler, wsHandler, config = cfg, logHandler = logHandler)
if getEnv("QSOAK_ARM_MS") != "":
  createThread(watcher, watchForArm)
server.serve(Port(parseInt(paramStr(1))), "127.0.0.1")
