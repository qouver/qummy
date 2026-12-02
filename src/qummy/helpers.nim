## Response and Server-Sent Events helpers. Each one is a thin wrapper over
## `respond`/`startStream`: no state, no new deps, and the SSE framing follows
## the EventSource algorithm in the HTML standard (one `data:` line per line of
## the payload).

import ./common, ./server_types, ./response_io, webby/httpheaders

proc respondText*(
  request: Request,
  statusCode: int,
  body: sink string,
  headers: sink HttpHeaders = emptyHttpHeaders()
) {.raises: [], gcsafe.} =
  ## Responds with `text/plain; charset=utf-8`.
  headers["Content-Type"] = "text/plain; charset=utf-8"
  request.respond(statusCode, headers, body)

proc respondHtml*(
  request: Request,
  statusCode: int,
  body: sink string,
  headers: sink HttpHeaders = emptyHttpHeaders()
) {.raises: [], gcsafe.} =
  ## Responds with `text/html; charset=utf-8`.
  headers["Content-Type"] = "text/html; charset=utf-8"
  request.respond(statusCode, headers, body)

proc respondJson*(
  request: Request,
  statusCode: int,
  jsonBody: sink string,
  headers: sink HttpHeaders = emptyHttpHeaders()
) {.raises: [], gcsafe.} =
  ## Responds with `application/json; charset=utf-8`. The body is sent as
  ## given: encoding is the caller's job, and this module adds no dependency
  ## for it.
  headers["Content-Type"] = "application/json; charset=utf-8"
  request.respond(statusCode, headers, jsonBody)

proc validLocation(location: string): bool {.raises: [], gcsafe.} =
  ## Rejects control bytes (`< 0x20`, including `\t`, `\r`, `\n`) and
  ## non-ASCII bytes (`>= 0x7F`) in a `Location` header value.
  for c in location:
    let o = ord(c)
    if o < 0x20 or o >= 0x7F:
      return false
  true

proc redirect*(
  request: Request,
  location: string,
  statusCode = 302,
  headers: sink HttpHeaders = emptyHttpHeaders()
) {.raises: [], gcsafe.} =
  ## Responds with `Location: location`. A handler behind a reverse proxy has
  ## to build an absolute `location` itself; this does not rewrite the scheme
  ## or host from `X-Forwarded-Proto`/`X-Forwarded-Host`.
  if not validLocation(location):
    if request.server != nil:
      request.server.log(
        ErrorLevel,
        "Refusing redirect with invalid Location header value"
      )
    request.respond(500)
    return
  headers["Location"] = location
  request.respond(statusCode, headers)

proc startSse*(
  request: Request,
  headers: sink HttpHeaders = emptyHttpHeaders()
): ResponseStream {.raises: [], gcsafe.} =
  ## Starts a `text/event-stream` chunked response. Send events with
  ## `sendEvent`, keep the connection warm with `sendComment`, and end with
  ## `finish`.
  headers["Content-Type"] = "text/event-stream"
  headers["Cache-Control"] = "no-cache"
  headers["X-Accel-Buffering"] = "no"
  request.startStream(200, headers)

proc addPrefixedLines(
  frame: var string,
  prefix: string,
  text: string
) {.raises: [], gcsafe.} =
  var lineStart = 0
  var i = 0
  while i <= text.len:
    let atEnd = i == text.len
    if atEnd or text[i] == '\n' or text[i] == '\r':
      frame.add prefix
      frame.add text[lineStart ..< i]
      frame.add '\n'
      if not atEnd and text[i] == '\r' and i + 1 < text.len and
        text[i + 1] == '\n':
        inc i
      lineStart = i + 1
    inc i

proc isOpen*(stream: ResponseStream): bool {.raises: [], gcsafe.} =
  ## True until the stream is finished or the peer disconnects. A broadcaster
  ## should also cap its own lifetime (the SSE `retry` note, an idle deadline)
  ## so a silent client cannot pin a worker indefinitely.
  stream.isStreamAlive()

proc sendEvent*(
  stream: var ResponseStream,
  data: string,
  event = "",
  id = "",
  retryMs = -1
): bool {.raises: [], gcsafe.} =
  ## Writes one Server-Sent Event. Every line of `data` becomes its own
  ## `data:` line, as the EventSource algorithm requires; `\r\n`, `\r` and
  ## `\n` all separate lines. Returns false once the stream is closed or the
  ## peer has disconnected, so a broadcaster can stop without a second write.
  if not stream.isOpen():
    return false
  if event.len > 0 and (event.contains('\n') or event.contains('\r')):
    # The standard replaces a malformed event name with "message"; doing it
    # here keeps the frame parseable instead of injecting a second field.
    return stream.sendEvent(data, "", id, retryMs)
  var frame = newStringOfCap(data.len + 32)
  if id.len > 0 and not id.contains('\n') and not id.contains('\r') and
      not id.contains('\0'):
    frame.add "id: "
    frame.add id
    frame.add '\n'
  if event.len > 0:
    frame.add "event: "
    frame.add event
    frame.add '\n'
  if retryMs >= 0:
    frame.add "retry: "
    frame.add $retryMs
    frame.add '\n'
  frame.addPrefixedLines("data: ", data)
  frame.add '\n'
  stream.writeChunk(frame)

proc sendComment*(
  stream: var ResponseStream,
  comment = "keep-alive"
): bool {.raises: [], gcsafe.} =
  ## Writes one SSE comment line (or one `: ` line per line of `comment`), the
  ## portable keep-alive. Returns false once the stream is closed or the peer
  ## has disconnected.
  if not stream.isOpen():
    return false
  var frame = newStringOfCap(comment.len + 8)
  frame.addPrefixedLines(": ", comment)
  frame.add '\n'
  stream.writeChunk(frame)

proc lastEventId*(request: Request): string {.raises: [], gcsafe.} =
  ## The `Last-Event-ID` a reconnecting EventSource sent, or an empty string.
  request.headers["Last-Event-ID"]
