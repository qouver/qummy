## PERF-7: `AF_UNIX` listeners. The safety rules are the test: a stale socket
## is replaced, a live one is never hijacked, a regular file is never deleted,
## and the file is only unlinked by the server that bound it.

import qummy, qummy/private/listener, ./raw_ws
import std/[nativesockets, os, strutils]
when defined(posix):
  import std/posix

when defined(posix):
  proc socketPath(): string = "/tmp/qummy_test_" & $getCurrentProcessId() & ".sock"

  proc connectUnix(path: string): SocketHandle =
    result = posix.socket(AF_UNIX.cint, SOCK_STREAM.cint, 0.cint)
    doAssert result != osInvalidSocket
    var address = makeUnixAddr(path)
    doAssert posix.connect(
      result, cast[ptr SockAddr](addr address), sizeof(Sockaddr_un).SockLen
    ) == 0, "connect failed: " & osErrorMsg(osLastError())

  proc ask(path: string, requestLine: string): string =
    ## One request over a fresh Unix stream connection.
    let socket = connectUnix(path)
    try:
      socket.sendAll(requestLine)
      result = socket.recvUntilClose()
    finally:
      discard posix.close(socket)

  proc handler(request: Request) =
    case request.uri:
    of "/unix":
      request.respond(200, body = "over unix: " & request.remoteAddress)
    of "/ws":
      let websocket = request.upgradeToWebSocket()
      websocket.send("hello ws")
    else:
      request.respond(404)

  proc websocketHandler(
    websocket: WebSocket,
    event: WebSocketEvent,
    message: Message
  ) =
    if event == MessageEvent:
      websocket.send(message.data)

  proc socketFileExists(path: string): bool =
    ## `fileExists` is true only for regular files, so a socket needs `lstat`.
    var st: Stat
    lstat(path.cstring, st) == 0

  proc cleanup() =
    var st: Stat
    if lstat(socketPath().cstring, st) == 0:
      discard unlink(socketPath().cstring)

  proc bindStaleSocketFile() =
    ## A socket file with nothing listening behind it.
    let stale = posix.socket(AF_UNIX.cint, SOCK_STREAM.cint, 0.cint)
    doAssert stale != osInvalidSocket
    var address = makeUnixAddr(socketPath())
    doAssert bindAddr(
      stale, cast[ptr SockAddr](addr address), sizeof(Sockaddr_un).SockLen
    ) == 0
    discard posix.close(stale)

  cleanup()

  block regularFileIsNeverReplaced:
    writeFile(socketPath(), "not a socket")
    doAssertRaises QummyError:
      discard createUnixListenerSocket(socketPath(), 0o660)
    doAssert readFile(socketPath()) == "not a socket"
    removeFile(socketPath())

  block staleSocketIsReplaced:
    bindStaleSocketFile()
    doAssert socketFileExists(socketPath())
    let socket = createUnixListenerSocket(socketPath(), 0o600)
    doAssert socket != osInvalidSocket
    discard posix.close(socket)
    cleanup()

  let first = newServer(handler, websocketHandler)
  let second = newServer(handler, websocketHandler)
  var firstThread: Thread[void]

  proc serveFirst() {.thread.} =
    first.serveUnix(socketPath())

  createThread(firstThread, serveFirst)
  first.waitUntilReady()
  doAssert socketFileExists(socketPath())

  block permissionBitsAreApplied:
    var st: Stat
    doAssert lstat(socketPath().cstring, st) == 0
    doAssert (st.st_mode and 0o777.Mode) == 0o660.Mode,
      "mode was 0o" & toOct(st.st_mode.int, 3)

  block httpOverUnixSocketReportsTheUnixPeer:
    let response = ask(socketPath(),
      "GET /unix HTTP/1.1\r\nHost: unix\r\nConnection: close\r\n\r\n")
    doAssert response.contains("HTTP/1.1 200"), response
    doAssert response.contains("over unix: unix"), response

  block liveSocketIsNeverHijacked:
    doAssertRaises QummyError:
      second.serveUnix(socketPath())
    # The first server is still healthy after the refusal.
    let stillUp = ask(socketPath(),
      "GET /unix HTTP/1.1\r\nHost: unix\r\nConnection: close\r\n\r\n")
    doAssert stillUp.contains("HTTP/1.1 200"), stillUp

  block websocketUpgradeWorksOverUnixSocket:
    let socket = connectUnix(socketPath())
    try:
      socket.sendAll(handshakeRequest())
      let head = socket.readUntil("\r\n\r\n")
      doAssert head.startsWith("HTTP/1.1 101"), repr(head)
      socket.sendAll(clientFrame(0x1, "hi"))
      # The upgrade handler sends "hello ws" first, then echoes the text frame.
      let reply = socket.readUntil("\x81\x02hi")
      doAssert reply.contains("\x81\x02hi"), "reply was " & repr(reply)
    finally:
      discard posix.close(socket)

  first.close()
  joinThread(firstThread)
  doAssert not socketFileExists(socketPath()), "close() must unlink the owned socket"

  block replacedSocketFileIsNotUnlinkedByTheOldOwner:
    # Take the path with a new server, then ask the previous owner to clean up
    # with its stale (dev, ino): the replacement's file must survive.
    # Bind the replacement before unlinking the original so filesystems that
    # reuse freed inodes immediately (tmpfs/ext4) assign a distinct st_ino.
    var before: Stat
    doAssert not socketFileExists(socketPath())
    bindStaleSocketFile()
    doAssert lstat(socketPath().cstring, before) == 0
    let replacementPath = socketPath() & ".next"
    discard unlink(replacementPath.cstring)
    let replacement = posix.socket(AF_UNIX.cint, SOCK_STREAM.cint, 0.cint)
    doAssert replacement != osInvalidSocket
    var replacementAddr = makeUnixAddr(replacementPath)
    doAssert bindAddr(
      replacement,
      cast[ptr SockAddr](addr replacementAddr),
      sizeof(Sockaddr_un).SockLen
    ) == 0
    discard posix.close(replacement)
    proc cRename(oldpath, newpath: cstring): cint {.importc: "rename", header: "<stdio.h>".}
    doAssert cRename(replacementPath.cstring, socketPath().cstring) == 0
    var after: Stat
    doAssert lstat(socketPath().cstring, after) == 0
    doAssert before.st_dev != after.st_dev or before.st_ino != after.st_ino
    unlinkUnixSocketIfOwned(socketPath(), before.st_dev.uint64, before.st_ino.uint64)
    doAssert socketFileExists(socketPath()), "a stale (dev, ino) must not unlink"
    unlinkUnixSocketIfOwned(socketPath(), after.st_dev.uint64, after.st_ino.uint64)
    doAssert not socketFileExists(socketPath()), "the owning (dev, ino) must unlink"

  block multiReactorServeUnixHandlesRequests:
    var cfg = defaultServerConfig()
    cfg.ioThreads = 2
    let mrServer = newServer(handler, config = cfg)
    var mrThread: Thread[void]
    proc serveMr() {.thread.} =
      mrServer.serveUnix(socketPath())
    createThread(mrThread, serveMr)
    mrServer.waitUntilReady()
    for i in 0 ..< 8:
      let response = ask(socketPath(),
        "GET /unix HTTP/1.1\r\nHost: unix\r\nConnection: close\r\n\r\n")
      doAssert response.contains("HTTP/1.1 200"), "mr req " & $i & ": " & response
      doAssert response.contains("over unix: unix"), "mr req " & $i & ": " & response
    mrServer.close()
    joinThread(mrThread)
    doAssert not socketFileExists(socketPath()), "multi-reactor close() must unlink socket"

  block invalidUnixPathsFailCleanly:
    for badPath in [
      "",
      "/" & repeat('a', 120) & ".sock",
      "/nonexistent_qummy_dir_xyz/test.sock"
    ]:
      let badServer = newServer(handler)
      doAssertRaises QummyError:
        badServer.serveUnix(badPath)

  # `second` was already destroyed by the failed `serveUnix` call above.
  cleanup()
  echo "test_unix_socket: PASS"
else:
  echo "test_unix_socket: skipped, needs POSIX"
