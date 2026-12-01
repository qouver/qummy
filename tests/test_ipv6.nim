## QUM-012: verifies IPv6 listener binding (`::1`, `::` dual-stack, `ioThreads = 2`)
## with clean `remoteAddress` rendering alongside `127.0.0.1` IPv4 regression.

import qummy, ./raw_tcp
import std/[nativesockets, os]

const port = Port(8151)

type ServeArgs = tuple[server: Server, address: string]

proc openSocket(host: string, domain: Domain, port: Port): SocketHandle =
  result = createNativeSocket(
    domain, SockType.SOCK_STREAM, Protocol.IPPROTO_TCP, false
  )
  if result == osInvalidSocket:
    raiseOSError(osLastError())
  let ai = getAddrInfo(
    host, port, domain, SockType.SOCK_STREAM, Protocol.IPPROTO_TCP
  )
  try:
    if result.connect(ai.ai_addr, ai.ai_addrlen.SockLen) < 0:
      result.close()
      raiseOSError(osLastError())
  finally:
    freeAddrInfo(ai)

proc exchangeOn(host: string, domain: Domain, port: Port, req: string): string =
  let sock = openSocket(host, domain, port)
  try:
    sock.sendAll(req)
    result = sock.recvUntilClose()
  finally:
    sock.close()

proc handler(request: Request) {.gcsafe.} =
  case request.httpMethod
  of "GET":
    request.respond(200, body = "get:" & request.remoteAddress & ":" & request.path)
  of "POST":
    request.respond(200, body = "post:" & request.remoteAddress & ":" & request.body)
  else:
    request.respond(405)

proc serveProc(args: ServeArgs) {.thread.} =
  try:
    args.server.serve(port, args.address)
  except Exception as e:
    stderr.writeLine("serveProc(", args.address, ") failed: ", e.msg)

# 1. IPv6 loopback (::1): GET and POST + remoteAddress rendering.
block:
  let server = newServer(handler, config = serverConfig(workerThreads = 2, shutdownDrainTimeout = 1.0))
  var t: Thread[ServeArgs]
  createThread(t, serveProc, (server, "::1"))
  server.waitUntilReady()

  let getResp = exchangeOn(
    "::1", Domain.AF_INET6, port,
    "GET /hello-v6 HTTP/1.1\r\nHost: [::1]:8151\r\nConnection: close\r\n\r\n"
  )
  doAssert getResp.startsWith("HTTP/1.1 200"), repr(getResp)
  doAssert bodyOf(getResp) == "get:::1:/hello-v6", repr(getResp)

  let postBody = "ipv6-payload-123"
  let postResp = exchangeOn(
    "::1", Domain.AF_INET6, port,
    "POST /echo HTTP/1.1\r\nHost: [::1]:8151\r\nContent-Length: " &
      $postBody.len & "\r\nConnection: close\r\n\r\n" & postBody
  )
  doAssert postResp.startsWith("HTTP/1.1 200"), repr(postResp)
  doAssert bodyOf(postResp) == "post:::1:" & postBody, repr(postResp)

  server.close()
  joinThread(t)
  echo "  IPv6 ::1 GET & POST: ok"

# 2. IPv6 loopback with ioThreads = 2.
block:
  let server = newServer(
    handler,
    config = serverConfig(
      workerThreads = 2,
      ioThreads = 2,
      shutdownDrainTimeout = 1.0
    )
  )
  var t: Thread[ServeArgs]
  createThread(t, serveProc, (server, "::1"))
  server.waitUntilReady()

  for i in 0 ..< 4:
    let resp = exchangeOn(
      "::1", Domain.AF_INET6, port,
      "GET /mr-" & $i & " HTTP/1.1\r\nHost: [::1]:8151\r\nConnection: close\r\n\r\n"
    )
    doAssert resp.startsWith("HTTP/1.1 200"), repr(resp)
    doAssert bodyOf(resp) == "get:::1:/mr-" & $i, repr(resp)

  server.close()
  joinThread(t)
  echo "  IPv6 ::1 multi-reactor (ioThreads=2): ok"

# 3. IPv6 dual-stack wildcard (::): accepts IPv6 ::1 (and IPv4 127.0.0.1 when OS allows).
block:
  let server = newServer(handler, config = serverConfig(workerThreads = 2, shutdownDrainTimeout = 1.0))
  var t: Thread[ServeArgs]
  createThread(t, serveProc, (server, "::"))
  server.waitUntilReady()

  let v6Resp = exchangeOn(
    "::1", Domain.AF_INET6, port,
    "GET /dual-v6 HTTP/1.1\r\nHost: [::1]:8151\r\nConnection: close\r\n\r\n"
  )
  doAssert v6Resp.startsWith("HTTP/1.1 200"), repr(v6Resp)
  doAssert bodyOf(v6Resp) == "get:::1:/dual-v6", repr(v6Resp)

  let v4Resp = exchangeOn(
    "127.0.0.1", Domain.AF_INET, port,
    "GET /dual-v4 HTTP/1.1\r\nHost: 127.0.0.1:8151\r\nConnection: close\r\n\r\n"
  )
  doAssert v4Resp.startsWith("HTTP/1.1 200"), repr(v4Resp)
  doAssert bodyOf(v4Resp) in ["get:127.0.0.1:/dual-v4", "get:::ffff:127.0.0.1:/dual-v4"],
    repr(v4Resp)

  server.close()
  joinThread(t)
  echo "  IPv6 :: dual-stack (::1 + 127.0.0.1): ok"

# 4. IPv4 127.0.0.1 regression.
block:
  let server = newServer(handler, config = serverConfig(workerThreads = 2, shutdownDrainTimeout = 1.0))
  var t: Thread[ServeArgs]
  createThread(t, serveProc, (server, "127.0.0.1"))
  server.waitUntilReady()

  let resp = exchangeOn(
    "127.0.0.1", Domain.AF_INET, port,
    "GET /v4 HTTP/1.1\r\nHost: 127.0.0.1:8151\r\nConnection: close\r\n\r\n"
  )
  doAssert resp.startsWith("HTTP/1.1 200"), repr(resp)
  doAssert bodyOf(resp) == "get:127.0.0.1:/v4", repr(resp)

  server.close()
  joinThread(t)
  echo "  IPv4 127.0.0.1 regression: ok"

echo "Done"
