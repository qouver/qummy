## Internal receive-buffer helpers shared by the HTTP and WebSocket connection
## modules.

import server_types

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
