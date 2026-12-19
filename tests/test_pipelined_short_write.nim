## Pipelined responses: one scatter-gather send moves several queued buffers,
## and a short write charges each buffer with exactly the bytes the kernel
## accepted before the reader drains the rest.

import qummy/private/[response_io, server_types], std/[deques, nativesockets, os, strutils]
when defined(posix):
  import std/posix

when defined(posix):
  signal(SIGPIPE, SIG_IGN)

  proc makePair(): tuple[writer, reader: SocketHandle] =
    var fds: array[0 .. 1, cint]
    doAssert socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0
    result.writer = SocketHandle(fds[0])
    result.reader = SocketHandle(fds[1])
    result.writer.setBlocking(false)
    result.reader.setBlocking(false)
    result.writer.setSockOptInt(SOL_SOCKET, SO_SNDBUF, 4096)
    result.reader.setSockOptInt(SOL_SOCKET, SO_RCVBUF, 4096)

  proc pull(reader: SocketHandle, got: var string) =
    var chunk = newString(4096)
    while true:
      let n = reader.recv(chunk[0].addr, chunk.len.cint, 0)
      if n <= 0: break
      got.add chunk[0 ..< n]

  proc addResponse(entry: var DataEntry, expected: var string,
      b1: string, b2 = "") =
    var buf = OutgoingBuffer()
    buf.buffer1 = b1
    buf.buffer2 = b2
    expected.add b1
    expected.add b2
    entry.outgoingBuffers.addLast(move buf)

  block: # three small buffers leave in one call
    let (writer, reader) = makePair()
    defer:
      writer.close()
      reader.close()
    var
      entry = DataEntry(kind: ClientSocketEntry)
      expected = ""
    addResponse(entry, expected, repeat('a', 12))
    addResponse(entry, expected, repeat('b', 20), repeat('c', 7))
    addResponse(entry, expected, repeat('d', 33))
    doAssert trySendBatch(nil, writer, entry) == srSent
    for buf in entry.outgoingBuffers:
      doAssert buf.bytesSent == buf.buffer1.len + buf.buffer2.len,
        "batch did not send every queued buffer: " & $buf.bytesSent
    var got = ""
    pull(reader, got)
    doAssert got == expected, repr(got)
    echo "  three queued buffers in one call: ok"

  block: # a small send buffer makes the first call a short write
    let (writer, reader) = makePair()
    defer:
      writer.close()
      reader.close()
    var
      entry = DataEntry(kind: ClientSocketEntry)
      expected = ""
    addResponse(entry, expected, repeat('H', 64))
    addResponse(entry, expected, repeat('B', 256 * 1024), repeat('C', 256 * 1024))
    addResponse(entry, expected, repeat('T', 1024))
    doAssert trySendBatch(nil, writer, entry) == srSent
    doAssert entry.outgoingBuffers[0].bytesSent == 64,
      "short write did not finish the first buffer"
    let middle = entry.outgoingBuffers[1].bytesSent
    doAssert middle > 0 and middle < 256 * 1024,
      "expected a partial second buffer, got " & $middle
    doAssert entry.outgoingBuffers[2].bytesSent == 0,
      "short write reached a buffer past its iovec"
    var
      got = ""
      spins = 0
    while got.len < expected.len and spins < 20000:
      pull(reader, got)
      if got.len == expected.len: break
      let r = trySendBatch(nil, writer, entry)
      doAssert r in {srSent, srWouldBlock}, $r
      if r == srWouldBlock:
        os.sleep(1)
        inc spins
    var totalSent = 0
    for buf in entry.outgoingBuffers:
      totalSent += buf.bytesSent
    doAssert totalSent == expected.len,
      "bytesSent " & $totalSent & " != wire length " & $expected.len
    doAssert got == expected, "wire mismatch after short writes"
    echo "  short write advances each buffer exactly: ok"
else:
  echo "test_pipelined_short_write: skipped, needs POSIX"
echo "Done"
