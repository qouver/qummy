## Internal socket listener and TCP socket option helpers.

import common, server_types, std/[nativesockets, os]

when defined(linux) and not defined(nimdoc):
  import std/posix
  when not declared(SO_REUSEPORT):
    let SO_REUSEPORT
      {.importc: "SO_REUSEPORT", header: "<sys/socket.h>".}: cint
elif defined(windows):
  from std/winlean import TCP_NODELAY
elif defined(posix):
  when defined(macosx) and not defined(nimdoc):
    from std/posix import TCP_NODELAY, SO_NOSIGPIPE, IPPROTO_IPV6, IPV6_V6ONLY
  else:
    from std/posix import TCP_NODELAY, IPPROTO_IPV6, IPV6_V6ONLY

proc setNoDelay*(
  server: Server,
  socket: SocketHandle
) {.inline, raises: [].} =
  try:
    socket.setSockOptInt(Protocol.IPPROTO_TCP.int, TCP_NODELAY.int, 1)
  except Exception as e:
    # A Defect is caught too: losing TCP_NODELAY costs latency, an exception
    # out of here would cost the connection.
    server.log(
      ErrorLevel,
      "Error setting TCP_NODELAY: ", e.msg
    )

proc setNoSigPipe*(
  server: Server,
  socket: SocketHandle
) {.inline, raises: [].} =
  when defined(macosx) and not defined(nimdoc):
    try:
      socket.setSockOptInt(SOL_SOCKET, SO_NOSIGPIPE, 1)
    except Exception as e:
      server.log(
        ErrorLevel,
        "Error setting SO_NOSIGPIPE: ", e.msg
      )

proc listenerBindTarget*(
  address: string
): tuple[address: string, domain: Domain] {.raises: [].} =
  let normalized =
    if address.len >= 2 and address[0] == '[' and address[^1] == ']':
      address[1 .. ^2]
    else:
      address
  let domain =
    if ':' in normalized: Domain.AF_INET6
    else: Domain.AF_INET
  (normalized, domain)

proc createListenerSocket*(
  address: string,
  port: Port,
  reusePort: bool
): SocketHandle {.raises: [OSError].} =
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
