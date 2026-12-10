## PERF-1..6: kernel-assisted `sendfile` and `staticDirHandler`.
##
## The cases that matter are the ones a naive implementation gets wrong: macOS
## returning EAGAIN after accepting bytes, a file truncated under a promised
## `Content-Length`, a reader that trickles, and a symlink that points outside
## the root after the name was checked.

import qummy, qummy/static_files, ./raw_tcp
import std/[nativesockets, os, sequtils, strutils]
when defined(posix):
  import std/posix

when defined(posix):
  const port = Port(8310)

  proc testDir(): string = "/tmp/qummy_sendfile_test_" & $getCurrentProcessId()
  proc outsideDir(): string = "/tmp/qummy_sendfile_outside_" & $getCurrentProcessId()

  proc makeFile(path, content: string) =
    writeFile(path, content)

  proc setupFiles() =
    if dirExists(testDir()):
      removeDir(testDir())
    if dirExists(outsideDir()):
      removeDir(outsideDir())
    createDir(testDir())
    createDir(outsideDir() / "nested")
    var big = newString(4 * 1024 * 1024)
    for i in 0 ..< big.len:
      big[i] = char((i * 31 + i div 251) and 0xFF)
    makeFile(testDir() / "big.bin", big)
    makeFile(testDir() / "empty.txt", "")
    makeFile(testDir() / "small.txt", "hello static")
    makeFile(testDir() / "foo.txt", "prefix sibling")
    makeFile(testDir() / "a+b.txt", "plus literal")
    makeFile(testDir() / "index.html", "<h1>index</h1>")
    makeFile(testDir() / "sub", "not a directory")
    createDir(testDir() / "dir")
    makeFile(testDir() / "trunc.bin", repeat('T', 512 * 1024))
    makeFile(testDir() / "dir" / "index.html", "<h1>dir index</h1>")
    makeFile(testDir() / ".env", "SECRET=1")
    makeFile(outsideDir() / "secret.txt", "outside")
    when defined(posix):
      discard symlink(
        (outsideDir() / "secret.txt").cstring, (testDir() / "escape").cstring
      )
      discard symlink("small.txt".cstring, (testDir() / "inside-link").cstring)
      discard mkfifo((testDir() / "pipe").cstring, 0.Mode)

  setupFiles()

  proc countOpenFds(): int =
    ## Open descriptors of this process. Linux and macOS both expose the live
    ## descriptor set as a directory; the count includes the enumeration itself,
    ## which is why the assertion allows a small constant slack.
    let dir = if dirExists("/proc/self/fd"): "/proc/self/fd" else: "/dev/fd"
    for _, _ in walkDir(dir):
      inc result

  let server = newServer(staticDirHandler(testDir(), "/static"))

  proc clientProc() {.thread.} =
    server.waitUntilReady()

    block fourMegabytesMatchByHash:
      let raw = exchange(port,
        "GET /static/big.bin HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      doAssert raw.startsWith("HTTP/1.1 200"), raw[0 ..< 60]
      doAssert raw.contains("Content-Length: 4194304"), raw[0 ..< 300]
      doAssert raw.contains("Accept-Ranges: bytes")
      doAssert raw.contains("Content-Type: application/octet-stream")
      let body = raw[raw.find("\r\n\r\n") + 4 .. ^1]
      doAssert body.len == 4 * 1024 * 1024, $body.len
      doAssert body == readFile(testDir() / "big.bin")
      doAssert server.bytesWritten() >= 4 * 1024 * 1024,
        "sendfile bytes not counted in bytesWritten: " & $server.bytesWritten()

    block emptyFileIsZeroLength:
      let raw = exchange(port,
        "GET /static/empty.txt HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      doAssert raw.startsWith("HTTP/1.1 200"), raw
      doAssert raw.contains("Content-Length: 0"), raw
      doAssert bodyOf(raw) == ""

    block headSendsHeadersWithoutBody:
      let raw = exchange(port,
        "HEAD /static/small.txt HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      doAssert raw.startsWith("HTTP/1.1 200"), raw
      doAssert raw.contains("Content-Length: 12"), raw
      doAssert not raw.contains("hello static"), raw

    block directoryServesItsIndex:
      let raw = exchange(port,
        "GET /static/dir/ HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      # A path that is a directory serves its index file.
      doAssert raw.contains("HTTP/1.1 200"), raw
      doAssert raw.contains("text/html"), raw

    block etagProduces304AndRangeProduces206:
      let first = exchange(port,
        "GET /static/small.txt HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      let etag = first.split("\r\n").filterIt(it.startsWith("ETag: "))[0][6 .. ^1]
      doAssert etag.startsWith("W/\""), "weak ETag must carry W/ prefix: " & etag
      let lastMod =
        first.split("\r\n").filterIt(it.startsWith("Last-Modified: "))[0][15 .. ^1]
      # IMF-fixdate is always 29 chars: "Thu, 01 Jan 1970 00:00:00 GMT"
      doAssert lastMod.len == 29 and lastMod.endsWith(" GMT"),
        "bad IMF-fixdate Last-Modified: " & lastMod
      let notModified = exchange(port,
        "GET /static/small.txt HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n" &
        "If-None-Match: " & etag & "\r\n\r\n")
      doAssert notModified.contains("HTTP/1.1 304"), notModified
      doAssert bodyOf(notModified) == ""

      let notModifiedSince = exchange(port,
        "GET /static/small.txt HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n" &
        "If-Modified-Since: " & lastMod & "\r\n\r\n")
      doAssert notModifiedSince.contains("HTTP/1.1 304"), notModifiedSince
      doAssert bodyOf(notModifiedSince) == ""

      let weakIfRange = exchange(port,
        "GET /static/small.txt HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n" &
        "Range: bytes=0-4\r\nIf-Range: " & etag & "\r\n\r\n")
      doAssert weakIfRange.startsWith("HTTP/1.1 200"), weakIfRange
      doAssert bodyOf(weakIfRange) == "hello static"

      let dateIfRangeMatch = exchange(port,
        "GET /static/small.txt HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n" &
        "Range: bytes=0-4\r\nIf-Range: " & lastMod & "\r\n\r\n")
      doAssert dateIfRangeMatch.startsWith("HTTP/1.1 206"), dateIfRangeMatch
      doAssert bodyOf(dateIfRangeMatch) == "hello"

      let dateIfRangeMismatch = exchange(port,
        "GET /static/small.txt HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n" &
        "Range: bytes=0-4\r\nIf-Range: Thu, 01 Jan 1970 00:00:00 GMT\r\n\r\n")
      doAssert dateIfRangeMismatch.startsWith("HTTP/1.1 200"), dateIfRangeMismatch
      doAssert bodyOf(dateIfRangeMismatch) == "hello static"

      let plusFile = exchange(port,
        "GET /static/a+b.txt HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      doAssert plusFile.startsWith("HTTP/1.1 200"), plusFile
      doAssert bodyOf(plusFile) == "plus literal"

      let badPrefix = exchange(port,
        "GET /staticfoo.txt HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      doAssert badPrefix.startsWith("HTTP/1.1 404"), badPrefix

      let methodNotAllowed = exchange(port,
        "POST /static/small.txt HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\n" &
        "Connection: close\r\n\r\n")
      doAssert methodNotAllowed.startsWith("HTTP/1.1 405"), methodNotAllowed
      doAssert methodNotAllowed.contains("Allow: GET, HEAD"), methodNotAllowed

      let partial = exchange(port,
        "GET /static/small.txt HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n" &
        "Range: bytes=0-4\r\n\r\n")
      doAssert partial.contains("HTTP/1.1 206"), partial
      doAssert partial.contains("Content-Range: bytes 0-4/12"), partial
      doAssert bodyOf(partial) == "hello"

      let openEnded = exchange(port,
        "GET /static/small.txt HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n" &
        "Range: bytes=6-\r\n\r\n")
      doAssert openEnded.contains("HTTP/1.1 206"), openEnded
      doAssert bodyOf(openEnded) == "static"

      let suffix = exchange(port,
        "GET /static/small.txt HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n" &
        "Range: bytes=-6\r\n\r\n")
      doAssert suffix.contains("HTTP/1.1 206"), suffix
      doAssert bodyOf(suffix) == "static"

      let multi = exchange(port,
        "GET /static/small.txt HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n" &
        "Range: bytes=0-2,4-5\r\n\r\n")
      doAssert multi.contains("HTTP/1.1 200"), multi
      doAssert bodyOf(multi) == "hello static"

      let unsatisfiable = exchange(port,
        "GET /static/small.txt HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n" &
        "Range: bytes=99-200\r\n\r\n")
      doAssert unsatisfiable.contains("HTTP/1.1 416"), repr(unsatisfiable)
      doAssert unsatisfiable.contains("Content-Range: bytes */12"), unsatisfiable

      let overflow = exchange(port,
        "GET /static/small.txt HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n" &
        "Range: bytes=0-99999999999999999999999\r\n\r\n")
      # An overflowing bound is ignored like a malformed one: the whole file, 200.
      doAssert overflow.contains("HTTP/1.1 200"), overflow

    block pathContainmentRejectsEscapes:
      for attack in ["/static/../static/small.txt", "/static/%2e%2e/static/small.txt",
                     "/static/%252e%252e/static/small.txt", "/static/escape",
                     "/static/.env", "/static/%00", "/static/pipe"]:
        let raw = exchange(port,
          "GET " & attack & " HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
        doAssert raw.contains("HTTP/1.1 404") or raw.contains("HTTP/1.1 400"), attack & " -> " & raw
        doAssert not raw.contains("outside"), attack & " leaked outside content"
        doAssert not raw.contains("SECRET=1"), attack & " served a dotfile"

    block symlinkInsideRootIsAllowed:
      let raw = exchange(port,
        "GET /static/inside-link HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      doAssert raw.contains("HTTP/1.1 200"), raw
      doAssert bodyOf(raw) == "hello static"

    block prefixTrickCannotEscape:
      # A sibling directory whose name starts with the root's name must not pass.
      makeFile(testDir() & "_other", "nope")
      let raw = exchange(port,
        "GET /static/../" & (testDir() & "_other").lastPathPart &
        " HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      doAssert raw.contains("HTTP/1.1 404"), raw
      removeFile(testDir() & "_other")

    block fdCountReturnsToBaseline:
      let before = countOpenFds()
      for _ in 0 ..< 50:
        let raw = exchange(port,
          "GET /static/big.bin HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
        doAssert raw.contains("HTTP/1.1 200")
      var after = countOpenFds()
      for _ in 0 ..< 200:
        if after <= before + 4:
          break
        sleep(10)
        after = countOpenFds()
      doAssert after <= before + 4, $before & " -> " & $after

    block truncatedFileClosesConnection:
      # PERF-2: the promised Content-Length is longer than the file after it is
      # truncated mid-transfer. The server must close, not spin.
      let socket = openTcpSocket(port)
      sendAll(socket,
        "GET /static/trunc.bin HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      # Read only the headers, then truncate the file under the transfer.
      var buffer = newString(4096)
      var readable = @[socket]
      discard selectRead(readable, 2000)
      discard socket.recv(buffer[0].addr, buffer.len.cint, 0)
      doAssert posix.truncate((testDir() / "trunc.bin").cstring, 100.Off) == 0
      let (rest, closed) = readUntilEof(socket, 2000)
      socket.close()
      doAssert closed, "the server did not close the truncated transfer"
      doAssert rest.len < 512 * 1024, "the server sent more than the file had"

    block slowReaderGetsEveryByte:
      # PERF-1: a tiny receive window plus delayed reads makes macOS `sendfile`
      # return EAGAIN with bytes already accepted. The offset must still advance
      # by exactly the accepted count, or the file arrives with a gap.
      let socket = openTcpSocket(port, receiveBufferBytes = 4096)
      sendAll(socket,
        "GET /static/big.bin HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      var received = ""
      var buffer = newString(16384)
      while true:
        var readable = @[socket]
        if selectRead(readable, 3000) == 0:
          break
        let n = socket.recv(buffer[0].addr, buffer.len.cint, 0)
        if n <= 0:
          break
        received.add buffer[0 ..< n]
        sleep(1)
      socket.close()
      let body = received[received.find("\r\n\r\n") + 4 .. ^1]
      doAssert body == readFile(testDir() / "big.bin"),
        "slow reader got " & $body.len & " bytes"

    echo "test_sendfile: PASS"
    server.close()

  var clientThread: Thread[void]
  createThread(clientThread, clientProc)
  server.serve(port)
  joinThread(clientThread)
  removeDir(testDir())
  removeDir(outsideDir())
else:
  echo "test_sendfile: skipped, needs POSIX"
