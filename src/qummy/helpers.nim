## Response and Server-Sent Events helpers. Each one is a thin wrapper over
## `respond`/`startStream`: no state, no new deps, and the SSE framing follows
## the EventSource algorithm in the HTML standard (one `data:` line per line of
## the payload).

import ./server_types, ./response_io, webby/httpheaders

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

proc redirect*(
  request: Request,
  location: string,
  statusCode = 302,
  headers: sink HttpHeaders = emptyHttpHeaders()
) {.raises: [], gcsafe.} =
  ## Responds with `Location: location`. A handler behind a reverse proxy has
  ## to build an absolute `location` itself; this does not rewrite the scheme
  ## or host from `X-Forwarded-Proto`/`X-Forwarded-Host`.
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

proc isOpen*(stream: ResponseStream): bool {.raises: [], gcsafe.} =
  ## True until the stream is finished. A peer that disconnects is noticed by
  ## the reactor, which drops the queued chunks; a broadcaster should also cap
  ## its own lifetime (the SSE `retry` note, an idle deadline) so a silent
  ## client cannot pin a worker.
  not stream.closed and not stream.isHead

proc sendEvent*(
  stream: var ResponseStream,
  data: string,
  event = "",
  id = "",
  retryMs = -1
): bool {.raises: [], gcsafe.} =
  ## Writes one Server-Sent Event. Every line of `data` becomes its own
  ## `data:` line, as the EventSource algorithm requires; `\r\n`, `\r` and
  ## `\n` all separate lines. Returns false once the stream is closed, so a
  ## broadcaster can stop without a second write.
  if not stream.isOpen():
    return false
  if event.len > 0 and (event.contains('\n') or event.contains('\r')):
    # The standard replaces a malformed event name with "message"; doing it
    # here keeps the frame parseable instead of injecting a second field.
    return stream.sendEvent(data, "", id, retryMs)
  var frame = newStringOfCap(data.len + 32)
  if id.len > 0 and not id.contains('\n') and not id.contains('\r'):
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
  var lineStart = 0
  var i = 0
  while i <= data.len:
    let atEnd = i == data.len
    if atEnd or data[i] == '\n' or data[i] == '\r':
      frame.add "data: "
      frame.add data[lineStart ..< i]
      frame.add '\n'
      if not atEnd and data[i] == '\r' and i + 1 < data.len and
        data[i + 1] == '\n':
        inc i
      lineStart = i + 1
    inc i
  frame.add '\n'
  stream.writeChunk(frame)
  true

proc sendComment*(
  stream: var ResponseStream,
  comment = "keep-alive"
): bool {.raises: [], gcsafe.} =
  ## Writes one SSE comment line, the portable keep-alive. Returns false once
  ## the stream is closed.
  if not stream.isOpen():
    return false
  stream.writeChunk(": " & comment & "\n\n")
  true

proc lastEventId*(request: Request): string {.raises: [], gcsafe.} =
  ## The `Last-Event-ID` a reconnecting EventSource sent, or an empty string.
  request.headers["Last-Event-ID"]
