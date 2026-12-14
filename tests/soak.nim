## Qummy stability soak: nine targeted stability phases plus a chaos mix.
##
##     nim r --hints:off tests/soak.nim            # run all ten phases
##
## The weekly `.github/workflows/soak.yml` workflow runs this driver with a
## shorter `--duration` so the chaos phase fits the job timeout.
##
## Exit 0 requires every phase to be measured and pass. A failing phase prints
## the failing metric; an unmeasurable phase prints why and exits non-zero.
## Use `--skip` to iterate on one phase; skipping any phase still exits non-zero.
##
## Phases, in run order:
##
##   1 churn          20k short connections, half completed and half aborted
##                    mid-header; checks RSS and TCP fd growth.
##   2 idle-deadline  250 silent or half-sent connections plus 5 idle keep-alive
##                    sockets; checks that the server closes all of them within
##                    --idle-wait seconds.
##   3 accept-cap     two runs: 200 keep-alive clients under a 48 fd limit
##                    (QSOAK_ACCEPT_FD_LIMIT; multi-reactor legs raise it) to
##                    check accept-failure logging and recovery, then clients
##                    above maxConnections=20 to check 503 responses and
##                    rejection logging.
##   4 queued-cap     5,000 concurrent /slow requests into a tight task-queue
##                    bound; checks 503 responses and RSS growth.
##   5 sweep-scale    thousands of idle held connections plus wrk on /fast;
##                    checks that deadline sweeps do not degrade throughput.
##   6 sweep-burst    one burst of 10,000 connections; checks that the server
##                    accepts and answers them without resets.
##   7 ws-cap         5 WebSocket clients that never read; checks RSS growth and
##                    that each receives a 1013 Close frame.
##   8 close-drain    a slow request in flight when close() runs at +300ms;
##                    checks that the client gets the full response and the
##                    process exits within the deadline.
##   9 half-close     20 complete requests followed by shutdown(SHUT_WR); checks
##                    that every request returns 200.
##  10 chaos          24 threads mixing five request shapes (fast, big, `sendfile`
##                    dropped after 8KB, slow handler, request aborted mid-header)
##                    for --duration seconds; checks peak RSS against
##                    --max-rss-mb, post-warm-up growth against --max-growth-mb,
##                    and open fd recovery.
##
## Each phase starts its own server process from tests/soak_server.nim so state
## never leaks between phases. Build output goes to a temporary directory.
##
## Notes: Linux/Alpine musl uses a different accept path (accept4) and allocator
## than macOS, so test on the target OS as well. This driver binds local ports
## and sleeps by design; run it on a schedule or manually, not as a PR check.
## It is a port of the former tests/soak.py: same phases, thresholds, flags,
## output lines and exit codes.

import std/[atomics, base64, math, nativesockets, os, osproc, posix, strtabs,
  streams, strutils, sysrand, tables, tempfiles, times]

const
  Tests = currentSourcePath().parentDir
  ProbeSrc = Tests / "soak_server.nim"

# Thresholds. A change here is a change to what the soak promises.
const
  ChurnConnections = 20_000
  ChurnRssLimitMb = 32 # measured clean growth is 1MB
  ChurnFdSlack = 4 # measured clean is 0 net fds
  IdleConnections = 250
  IdleKeepalive = 5
  AcceptClients = 200
  # The connection cap the accept-cap phase runs with. It has to be below what
  # the fd limit allows to be reached at all: at 48 fds the server accepts
  # about 45 connections, so a cap of 4096 would never answer 503 here.
  AcceptMaxConn = 20
  # Queued-requests phase: a tight queue bound (far below the 4,096 default)
  # with a higher connection cap so the 5,000-request burst hits the queue
  # bound and triggers 503 responses instead of the connection cap.
  QueueRequests = 5000
  QueueMaxQueue = 256
  QueueMaxConn = 6000
  QueueReadDeadlineS = 3.0
  QueueRssLimitMb = 64
  # Sweep-scale phase: holds idle connections and measures /fast throughput.
  # One client host has ~16.4k ephemeral ports (49152-65535), so target 10,000
  # held connections and require at least 6,000 to avoid passing on an empty
  # hold set after port exhaustion.
  SweepHoldTarget = 10_000
  SweepHoldFloor = 6_000
  SweepRatio = 0.95 # held throughput must stay within 5% of baseline
  SweepWrkSeconds = 5
  SweepWrkRounds = 2
  # Connect-burst phase: 10,000 connections with 10% listen-backlog slack.
  SweepBurstConnections = 10_000
  SweepBurstFloor = 9_000
  WsClients = 5
  WsRssLimitMb = 128
  WsDrainLimit = 32 * 1024 * 1024 # per client, for close-frame detection
  WsSampleIntervalS = 0.2 # the queue peaked and drained inside one reading
  # Reading starts this far into the window. Earlier and the queue never
  # builds; later and the 10 s close deadline fires before the frame can be
  # written, so the phase measures the deadline instead of the cap.
  WsDrainAtS = 3.0
  WsDrainTimeoutS = 12.0
  # The Close frame a server sends when it stops reading to protect itself:
  # opcode 0x8, length 2, code 1013 (Try Again Later) big-endian.
  WsClose1013 = "\x88\x02\x03\xf5"
  # Chaos phase: mixed workload under peak RSS, post-warm-up growth, and fd
  # bounds. Use CLI flags to adjust duration and thresholds for CI runs.
  ChaosThreads = 24
  ChaosWarmupS = 5.0
  ChaosFileMb = 4
  ChaosMaxRssMb = 256
  ChaosMaxGrowthMb = 16
  ChaosFdSlack = 8
  CloseDrainMs = 300
  CloseExitDeadlineS = 11.0 # drain deadline (10s) plus 1s margin
  HalfCloseRuns = 20

# Calibrated for one reactor: the listener, the selector and the wakeup events
# leave ~45 connection slots under 48 fds, so 200 keep-alive clients reach
# EMFILE. Every extra reactor holds its own listener, selector and wakeup
# events, so a multi-reactor leg (QSOAK_IO > 1) must raise the limit
# proportionally or the server exhausts the rlimit before the first
# connection; the ioThreads=4 CI leg runs with 64. The phase stays meaningful
# as long as the limit leaves fewer slots than AcceptClients.
let acceptFdLimit = parseInt(getEnv("QSOAK_ACCEPT_FD_LIMIT", "48"))

type
  SockTimeout = object of OSError
  RuntimeError = object of CatchableError
  CalledProcessError = object of CatchableError
  BuildFailed = object of CatchableError

  Sock = ref object
    ## A non-blocking descriptor driven with Python socket timeout semantics:
    ## every operation waits at most `timeout` seconds (negative: forever).
    fd: SocketHandle
    timeout: float

  Args = object
    idleWait, wsWait, duration: float
    maxRssMb, maxGrowthMb: int
    logDir: string
    skip: seq[string]

  Verdict = tuple[phase, verdict, detail: string]

var results: seq[Verdict] # verdict in PASS / FAIL / SKIP

# --- formatting ------------------------------------------------------------

proc f1(x: float): string = formatFloat(x, ffDecimal, 1)

proc pyG(x: float): string =
  ## Python `format(x, "g")`.
  result = formatFloat(x, ffDefault, 6)
  var mantissa = result
  var exponent = ""
  let e = result.find('e')
  if e >= 0:
    mantissa = result[0 ..< e]
    exponent = result[e .. ^1]
  if '.' in mantissa:
    mantissa = mantissa.strip(leading = false, chars = {'0'})
    mantissa = mantissa.strip(leading = false, chars = {'.'})
  result = mantissa & exponent

proc commas0(x: float): string =
  ## Python `format(x, ",.0f")`.
  let n = int64(round(x))
  var s = $abs(n)
  var i = s.len - 3
  while i > 0:
    s.insert(",", i)
    i -= 3
  if n < 0: "-" & s else: s

proc pct0(x: float): string = $int64(round(x * 100)) & "%"

proc pyBytesRepr(s: string): string =
  ## Python `repr(bytes)`, for error messages.
  let quote = if '\'' in s and '"' notin s: '"' else: '\''
  result = "b" & quote
  for c in s:
    case c
    of '\\': result.add "\\\\"
    of '\t': result.add "\\t"
    of '\n': result.add "\\n"
    of '\r': result.add "\\r"
    else:
      if c == quote: result.add "\\" & c
      elif ord(c) < 32 or ord(c) >= 127: result.add "\\x" & toHex(ord(c), 2).toLowerAscii
      else: result.add c
  result.add quote

proc pyErrName(e: ref CatchableError): string =
  ## The Python exception class name the former driver printed.
  if e of SockTimeout: return "TimeoutError"
  if e of OSError:
    let code = cint((ref OSError)(e).errorCode)
    if code == ECONNRESET: return "ConnectionResetError"
    if code == ECONNREFUSED: return "ConnectionRefusedError"
    if code == ECONNABORTED: return "ConnectionAbortedError"
    if code == EPIPE: return "BrokenPipeError"
    return "OSError"
  $e.name

proc record(phase: string, ok: bool, detail: string, skipped = false): bool {.discardable.} =
  let verdict = if skipped: "SKIP" elif ok: "PASS" else: "FAIL"
  results.add (phase, verdict, detail)
  echo "  [", verdict, "] ", phase, ": ", detail
  ok

# --- sockets ---------------------------------------------------------------

proc raiseOs(err: cint) {.noreturn.} =
  raise (ref OSError)(errorCode: int32(err),
    msg: "[Errno " & $err & "] " & $strerror(err))

proc newTimeout(): ref SockTimeout = (ref SockTimeout)(msg: "timed out")

proc waitFd(fd: SocketHandle, events: cshort, timeout: float): bool =
  ## Poll one descriptor; false when `timeout` seconds passed first.
  let deadline = epochTime() + timeout
  while true:
    var ms = -1.cint
    if timeout >= 0:
      ms = cint(max(0.0, ceil((deadline - epochTime()) * 1000)))
    var pfd = TPollfd(fd: cint(fd), events: events)
    let r = posix.poll(pfd.addr, 1, ms)
    if r > 0: return true
    if r == 0: return false
    if errno != EINTR: raiseOs(errno)

proc recvFd(fd: SocketHandle, n: int, timeout: float): string =
  result = newString(n)
  while true:
    let r = posix.recv(fd, result[0].addr, n, 0)
    if r >= 0:
      result.setLen(r)
      return
    let err = errno
    if err == EINTR: continue
    if err != EAGAIN and err != EWOULDBLOCK: raiseOs(err)
    if not waitFd(fd, POLLIN, timeout): raise newTimeout()

proc sendAllFd(fd: SocketHandle, data: string, timeout: float) =
  var sent = 0
  while sent < data.len:
    let r = posix.send(fd, data[sent].addr, data.len - sent, 0)
    if r >= 0:
      sent += r
      continue
    let err = errno
    if err == EINTR: continue
    if err != EAGAIN and err != EWOULDBLOCK: raiseOs(err)
    if not waitFd(fd, POLLOUT, timeout): raise newTimeout()

proc recv(s: Sock, n: int): string = recvFd(s.fd, n, s.timeout)
proc sendAll(s: Sock, data: string) = sendAllFd(s.fd, data, s.timeout)

proc close(s: Sock) =
  if s.fd != osInvalidSocket:
    discard posix.close(s.fd)
    s.fd = osInvalidSocket

proc loopback(port: int): Sockaddr_in =
  result.sin_family = TSa_Family(posix.AF_INET)
  result.sin_port = nativesockets.htons(uint16(port))
  result.sin_addr.s_addr = inet_addr("127.0.0.1")

proc newRawSocket(): SocketHandle =
  result = createNativeSocket(posix.AF_INET, posix.SOCK_STREAM,
    posix.IPPROTO_TCP, inheritable = false)
  if result == osInvalidSocket: raiseOs(errno)

proc setLinger0(fd: SocketHandle) =
  ## SO_LINGER 0: close sends an RST and leaves no TIME_WAIT.
  var lg = TLinger(l_onoff: 1, l_linger: 0)
  if setsockopt(fd, SOL_SOCKET, SO_LINGER, lg.addr, SockLen(sizeof(lg))) != 0:
    raiseOs(errno)

proc soError(fd: SocketHandle): cint =
  var err: cint
  var len = SockLen(sizeof(err))
  if getsockopt(fd, SOL_SOCKET, SO_ERROR, err.addr, len.addr) != 0: return errno
  err

proc connect(port: int, timeout = 5.0, linger0 = false): Sock =
  ## Python `socket.create_connection(("127.0.0.1", port), timeout)`.
  let fd = newRawSocket()
  try:
    if linger0: setLinger0(fd)
    fd.setBlocking(false)
    var sa = loopback(port)
    if posix.connect(fd, cast[ptr SockAddr](sa.addr), SockLen(sizeof(sa))) != 0:
      let err = errno
      if err != EINPROGRESS and err != EINTR: raiseOs(err)
      if not waitFd(fd, POLLOUT, timeout): raise newTimeout()
      let soErr = soError(fd)
      if soErr != 0: raiseOs(soErr)
  except CatchableError:
    discard posix.close(fd)
    raise
  Sock(fd: fd, timeout: timeout)

proc freePort(): int =
  let fd = newRawSocket()
  defer: discard posix.close(fd)
  var sa = loopback(0)
  if posix.bindSocket(fd, cast[ptr SockAddr](sa.addr), SockLen(sizeof(sa))) != 0:
    raiseOs(errno)
  int(getSockName(fd))

proc readResponse(s: Sock, timeout = 30.0): tuple[status: string, bodyLen: int, body: string] =
  ## (status_line, body_length, body) or ("", 0, partial) on EOF/timeout.
  s.timeout = timeout
  var buf = ""
  while "\r\n\r\n" notin buf:
    var chunk: string
    try:
      chunk = s.recv(65536)
    except SockTimeout:
      return ("", 0, buf)
    if chunk.len == 0:
      return ("", 0, buf)
    buf.add chunk
  let split = buf.find("\r\n\r\n")
  let head = buf[0 ..< split]
  var rest = buf[split + 4 .. ^1]
  var length = 0
  let headLines = head.split("\r\n")
  for line in headLines[1 .. ^1]:
    if line.toLowerAscii.startsWith("content-length:"):
      length = parseInt(line.split(":", 1)[1].strip)
  while rest.len < length:
    var chunk: string
    try:
      chunk = s.recv(65536)
    except SockTimeout:
      break
    if chunk.len == 0:
      break
    rest.add chunk
  (headLines[0], rest.len, rest)

proc isOpen(s: Sock): bool =
  ## A connection is still held by the server unless we see EOF.
  s.timeout = 0.2
  try:
    s.recv(1).len > 0
  except SockTimeout:
    true
  except OSError:
    false

proc wsUpgrade(port: int, path = "/ws", timeout = 5.0): Sock =
  let key = base64.encode(urandom(16))
  let s = connect(port, timeout)
  try:
    s.sendAll("GET " & path & " HTTP/1.1\r\nHost: soak\r\nUpgrade: websocket\r\n" &
      "Connection: Upgrade\r\nSec-WebSocket-Key: " & key & "\r\n" &
      "Sec-WebSocket-Version: 13\r\n\r\n")
    var buf = ""
    while "\r\n\r\n" notin buf:
      let chunk = s.recv(4096)
      if chunk.len == 0:
        raise newException(RuntimeError,
          "no upgrade response: " & pyBytesRepr(buf[0 ..< min(40, buf.len)]))
      buf.add chunk
    if not buf.startsWith("HTTP/1.1 101"):
      raise newException(RuntimeError,
        "upgrade rejected: " & pyBytesRepr(buf[0 ..< min(40, buf.len)]))
  except CatchableError:
    s.close()
    raise
  s

# --- processes -------------------------------------------------------------

proc cmdRepr(cmd: openArray[string]): string =
  var parts: seq[string]
  for c in cmd: parts.add "'" & c & "'"
  "[" & parts.join(", ") & "]"

proc runCapture(cmd: openArray[string]): tuple[output, errors: string, code: int] =
  let p = startProcess(cmd[0], args = cmd[1 .. ^1], options = {poUsePath})
  try:
    result.output = p.outputStream.readAll()
    result.errors = p.errorStream.readAll()
    result.code = p.waitForExit()
  finally:
    p.close()

proc checkedOutput(cmd: openArray[string]): string =
  let r = runCapture(cmd)
  if r.code != 0:
    raise newException(CalledProcessError, "Command '" & cmdRepr(cmd) &
      "' returned non-zero exit status " & $r.code & ".")
  r.output

proc serverRssMb(pid: int): int =
  parseInt(checkedOutput(["ps", "-o", "rss=", "-p", $pid]).strip) div 1024

proc serverTcpFds(pid: int): int =
  let cmd = ["lsof", "-nP", "-p", $pid]
  let r = runCapture(cmd)
  if r.code notin [0, 1]:
    raise newException(CalledProcessError, "Command '" & cmdRepr(cmd) &
      "' returned non-zero exit status " & $r.code & ".")
  let lines = r.output.splitLines
  for line in lines[1 .. ^1]:
    if "TCP" in line: inc result

proc serverOpenFds(pid: int): int =
  ## Total open descriptors for `pid`, including regular files (`sendfile`).
  let procFd = "/proc/" & $pid & "/fd"
  if dirExists(procFd):
    for _ in walkDir(procFd): inc result
    return
  # lsof prints one header line followed by one line per open entry.
  max(0, checkedOutput(["lsof", "-nP", "-p", $pid]).strip(leading = false,
    chars = {'\n'}).splitLines.len - 1)

type
  Probe = ref object
    ## One server process from tests/soak_server.nim.
    binary, logPath: string
    env: StringTableRef
    fdLimit: int # 0: inherit the driver's limit
    port: int
    process: Process

proc newProbe(binary, logDir: string, env: openArray[(string, string)] = [],
    fdLimit = 0, workers = 0, armCloseMs = -1, maxConn = -1, maxQueue = -1,
    noTimeouts = false): Probe =
  result = Probe(binary: binary, fdLimit: fdLimit, env: newStringTable(modeCaseSensitive))
  for k, v in envPairs():
    if k notin ["QSOAK_ARM_MS", "QSOAK_WORKERS", "QSOAK_MAX_CONN",
        "QSOAK_MAX_QUEUE", "QSOAK_FILE"]:
      result.env[k] = v
  for (k, v) in env: result.env[k] = v
  if workers != 0: result.env["QSOAK_WORKERS"] = $workers
  if armCloseMs >= 0: result.env["QSOAK_ARM_MS"] = $armCloseMs
  if maxConn >= 0: result.env["QSOAK_MAX_CONN"] = $maxConn
  if maxQueue >= 0: result.env["QSOAK_MAX_QUEUE"] = $maxQueue
  if noTimeouts: result.env["QSOAK_NO_TIMEOUTS"] = "1"
  result.port = freePort()
  result.logPath = logDir / ("probe-" & $result.port & ".log")

proc pid(p: Probe): int = processID(p.process)

proc logText(p: Probe): string =
  try: readFile(p.logPath) except IOError: ""

proc logTail(p: Probe, lines = 5): string =
  let all = p.logText.strip.splitLines
  all[max(0, all.len - lines) .. ^1].join("\n")

proc stop(p: Probe) =
  if p.process == nil: return
  if p.process.running: p.process.terminate()
  let deadline = epochTime() + 10
  while p.process.running and epochTime() < deadline: sleep(20)
  if p.process.running:
    p.process.kill()
    discard p.process.waitForExit()
  p.process.close()
  p.process = nil

proc waitReady(p: Probe, timeout = 20.0) =
  let deadline = epochTime() + timeout
  while epochTime() < deadline:
    if not p.process.running:
      raise newException(RuntimeError, "probe server exited " &
        $p.process.peekExitCode & ": " & p.logTail)
    try:
      connect(p.port, timeout = 0.5).close()
      return
    except OSError:
      sleep(50)
  raise newException(RuntimeError, "probe server never accepted on " & $p.port)

proc start(p: Probe) =
  # The shell applies the child's RLIMIT_NOFILE (soft and hard, as the former
  # setrlimit preexec did) and the log redirect, then execs the probe, so the
  # pid stays the probe's.
  const script = "log=$1; lim=$2; shift 2; " &
    "if [ -n \"$lim\" ]; then ulimit -n \"$lim\" || exit 97; fi; " &
    "exec \"$@\" >\"$log\" 2>&1"
  let lim = if p.fdLimit > 0: $p.fdLimit else: ""
  p.process = startProcess("/bin/sh", args = ["-c", script, "sh", p.logPath,
    lim, p.binary, $p.port], env = p.env, options = {poParentStreams})
  try:
    p.waitReady()
  except CatchableError:
    p.stop()
    raise

template withProbe(name: untyped, probe: Probe, body: untyped) =
  let name = probe
  name.start()
  try:
    body
  finally:
    name.stop()

# --- phases ----------------------------------------------------------------

proc phaseChurn(probe: Probe) =
  let baseRss = serverRssMb(probe.pid)
  let baseFds = serverTcpFds(probe.pid)
  let t0 = epochTime()
  for i in 0 ..< ChurnConnections:
    let s = connect(probe.port)
    try:
      if i mod 2 == 0:
        s.sendAll("GET /fast HTTP/1.1\r\nHost: soak\r\nConnection: close\r\n\r\n")
        while s.recv(65536).len > 0: discard
      else:
        s.sendAll("GET /big HTTP/1.1\r\nHost: soak\r\n")
    finally:
      s.close()
  sleep(2000)
  let growth = serverRssMb(probe.pid) - baseRss
  let fdGrowth = serverTcpFds(probe.pid) - baseFds
  let dt = epochTime() - t0
  let ok = growth <= ChurnRssLimitMb and fdGrowth <= ChurnFdSlack
  record("churn", ok, $ChurnConnections & " connections in " & f1(dt) &
    "s, RSS +" & $growth & "MB (limit " & $ChurnRssLimitMb & "MB), TCP fds +" &
    $fdGrowth & " (limit +" & $ChurnFdSlack & ")")

proc phaseIdleDeadline(probe: Probe, wait: float) =
  var silent, halfSent, keepalive: seq[Sock]
  var held, heldKa: int
  try:
    for _ in 0 ..< IdleConnections - 50:
      silent.add connect(probe.port)
    for _ in 0 ..< 50:
      let s = connect(probe.port)
      s.sendAll("GET /fast HTTP/1.1\r\nHost: soak\r\n")
      halfSent.add s
    for _ in 0 ..< IdleKeepalive:
      let s = connect(probe.port)
      s.sendAll("GET /fast HTTP/1.1\r\nHost: soak\r\n\r\n")
      discard readResponse(s, timeout = 10)
      keepalive.add s

    sleep(int(wait * 1000))

    for s in silent & halfSent:
      if s.isOpen: inc held
    for s in keepalive:
      if s.isOpen: inc heldKa
  finally:
    for s in silent & halfSent & keepalive: s.close()
  record("idle-deadline", held == 0 and heldKa == 0, $held & "/" &
    $IdleConnections & " silent or half-sent connections and " & $heldKa &
    "/" & $IdleKeepalive & " idle keep-alive sockets still held after " &
    pyG(wait) & "s (want 0 and 0)")

proc acceptCapFdExhaustion(binary, workdir: string): (int, bool) =
  ## 200 clients under a 48 fd limit must trigger accept-failure logging.
  ##
  ## Keep-alive clients hold descriptors until the process hits RLIMIT_NOFILE.
  ## When accept() fails there is no client socket to answer, so the server
  ## must record a rate-limited log line and recover once clients close.
  var acceptLines = 0
  var recovered = false
  withProbe(probe, newProbe(binary, workdir, env = {"QSOAK_DEBUG_LOG": "1"},
      fdLimit = acceptFdLimit, workers = 4)):
    var socks: seq[Sock]
    try:
      for _ in 0 ..< AcceptClients:
        var s: Sock
        try:
          s = connect(probe.port, timeout = 2.0)
        except OSError:
          continue
        socks.add s
        try:
          s.sendAll("GET /fast HTTP/1.1\r\nHost: soak\r\n\r\n")
          discard readResponse(s, timeout = 2.0)
        except OSError:
          discard

      # The probe's log is flushed by the server's stderr: poll for the first
      # accept line for up to 3 s instead of one fixed 500 ms read.
      for _ in 0 ..< 30:
        if "accept" in probe.logText.toLowerAscii:
          break
        sleep(100)
      let log = probe.logText.toLowerAscii
      # Require both "accept" and a failure keyword so normal request log
      # lines ("GET /fast") never match.
      for line in log.splitLines:
        # Only the accept() failure line counts. "Error registering accepted
        # client socket" also matches "accept" and "error", and counting it
        # passed the probe while every accepted socket was being dropped.
        if "error accepting client connection" in line:
          inc acceptLines
    finally:
      for s in socks: s.close()
      block traceDiagnostic:
        # Diagnostic only: print the full probe log (all levels) on every run.
        echo "accept-cap trace: probe log was: " & repr(probe.logText)
        # Check that the fd limit reached the server: a server that never hit
        # EMFILE logs no accept failure, whatever the driver does.
        when defined(linux):
          let limitsPath = "/proc/" & $probe.pid & "/limits"
          try:
            for line in readFile(limitsPath).splitLines:
              if "open files" in line:
                echo "accept-cap diagnostic: " & line
            var fds = 0
            for _ in walkDir("/proc/" & $probe.pid & "/fd"):
              inc fds
            echo "accept-cap diagnostic: server holds " & $fds & " open descriptors"
          except OSError as e:
            echo "accept-cap diagnostic: /proc unreadable: " & e.msg

    sleep(1000)
    try:
      let s = connect(probe.port, timeout = 5.0)
      try:
        s.sendAll("GET /fast HTTP/1.1\r\nHost: soak\r\nConnection: close\r\n\r\n")
        recovered = readResponse(s, timeout = 5.0).status.startsWith("HTTP/1.1 200")
      finally:
        s.close()
    except OSError:
      recovered = false
  (acceptLines, recovered)

proc acceptCapConnectionBound(binary, workdir: string): (int, int, int, int) =
  ## Clients past maxConnections are answered 503, and no handler sees them.
  ##
  ## Every client stays open until the cap has been measured, so what holds a
  ## slot is the live cap and not a response: the first maxConnections are
  ## served, the rest get 503. The rejection is logged too, once per interval,
  ## which is the only record a client that never reads sees.
  var answered200, answered503, noAnswer, rejectLines: int
  # DebugLevel logging is what counts the 503 refusals (see soak_server.nim).
  withProbe(probe, newProbe(binary, workdir, env = {"QSOAK_DEBUG_LOG": "1"},
      workers = 4, maxConn = AcceptMaxConn)):
    var socks: seq[Sock]
    try:
      for _ in 0 ..< AcceptClients:
        try:
          socks.add connect(probe.port, timeout = 2.0)
        except OSError:
          inc noAnswer
      for s in socks:
        try:
          s.sendAll("GET /fast HTTP/1.1\r\nHost: soak\r\n\r\n")
        except OSError:
          inc noAnswer
          continue
        var status = ""
        try:
          status = readResponse(s, timeout = 5.0).status
        except OSError:
          status = ""
        if status.startsWith("HTTP/1.1 200"): inc answered200
        elif status.startsWith("HTTP/1.1 503"): inc answered503
        else: inc noAnswer
      rejectLines = probe.logText.count("at maxConnections ")
    finally:
      for s in socks: s.close()
  (answered200, answered503, noAnswer, rejectLines)

proc phaseAcceptCap(binary, workdir: string) =
  var acceptLines, answered200, answered503, noAnswer, rejectLines: int
  var recovered: bool
  try:
    (acceptLines, recovered) = acceptCapFdExhaustion(binary, workdir)
    (answered200, answered503, noAnswer, rejectLines) =
      acceptCapConnectionBound(binary, workdir)
  except RuntimeError as e:
    record("accept-cap", false, "could not measure: " & e.msg, skipped = true)
    return
  # Two runs are needed: exhausting RLIMIT_NOFILE exercises accept() failure,
  # while a lower maxConnections exercises 503 rejection.
  let ok = acceptLines > 0 and recovered and answered503 > 0 and rejectLines > 0
  record("accept-cap", ok, $AcceptClients & " clients at " & $acceptFdLimit &
    " fds: " & $acceptLines & " accept-failure log lines, recovered after " &
    "release: " & (if recovered: "yes" else: "no") & "; at maxConnections " &
    $AcceptMaxConn & ": " & $answered200 & " got 200, " & $answered503 &
    " got 503, " & $noAnswer & " got no answer or EOF, " & $rejectLines &
    " rejection log lines")

proc phaseQueuedCap(binary, workdir: string) =
  ## 5,000 concurrent /slow requests into a bounded task queue.
  ##
  ## Uses a tight queue cap (256 instead of the 4,096 default) so a short
  ## burst fills the queue, verifies 503 shedding, and bounds RSS growth.
  var answered200, answered503, noAnswer, growth: int
  try:
    withProbe(probe, newProbe(binary, workdir, maxQueue = QueueMaxQueue,
        maxConn = QueueMaxConn)):
      let baseRss = serverRssMb(probe.pid)
      var socks: seq[Sock]
      var peakRss: int
      try:
        for _ in 0 ..< QueueRequests:
          var s: Sock
          try:
            s = connect(probe.port, timeout = 5.0)
          except OSError:
            inc noAnswer
            continue
          socks.add s
          try:
            s.sendAll("GET /slow HTTP/1.1\r\nHost: soak\r\nConnection: close\r\n\r\n")
          except OSError:
            inc noAnswer
        peakRss = serverRssMb(probe.pid)

        # Only the promptly answered requests are counted: the 503s and the
        # few the pool picked up before the queue filled. The rest are still
        # waiting and are closed below; they are not a pass. poll, not select:
        # 5,000 descriptors is past FD_SETSIZE.
        var pfds: seq[TPollfd]
        var byFd = initTable[int, Sock]()
        for s in socks:
          pfds.add TPollfd(fd: cint(s.fd), events: POLLIN)
          byFd[int(s.fd)] = s
        var pending = socks.len
        let deadline = epochTime() + QueueReadDeadlineS
        while pending > 0 and epochTime() < deadline:
          if posix.poll(pfds[0].addr, Tnfds(pfds.len), 50) > 0:
            var keep: seq[TPollfd]
            for pfd in pfds:
              if pfd.revents == 0:
                keep.add TPollfd(fd: pfd.fd, events: POLLIN)
                continue
              var status = ""
              try:
                status = readResponse(byFd[int(pfd.fd)], timeout = 0.5).status
              except OSError:
                status = ""
              dec pending
              if status.startsWith("HTTP/1.1 200"): inc answered200
              elif status.startsWith("HTTP/1.1 503"): inc answered503
              else: inc noAnswer
            pfds = keep
          peakRss = max(peakRss, serverRssMb(probe.pid))
        noAnswer += pending
      finally:
        for s in socks: s.close()
      growth = peakRss - baseRss
  except RuntimeError as e:
    record("queued-cap", false, "could not measure: " & e.msg, skipped = true)
    return
  # Excess requests must receive 503, and queued requests must stay under the
  # RSS growth limit.
  let ok = answered503 > 0 and growth <= QueueRssLimitMb
  record("queued-cap", ok, $QueueRequests & " concurrent /slow requests into a " &
    $QueueMaxQueue & "-deep queue: " & $answered200 & " got 200, " &
    $answered503 & " got 503, " & $noAnswer & " unanswered inside " &
    pyG(QueueReadDeadlineS) & "s, RSS +" & $growth & "MB (limit " &
    $QueueRssLimitMb & "MB)")

proc wrkRequestsPerSecond(port, seconds: int): float =
  ## wrk against /fast on an already-running probe; NaN if wrk printed no rate.
  let r = runCapture(["wrk", "-t2", "-c64", "-d", $seconds & "s",
    "http://127.0.0.1:" & $port & "/fast"])
  for line in r.output.splitLines:
    if line.strip.startsWith("Requests/sec:"):
      return parseFloat(line.split(":")[1].strip)
  NaN

proc wrkBestOf(port, seconds, rounds: int): float =
  ## The best of several identical wrk runs, to reduce scheduler noise.
  result = NaN
  for _ in 0 ..< rounds:
    let rps = wrkRequestsPerSecond(port, seconds)
    if rps.isNaN: return NaN
    result = if result.isNaN: rps else: max(result, rps)

proc connectForHold(port: int): Sock =
  ## A held socket that leaves no TIME_WAIT when closed.
  ##
  ## The hold population is closed by this driver, and thousands of ordinary
  ## closes would sit in TIME_WAIT long enough to exhaust the ephemeral port
  ## range for the next phase. SO_LINGER 0 sends an RST instead, which frees
  ## the port at close.
  connect(port, timeout = 5.0, linger0 = true)

proc phaseSweepScale(binary, workdir: string) =
  ## Idle held connections must not degrade /fast throughput by more than 5%.
  ##
  ## Measures the same server alone and then with thousands of idle sockets
  ## held open. Both timeouts and the connection cap are disabled so the held
  ## population survives the measurement while the deadline sweep still runs.
  if findExe("wrk") == "":
    record("sweep-scale", false, "could not measure: wrk not found", skipped = true)
    return
  var baseline, heldRps: float
  var heldCount = 0
  try:
    # Disable maxConnections and timeouts so held sockets stay open during the
    # wrk run.
    withProbe(probe, newProbe(binary, workdir, workers = 0, maxConn = 0,
        noTimeouts = true)):
      baseline = wrkBestOf(probe.port, SweepWrkSeconds, SweepWrkRounds)
      if baseline.isNaN:
        raise newException(RuntimeError, "wrk printed no Requests/sec line")

      var rl: RLimit
      discard getrlimit(RLIMIT_NOFILE, rl)
      # RLIM_INFINITY reads as -1 on Linux and high(int) on macOS.
      let holdTarget = if rl.rlim_cur < 0 or rl.rlim_cur == high(int): SweepHoldTarget
                       else: min(SweepHoldTarget, max(0, rl.rlim_cur - 512))
      var held: seq[Sock]
      var consecutiveFailures = 0
      try:
        for _ in 0 ..< holdTarget:
          try:
            held.add connectForHold(probe.port)
            consecutiveFailures = 0
          except OSError:
            # Port exhaustion is the real limit here, and retrying 10,000
            # times against it just burns the budget: give the wrk clients
            # their ports back.
            inc consecutiveFailures
            if consecutiveFailures >= 20:
              break
        heldCount = held.len
        sleep(500)
        heldRps = wrkBestOf(probe.port, SweepWrkSeconds, SweepWrkRounds)
        if heldRps.isNaN:
          raise newException(RuntimeError, "wrk printed no Requests/sec line")
      finally:
        for s in held: s.close()
  except RuntimeError as e:
    record("sweep-scale", false, "could not measure: " & e.msg, skipped = true)
    return

  let enough = heldCount >= SweepHoldFloor
  let ratio = if baseline != 0: heldRps / baseline else: 0.0
  let ok = enough and ratio >= SweepRatio
  let holdNote = if enough: "held " & $heldCount
                 else: "held only " & $heldCount & " (floor " & $SweepHoldFloor & ")"
  record("sweep-scale", ok, "wrk /fast " & commas0(baseline) & " req/s alone, " &
    commas0(heldRps) & " req/s with " & holdNote & " idle connections (" &
    pct0(ratio) & " of baseline, want >= " & pct0(SweepRatio) & ")")

proc burstConnect(port, count: int, batch = 400): (seq[Sock], int) =
  ## Open `count` sockets as fast as the kernel allows, return (socks, failed).
  ##
  ## Non-blocking connect in batches of a few hundred, so the count reflects
  ## the server's accept rate and backlog rather than this driver's speed.
  ## Every socket has SO_LINGER 0: closed at the end of the phase it sends an
  ## RST instead of parking thousands of ports in TIME_WAIT for the next phase.
  var socks: seq[Sock]
  var failed = 0
  var queue = count
  var pending = initOrderedTable[int, Sock]()
  let deadline = epochTime() + 120
  while (queue > 0 or pending.len > 0) and epochTime() < deadline:
    while queue > 0 and pending.len < batch and epochTime() < deadline:
      var fd = osInvalidSocket
      var err: cint
      try:
        fd = newRawSocket()
        setLinger0(fd)
        fd.setBlocking(false)
        var sa = loopback(port)
        err = 0
        if posix.connect(fd, cast[ptr SockAddr](sa.addr), SockLen(sizeof(sa))) != 0:
          err = errno
      except OSError:
        if fd != osInvalidSocket: discard posix.close(fd)
        inc failed
        dec queue
        continue
      if err == 0:
        socks.add Sock(fd: fd, timeout: 0)
      elif err == EINPROGRESS:
        pending[int(fd)] = Sock(fd: fd, timeout: 0)
      else:
        discard posix.close(fd)
        inc failed
      dec queue
    if pending.len == 0:
      continue
    var pfds: seq[TPollfd]
    for fd in pending.keys: pfds.add TPollfd(fd: cint(fd), events: POLLOUT)
    if posix.poll(pfds[0].addr, Tnfds(pfds.len), 200) > 0:
      for pfd in pfds:
        if pfd.revents == 0: continue
        var s: Sock
        if not pending.pop(int(pfd.fd), s): continue
        if soError(s.fd) == 0:
          socks.add s
        else:
          inc failed
          s.close()
  if queue > 0 or pending.len > 0:
    failed += queue + pending.len
    for s in pending.values: s.close()
  (socks, failed)

proc phaseSweepBurst(binary, workdir: string) =
  ## A 10,000-connection burst must be accepted and answered with HTTP 200.
  ##
  ## Verifies that per-tick sweeps do not starve the accept loop under a large
  ## connect burst.
  var ok, reset, other, noAnswer, refused: int
  try:
    withProbe(probe, newProbe(binary, workdir, maxConn = 0, noTimeouts = true)):
      var socks: seq[Sock]
      (socks, refused) = burstConnect(probe.port, SweepBurstConnections)
      let request = "GET /fast HTTP/1.1\r\nHost: soak\r\nConnection: close\r\n\r\n"
      for s in socks:
        s.timeout = 10.0
        try:
          s.sendAll(request)
        except OSError:
          discard
      var byFd = initTable[int, Sock]()
      for s in socks: byFd[int(s.fd)] = s
      var waiting: seq[int]
      for fd in byFd.keys: waiting.add fd
      var done = 0
      let deadline = epochTime() + 30
      while done < byFd.len and epochTime() < deadline:
        var pfds: seq[TPollfd]
        for fd in waiting: pfds.add TPollfd(fd: cint(fd), events: POLLIN)
        if posix.poll(pfds[0].addr, Tnfds(pfds.len), 200) <= 0: continue
        waiting.setLen(0)
        for pfd in pfds:
          if pfd.revents == 0:
            waiting.add int(pfd.fd)
            continue
          inc done
          var data: string
          try:
            data = byFd[int(pfd.fd)].recv(65536)
          except OSError:
            inc reset
            continue
          if data.len == 0: inc reset
          elif data.startsWith("HTTP/1.1 200"): inc ok
          else: inc other
      noAnswer = byFd.len - done
      for s in socks: s.close()
  except RuntimeError as e:
    record("sweep-burst", false, "could not measure: " & e.msg, skipped = true)
    return

  let okBurst = ok >= SweepBurstFloor and reset == 0 and other == 0 and noAnswer == 0
  record("sweep-burst", okBurst, $SweepBurstConnections & " connections: " &
    $ok & " got 200, " & $reset & " reset or EOF, " & $other & " other, " &
    $noAnswer & " no answer, " & $refused & " refused at connect (want >= " &
    $SweepBurstFloor & " answered and 0 reset)")

var
  wsSeen, wsDone: array[WsClients, Atomic[bool]]
  wsDetail: array[WsClients, string]
  wsThreads: array[WsClients, Thread[(SocketHandle, int)]]

proc wsDrain(arg: (SocketHandle, int)) {.thread.} =
  ## Read this peer until it closes or stops sending, and report whether the
  ## Close frame with code 1013 (Try Again Later) arrived.
  ##
  ## The frame is matched by its four bytes on the wire instead of by walking
  ## frame headers: a peer that is cut at the close deadline ends in the middle
  ## of a data frame, and a header walk then cannot reach the Close frame
  ## behind it even though it arrived. Only the tail a new match can overlap
  ## is kept, which finds exactly what a search of the whole capture finds.
  let (fd, index) = arg
  var tail = ""
  var total = 0
  var detail = ""
  var seen = false
  var exhausted = true
  # Long enough to cover the server's 10 s close deadline. A peer the server
  # cuts at the deadline ends with EOF, and that is a pass as long as the
  # Close frame was in the capture.
  while total < WsDrainLimit:
    var chunk: string
    try:
      chunk = recvFd(fd, min(65536, WsDrainLimit - total), WsDrainTimeoutS)
    except OSError as e:
      detail = pyErrName(e) & " at " & $total
      exhausted = false
      break
    if chunk.len == 0:
      detail = "EOF at " & $total
      exhausted = false
      break
    total += chunk.len
    tail.add chunk
    if WsClose1013 in tail:
      seen = true
      detail = "close at " & $total
      exhausted = false
      break
    if tail.len > WsClose1013.len - 1:
      tail = tail[tail.len - (WsClose1013.len - 1) .. ^1]
  if exhausted:
    detail = "budget at " & $total
  {.cast(gcsafe).}:
    wsDetail[index] = detail
  wsSeen[index].store(seen)
  wsDone[index].store(true)

proc waitDone(flag: var Atomic[bool], timeout: float): bool =
  ## Python `Thread.join(timeout)`: wait for the flag, give up after timeout.
  let deadline = epochTime() + timeout
  while not flag.load and epochTime() < deadline: sleep(10)
  flag.load

proc phaseWsCap(probe: Probe, wait: float) =
  let baseRss = serverRssMb(probe.pid)
  var clients: seq[Sock]
  var started = 0
  var peakGrowth, endGrowth, closeFrames: int
  var detail: seq[string]
  try:
    for _ in 0 ..< WsClients:
      clients.add wsUpgrade(probe.port)
    for i in 0 ..< clients.len:
      wsSeen[i].store(false)
      wsDone[i].store(false)
      wsDetail[i] = ""

    proc startDrains() =
      for index in 0 ..< clients.len:
        createThread(wsThreads[index], wsDrain, (clients[index].fd, index))
        started = index + 1

    # One reading after the sleep missed the queue entirely: the bytes are
    # written out and the heap released within a second or two, so the window
    # end only shows a few MB even when the peak was hundreds. The whole window
    # is sampled and the peak is what the threshold judges.
    var peak = baseRss
    var last = baseRss
    let t0 = epochTime()
    var drained = false
    while epochTime() - t0 < wait:
      sleep(int(WsSampleIntervalS * 1000))
      let rss = serverRssMb(probe.pid)
      peak = max(peak, rss)
      last = rss
      if not drained and epochTime() - t0 >= WsDrainAtS:
        drained = true
        startDrains()
    if not drained:
      startDrains()
    for i in 0 ..< started:
      if waitDone(wsDone[i], WsDrainTimeoutS + 5):
        joinThread(wsThreads[i])
    peakGrowth = peak - baseRss
    endGrowth = last - baseRss
    for i in 0 ..< clients.len:
      if wsSeen[i].load: inc closeFrames
      detail.add wsDetail[i]
  finally:
    for s in clients: s.close()
  let ok = peakGrowth < WsRssLimitMb and closeFrames == WsClients
  record("ws-cap", ok, "RSS peak +" & $peakGrowth & "MB, end +" & $endGrowth &
    "MB for " & $WsClients & " non-reading clients (limit " & $WsRssLimitMb &
    "MB), " & $closeFrames & "/" & $WsClients & " got a close frame (" &
    detail.join(", ") & ")")

proc phaseCloseDrain(binary, workdir: string) =
  var status, partial: string
  var bodyLen: int
  var exitAt = -1.0
  try:
    withProbe(probe, newProbe(binary, workdir, armCloseMs = CloseDrainMs)):
      let s = connect(probe.port, timeout = 5.0)
      # The clock starts at the request that arms close(): /slow runs, the
      # watcher closes 300ms later, the handler answers at 1s.
      let t0 = epochTime()
      try:
        s.sendAll("GET /slow HTTP/1.1\r\nHost: soak\r\nConnection: close\r\n\r\n")
        (status, bodyLen, partial) = readResponse(s, timeout = 15.0)
      finally:
        s.close()
      while epochTime() - t0 < CloseExitDeadlineS + 5:
        if not probe.process.running:
          exitAt = epochTime() - t0
          break
        sleep(20)
  except RuntimeError as e:
    record("close-drain", false, "could not measure: " & e.msg, skipped = true)
    return
  let got200 = status.startsWith("HTTP/1.1 200") and bodyLen == "slow".len
  let within = exitAt >= 0 and exitAt <= CloseExitDeadlineS
  let exitNote = if exitAt >= 0: "exited at +" & f1(exitAt) & "s" else: "did not exit"
  record("close-drain", got200 and within, "client got " & $partial.len &
    " bytes, status " & (if status.len > 0: status else: "none") & ", " &
    exitNote & " after close() at +" & $CloseDrainMs & "ms (want 200 'slow' " &
    "and exit <= " & pyG(CloseExitDeadlineS) & "s)")

proc phaseHalfClose(probe: Probe) =
  var okRuns = 0
  for _ in 0 ..< HalfCloseRuns:
    try:
      let s = connect(probe.port, timeout = 5.0)
      try:
        s.sendAll("GET /fast HTTP/1.1\r\nHost: soak\r\nConnection: close\r\n\r\n")
        if posix.shutdown(s.fd, SHUT_WR) != 0: raiseOs(errno)
        if readResponse(s, timeout = 5.0).status.startsWith("HTTP/1.1 200"):
          inc okRuns
      finally:
        s.close()
    except OSError:
      discard
  record("half-close", okRuns == HalfCloseRuns, $okRuns & "/" & $HalfCloseRuns &
    " complete requests followed by shutdown(SHUT_WR) got 200 (want " &
    $HalfCloseRuns & ")")

var
  chaosStop: Atomic[bool]
  chaosOk, chaosAborted, chaosSlowread, chaosError: Atomic[int]
  chaosDone: array[ChaosThreads, Atomic[bool]]
  chaosThreads: array[ChaosThreads, Thread[(int, int)]]

proc chaosWorker(arg: (int, int)) {.thread.} =
  ## One of five shapes, cycled by thread index, until `chaosStop` is set.
  ##
  ## The mix is the point: a fast body, a large in-memory body, a `sendfile`
  ## the client stops reading, a slow handler, and a request aborted
  ## mid-header. Each of those leaves the server in a different state, and the
  ## phase fails if any combination of them grows RSS or leaks a descriptor.
  let (port, idx) = arg
  var i = idx
  while not chaosStop.load:
    let shape = i mod 5
    inc i
    try:
      case shape
      of 0, 1:
        let path = if shape == 0: "/fast" else: "/big"
        let s = connect(port, timeout = 5.0)
        try:
          s.sendAll("GET " & path & " HTTP/1.1\r\nHost: soak\r\nConnection: close\r\n\r\n")
          while s.recv(65536).len > 0: discard
        finally:
          s.close()
        discard chaosOk.fetchAdd(1)
      of 2:
        # A `sendfile` response read 8KB and dropped: the server has to notice
        # the closed socket and release the file, every time.
        let s = connect(port, timeout = 5.0)
        try:
          s.sendAll("GET /file HTTP/1.1\r\nHost: soak\r\nConnection: close\r\n\r\n")
          try:
            discard s.recv(8192)
          except OSError:
            discard
        finally:
          s.close()
        discard chaosSlowread.fetchAdd(1)
      of 3:
        let s = connect(port, timeout = 5.0)
        try:
          s.sendAll("GET /slow HTTP/1.1\r\nHost: soak\r\nConnection: close\r\n\r\n")
          discard readResponse(s, timeout = 10.0)
        finally:
          s.close()
        discard chaosOk.fetchAdd(1)
      else:
        let s = connect(port, timeout = 5.0)
        try:
          s.sendAll("GET /fast HTTP/1.1\r\nHost: soak\r\n")
        finally:
          s.close()
        discard chaosAborted.fetchAdd(1)
    except OSError:
      discard chaosError.fetchAdd(1)
    if i mod 17 == 0:
      try:
        wsUpgrade(port).close()
      except OSError, RuntimeError:
        discard chaosError.fetchAdd(1)
  chaosDone[idx].store(true)

proc phaseChaos(binary, logDir, chaosFile: string, args: Args) =
  ## Mixed workload for `--duration` seconds under RSS, growth, and fd bounds.
  ##
  ## The growth bound is measured from a baseline taken after `ChaosWarmupS`,
  ## not from process start: a first pass through every request shape
  ## allocates buffers the server keeps, and counting that as a leak would fail
  ## a healthy server. The fd check is at the end and after a settle, because
  ## a descriptor is freed by the reactor, not by the client's close.
  withProbe(probe, newProbe(binary, logDir, env = {"QSOAK_FILE": chaosFile})):
    # Baseline before any load: the fd question is "did the server give every
    # descriptor back", including regular files from `sendfile`, which only a
    # quiet baseline of total open FDs can answer.
    let idleFds = serverOpenFds(probe.pid)
    chaosStop.store(false)
    for c in [addr chaosOk, addr chaosAborted, addr chaosSlowread, addr chaosError]:
      c[].store(0)
    for i in 0 ..< ChaosThreads:
      chaosDone[i].store(false)
      createThread(chaosThreads[i], chaosWorker, (probe.port, i))
    var peak = 0
    let warmDone = epochTime() + ChaosWarmupS
    var warmBaseline = -1
    let deadline = epochTime() + args.duration
    while epochTime() < deadline:
      let rss = serverRssMb(probe.pid)
      peak = max(peak, rss)
      if warmBaseline < 0 and epochTime() >= warmDone:
        warmBaseline = rss
      sleep(250)
    chaosStop.store(true)
    for i in 0 ..< ChaosThreads:
      if waitDone(chaosDone[i], 5.0):
        joinThread(chaosThreads[i])
    sleep(2000)
    let finalRss = serverRssMb(probe.pid)
    let finalFds = serverOpenFds(probe.pid)
    peak = max(peak, finalRss)
    if warmBaseline < 0:
      warmBaseline = finalRss
    let growth = peak - warmBaseline
    let fdGrowth = finalFds - idleFds
    let ok = peak <= args.maxRssMb and growth <= args.maxGrowthMb and
      fdGrowth <= ChaosFdSlack
    record("chaos", ok, pyG(args.duration) & "s mixed load: peak RSS " & $peak &
      "MB (limit " & $args.maxRssMb & "MB), growth after warm-up " & $growth &
      "MB (limit " & $args.maxGrowthMb & "MB), open fds +" & $fdGrowth &
      " (limit +" & $ChaosFdSlack & "); " & $chaosOk.load & " ok, " &
      $chaosSlowread.load & " sendfile dropped, " & $chaosAborted.load &
      " aborted, " & $chaosError.load & " errors")

# --- driver ----------------------------------------------------------------

proc buildProbe(workdir: string): string =
  let binary = workdir / "soak_server"
  # Own nimcache: two soak runs at once must not race on the shared default
  # cache, which Nim keys by project name alone.
  let nimcache = workdir / "nimcache"
  let started = epochTime()
  let r = runCapture(["nim", "c", "-d:release", "--hints:off", "--warnings:off",
    "--nimcache:" & nimcache, "-o:" & binary, ProbeSrc])
  if r.code != 0:
    stderr.write(r.output & r.errors)
    raise newException(BuildFailed, "soak: probe server failed to build")
  echo "built tests/soak_server.nim in ", f1(epochTime() - started), "s (",
    binary, ")"
  binary

const
  Usage = "usage: soak [-h] [--idle-wait IDLE_WAIT] [--ws-wait WS_WAIT]\n" &
    "            [--duration DURATION] [--max-rss-mb MAX_RSS_MB]\n" &
    "            [--max-growth-mb MAX_GROWTH_MB] [--log-dir DIR] [--skip PHASE]"
  Help = Usage & "\n\nQummy stability soak: nine targeted stability phases " &
    "plus a chaos mix.\n\noptions:\n" &
    "  -h, --help            show this help message and exit\n" &
    "  --idle-wait IDLE_WAIT\n" &
    "                        seconds the idle phase holds its connections before\n" &
    "                        checking (default 15; server idle deadline must be\n" &
    "                        shorter)\n" &
    "  --ws-wait WS_WAIT     seconds the ws phase holds its non-reading clients\n" &
    "                        (default 15)\n" &
    "  --duration DURATION   seconds the chaos phase holds its mixed load (default\n" &
    "                        60; CI runs it shorter)\n" &
    "  --max-rss-mb MAX_RSS_MB\n" &
    "                        chaos peak RSS ceiling in MB (default " & $ChaosMaxRssMb & ")\n" &
    "  --max-growth-mb MAX_GROWTH_MB\n" &
    "                        chaos RSS growth after warm-up in MB (default " &
    $ChaosMaxGrowthMb & ")\n" &
    "  --log-dir DIR         directory to keep probe server logs (default: removed\n" &
    "                        with temporary workdir on exit)\n" &
    "  --skip PHASE          skip a phase by name (repeatable); any skipped phase\n" &
    "                        still exits non-zero"
  Flags = ["--idle-wait", "--ws-wait", "--duration", "--max-rss-mb",
    "--max-growth-mb", "--log-dir", "--skip", "--help"]

proc usageError(msg: string) {.noreturn.} =
  stderr.writeLine Usage
  stderr.writeLine "soak: error: ", msg
  quit(2)

proc parseArgs(argv: seq[string]): Args =
  ## argparse semantics: `--flag value` or `--flag=value`, unique prefixes.
  result = Args(idleWait: 15.0, wsWait: 15.0, duration: 60.0,
    maxRssMb: ChaosMaxRssMb, maxGrowthMb: ChaosMaxGrowthMb)
  var i = 0
  var optionsDone = false
  while i < argv.len:
    let arg = argv[i]
    inc i
    if arg == "--" and not optionsDone:
      optionsDone = true
      continue
    if optionsDone or not arg.startsWith("-"):
      usageError("unrecognized arguments: " & argv[i - 1 .. ^1].join(" "))
    if arg == "-h":
      echo Help
      quit(0)
    let eq = arg.find('=')
    let given = if eq >= 0: arg[0 ..< eq] else: arg
    var matches: seq[string]
    for f in Flags:
      if f == given:
        matches = @[f]
        break
      if f.startsWith(given) and given.len > 2: matches.add f
    if matches.len == 0:
      usageError("unrecognized arguments: " & arg)
    if matches.len > 1:
      usageError("ambiguous option: " & given & " could match " & matches.join(", "))
    let flag = matches[0]
    if flag == "--help":
      echo Help
      quit(0)
    var value: string
    if eq >= 0:
      value = arg[eq + 1 .. ^1]
    elif i < argv.len and not (argv[i].startsWith("-") and argv[i].len > 1 and
        not argv[i][1].isDigit):
      value = argv[i]
      inc i
    else:
      usageError("argument " & flag & ": expected one argument")
    try:
      case flag
      of "--idle-wait": result.idleWait = parseFloat(value)
      of "--ws-wait": result.wsWait = parseFloat(value)
      of "--duration": result.duration = parseFloat(value)
      of "--max-rss-mb": result.maxRssMb = parseInt(value)
      of "--max-growth-mb": result.maxGrowthMb = parseInt(value)
      of "--log-dir": result.logDir = value
      of "--skip": result.skip.add value
      else: discard
    except ValueError:
      let kind = if flag in ["--max-rss-mb", "--max-growth-mb"]: "int" else: "float"
      usageError("argument " & flag & ": invalid " & kind & " value: '" & value & "'")

proc main(): int =
  let args = parseArgs(commandLineParams())
  signal(SIGPIPE, SIG_IGN) # Python ignores SIGPIPE; a dead peer is an error, not a kill
  results.setLen(0)
  let started = epochTime()
  let workdir = createTempDir("qummy-soak-", "")
  try:
    var logDir = workdir
    if args.logDir != "":
      createDir(args.logDir)
      logDir = args.logDir
    let binary = buildProbe(workdir)
    # The 4MB file the chaos phase's `sendfile` shape reads and drops. Written
    # once: rewriting it per iteration would measure the disk, not the server.
    let chaosFile = workdir / "chaos.bin"
    var block1k = newString(1024)
    let rnd = urandom(1024)
    for j in 0 ..< 1024: block1k[j] = char(rnd[j])
    writeFile(chaosFile, block1k.repeat(ChaosFileMb * 1024))

    proc inProbe(fn: proc(probe: Probe)): proc() =
      result = proc() =
        withProbe(probe, newProbe(binary, logDir)):
          fn(probe)

    let phases: seq[(string, proc())] = @[
      ("churn", inProbe(phaseChurn)),
      ("idle-deadline", inProbe(proc(probe: Probe) = phaseIdleDeadline(probe, args.idleWait))),
      ("accept-cap", proc() = phaseAcceptCap(binary, logDir)),
      ("queued-cap", proc() = phaseQueuedCap(binary, logDir)),
      ("sweep-scale", proc() = phaseSweepScale(binary, logDir)),
      ("sweep-burst", proc() = phaseSweepBurst(binary, logDir)),
      ("ws-cap", inProbe(proc(probe: Probe) = phaseWsCap(probe, args.wsWait))),
      ("close-drain", proc() = phaseCloseDrain(binary, logDir)),
      ("half-close", inProbe(phaseHalfClose)),
      ("chaos", proc() = phaseChaos(binary, logDir, chaosFile, args)),
    ]
    for (name, run) in phases:
      echo "phase ", name
      if name in args.skip:
        record(name, false, "skipped by --skip", skipped = true)
        continue
      try:
        run()
      except CatchableError as e: # a phase that blows up is not a pass
        record(name, false, "could not measure: " & pyErrName(e) & ": " & e.msg,
          skipped = true)
  except BuildFailed as e:
    removeDir(workdir, checkDir = false)
    stderr.writeLine e.msg
    return 1
  finally:
    try: removeDir(workdir, checkDir = false) except OSError: discard

  let elapsed = epochTime() - started
  var failed, skipped: seq[string]
  for (name, verdict, _) in results:
    if verdict == "FAIL": failed.add name
    elif verdict == "SKIP": skipped.add name
  echo "\nran ", results.len, " phases in ", f1(elapsed), "s"
  if skipped.len > 0:
    # Exit 0 needs every phase measured and passing, so no run can look green
    # by dropping or failing to measure a phase.
    echo "not measured: ", skipped.join(", ")
  if failed.len > 0 or skipped.len > 0:
    echo "RESULT: FAIL ", (failed & skipped).join(", ")
    return 1
  echo "RESULT: PASS"
  0

when isMainModule:
  quit(main())
