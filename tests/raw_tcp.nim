## Raw TCP client for the tests that have to see the bytes on the wire, such as
## the response to a request the server rejects before it becomes a Request.
## Not a test file: `nimble test` only runs tests/test*.nim.

import qummy, std/[atomics, monotimes, nativesockets, os, strutils]
export strutils

when defined(windows):
  import winlean
elif defined(posix):
  import posix

proc openTcpSocket*(
  port: Port,
  receiveBufferBytes = 0,
  host = "localhost",
  domain = Domain.AF_INET
): SocketHandle =
  result = createNativeSocket(
    domain,
    SockType.SOCK_STREAM,
    Protocol.IPPROTO_TCP,
    false
  )
  if result == osInvalidSocket:
    raiseOSError(osLastError())

  when defined(posix):
    # Set before connect: a small window is what makes a peer that never reads
    # keep the server's frames in its own queue.
    if receiveBufferBytes > 0:
      result.setSockOptInt(SOL_SOCKET, SO_RCVBUF, receiveBufferBytes)

  let ai = getAddrInfo(
    host,
    port,
    domain,
    SockType.SOCK_STREAM,
    Protocol.IPPROTO_TCP,
  )
  try:
    if result.connect(ai.ai_addr, ai.ai_addrlen.SockLen) < 0:
      let err = osLastError()
      result.close()
      raiseOSError(err)
  finally:
    freeAddrInfo(ai)

proc sendAll*(socket: SocketHandle, data: string) =
  ## Sends all of `data`, looping over short writes: one `send` can return
  ## less than asked on a loaded host, and a silently truncated body used to
  ## surface as a confusing timeout further down the test.
  var sent = 0
  while sent < data.len:
    let bytesSent = socket.send(data[sent].addr, (data.len - sent).cint, 0)
    if bytesSent < 0:
      raiseOSError(osLastError())
    if bytesSent == 0:
      raise newException(IOError, "send wrote nothing; failing instead of looping")
    sent += bytesSent

const readTimeoutMs* = 3000

proc recvUntilClose*(socket: SocketHandle): string =
  ## Reads until the server closes the connection, or until readTimeoutMs pass
  ## with nothing more to read. The timeout turns a server that never answers
  ## into a failed assertion on the bytes received, not a test that hangs.
  var buffer = newString(4096)
  while true:
    var readable = @[socket]
    if selectRead(readable, readTimeoutMs) == 0:
      doAssert result.len > 0, "no response within " & $readTimeoutMs & "ms"
      return
    let bytesReceived = socket.recv(buffer[0].addr, buffer.len.cint, 0)
    if bytesReceived <= 0:
      break
    result.add buffer[0 ..< bytesReceived]

proc recvFor*(socket: SocketHandle, ms = readTimeoutMs): string =
  ## Everything that arrives until `ms` pass with nothing more to read. Unlike
  ## recvUntilClose this does not mind an empty answer: it is the assertion for
  ## a case that expects the server to stay silent.
  var buffer = newString(4096)
  while true:
    var readable = @[socket]
    if selectRead(readable, ms) == 0:
      return
    let bytesReceived = socket.recv(buffer[0].addr, buffer.len.cint, 0)
    if bytesReceived <= 0:
      return
    result.add buffer[0 ..< bytesReceived]

proc exchange*(port: Port, request: string): string =
  ## Sends one request and returns everything read back until the server closes.
  let socket = openTcpSocket(port)
  try:
    sendAll(socket, request)
    result = recvUntilClose(socket)
  finally:
    socket.close()

proc countOpenFds*(): int =
  ## Open descriptors of this process. Linux and macOS both expose the live
  ## descriptor set as a directory; the count includes the enumeration itself,
  ## which is why callers allow a small constant slack.
  let dir = if dirExists("/proc/self/fd"): "/proc/self/fd" else: "/dev/fd"
  for _, _ in walkDir(dir):
    inc result

proc responseCount*(responses: string): int =
  ## Number of HTTP responses in a capture, by status line.
  var offset = 0
  while true:
    let found = responses.find("HTTP/1.1 ", start = offset)
    if found < 0:
      return
    inc result
    offset = found + 9

proc bodyOf*(response: string): string =
  ## The body of the first response, taken from the last blank line.
  let splitAt = response.find("\r\n\r\n")
  if splitAt < 0:
    return ""
  response[splitAt + 4 .. ^1]

proc readUntil*(socket: SocketHandle, marker: string, ms = readTimeoutMs): string =
  ## Reads from `socket` until the buffer contains `marker`, the peer closes, or `ms` elapses.
  var buffer = newString(4096)
  while not result.contains(marker):
    var readable = @[socket]
    if selectRead(readable, ms) == 0:
      return
    let bytesReceived = socket.recv(buffer[0].addr, buffer.len.cint, 0)
    if bytesReceived <= 0:
      return
    result.add buffer[0 ..< bytesReceived]

proc readUntilEof*(
  socket: SocketHandle,
  ms = readTimeoutMs
): tuple[data: string, closed: bool] =
  ## Reads until the peer closes or `ms` elapses. Sets `closed` to true on EOF or error.
  var buffer = newString(4096)
  let deadline = getMonoTime().ticks + int64(ms) * 1_000_000
  while true:
    let remaining = int((deadline - getMonoTime().ticks) div 1_000_000)
    if remaining <= 0:
      return (result.data, false)
    var readable = @[socket]
    if selectRead(readable, remaining) == 0:
      return (result.data, false)
    let bytesReceived = socket.recv(buffer[0].addr, buffer.len.cint, 0)
    if bytesReceived <= 0:
      return (result.data, true)
    result.data.add buffer[0 ..< bytesReceived]

proc closedWithin*(socket: SocketHandle, ms = readTimeoutMs): bool =
  ## Returns true if the peer closes `socket` within `ms`.
  let deadline = getMonoTime().ticks + int64(ms) * 1_000_000
  var buffer = newString(64)
  while true:
    let remaining = int((deadline - getMonoTime().ticks) div 1_000_000)
    if remaining <= 0:
      return false
    var readable = @[socket]
    if selectRead(readable, min(50, remaining)) > 0:
      if socket.recv(buffer[0].addr, buffer.len.cint, 0) <= 0:
        return true

proc waitFor*(counter: var Atomic[int], value: int, ms = readTimeoutMs): bool =
  ## Polls `counter` until it reaches at least `value` or `ms` elapses.
  let deadline = getMonoTime().ticks + int64(ms) * 1_000_000
  while getMonoTime().ticks < deadline:
    if counter.load(moAcquire) >= value:
      return true
    sleep(10)
  counter.load(moAcquire) >= value

proc headerValues*(raw, name: string): seq[string] =
  ## Returns all trimmed values for header `name` (case-insensitive) from the response head.
  let headEnd = raw.find("\r\n\r\n")
  let head = if headEnd >= 0: raw[0 ..< headEnd] else: raw
  for line in head.split("\r\n"):
    let idx = line.find(':')
    if idx > 0 and cmpIgnoreCase(line[0 ..< idx], name) == 0:
      result.add line[idx + 1 .. ^1].strip()

proc headerValue*(raw, name: string): string =
  ## Returns the first trimmed value for header `name` (case-insensitive), or "".
  let values = headerValues(raw, name)
  if values.len > 0: values[0] else: ""

proc statusOf*(response: string): int =
  ## Returns the HTTP status code from the status line, or -1 if invalid.
  let lineEnd = response.find("\r\n")
  let line = if lineEnd >= 0: response[0 ..< lineEnd] else: response
  let parts = line.split(' ')
  if parts.len < 2 or not parts[0].startsWith("HTTP/"):
    return -1
  try:
    parseInt(parts[1])
  except ValueError:
    -1

proc newTestRequest*(httpMethod = "", path = "", body = ""): Request =
  ## Allocates a zeroed `Request` for unit tests. Free it with `freeTestRequest`.
  result = cast[Request](allocShared0(sizeof(RequestObj)))
  result.httpMethod = httpMethod
  result.path = path
  result.body = body

proc freeTestRequest*(req: Request) =
  ## Destroys owned fields and frees a `Request` from `newTestRequest`.
  if req != nil:
    {.gcsafe.}:
      `=destroy`(req[])
    deallocShared(req)

when defined(posix):
  proc captureStderrBegin*(tag: string): tuple[path: string, saved: cint] =
    result.path =
      getTempDir() / "qummy-stderr-" & tag & "-" & $getCurrentProcessId() & ".txt"
    removeFile(result.path)
    result.saved = posix.dup(STDERR_FILENO)
    doAssert result.saved >= 0, "dup(stderr) failed"
    let fd = posix.open(result.path.cstring, O_WRONLY or O_CREAT or O_TRUNC, 0o600)
    doAssert fd >= 0, "open(capturePath) failed"
    doAssert posix.dup2(fd, STDERR_FILENO) >= 0, "dup2(stderr) failed"
    discard posix.close(fd)
    flushFile(stderr)

  proc captureStderrEnd*(state: tuple[path: string, saved: cint]): string =
    flushFile(stderr)
    discard posix.dup2(state.saved, STDERR_FILENO)
    discard posix.close(state.saved)
    try:
      result = readFile(state.path)
    finally:
      removeFile(state.path)

  template captureStderr*(tag: string, body: untyped): string =
    ## Redirects stderr to a temporary file while `body` runs and returns the output.
    block:
      let capState = captureStderrBegin(tag)
      var capOut = ""
      try:
        body
      finally:
        capOut = captureStderrEnd(capState)
      capOut
