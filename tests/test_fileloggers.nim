## Tests for `qummy/fileloggers`: normal queued logging, ErrorLevel direct
## flush, `maxQueuedLines` bounding with `droppedLines()` and one-shot stderr
## reporting, write-error one-shot stderr reporting, and multithreaded close.

import qummy/common, qummy/fileloggers
import std/os, std/sequtils, std/strutils
when defined(posix):
  import std/posix

proc tempPath(tag: string): string =
  getTempDir() / ("qummy-filelogger-" & tag & "-" & $getCurrentProcessId() & ".log")

when defined(posix):
  template captureStderr(tag: string, body: untyped): string =
    block:
      let capturePath = tempPath("stderr-" & tag)
      removeFile(capturePath)
      let saved = dup(STDERR_FILENO)
      doAssert saved >= 0, "dup(stderr) failed"
      let fd = open(capturePath.cstring, O_WRONLY or O_CREAT or O_TRUNC, 0o600)
      doAssert fd >= 0, "open capture file failed"
      doAssert dup2(fd, STDERR_FILENO) >= 0, "dup2 failed"
      discard close(fd)
      flushFile(stderr)
      try:
        body
      finally:
        flushFile(stderr)
        discard dup2(saved, STDERR_FILENO)
        discard close(saved)
      let output = readFile(capturePath)
      removeFile(capturePath)
      output

  proc drainPipeProc(readFd: cint) {.thread.} =
    var buf: array[4096, char]
    while true:
      let n = posix.read(readFd, addr buf[0], buf.len)
      if n <= 0:
        break

type
  WorkerArg = object
    logger: FileLogger
    workerId: int
    linesPerWorker: int

proc logWorkerProc(arg: WorkerArg) {.thread.} =
  for i in 0 ..< arg.linesPerWorker:
    case i mod 3
    of 0: arg.logger.debug("w", arg.workerId, "-d-", i)
    of 1: arg.logger.info("w", arg.workerId, "-i-", i)
    else: arg.logger.error("w", arg.workerId, "-e-", i)

# 1. Normal logging and clean close (default maxQueuedLines, filePath overload).
block:
  let path = tempPath("normal")
  removeFile(path)
  let logger = newFileLogger(path)
  logger.debug("dbg ", 1)
  logger.info("inf ", "two")
  logger.log(InfoLevel, "raw-", 3)
  doAssert logger.droppedLines() == 0
  logger.close()
  let contents = readFile(path)
  removeFile(path)
  doAssert contents == "dbg 1\ninf two\nraw-3\n", repr(contents)
  echo "  normal logging + clean close"

# 2. ErrorLevel skips the queue and flushes directly before close().
block:
  let path = tempPath("error-direct")
  removeFile(path)
  let logger = newFileLogger(path)
  logger.error("urgent ", 42)
  let immediate = readFile(path)
  doAssert immediate == "urgent 42\n", repr(immediate)
  logger.close()
  removeFile(path)
  echo "  ErrorLevel direct flush"

# 3. maxQueuedLines <= 0 disables queue bounding.
block:
  for limit in [0, -1]:
    let path = tempPath("unbounded-" & $limit)
    removeFile(path)
    let logger = newFileLogger(path, maxQueuedLines = limit)
    for i in 0 ..< 50:
      logger.info("line-", i)
    doAssert logger.droppedLines() == 0
    logger.close()
    let lines = readFile(path).splitLines().filterIt(it.len > 0)
    removeFile(path)
    doAssert lines.len == 50, $lines.len
  echo "  maxQueuedLines <= 0 disables bounding"

# 4. maxQueuedLines bounds queue, increments droppedLines(), warns once on stderr.
when defined(posix):
  block:
    var fds: array[2, cint]
    doAssert pipe(fds) == 0, "pipe() failed"

    # Fill the kernel pipe buffer so writerProc blocks on its first flush.
    let origFlags = fcntl(fds[1], F_GETFL, 0)
    doAssert origFlags >= 0
    doAssert fcntl(fds[1], F_SETFL, origFlags or O_NONBLOCK) == 0
    var fillBuf: array[4096, char]
    for i in 0 ..< fillBuf.len:
      fillBuf[i] = 'x'
    while true:
      let n = posix.write(fds[1], addr fillBuf[0], fillBuf.len)
      if n <= 0:
        break
    doAssert fcntl(fds[1], F_SETFL, origFlags) == 0

    var writeFile: File
    doAssert open(writeFile, FileHandle(fds[1]), fmWrite)

    var droppedCount = 0
    let stderrOut = captureStderr("drop"):
      let logger = newFileLogger(writeFile, maxQueuedLines = 4)
      for i in 0 ..< 40:
        logger.info("queued-", i)
      droppedCount = logger.droppedLines()
      var drainThread: Thread[cint]
      createThread(drainThread, drainPipeProc, fds[0])
      logger.close()
      joinThread(drainThread)
      discard close(fds[0])

    doAssert droppedCount >= 30, "expected >= 30 drops, got " & $droppedCount
    let errLines = stderrOut.splitLines().filterIt(it.len > 0)
    doAssert errLines.len == 1,
      "expected 1 drop warning on stderr, got " & $errLines.len & ":\n" & stderrOut
    doAssert "maxQueuedLines" in errLines[0], errLines[0]
    echo "  maxQueuedLines bounding + droppedLines() + one-shot stderr warning"

# 5. Write errors report once on stderr (both ErrorLevel and writerProc paths).
when defined(posix):
  block:
    let path = tempPath("readonly")
    writeFile(path, "")

    # ErrorLevel first, then writerProc: still only one stderr warning total.
    let errOut1 = captureStderr("write-err-direct"):
      let roFile = open(path, fmRead)
      let logger = newFileLogger(roFile)
      logger.error("direct-fail-1")
      logger.error("direct-fail-2")
      logger.info("bg-fail-after-direct")
      logger.close()
    let lines1 = errOut1.splitLines().filterIt(it.len > 0)
    doAssert lines1.len == 1,
      "expected 1 write-error line, got " & $lines1.len & ":\n" & errOut1
    doAssert "IOError" in lines1[0], lines1[0]

    # writerProc only: reports once across multiple failed writes.
    let errOut2 = captureStderr("write-err-bg"):
      let roFile = open(path, fmRead)
      let logger = newFileLogger(roFile)
      logger.info("bg-fail-1")
      logger.info("bg-fail-2")
      logger.close()
    let lines2 = errOut2.splitLines().filterIt(it.len > 0)
    doAssert lines2.len == 1,
      "expected 1 write-error line from writerProc, got " & $lines2.len & ":\n" & errOut2
    doAssert "IOError" in lines2[0], lines2[0]

    removeFile(path)
    echo "  write-error one-shot stderr warning (ErrorLevel + writerProc)"

# 6. Concurrent multithreaded logging + clean close (exercises locks/atomics under TSan).
block:
  let path = tempPath("concurrent")
  removeFile(path)
  let logger = newFileLogger(path)
  const
    numWorkers = 4
    linesPerWorker = 100
  var workers: array[numWorkers, Thread[WorkerArg]]
  for i in 0 ..< numWorkers:
    createThread(
      workers[i],
      logWorkerProc,
      WorkerArg(logger: logger, workerId: i, linesPerWorker: linesPerWorker)
    )
  joinThreads(workers)
  doAssert logger.droppedLines() == 0
  logger.close()
  let lines = readFile(path).splitLines().filterIt(it.len > 0)
  removeFile(path)
  doAssert lines.len == numWorkers * linesPerWorker, $lines.len
  echo "  concurrent multithreaded logging + clean close"

echo "Done"
