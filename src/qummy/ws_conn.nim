## Internal WebSocket frame decoding, close-handshake helpers, and pending
## event dispatch.

import common, internal, response_io, server_types, workers, ws_frames, std/[
  atomics, deques, locks, nativesockets, selectors, sets, tables, times
]

proc noteCloseQueued*(
  reactor: Reactor,
  dataEntry: DataEntry
) {.raises: [], gcsafe.} =
  ## A Close frame just moved into the connection's outgoing buffers. The dance
  ## is counted from here, not from when the frame is written: behind a peer
  ## that never reads, the last byte is never written, and the select loop must
  ## still keep waking to enforce `webSocketCloseDeadline`. Counted once per
  ## connection; the teardown decrements it.
  dataEntry.closeFrameQueuedAt = epochTime()
  if not dataEntry.closeDanceCounted:
    dataEntry.closeDanceCounted = true
    inc reactor.closeDancesPending

proc sendCloseFrame*(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  closeConnection: bool,
  code = 0
) {.raises: [IOSelectorsException], gcsafe.} =
  var outgoingBuffer = closeFrame(clientSocket, dataEntry.clientId, code)
  outgoingBuffer.closeConnection = closeConnection
  dataEntry.outgoingBuffers.addLast(move outgoingBuffer)
  reactor.noteCloseQueued(dataEntry)
  if closeConnection:
    # RFC 6455 5.5.1 / 8.1: stop reading and discard buffered bytes once a
    # terminating Close frame is queued so no post-close frames reach handlers.
    dataEntry.wsClosingRead = true
    dataEntry.bytesReceived = 0
    reactor.setSocketEvents(clientSocket, dataEntry, {Write})
  else:
    reactor.setSocketEvents(clientSocket, dataEntry, readableEvents(reactor, dataEntry) + {Write})

proc afterRecvWebSocket*(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry
): bool {.raises: [IOSelectorsException], gcsafe.} =
  let server = reactor.server
  if dataEntry.wsClosingRead:
    dataEntry.bytesReceived = 0
    return false
  if dataEntry.closeFrameSentAt > 0 and
    epochTime() - dataEntry.closeFrameSentAt > webSocketCloseDeadline:
    # The Close frame dance didn't work out, just close the connection.
    # sweepTimeouts enforces the same deadline for a peer that sends nothing.
    return true

  # Try to parse entire frames out of the receive buffer
  while true:
    if dataEntry.bytesReceived < 2:
      return false # Need to receive more bytes

    let
      b0 = dataEntry.recvBuf[0].uint8
      b1 = dataEntry.recvBuf[1].uint8
      fin = (b0 and 0b10000000) != 0
      rsv1 = b0 and 0b01000000
      rsv2 = b0 and 0b00100000
      rsv3 = b0 and 0b00010000
      opcode = b0 and 0b00001111

    if rsv1 != 0 or rsv2 != 0 or rsv3 != 0:
      return true # Per spec this must fail, close the connection

    # Masking bit should be set
    if (b1 and 0b10000000) == 0:
      return true # Per spec, close the connection

    if opcode notin {0x0'u8, 0x1, 0x2, 0x8, 0x9, 0xA}:
      server.log(DebugLevel, "Dropped WebSocket, reserved opcode")
      return true # RFC 6455 5.2: reject reserved/unknown opcodes immediately

    if opcode == 0 and dataEntry.frameState.opcode == 0:
      # Per spec, the first frame must have an opcode > 0
      return true # Close the connection

    if dataEntry.frameState.opcode != 0 and opcode != 0 and
      opcode notin [0x8.uint8, 0x9, 0xA]:
      # Per spec, if we have buffered fragments the opcode must be 0. A control
      # frame is exempt (RFC 6455 5.4): it may land between fragments and is
      # processed there instead of ending the message.
      return true # Close the connection

    var pos = 2

    var payloadLen = (b1 and 0b01111111).int
    if payloadLen <= 125:
      discard
    elif payloadLen == 126:
      if dataEntry.bytesReceived < 4:
        return false # Need to receive more bytes
      var l: uint16
      copyMem(l.addr, dataEntry.recvBuf[pos].addr, 2)
      payloadLen = nativesockets.htons(l).int
      pos += 2
      if payloadLen < 126:
        # RFC 6455 5.2: minimal number of bytes MUST be used to encode length.
        server.log(DebugLevel, "Dropped WebSocket, non-minimal 16-bit length")
        return true
    else:
      if dataEntry.bytesReceived < 10:
        return false # Need to receive more bytes
      # RFC 6455 5.2: all 8 bytes are the length, big-endian. Reading only the
      # low 32 bits let the rest of the declared payload be served as frames of
      # its own (CVE-2026-27889, CVE-2026-43678), so bit 63 and the cap are
      # both checked here, before the frame can move the buffer or grow it.
      var l: uint64
      for i in 0 ..< 8:
        l = (l shl 8) or dataEntry.recvBuf[pos + i].uint8.uint64
      pos += 8
      if l < 65536'u64:
        server.log(DebugLevel, "Dropped WebSocket, non-minimal 64-bit length")
        return true
      if (l and 0x8000_0000_0000_0000'u64) != 0 or
        l > server.maxMessageLen.uint64:
        server.log(DebugLevel, "Dropped WebSocket, message too long")
        return true # Length is illegal or past the cap, close the connection
      payloadLen = l.int

    let isControlFrame = opcode in [0x8.uint8, 0x9, 0xA]
    if isControlFrame and not fin:
      # Per spec, control frames must not be fragmented
      return true # Close the connection
    if payloadLen > 125 and isControlFrame:
      # Per spec, control frames are only allowed payloads up to 125 bytes
      return true # Close the connection

    if not isControlFrame and
      (dataEntry.frameState.frameLen > server.maxMessageLen or
        payloadLen > server.maxMessageLen - dataEntry.frameState.frameLen):
      server.log(DebugLevel, "Dropped WebSocket, message too long")
      return true # Message is too large, close the connection

    if dataEntry.bytesReceived < pos + 4:
      return false # Need to receive more bytes

    var mask: array[4, uint8]
    copyMem(mask.addr, dataEntry.recvBuf[pos].addr, 4)

    pos += 4

    if dataEntry.bytesReceived - pos < payloadLen:
      return false # Need to receive more bytes

    # Unmask the payload
    if payloadLen > 0:
      unmaskPayload(dataEntry.recvBuf.toOpenArray(pos, pos + payloadLen - 1), mask)

    if isControlFrame:
      # RFC 6455 5.4: a control frame is processed where it lands. Its payload
      # never joins the fragmented message, and it leaves the fragment state
      # untouched, so a Ping between fragments neither ends nor corrupts the
      # message being assembled.
      var message: Message
      if payloadLen > 0:
        message.data = dataEntry.recvBuf[pos ..< pos + payloadLen]

      # Remove this frame from the receive buffer
      let controlFrameLen = pos + payloadLen
      if dataEntry.bytesReceived == controlFrameLen:
        dataEntry.bytesReceived = 0
      else:
        moveMem( # overlap-shift-guard
          dataEntry.recvBuf[0].addr,
          dataEntry.recvBuf[controlFrameLen].addr,
          dataEntry.bytesReceived - controlFrameLen
        )
        dataEntry.bytesReceived -= controlFrameLen

      if opcode == 0x8: # Close
        # If we already queued a close, just close the connection
        if dataEntry.closeFrameQueuedAt > 0:
          return true # Close the connection
        # RFC 6455 5.5.1, 7.4.1, 8.1: validate Close payload length, wire
        # status code, and UTF-8 reason text before replying and closing.
        var replyCode = 0
        if payloadLen == 1:
          replyCode = 1002
        elif payloadLen >= 2:
          let code =
            (message.data[0].uint8.int shl 8) or message.data[1].uint8.int
          if not validCloseCode(code):
            replyCode = 1002
          elif payloadLen > 2 and not validUtf8(message.data[2 .. ^1]):
            replyCode = 1007
          else:
            replyCode = code
        reactor.sendCloseFrame(clientSocket, dataEntry, true, replyCode)
        return false

      # Ping and Pong reach the handler as their own message. The library does
      # not answer a Ping on its own: the application sends the Pong (RFC 6455
      # 5.5.2), and auto-answering would send a second one.
      message.kind = if opcode == 0x9: Ping else: Pong
      let websocket = WebSocket(
        server: server,
        clientSocket: clientSocket,
        clientId: dataEntry.clientId,
        reactorIdx: reactor.id
      )
      websocket.postWebSocketUpdate(WebSocketUpdate(
        event: MessageEvent,
        message: move message,
        countedBytes: payloadLen + sizeof(WebSocketUpdate)
      ))
      continue

    if dataEntry.frameState.opcode == 0:
      # This is the first fragment
      dataEntry.frameState.opcode = opcode

    # Make room in the message buffer for this fragment
    let newFrameLen = dataEntry.frameState.frameLen + payloadLen
    if dataEntry.frameState.buffer.len < newFrameLen:
      let newBufferLen = max(dataEntry.frameState.buffer.len * 2, newFrameLen)
      dataEntry.frameState.buffer.setLen(newBufferLen)

    if payloadLen > 0:
      # Copy the fragment into the message buffer
      copyMem(
        dataEntry.frameState.buffer[dataEntry.frameState.frameLen].addr,
        dataEntry.recvBuf[pos].addr,
        payloadLen
      )
      dataEntry.frameState.frameLen += payloadLen

    # Remove this frame from the receive buffer
    let frameLen = pos + payloadLen
    if dataEntry.bytesReceived == frameLen:
      dataEntry.bytesReceived = 0
    else:
      moveMem( # overlap-shift-guard
        dataEntry.recvBuf[0].addr,
        dataEntry.recvBuf[frameLen].addr,
        dataEntry.bytesReceived - frameLen
      )
      dataEntry.bytesReceived -= frameLen

    if fin:
      let frameOpcode = dataEntry.frameState.opcode

      # We have a full message

      var message: Message
      message.data = move dataEntry.frameState.buffer
      message.data.setLen(dataEntry.frameState.frameLen)

      dataEntry.frameState = IncomingFrameState()

      case frameOpcode:
      of 0x1: # Text
        # RFC 6455 8.1: a Text message must be valid UTF-8. The check is here,
        # on the assembled message: a multi-byte character may straddle a
        # fragment boundary, so per-fragment validation would reject text that
        # is legal on the wire. Invalid text is closed with 1007 (5.5.1) and
        # never reaches the handler.
        if not validUtf8(message.data):
          server.log(DebugLevel, "Dropped WebSocket, invalid UTF-8 in text")
          reactor.sendCloseFrame(clientSocket, dataEntry, true, 1007)
          return false
        message.kind = TextMessage
      of 0x2: # Binary
        message.kind = BinaryMessage
      else:
        # Control frames are handled above, and 0x0 is never the first
        # fragment's opcode, so nothing else can reach a completed message.
        server.log(DebugLevel, "Dropped WebSocket, received invalid opcode")
        return true # Invalid opcode, close the connection

      let
        messageBytes = message.data.len
        websocket = WebSocket(
          server: server,
          clientSocket: clientSocket,
          clientId: dataEntry.clientId,
          reactorIdx: reactor.id
        )
        update = WebSocketUpdate(
          event: MessageEvent,
          message: move message,
          countedBytes: messageBytes + sizeof(WebSocketUpdate)
        )
      websocket.postWebSocketUpdate(update)

proc afterRecvWebSocket*(
  server: Server,
  clientSocket: SocketHandle,
  dataEntry: DataEntry
): bool {.raises: [IOSelectorsException].} =
  ## Direct-test overload used by `tests/fuzz_recv.nim`.
  server.reactors[0].afterRecvWebSocket(clientSocket, dataEntry)

proc liveWebSocket*(reactor: Reactor, websocket: WebSocket): bool {.raises: [], gcsafe.} =
  ## True when this exact connection (descriptor and clientId) is still
  ## registered on this reactor. Owning reactor loop only.
  if websocket.clientSocket notin reactor.clientSockets:
    return false
  try:
    let dataEntry = reactor.selector.getData(websocket.clientSocket)
    dataEntry.clientId == websocket.clientId
  except IOSelectorsException:
    false


proc releaseGoneWebSocketQueues*(reactor: Reactor) {.raises: [], gcsafe.} =
  ## Releases the queued events of connections owned by this reactor that are
  ## gone once no worker is going to drain them, even when every worker stays
  ## blocked. Runs in the owning reactor loop, after teardown has stamped them.
  if reactor.goneEventQueuesPending == 0:
    return
  let server = reactor.server
  var pending = 0
  var gone: seq[WebSocket]
  let now = epochTime()
  withLock server.websocketQueuesLock:
    for websocket, goneSince in server.websocketGoneSince.mpairs:
      if websocket.reactorIdx != reactor.id:
        continue
      if now - goneSince > webSocketGoneEventRetention:
        gone.add websocket
      else:
        inc pending
  for websocket in gone:
    if reactor.liveWebSocket(websocket):
      # The descriptor was reused by a new connection: this stamp is stale.
      withLock server.websocketQueuesLock:
        server.websocketGoneSince.del(websocket)
      continue
    var droppedBytes: int
    withLock server.websocketQueuesLock:
      droppedBytes = server.queuedEventBytes.getOrDefault(websocket)
      server.dropQueuedEvents(websocket)
    server.countDroppedEventBytes(droppedBytes, "connection gone")
  reactor.goneEventQueuesPending = pending

proc dispatchPendingWebSockets*(reactor: Reactor) {.raises: [], gcsafe.} =
  ## Retries the WebSocket events (for connections owned by this reactor) whose
  ## worker task could not be posted because the task queue was full.
  let server = reactor.server
  if server.awaitingDispatchPending.load(moRelaxed) == 0:
    return
  var dispatchable: seq[WebSocket]
  withLock server.websocketQueuesLock:
    for websocket in server.websocketsAwaitingDispatch.keys:
      if websocket.reactorIdx == reactor.id:
        dispatchable.add websocket
  let now = epochTime()
  for websocket in dispatchable:
    var
      stillQueued: bool
      waitingSince: float64
    withLock server.websocketQueuesLock:
      # The Close may already have been delivered, which removes the entry.
      stillQueued = websocket in server.websocketQueues
      waitingSince = server.websocketsAwaitingDispatch.getOrDefault(websocket)
    if not stillQueued:
      withLock server.websocketQueuesLock:
        server.websocketsAwaitingDispatch.del(websocket)
        server.awaitingDispatchPending.store(
          server.websocketsAwaitingDispatch.len, moRelaxed
        )
    elif not reactor.liveWebSocket(websocket) and
      now - waitingSince > webSocketDispatchRetryDeadline:
      # The connection that these events belong to is gone and the retry window
      # closed: nothing will ever dispatch them, and a task queue that stays
      # full under churn would otherwise retain one dead entry per connection.
      server.forgetAwaitingDispatch(websocket)
    elif server.postTask(WorkerTask(websocket: websocket)):
      withLock server.websocketQueuesLock:
        server.websocketsAwaitingDispatch.del(websocket)
        server.awaitingDispatchPending.store(
          server.websocketsAwaitingDispatch.len, moRelaxed
        )

