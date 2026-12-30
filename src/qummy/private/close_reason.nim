## Why the select loop closed a client connection, and the label logged for it.

type
  CloseReason* = enum
    ## Why the select loop closed a client connection. Diagnostic counters only:
    ## no close decision reads them, and a connection is counted once on close.
    crNone ## Not closed through a counted path
    crRecvEof ## recv() == 0: the peer half-closed and the connection closed
    crRecvError ## recv() < 0: reset or another error
    crSendError ## send() returned <= 0 on the Write path
    crErrorEvent ## The selector reported Error, not a half-close
    crParserClose ## The HTTP parser refused the bytes (prClose)
    crAfterSendClose ## The response itself asked for the close
    crIdleTimeout
    crHeaderTimeout
    crBodyTimeout
    crWriteTimeout
    crFileTransferTimeout
    crHalfCloseSweep ## Read-closed with nothing in flight, closed by the sweep
    crWebSocketDeadline ## A WebSocket close dance ran past its deadline
    crWebSocketQueuedClose ## A queued WebSocket Close frame never left
    crWebSocketIdleTimeout ## A WebSocket was silent past websocketIdleTimeout
    crMaxConnections ## 503 past maxConnections
    crMaxConnectionsPerPeer ## 503 past maxConnectionsPerPeer
    crDraining ## Shutdown drain: nothing left to deliver
    crDrainDeadline ## Shutdown drain window ran out
    crSelectorError ## The selector refused an update on an open connection
    crShutdown ## Still open when the server was torn down

proc closeReasonName*(reason: CloseReason): string {.raises: [].} =
  ## Internal: the kebab-case label used for `reason` in debug logs.
  case reason
  of crNone: "none"
  of crRecvEof: "recv-eof"
  of crRecvError: "recv-error"
  of crSendError: "send-error"
  of crErrorEvent: "error-event"
  of crParserClose: "parser-close"
  of crAfterSendClose: "after-send-close"
  of crIdleTimeout: "idle-timeout"
  of crHeaderTimeout: "header-timeout"
  of crBodyTimeout: "body-timeout"
  of crWriteTimeout: "write-timeout"
  of crFileTransferTimeout: "file-transfer-timeout"
  of crHalfCloseSweep: "half-close-sweep"
  of crWebSocketDeadline: "websocket-deadline"
  of crWebSocketQueuedClose: "websocket-queued-close"
  of crWebSocketIdleTimeout: "websocket-idle-timeout"
  of crMaxConnections: "max-connections"
  of crMaxConnectionsPerPeer: "max-connections-per-peer"
  of crDraining: "draining"
  of crDrainDeadline: "drain-deadline"
  of crSelectorError: "selector-error"
  of crShutdown: "shutdown"
