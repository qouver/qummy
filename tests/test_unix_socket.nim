## PERF-7: `AF_UNIX` listeners. The safety rules are the test: a stale socket
## is replaced, a live one is never hijacked, a regular file is never deleted,
## and the file is only unlinked by the server that bound it.

import qummy, qummy/listener, ./raw_tcp
import std/[nativesockets, os, strutils]
when defined(posix):
  import std/posix

when defined(posix):
  proc socketPath(): string = "/tmp/qummy_test_" & $getCurrentProcessId() & ".sock"

  proc ask(path: string, requestLine: string): string =
    ## One request over a fresh Unix stream connection.
    let socket = posix.socket(AF_UNIX.cint, SOCK_STREAM.cint, 0.cint)
    doAssert socket != osInvalidSocket
    try:
      var address = makeUnixAddr(path)
      doAssert posix.connect(
        socket, cast[ptr SockAddr](addr address), sizeof(Sockaddr_un).SockLen
      ) == 0, "connect failed: " & osErrorMsg(osLastError())
      doAssert socket.send(requestLine.cstring, requestLine.len.cint, 0) ==
        requestLine.len.cint
      var buffer = newString(4096)
      while true:
        var readable = @[socket]
        if selectRead(readable, 3000) == 0:
          break
        let n = socket.recv(buffer[0].addr, buffer.len.cint, 0)
        if n <= 0:
          break
        result.add buffer[0 ..< n]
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
    var raised = false
    try:
      discard createUnixListenerSocket(socketPath(), 0o660)
    except QummyError:
      raised = true
    doAssert raised, "a regular file must not be replaced"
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
    var raised = false
    try:
      second.serveUnix(socketPath())
    except QummyError:
      raised = true
    doAssert raised, "a live listening socket must not be hijacked"
    # The first server is still healthy after the refusal.
    let stillUp = ask(socketPath(),
      "GET /unix HTTP/1.1\r\nHost: unix\r\nConnection: close\r\n\r\n")
    doAssert stillUp.contains("HTTP/1.1 200"), stillUp

  block websocketUpgradeWorksOverUnixSocket:
    let socket = posix.socket(AF_UNIX.cint, SOCK_STREAM.cint, 0.cint)
    doAssert socket != osInvalidSocket
    try:
      var address = makeUnixAddr(socketPath())
      doAssert posix.connect(
        socket, cast[ptr SockAddr](addr address), sizeof(Sockaddr_un).SockLen
      ) == 0
      let handshake = "GET /ws HTTP/1.1\r\nHost: unix\r\nConnection: Upgrade\r\n" &
        "Upgrade: websocket\r\nSec-WebSocket-Version: 13\r\n" &
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
      doAssert socket.send(handshake.cstring, handshake.len.cint, 0) ==
        handshake.len.cint
      var buffer = newString(4096)
      var readable = @[socket]
      doAssert selectRead(readable, 3000) > 0
      let got = socket.recv(buffer[0].addr, buffer.len.cint, 0)
      doAssert got > 0 and buffer[0 ..< got].startsWith("HTTP/1.1 101"),
        repr(buffer[0 ..< max(got, 0)])
      # A masked text frame "hi" from the client, RFC 6455 5.3.
      let frame = "\x81\x82\x01\x02\x03\x04" & char(ord('h') xor 1) &
        char(ord('i') xor 2)
      doAssert socket.send(frame.cstring, frame.len.cint, 0) == frame.len.cint
      # The upgrade handler sends "hello ws" first, then echoes the text frame.
      var reply = ""
      var more = newString(4096)
      for _ in 0 ..< 4:
        var again = @[socket]
        if selectRead(again, 3000) == 0:
          break
        let n = socket.recv(more[0].addr, more.len.cint, 0)
        if n <= 0:
          break
        reply.add more[0 ..< n]
        if reply.contains("\x81\x02hi"):
          break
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
      var failed = false
      try:
        badServer.serveUnix(badPath)
      except QummyError:
        failed = true
      doAssert failed, "expected QummyError for path: " & badPath

  # `second` was already destroyed by the failed `serveUnix` call above.
  cleanup()
  echo "test_unix_socket: PASS"
else:
  echo "test_unix_socket: skipped, needs POSIX"
