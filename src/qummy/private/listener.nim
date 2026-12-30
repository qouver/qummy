## Internal socket listener and TCP socket option helpers.

import common, server_types, std/[nativesockets, os, selectors]

when defined(posix) and not defined(nimdoc):
  import std/posix
  when defined(linux):
    let SOCK_NONBLOCK
      {.importc: "SOCK_NONBLOCK", header: "<sys/socket.h>".}: cint
    when not declared(SO_REUSEPORT):
      let SO_REUSEPORT
        {.importc: "SO_REUSEPORT", header: "<sys/socket.h>".}: cint
elif defined(windows):
  import std/winlean
elif defined(posix):
  from std/posix import TCP_NODELAY

var injectListenerRegisterFailure* = false ## Test seam: the next listener re-registration fails.
var injectInheritableFailure* = false ## Test seam: clearInheritable reports failure.

proc clearInheritable*(socket: SocketHandle): bool {.raises: [].} =
  ## Internal: clears inheritance so children do not keep `socket`; false when
  ## the flag did not take.
  not injectInheritableFailure and setInheritable(socket, false)

proc prepareUnixListener(socket: SocketHandle): bool {.raises: [].} =
  ## Internal: close-on-exec and non-blocking for a new Unix listener; false
  ## when either setting did not take.
  try:
    if not clearInheritable(socket): return false
    socket.setBlocking(false)
    result = true
  except OSError:
    result = false

proc registerListener*(
  selector: Selector[DataEntry], socket: SocketHandle
) {.raises: [IOSelectorsException].} =
  ## Internal: registers the listening socket for readability. The test seam
  ## fails the registration on demand.
  if injectListenerRegisterFailure: raise newException(IOSelectorsException, "injected")
  selector.registerHandle2(socket, {Read}, DataEntry(kind: ServerSocketEntry))

proc setNoDelay*(
  server: Server,
  socket: SocketHandle
) {.inline, raises: [].} =
  ## Internal: sets TCP_NODELAY on `socket`; a failure is logged, not raised.
  try:
    socket.setSockOptInt(Protocol.IPPROTO_TCP.int, TCP_NODELAY.int, 1)
  except CatchableError as e:
    # Losing TCP_NODELAY costs latency, an exception out of here would cost
    # the connection.
    server.log(
      ErrorLevel,
      "Error setting TCP_NODELAY: ", e.msg
    )

proc setKeepAlive*(
  server: Server,
  socket: SocketHandle
) {.inline, raises: [].} =
  ## Lets the kernel find a peer that vanished without FIN or RST, so a
  ## half-open connection does not hold its slot for the process lifetime.
  try:
    socket.setSockOptInt(SOL_SOCKET, SO_KEEPALIVE.int, 1)
  except CatchableError as e:
    server.log(ErrorLevel, "Error setting SO_KEEPALIVE: ", e.msg)

proc setNoSigPipe*(
  server: Server,
  socket: SocketHandle
) {.inline, raises: [].} =
  ## Internal: sets SO_NOSIGPIPE on macOS (no-op elsewhere); failures are logged.
  when defined(macosx) and not defined(nimdoc):
    try:
      socket.setSockOptInt(SOL_SOCKET, SO_NOSIGPIPE, 1)
    except CatchableError as e:
      let level =
        if osLastError().cint == EINVAL: DebugLevel
        else: ErrorLevel
      server.log(level, "Error setting SO_NOSIGPIPE: ", e.msg)

proc listenerBindTarget*(
  address: string
): tuple[address: string, domain: Domain] {.raises: [].} =
  ## Internal: strips IPv6 brackets from `address` and picks its domain.
  let normalized =
    if address.len >= 2 and address[0] == '[' and address[^1] == ']':
      address[1 .. ^2]
    else:
      address
  let domain =
    if ':' in normalized: Domain.AF_INET6
    else: Domain.AF_INET
  (normalized, domain)

proc createUnixListenerSocket*(
  socketPath: string,
  permissions: int
): SocketHandle {.raises: [QummyError].} =
  ## Creates a listening `AF_UNIX` socket at `socketPath`.
  ##
  ## An existing socket file is only removed after probing it with a
  ## non-blocking `connect()`. `ECONNREFUSED` means nobody is listening, so the
  ## file is stale and safe to replace; a socket that accepts belongs to a live
  ## server and is never unlinked.
  when not defined(posix) or defined(nimdoc):
    raise newException(QummyError, "Unix sockets require a POSIX target")
  else:
    if socketPath.len == 0:
      raise newException(QummyError, "Unix socket path must not be empty")
    if socketPath.len >= Sockaddr_un_path_length:
      raise newException(
        QummyError,
        "Unix socket path must be shorter than " & $Sockaddr_un_path_length &
        " bytes"
      )

    var address: Sockaddr_un
    try:
      address = makeUnixAddr(socketPath)
    except ValueError:
      raise newException(QummyError, "Unix socket path is too long")

    var existing: Stat
    let statResult = lstat(socketPath.cstring, existing)
    if statResult == 0:
      if not S_ISSOCK(existing.st_mode):
        raise newException(
          QummyError,
          "Refusing to replace " & socketPath & ": it exists and is not a socket"
        )
      let probe = posix.socket(AF_UNIX.cint, SOCK_STREAM.cint, 0.cint)
      if probe == osInvalidSocket:
        raise newException(QummyError, "Unable to create a probe socket")
      try:
        try:
          probe.setBlocking(false)
        except OSError:
          raise newException(QummyError, "Unable to make the probe socket non-blocking")
        let connectResult = posix.connect(
          probe, cast[ptr SockAddr](addr address),
          sizeof(Sockaddr_un).SockLen
        )
        if connectResult == 0:
          raise newException(
            QummyError,
            "Unix socket already in use: " & socketPath
          )
        else:
          let err = osLastError()
          if err.cint == EINPROGRESS:
            raise newException(
              QummyError,
              "Unix socket already in use: " & socketPath
            )
          if err.cint != ECONNREFUSED:
            raise newException(
              QummyError,
              "Unable to probe " & socketPath & ": " & osErrorMsg(err)
            )
        # Only a refused connect reaches here: nothing is listening.
        if unlink(socketPath.cstring) != 0:
          raise newException(
            QummyError,
            "Unable to unlink the stale Unix socket " & socketPath
          )
      finally:
        discard posix.close(probe) # The error, if any, is already reported

    result = posix.socket(AF_UNIX.cint, SOCK_STREAM.cint, 0.cint)
    if result != osInvalidSocket:
      # Set after creation rather than through SOCK_CLOEXEC/SOCK_NONBLOCK,
      # which not every POSIX target defines.
      # Not inherited by children by design.
      if not prepareUnixListener(result):
        result.close()
        result = osInvalidSocket
    if result == osInvalidSocket:
      raise newException(
        QummyError, "Unable to create a Unix socket: " & osErrorMsg(osLastError())
      )
    var bound = false
    try:
      if bindAddr(
        result, cast[ptr SockAddr](addr address), sizeof(Sockaddr_un).SockLen
      ) < 0:
        raise newException(
          QummyError, "Unable to bind " & socketPath & ": " &
          osErrorMsg(osLastError())
        )
      bound = true
      if chmod(socketPath.cstring, permissions.Mode) != 0:
        raise newException(
          QummyError, "Unable to chmod " & socketPath & ": " &
          osErrorMsg(osLastError())
        )
      if nativesockets.listen(result, listenBacklogLen) < 0:
        raise newException(
          QummyError, "Unable to listen on " & socketPath & ": " &
          osErrorMsg(osLastError())
        )
    except QummyError as e:
      result.close()
      result = osInvalidSocket
      if bound:
        discard unlink(socketPath.cstring) # Remove newly bound socket on setup failure
      raise e

proc unlinkUnixSocketIfOwned*(
  socketPath: string,
  dev: uint64,
  ino: uint64
) {.raises: [].} =
  ## Removes the socket file only while it is still the one this server bound:
  ## a `(st_dev, st_ino)` mismatch means another server replaced it, and its
  ## file is not ours to delete.
  when defined(posix) and not defined(nimdoc):
    var current: Stat
    if lstat(socketPath.cstring, current) == 0 and
      current.st_dev.uint64 == dev and current.st_ino.uint64 == ino:
      discard unlink(socketPath.cstring) # A failed unlink leaves the file, nothing to report

proc addrStringOrEmpty(sockAddr: ptr SockAddr): string {.raises: [].} =
  ## The address text for logs, or "" when the OS cannot format it. Windows
  ## binds getAddrString with an unlisted `Exception` effect, but its only raise
  ## is raiseOSError (a CatchableError), so the cast does not hide a real Exception.
  {.cast(raises: []).}:
    try:
      result = getAddrString(sockAddr)
    except CatchableError:
      result = ""

proc createListenerSocket*(
  address: string,
  port: Port,
  reusePort: bool
): SocketHandle {.raises: [OSError].} =
  ## Internal: creates, binds and listens a TCP socket for `address`:`port`.
  let (bindAddress, domain) = listenerBindTarget(address)
  result = createNativeSocket(
    domain,
    SockType.SOCK_STREAM,
    Protocol.IPPROTO_TCP,
    false
  )
  if result == osInvalidSocket:
    raiseOSError(osLastError())
  try:
    result.setBlocking(false)
    result.setSockOptInt(SOL_SOCKET, SO_REUSEADDR, 1)
    when defined(posix) and not defined(nimdoc):
      if domain == Domain.AF_INET6 and bindAddress == "::":
        try:
          result.setSockOptInt(IPPROTO_IPV6.int, IPV6_V6ONLY.int, 0)
        except OSError:
          discard # OS may disallow clearing IPV6_V6ONLY; continue IPv6-only
    when defined(linux) and not defined(nimdoc):
      if reusePort:
        result.setSockOptInt(SOL_SOCKET, SO_REUSEPORT, 1)

    let ai = getAddrInfo(
      bindAddress,
      port,
      domain,
      SockType.SOCK_STREAM,
      Protocol.IPPROTO_TCP,
    )
    try:
      if bindAddr(result, ai.ai_addr, ai.ai_addrlen.SockLen) < 0:
        raiseOSError(osLastError())
    finally:
      freeAddrInfo(ai)

    if nativesockets.listen(result, listenBacklogLen) < 0:
      raiseOSError(osLastError())
  except OSError as e:
    result.close()
    raise e

when defined(windows) and not defined(nimdoc):
  proc acceptClientWindows(
    listenerSocket: SocketHandle
  ): tuple[socket: SocketHandle, remoteAddress: string] {.raises: [], gcsafe.} =
    ## Raw `winlean.accept` into `Sockaddr_storage` so IPv6 peer addresses are
    ## never truncated and `WSAEWOULDBLOCK` is not clobbered by `setInheritable`.
    var
      sockAddr: Sockaddr_storage
      addrLen = sizeof(sockAddr).SockLen
    let socket = winlean.accept(
      listenerSocket,
      cast[ptr SockAddr](sockAddr.addr),
      addrLen.addr
    )
    if socket == osInvalidSocket:
      return (osInvalidSocket, "")
    let sockAddrStr = addrStringOrEmpty(cast[ptr SockAddr](sockAddr.addr))
    (socket, sockAddrStr)

when defined(posix) and not defined(nimdoc):
  proc selectorFdCeiling*(): int {.raises: [], gcsafe.} =
    ## First descriptor number std/selectors refuses to register: its checkFd
    ## raises for `fd >= maxDescriptors()`, which is RLIMIT_NOFILE's soft limit
    ## minus one. The reactor reads it once, when it creates its selector.
    var lim: RLimit
    if getrlimit(RLIMIT_NOFILE, lim) == 0:
      result = int(lim.rlim_cur) - 1
    else:
      result = high(int)

  proc refuseAboveSelectorCeiling(
    socket: SocketHandle, selectorCeiling: int
  ): SocketHandle {.raises: [], gcsafe.} =
    ## An accepted socket the reactor's selector would refuse is dropped there
    ## silently. Close it here and report it as the EMFILE it is, so the caller
    ## logs the accept failure and backs off like any descriptor exhaustion.
    if socket == osInvalidSocket or int(socket) < selectorCeiling:
      return socket
    socket.close()
    errno = EMFILE
    osInvalidSocket
else:
  proc selectorFdCeiling*(): int {.raises: [], gcsafe.} = high(int)

proc acceptClient*(
  server: Server,
  listenerSocket: SocketHandle,
  selectorCeiling: int
): tuple[socket: SocketHandle, remoteAddress: string] {.raises: [], gcsafe.} =
  ## Non-clobbering single-connection accept returning `(osInvalidSocket, "")`
  ## with `osLastError()` intact on failure/EAGAIN/WSAEWOULDBLOCK.
  when defined(posix) and not defined(nimdoc):
    var
      sockAddr: Sockaddr_storage
      addrLen = sizeof(sockAddr).SockLen
    let accepted =
      when defined(linux):
        accept4(
          listenerSocket,
          cast[ptr SockAddr](sockAddr.addr),
          addrLen.addr,
          SOCK_CLOEXEC or SOCK_NONBLOCK
        )
      else:
        posix.accept(
          listenerSocket,
          cast[ptr SockAddr](sockAddr.addr),
          addrLen.addr
        )
    let socket = refuseAboveSelectorCeiling(accepted, selectorCeiling)
    let sockAddrStr =
      if socket == osInvalidSocket: ""
      elif server.impl.unixListener: "unix"
      else:
        try:
          getAddrString(cast[ptr SockAddr](sockAddr.addr))
        except CatchableError:
          ""
    (socket, sockAddrStr)
  elif defined(windows) and not defined(nimdoc):
    acceptClientWindows(listenerSocket)
  else:
    try:
      listenerSocket.accept()
    except CatchableError:
      (osInvalidSocket, "")
