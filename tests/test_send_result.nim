## AUD-STB-04: `trySendHead` distinguishes progress (`srSent`), transient
## backpressure (`srWouldBlock`), and real socket errors (`srError`).

include qummy
import std/deques
from std/strutils import repeat

when defined(posix):
  from std/posix import signal, SIGPIPE, SIG_IGN, SO_RCVBUF, SO_SNDBUF

proc makeSocketPair(): (SocketHandle, SocketHandle) =
  let listener = createNativeSocket(
    Domain.AF_INET, SockType.SOCK_STREAM, Protocol.IPPROTO_TCP, false
  )
  doAssert listener != osInvalidSocket
  try:
    listener.setSockOptInt(SOL_SOCKET, SO_REUSEADDR, 1)
    let ai = getAddrInfo(
      "127.0.0.1", Port(0), Domain.AF_INET, SockType.SOCK_STREAM,
      Protocol.IPPROTO_TCP
    )
    try:
      doAssert bindAddr(listener, ai.ai_addr, ai.ai_addrlen.SockLen) == 0
    finally:
      freeAddrInfo(ai)
    doAssert nativesockets.listen(listener, 1) == 0
    let (_, boundPort) = listener.getLocalAddr(Domain.AF_INET)

    let client = createNativeSocket(
      Domain.AF_INET, SockType.SOCK_STREAM, Protocol.IPPROTO_TCP, false
    )
    doAssert client != osInvalidSocket
    when defined(posix):
      client.setSockOptInt(SOL_SOCKET, SO_RCVBUF, 4096)
    let cai = getAddrInfo(
      "127.0.0.1", boundPort, Domain.AF_INET, SockType.SOCK_STREAM,
      Protocol.IPPROTO_TCP
    )
    try:
      doAssert client.connect(cai.ai_addr, cai.ai_addrlen.SockLen) == 0
    finally:
      freeAddrInfo(cai)

    let (accepted, _) = listener.accept()
    doAssert accepted != osInvalidSocket
    accepted.setBlocking(false)
    when defined(posix):
      accepted.setSockOptInt(SOL_SOCKET, SO_SNDBUF, 4096)
    result = (accepted, client)
  finally:
    listener.close()

when defined(posix):
  signal(SIGPIPE, SIG_IGN)

block:
  let (writer, reader) = makeSocketPair()
  try:
    let entry = DataEntry(kind: ClientSocketEntry)
    var buf = OutgoingBuffer()
    buf.buffer1 = repeat('a', 4 * 1024 * 1024)
    entry.outgoingBuffers.addLast(move buf)

    # First send makes progress (srSent).
    let first = trySendHead(nil, writer, entry)
    doAssert first == srSent, "expected srSent, got " & $first
    doAssert entry.outgoingBuffers.peekFirst().bytesSent > 0

    # Keep sending without reading until the kernel send buffer fills -> srWouldBlock.
    var sawWouldBlock = false
    var prevSent = entry.outgoingBuffers.peekFirst().bytesSent
    for _ in 0 ..< 1000:
      let r = trySendHead(nil, writer, entry)
      if r == srWouldBlock:
        sawWouldBlock = true
        doAssert entry.outgoingBuffers.peekFirst().bytesSent == prevSent,
          "bytesSent must not advance on srWouldBlock"
        break
      doAssert r == srSent, "unexpected result while filling buffer: " & $r
      prevSent = entry.outgoingBuffers.peekFirst().bytesSent
      if entry.outgoingBuffers.peekFirst().bytesSent ==
        entry.outgoingBuffers.peekFirst().buffer1.len:
        entry.outgoingBuffers.peekFirst().bytesSent = 0
        prevSent = 0
    doAssert sawWouldBlock, "failed to trigger srWouldBlock on full send buffer"
    echo "  full send buffer: srWouldBlock without advancing bytesSent"

    # Closing the reader and writing into a closed peer yields srError.
    reader.close()
    sleep(20)
    var sawError = false
    for _ in 0 ..< 1000:
      if entry.outgoingBuffers.peekFirst().bytesSent ==
        entry.outgoingBuffers.peekFirst().buffer1.len:
        entry.outgoingBuffers.peekFirst().bytesSent = 0
      let r = trySendHead(nil, writer, entry)
      if r == srError:
        sawError = true
        break
      if r == srWouldBlock:
        sleep(10)
    doAssert sawError, "expected srError after peer closed"
    echo "  closed peer: srError"
  finally:
    writer.close()

echo "Done"
