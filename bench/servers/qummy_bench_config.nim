## Env-driven configuration shared by the two Qummy benchmark servers, so one
## binary covers every cell of the matrix.
##   QUMMY_WORKERS     worker pool size (default 100)
##   QUMMY_INLINE      1/true/yes/on runs handlers on the reactor thread
##   QUMMY_IO_THREADS  reactor count (default 1)

import qummy, std/[os, strutils]

proc benchQummyConfig*(): ServerConfig =
  result = defaultServerConfig()
  let workersEnv = getEnv("QUMMY_WORKERS")
  result.workerThreads = if workersEnv.len > 0: parseInt(workersEnv) else: 100
  if result.workerThreads < 1:
    raise newException(ValueError, "QUMMY_WORKERS must be >= 1, got " & $result.workerThreads)
  result.inlineHandler = getEnv("QUMMY_INLINE").toLowerAscii() in ["1", "true", "yes", "on"]
  let ioThreadsEnv = getEnv("QUMMY_IO_THREADS")
  result.ioThreads = if ioThreadsEnv.len > 0: parseInt(ioThreadsEnv) else: 1
  if result.ioThreads < 1:
    raise newException(ValueError, "QUMMY_IO_THREADS must be >= 1, got " & $result.ioThreads)
