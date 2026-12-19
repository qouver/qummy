## A lone inline response writes immediately through the single-buffer path:
## it never enters the per-pass batch deferral queue. Only a response with
## another request already buffered behind it defers for the parse pass.

import qummy/private/reactor {.all.}
import qummy/private/server_types, std/nativesockets

block loneResponseBypassesBatchQueue:
  deferredFlushes.setLen(0)
  deferResponseFlush = true
  defer:
    deferResponseFlush = false
    deferredFlushes.setLen(0)

  var lone = DataEntry(kind: ClientSocketEntry)
  doAssert not deferResponseForBatch(nil, SocketHandle(1), lone, false, false),
    "a lone response was deferred for batching"
  doAssert deferredFlushes.len == 0,
    "a lone response entered the batch queue"

  var pipelined = DataEntry(kind: ClientSocketEntry)
  pipelined.bytesReceived = 42
  doAssert deferResponseForBatch(nil, SocketHandle(2), pipelined, false, false),
    "a response with a buffered follow-up request was not deferred"
  doAssert deferredFlushes.len == 1, "deferred connection not queued once"
  doAssert deferResponseForBatch(nil, SocketHandle(2), pipelined, false, false)
  doAssert deferredFlushes.len == 1, "deferred connection queued twice"

  doAssert not deferResponseForBatch(nil, SocketHandle(3), pipelined, true, false)
  doAssert not deferResponseForBatch(nil, SocketHandle(4), pipelined, false, true)
  doAssert deferredFlushes.len == 1, "stream or close response entered the batch queue"

echo "  lone response bypasses the batch queue"
echo "Done"
