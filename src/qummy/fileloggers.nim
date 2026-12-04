import common, std/[atomics, deques, locks, times]

## Since Qummy is a multithreaded server, we need an easy way to handle incoming
## logs from many threads.
##
## FileLogger queues incoming logs from any number of threads, then an internal
## writer thread appends them to a file.
##
## Error logs skip the queue and are flushed directly by the calling thread.

type
  LogFormat* = enum
    lfText
      ## The line the caller wrote, with a newline appended.
    lfJson
      ## One RFC 8259 object per line: `{"ts":...,"level":...,"msg":...}`.
      ## `msg` is always a JSON *string*, so pairing `lfJson` with
      ## `accessLogMiddleware(format = alfJson)` double-encodes: the access
      ## log's message is already a JSON object, and every downstream parser
      ## must decode it twice. The working pairing is `lfText` here with
      ## `alfJson` there; use `lfJson` for plain-text log messages.

  FileLoggerObj = object
    format: LogFormat
    file: File
    queueLock, writeLock: Lock
    cond: Cond
    destroyCalled: bool
    threadStarted: bool
    maxQueuedLines: int
    droppedLines: Atomic[int]
    dropWarningReported: Atomic[bool]
    writeErrorReported: Atomic[bool]
    writerThread: Thread[FileLogger]
    queue: Deque[string]

  FileLogger* = ptr FileLoggerObj
    ## FileLogger is a thread-safe log writer that appends lines to a file.

proc reportWriteErrorMsg(e: ref Exception) {.raises: [], gcsafe.} =
  try:
    stderr.writeLine(
      "Qummy: FileLogger write failed (" & $e.name & ": " & e.msg &
      "); further write errors are not reported"
    )
  except Exception:
    discard # stderr itself is gone; there is nowhere left to report to

proc reportWriteError(
  logger: FileLogger,
  e: ref Exception
) {.raises: [], gcsafe.} =
  if not logger.writeErrorReported.exchange(true):
    reportWriteErrorMsg(e)

proc jsonEscape(text: string): string {.raises: [], gcsafe.} =
  ## Escapes one string for an RFC 8259 object. A byte that is not valid UTF-8
  ## becomes U+FFFD: a log line is written straight to a file, and one bad byte
  ## from a client must not turn every following line into invalid JSON.
  ## DEL and C1 controls (U+0080..U+009F) become `\u00XX` so a terminal
  ## tailing the log never executes them. The UTF-8 validation and the C1/DEL
  ## handling mirror `middlewares.nim`'s escapers on purpose: this module is a
  ## dependency leaf (common + std only), so sharing the helper would drag the
  ## middleware stack into every FileLogger user.
  result = newStringOfCap(text.len + 8)
  const hex = "0123456789abcdef"
  var i = 0
  while i < text.len:
    let c = text[i]
    case c
    of '"': result.add "\\\""
    of '\\': result.add "\\\\"
    of '\b': result.add "\\b"
    of '\f': result.add "\\f"
    of '\n': result.add "\\n"
    of '\r': result.add "\\r"
    of '\t': result.add "\\t"
    else:
      let b = c.uint8
      if b < 0x20:
        result.add "\\u00"
        result.add hex[b shr 4]
        result.add hex[b and 0x0F]
      elif b == 0x7F:
        result.add "\\u007f"
      elif b < 0x80:
        result.add c
      else:
        # RFC 3629 UTF-8 validation: reject overlong forms, UTF-16 surrogates,
        # and code points above U+10FFFF.
        var
          need = 0
          valid = false
        if b >= 0xC2'u8 and b <= 0xDF'u8:
          need = 1
          valid = i + 1 < text.len and
            (text[i + 1].uint8 and 0xC0'u8) == 0x80'u8
        elif b >= 0xE0'u8 and b <= 0xEF'u8:
          need = 2
          if i + 2 < text.len:
            let
              b1 = text[i + 1].uint8
              b2 = text[i + 2].uint8
              lo = if b == 0xE0'u8: 0xA0'u8 else: 0x80'u8
              hi = if b == 0xED'u8: 0x9F'u8 else: 0xBF'u8
            valid = b1 >= lo and b1 <= hi and (b2 and 0xC0'u8) == 0x80'u8
        elif b >= 0xF0'u8 and b <= 0xF4'u8:
          need = 3
          if i + 3 < text.len:
            let
              b1 = text[i + 1].uint8
              b2 = text[i + 2].uint8
              b3 = text[i + 3].uint8
              lo = if b == 0xF0'u8: 0x90'u8 else: 0x80'u8
              hi = if b == 0xF4'u8: 0x8F'u8 else: 0xBF'u8
            valid = b1 >= lo and b1 <= hi and
              (b2 and 0xC0'u8) == 0x80'u8 and
              (b3 and 0xC0'u8) == 0x80'u8
        if valid:
          if need == 1:
            # Only a 2-byte sequence can encode U+0080..U+009F (C1).
            let cp = (uint32(b and 0x1F) shl 6) or
              uint32(text[i + 1].uint8 and 0x3F)
            if cp >= 0x80'u32 and cp <= 0x9F'u32:
              result.add "\\u00"
              result.add hex[cp shr 4]
              result.add hex[cp and 0x0F]
              i += need + 1
              continue
          result.add text[i .. i + need]
          i += need + 1
          continue
        result.add "\\ufffd"
    inc i

proc formatLine(logger: FileLogger, level: LogLevel, message: string): string =
  ## The bytes a queued line becomes. Text mode appends a newline; JSON mode
  ## emits one object with a fixed key order.
  case logger.format
  of lfText:
    result = message & "\n"
  of lfJson:
    let levelName =
      case level
      of DebugLevel: "debug"
      of InfoLevel: "info"
      of ErrorLevel: "error"
    result = "{\"ts\":\"" & $getTime().toUnix & "\",\"level\":\"" &
      levelName & "\",\"msg\":\"" & jsonEscape(message) & "\"}\n"

proc droppedLines*(logger: FileLogger): int {.raises: [], gcsafe.} =
  ## Number of non-error log lines dropped because the queue reached
  ## `maxQueuedLines`.
  if logger == nil:
    return 0
  logger.droppedLines.load(moRelaxed)

proc log*(
  logger: FileLogger,
  level: LogLevel,
  args: varargs[string, `$`]
) {.raises: [], gcsafe.} =
  ## Adds a log entry to the queue. Log entries are taken from the queue
  ## and written to the file by an internal thread.
  ## Error logs skip the queue and are flushed directly by the calling thread.
  if logger == nil:
    return
  var lineLen = 1
  for arg in args:
    lineLen += arg.len
  var message = newStringOfCap(lineLen)
  for arg in args:
    message.add(arg)
  var line = logger.formatLine(level, message)
  if level == ErrorLevel:
    var
      writeErr: ref Exception = nil
      reportErr = false
    withLock logger.writeLock:
      if logger.file == nil:
        return
      try:
        write(logger.file, line)
        flushFile(logger.file)
      except Exception as e:
        writeErr = e
        reportErr = not logger.writeErrorReported.exchange(true)
    if reportErr and writeErr != nil:
      reportWriteErrorMsg(writeErr)
  else:
    var
      warnDrop = false
      maxLines = 0
    withLock logger.queueLock:
      if logger.destroyCalled:
        return
      if logger.maxQueuedLines > 0 and logger.queue.len >= logger.maxQueuedLines:
        discard logger.droppedLines.fetchAdd(1, moRelaxed)
        warnDrop = not logger.dropWarningReported.exchange(true)
        maxLines = logger.maxQueuedLines
      else:
        let queueWasEmpty = logger.queue.len == 0
        logger.queue.addLast(move line)
        if queueWasEmpty:
          signal(logger.cond)
    if warnDrop:
      try:
        stderr.writeLine(
          "Qummy: FileLogger queue reached maxQueuedLines (" &
          $maxLines &
          "), dropping log lines; further drops are not reported"
        )
      except Exception:
        discard # stderr itself is gone; there is nowhere left to report to

proc debug*(
  logger: FileLogger,
  args: varargs[string, `$`]
) {.raises: [], inline, gcsafe.} =
  ## Adds a debug log entry to the queue. Log entries are taken from the queue
  ## and written to the file by an internal thread.
  logger.log(DebugLevel, args)

proc info*(
  logger: FileLogger,
  args: varargs[string, `$`]
) {.raises: [], inline, gcsafe.} =
  ## Adds an info log entry to the queue. Log entries are taken from the queue
  ## and written to the file by an internal thread.
  logger.log(InfoLevel, args)

proc error*(
  logger: FileLogger,
  args: varargs[string, `$`]
) {.raises: [], inline, gcsafe.} =
  ## Error logs skip the queue and are flushed directly by the calling thread.
  logger.log(ErrorLevel, args)

proc destroy(logger: FileLogger, closeFile = true) {.raises: [], gcsafe.} =
  if logger == nil:
    return
  if logger.threadStarted:
    withLock logger.queueLock:
      logger.destroyCalled = true
      signal(logger.cond)
    joinThread(logger.writerThread)
  withLock logger.writeLock:
    if closeFile and logger.file != nil:
      close(logger.file)
    logger.file = nil
  deinitLock(logger.queueLock)
  deinitLock(logger.writeLock)
  deinitCond(logger.cond)
  {.gcsafe.}:
    # Nim 2.2.6 cannot prove synthesized `=destroy` on a `ptr` object is gcsafe.
    `=destroy`(logger[])
  deallocShared(logger)

proc close*(logger: FileLogger) {.raises: [], gcsafe.} =
  ## Cleanly stops and deallocates the logger.
  ## Queued log lines will be written before this returns.
  logger.destroy()

proc close*(logger: var FileLogger) {.raises: [], gcsafe.} =
  ## Cleanly stops and deallocates the logger, then sets `logger = nil` so
  ## repeated `close()` calls on the same variable are safe no-ops.
  if logger != nil:
    logger.destroy()
    logger = nil

proc writerProc(logger: FileLogger) {.raises: [].} =
  var
    logLines: seq[string]
    exitLoop: bool
  while true:
    acquire(logger.queueLock)

    while logger.queue.len == 0 and not logger.destroyCalled:
      wait(logger.cond, logger.queueLock)

    exitLoop = logger.destroyCalled

    while logger.queue.len > 0:
      logLines.add(logger.queue.popFirst)

    release(logger.queueLock)

    if logLines.len > 0:
      try:
        withLock logger.writeLock:
          if logger.file != nil:
            for line in logLines:
              write(logger.file, line)
            flushFile(logger.file)
      except Exception as e:
        logger.reportWriteError(e)
      logLines.setLen(0)

    if exitLoop:
      return

proc newFileLogger*(
  file: File,
  maxQueuedLines = 65536,
  format = lfText
): FileLogger {.raises: [IOError, ResourceExhaustedError].} =
  ## Creates a logger writing to an already open `file`. `format = lfJson`
  ## emits one RFC 8259 object per line instead of the plain text.
  if file == nil:
    raise newException(IOError, "FileLogger requires a non-nil File")
  result = cast[FileLogger](allocShared0(sizeof(FileLoggerObj)))
  result.file = file
  result.maxQueuedLines = maxQueuedLines
  result.format = format
  initLock(result.queueLock)
  initLock(result.writeLock)
  initCond(result.cond)
  try:
    createThread(result.writerThread, writerProc, result)
    result.threadStarted = true
  except ResourceExhaustedError as e:
    result.destroy(closeFile = false)
    raise e

proc newFileLogger*(
  filePath: string,
  maxQueuedLines = 65536,
  format = lfText
): FileLogger {.raises: [IOError, ResourceExhaustedError].} =
  ## Creates a logger appending to `filePath`.
  let f = open(filePath, fmAppend)
  var ok = false
  try:
    result = newFileLogger(f, maxQueuedLines, format)
    ok = true
  finally:
    if not ok:
      close(f)

