## Env-driven configuration shared by the two Qummy benchmark servers, so one
## binary covers every cell of the matrix.
##   QUMMY_WORKERS     worker pool size (default 100)
##   QUMMY_INLINE      1/true/yes/on runs handlers on the reactor thread
##   QUMMY_IO_THREADS  reactor count (default 1)
## `default` for QUMMY_WORKERS or QUMMY_IO_THREADS keeps the library default
## from defaultServerConfig() (bench/run.sh uses it for both).

import qummy, std/[os, strutils]

proc envCount(name: string, fallback, libDefault: int): int =
  let raw = getEnv(name)
  result = if raw.len == 0: fallback
           elif raw == "default": libDefault
           else: parseInt(raw)
  if result < 1:
    raise newException(ValueError, name & " must be >= 1, got " & $result)

proc benchQummyConfig*(): ServerConfig =
  result = defaultServerConfig()
  result.workerThreads = envCount("QUMMY_WORKERS", 100, result.workerThreads)
  result.inlineHandler = getEnv("QUMMY_INLINE").toLowerAscii() in ["1", "true", "yes", "on"]
  result.ioThreads = envCount("QUMMY_IO_THREADS", 1, result.ioThreads)
