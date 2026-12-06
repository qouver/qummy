## Tests for `qummy/fileloggers`: normal queued logging, ErrorLevel direct
## flush, `maxQueuedLines` bounding with `droppedLines()` and one-shot stderr
## reporting, write-error one-shot stderr reporting, and multithreaded close.

import qummy/common, qummy/fileloggers, qummy/log_escape
import std/[json, os, osproc, sequtils, strutils, unicode]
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
    DrainCaptureArg = object
      readFd: cint
      sawDuringClose: ptr bool

  proc drainPipeCheckProc(arg: DrainCaptureArg) {.thread.} =
    var
      buf: array[4096, char]
      tail = ""
    while true:
      let n = posix.read(arg.readFd, addr buf[0], buf.len)
      if n <= 0:
        break
      var chunk = newString(n)
      copyMem(addr chunk[0], addr buf[0], n)
      let combined = tail & chunk
      if "during-close" in combined:
        arg.sawDuringClose[] = true
      if combined.len > 32:
        tail = combined[^32 .. ^1]
      else:
        tail = combined

  proc closeLoggerProc(logger: FileLogger) {.thread.} =
    logger.close()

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

when defined(posix):
  proc queuedOnlyWorkerProc(arg: WorkerArg) {.thread.} =
    for i in 0 ..< arg.linesPerWorker:
      if (i and 1) == 0:
        arg.logger.info("during-close-w", arg.workerId, "-", i)
      else:
        arg.logger.debug("during-close-w", arg.workerId, "-", i)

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

# 7. JSON log format enforces RFC 3629 UTF-8 (overlong, surrogates, > U+10FFFF).
block:
  let path = tempPath("json-utf8")
  removeFile(path)
  let logger = newFileLogger(path, format = lfJson)
  let cases = [
    ("overlong-2", "a\xC0\x80b", "a\uFFFD\uFFFDb"),
    ("overlong-3", "a\xE0\x80\x80b", "a\uFFFD\uFFFD\uFFFDb"),
    ("overlong-4", "a\xF0\x80\x80\x80b", "a\uFFFD\uFFFD\uFFFD\uFFFDb"),
    ("surrogate-lo", "a\xED\xA0\x80b", "a\uFFFD\uFFFD\uFFFDb"),
    ("surrogate-hi", "a\xED\xBF\xBFb", "a\uFFFD\uFFFD\uFFFDb"),
    ("above-max-f4", "a\xF4\x90\x80\x80b", "a\uFFFD\uFFFD\uFFFD\uFFFDb"),
    ("above-max-f5", "a\xF5\x80\x80\x80b", "a\uFFFD\uFFFD\uFFFD\uFFFDb"),
    ("valid-utf8", "caf\xC3\xA9 \xE2\x82\xAC \xF0\x9F\x98\x80",
      "caf\xC3\xA9 \xE2\x82\xAC \xF0\x9F\x98\x80"),
  ]
  for (_, payload, _) in cases:
    logger.info(payload)
  logger.close()

  let raw = readFile(path)
  doAssert validateUtf8(raw) == -1, "JSON log output must be strictly valid UTF-8"
  let lines = raw.splitLines().filterIt(it.len > 0)
  doAssert lines.len == cases.len, $lines.len
  for i, (label, _, expected) in cases:
    let obj = parseJson(lines[i])
    doAssert obj["msg"].getStr() == expected,
      label & ": got " & repr(obj["msg"].getStr())

  # Also verify every line with strict Python UTF-8 + json.loads.
  let py = findExe("python3")
  if py.len > 0:
    let script =
      "import json, sys; " &
      "lines = open(sys.argv[1], 'r', encoding='utf-8', errors='strict').read().splitlines(); " &
      "objs = [json.loads(l) for l in lines]; " &
      "assert len(objs) == " & $cases.len
    let (output, code) = execCmdEx(
      quoteShell(py) & " -c " & quoteShell(script) & " " & quoteShell(path)
    )
    doAssert code == 0, "strict python json.loads failed: " & output
  removeFile(path)
  echo "  JSON RFC 3629 UTF-8 validation (overlong, surrogates, > U+10FFFF)"

# 7b. JSON mode escapes C1 controls and DEL as \u00XX (SEC03-1): a terminal
# tailing the log must never see them raw; valid UTF-8 >= U+00A0 passes.
block:
  let path = tempPath("json-c1-del")
  removeFile(path)
  let logger = newFileLogger(path, format = lfJson)
  logger.info("csi\xC2\x9B31m osc\xC2\x9D0;t\xC2\x87 del\x7F end caf\xC3\xA9")
  logger.close()
  let raw = readFile(path)
  removeFile(path)
  doAssert "\\u009b" in raw, repr(raw)
  doAssert "\\u009d" in raw, repr(raw)
  doAssert "\\u0087" in raw, repr(raw)
  doAssert "\\u007f" in raw, repr(raw)
  doAssert "caf\xC3\xA9" in raw, repr(raw)
  for b in raw:
    doAssert b.uint8 < 0x80 or b.uint8 > 0x9F, repr(raw)
  let obj = parseJson(raw.splitLines()[0])
  doAssert obj["msg"].getStr() ==
    "csi\u{009B}31m osc\u{009D}0;t\u{0087} del\u{007F} end caf\u{00E9}",
    repr(obj["msg"].getStr())
  echo "  JSON C1/DEL escaped as \\u00XX"

# 7c. The shared escaper leaf (qummy/log_escape) pins the byte-level contract
# once for both log producers : the JSON escaper emits the canonical
# \u00XX form for every C0 control (no \n-style short escapes), \" and \\,
# \u007f for DEL, \u00XX for C1, U+FFFD per invalid byte, and passes valid
# UTF-8 >= U+00A0 through; the text escaper keeps its \xNN form.
block:
  doAssert log_escape.jsonEscape("plain ascii") == "plain ascii"
  doAssert log_escape.jsonEscape("quote\"back\\slash") ==
    "quote\\\"back\\\\slash"
  doAssert log_escape.jsonEscape("\b\f\n\r\t") ==
    "\\u0008\\u000c\\u000a\\u000d\\u0009"
  doAssert log_escape.jsonEscape("\x00\x1f") == "\\u0000\\u001f"
  doAssert log_escape.jsonEscape("del\x7fhere") == "del\\u007fhere"
  doAssert log_escape.jsonEscape("csi\xC2\x9B osc\xC2\x9D st\xC2\x9C") ==
    "csi\\u009b osc\\u009d st\\u009c"
  doAssert log_escape.jsonEscape("bad\xFFbyte") == "bad\\ufffdbyte"
  doAssert log_escape.jsonEscape("overlong\xC0\xAF") == "overlong\\ufffd\\ufffd"
  doAssert log_escape.jsonEscape("surrogate\xED\xA0\x80") ==
    "surrogate\\ufffd\\ufffd\\ufffd"
  doAssert log_escape.jsonEscape("caf\xC3\xA9 \xF0\x9F\x98\x80") ==
    "caf\xC3\xA9 \xF0\x9F\x98\x80"
  doAssert escapeControlChars("tab\there") == "tab\\x09here"
  doAssert escapeControlChars("del\x7fhere") == "del\\x7fhere"
  doAssert escapeControlChars("csi\xC2\x9B31m") == "csi\\xc2\\x9b31m"
  doAssert escapeControlChars("bad\xFFbyte") == "bad\\xffbyte"
  doAssert escapeControlChars("caf\xC3\xA9") == "caf\xC3\xA9"
  echo "  shared log_escape byte-level contract"

# 8. nil FileLogger close/log/droppedLines safety and var FileLogger double-close.
block:
  FileLogger(nil).close()
  FileLogger(nil).info("noop-info")
  FileLogger(nil).error("noop-error")
  doAssert FileLogger(nil).droppedLines() == 0

  let path = tempPath("double-close")
  removeFile(path)
  var logger = newFileLogger(path)
  logger.info("before-close")
  logger.close()
  doAssert logger == nil
  logger.close()
  logger.info("after-close")
  doAssert readFile(path) == "before-close\n"
  removeFile(path)
  echo "  nil FileLogger safety + var FileLogger double-close"

# 9. newFileLogger(File(nil)) raises IOError instead of crashing.
block:
  var raised = false
  try:
    discard newFileLogger(File(nil))
  except IOError:
    raised = true
  doAssert raised, "newFileLogger(File(nil)) must raise IOError"
  echo "  newFileLogger(File(nil)) raises IOError"

# 10. Concurrent error() + info() + close() shutdown stress under TSan.
block:
  for round in 0 ..< 15:
    let path = tempPath("shutdown-stress-" & $round)
    removeFile(path)
    var logger = newFileLogger(path)
    var workers: array[4, Thread[WorkerArg]]
    for i in 0 ..< workers.len:
      createThread(
        workers[i],
        logWorkerProc,
        WorkerArg(logger: logger, workerId: i, linesPerWorker: 60)
      )
    for i in 0 ..< workers.len:
      joinThread(workers[i])
    logger.close()
    let lines = readFile(path).splitLines().filterIt(it.len > 0)
    removeFile(path)
    doAssert lines.len == 240, "round " & $round & ": got " & $lines.len
  echo "  concurrent error() + info() + close() stress (15 rounds)"

# 11. Queued log() calls arriving while close() is draining are dropped cleanly.
when defined(posix):
  block:
    var fds: array[2, cint]
    doAssert pipe(fds) == 0, "pipe() failed"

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

    let logger = newFileLogger(writeFile, maxQueuedLines = 64)
    # Trigger writerThread to block on the full pipe write.
    logger.info("initial-blocked")
    sleep(20)

    var closeThread: Thread[FileLogger]
    createThread(closeThread, closeLoggerProc, logger)
    sleep(20)

    # While close() is waiting in joinThread(writerThread) with destroyCalled = true,
    # concurrent info()/debug() calls must return cleanly without enqueueing.
    var workers: array[4, Thread[WorkerArg]]
    for i in 0 ..< workers.len:
      createThread(
        workers[i],
        queuedOnlyWorkerProc,
        WorkerArg(logger: logger, workerId: i, linesPerWorker: 40)
      )
    for i in 0 ..< workers.len:
      joinThread(workers[i])

    var sawDuringClose = false
    var drainThread: Thread[DrainCaptureArg]
    createThread(
      drainThread,
      drainPipeCheckProc,
      DrainCaptureArg(readFd: fds[0], sawDuringClose: addr sawDuringClose)
    )
    joinThread(closeThread)
    joinThread(drainThread)
    discard close(fds[0])
    doAssert not sawDuringClose, "info()/debug() after destroyCalled must not enqueue"
    echo "  queued log() ignored cleanly during close() drain"

# 12. FileLogger.logHandler plugs directly into newServer with optional level filter.
block:
  let path = tempPath("log-handler")
  removeFile(path)
  var logger = newFileLogger(path)
  let
    allHandler: LogHandler = logger.logHandler()
    infoOnly: LogHandler = logger.logHandler(InfoLevel)
  allHandler(DebugLevel, "debug-all")
  infoOnly(DebugLevel, "debug-filtered")
  infoOnly(InfoLevel, "info-", "kept")
  infoOnly(ErrorLevel, "error-kept")
  logger.close()
  let contents = readFile(path)
  removeFile(path)
  doAssert "debug-all\n" in contents, contents
  doAssert "debug-filtered" notin contents, contents
  doAssert "info-kept\n" in contents, contents
  doAssert "error-kept\n" in contents, contents
  echo "  FileLogger.logHandler() + level filter"

echo "Done"
