## Internal receive-buffer helpers shared by the HTTP and WebSocket connection
## modules.

import server_types

const
  wsFrameHeaderMax = 14 # 2-byte head, 8-byte extended length, 4-byte mask

proc consumeRecvBuf*(
  dataEntry: DataEntry,
  consumed: int
) {.inline, raises: [], gcsafe.} =
  ## Shifts unread bytes in `recvBuf` left by `consumed` bytes.
  let bytesRemaining = dataEntry.bytesReceived - consumed
  if bytesRemaining > 0:
    moveMem( # overlap-shift-guard
      dataEntry.recvBuf[0].addr,
      dataEntry.recvBuf[consumed].addr,
      bytesRemaining
    )
  dataEntry.bytesReceived = bytesRemaining

proc growCapped*(
  buf: var string,
  used, need, cap: int
) {.inline, raises: [], gcsafe.} =
  ## Grows `buf` to hold `need` bytes, keeping its first `used` bytes. Doubles
  ## for amortisation but clamps at `cap` into an exact allocation: setLen adds
  ## its own geometric slack, which let a buffer reach 2x the cap.
  if buf.len >= need:
    return
  var grown = newString(min(max(buf.len * 2, need), cap))
  if used > 0:
    copyMem(grown[0].addr, buf[0].addr, used)
  buf = move grown

proc recvRoom*(reactor: Reactor, dataEntry: DataEntry): int {.inline, raises: [], gcsafe.} =
  ## Returns how many bytes the next recv may fill, growing `recvBuf` toward the
  ## connection cap. Zero means the buffer is full at the cap; the caller must
  ## not recv then, because a zero-length recv reads as end of stream.
  let cap =
    if dataEntry.upgradedToWebSocket:
      reactor.server.config.maxMessageLen + wsFrameHeaderMax
    else:
      # The extra byte lets the parser reject a head one byte past maxHeadersLen.
      reactor.server.config.maxHeadersLen + reactor.server.config.maxBodyLen + 1
  if dataEntry.recvBuf.len == 0:
    dataEntry.recvBuf = reactor.acquireRecvBuf()
  elif dataEntry.bytesReceived == dataEntry.recvBuf.len and dataEntry.recvBuf.len < cap:
    dataEntry.recvBuf.growCapped(dataEntry.bytesReceived, dataEntry.recvBuf.len + 1, cap)
  max(min(dataEntry.recvBuf.len, cap) - dataEntry.bytesReceived, 0)
