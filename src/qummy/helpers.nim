## Response and Server-Sent Events helpers. Each one is a thin wrapper over
## `respond`/`startStream`: no state, no new deps, and the SSE framing follows
## the EventSource algorithm in the HTML standard (one `data:` line per line of
## the payload).

import ./common, ./server_types, ./stream_registry, ./response_io,
  std/strutils, webby/[httpheaders, queryparams]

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
    if request.impl.server != nil:
      request.impl.server.log(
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
  stream.isStreamOpen()

proc sendEvent*(
  stream: var ResponseStream,
  data: sink string,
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
  comment: sink string = "keep-alive"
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

proc param*(
  request: Request,
  name: string,
  default = ""
): string {.raises: [], gcsafe.} =
  ## The router named path parameter `name` (`/@id`), or `default`.
  request.pathParams.getOrDefault(name, default)

proc query*(
  request: Request,
  name: string,
  default = ""
): string {.raises: [], gcsafe.} =
  ## The decoded query parameter `name` (`?name=value`), or `default`.
  request.queryParams.getOrDefault(name, default)

proc tryParseInt64Strict(text: string, value: var int64): bool {.
  raises: [], gcsafe.} =
  ## Strict base-10 signed int64: optional leading `-`, at least one digit,
  ## nothing else. Overflow fails instead of wrapping or raising.
  if text.len == 0:
    return false
  var
    i = 0
    negative = false
  if text[0] == '-':
    negative = true
    i = 1
    if i == text.len:
      return false
  const
    posLimit = 9_223_372_036_854_775_807'u64
    negLimit = 9_223_372_036_854_775_808'u64
  let limit = if negative: negLimit else: posLimit
  var acc = 0'u64
  while i < text.len:
    let c = text[i]
    if c notin '0'..'9':
      return false
    let d = uint64(ord(c) - ord('0'))
    if acc > (limit - d) div 10:
      return false
    acc = acc * 10 + d
    inc i
  if negative:
    value = if acc == negLimit: low(int64) else: -int64(acc)
  else:
    value = int64(acc)
  true

proc tryParamInt*(
  request: Request,
  name: string,
  value: var int64
): bool {.raises: [], gcsafe.} =
  ## Parses the named path parameter as a strict base-10 int64. Returns false
  ## (leaving `value` untouched) when the parameter is missing, empty, has
  ## trailing garbage, or overflows.
  let raw = request.pathParams.getOrDefault(name, "")
  raw.len > 0 and tryParseInt64Strict(raw, value)

proc paramInt*(
  request: Request,
  name: string,
  default: int64 = 0
): int64 {.raises: [], gcsafe.} =
  ## The named path parameter as an int64, or `default` when it is missing
  ## or not a strict base-10 int64.
  var value: int64
  if request.tryParamInt(name, value): value else: default

proc tryQueryInt*(
  request: Request,
  name: string,
  value: var int64
): bool {.raises: [], gcsafe.} =
  ## Parses the query parameter as a strict base-10 int64. Returns false
  ## (leaving `value` untouched) when the parameter is missing, empty, has
  ## trailing garbage, or overflows.
  let raw = request.queryParams.getOrDefault(name, "")
  raw.len > 0 and tryParseInt64Strict(raw, value)

proc queryInt*(
  request: Request,
  name: string,
  default: int64 = 0
): int64 {.raises: [], gcsafe.} =
  ## The query parameter as an int64, or `default` when it is missing or not
  ## a strict base-10 int64.
  var value: int64
  if request.tryQueryInt(name, value): value else: default

proc bearerToken*(request: Request): string {.raises: [], gcsafe.} =
  ## The RFC 6750 bearer token from the `Authorization` header. The scheme
  ## match is ASCII case-insensitive and OWS around the token is trimmed;
  ## a missing header, another scheme, an empty credential, or anything
  ## that is not exactly one `b64token` yields "".
  const scheme = "bearer"
  let header = request.headers["Authorization"]
  var i = 0
  while i < header.len and header[i] in {' ', '\t'}:
    inc i
  if header.len - i <= scheme.len:
    return ""
  if cmpIgnoreCase(header[i ..< i + scheme.len], scheme) != 0:
    return ""
  i += scheme.len
  if header[i] notin {' ', '\t'}:
    return ""
  while i < header.len and header[i] in {' ', '\t'}:
    inc i
  var j = header.len
  while j > i and header[j - 1] in {' ', '\t'}:
    dec j
  let token = header[i ..< j]
  if token.len == 0:
    return ""
  for c in token:
    if c notin {
      'a'..'z', 'A'..'Z', '0'..'9', '-', '.', '_', '~', '+', '/', '='
    }:
      return ""
  token

proc respondNoContent*(
  request: Request,
  headers: sink HttpHeaders = emptyHttpHeaders()
) {.raises: [], gcsafe.} =
  ## Responds `204 No Content`: success with deliberately no body.
  request.respond(204, headers)

proc appendJsonEscaped(
  result: var string,
  text: string
) {.raises: [], gcsafe.} =
  ## RFC 8259 string escaping. A byte sequence that is not valid UTF-8
  ## becomes U+FFFD, so a problem document built from client input is always
  ## well-formed JSON.
  const hex = "0123456789abcdef"
  var i = 0
  while i < text.len:
    let b = text[i].uint8
    if b == uint8('"'):
      result.add "\\\""
    elif b == uint8('\\'):
      result.add "\\\\"
    elif b == 0x08:
      result.add "\\b"
    elif b == 0x09:
      result.add "\\t"
    elif b == 0x0A:
      result.add "\\n"
    elif b == 0x0C:
      result.add "\\f"
    elif b == 0x0D:
      result.add "\\r"
    elif b < 0x20:
      result.add "\\u00"
      result.add hex[b shr 4]
      result.add hex[b and 0x0F]
    elif b < 0x80:
      result.add text[i]
    else:
      let need =
        if b >= 0xC2'u8 and b <= 0xDF'u8: 1
        elif b >= 0xE0'u8 and b <= 0xEF'u8: 2
        elif b >= 0xF0'u8 and b <= 0xF4'u8: 3
        else: 0
      var valid = need > 0 and i + need < text.len
      if valid:
        for k in 1 .. need:
          if (text[i + k].uint8 and 0xC0'u8) != 0x80'u8:
            valid = false
            break
      if valid:
        # RFC 3629: reject overlong forms, surrogates, and > U+10FFFF.
        let b1 = text[i + 1].uint8
        if (b == 0xE0'u8 and b1 < 0xA0'u8) or
          (b == 0xED'u8 and b1 > 0x9F'u8) or
          (b == 0xF0'u8 and b1 < 0x90'u8) or
          (b == 0xF4'u8 and b1 > 0x8F'u8):
          valid = false
      if valid:
        result.add text[i .. i + need]
        i += need
      else:
        result.add "\xEF\xBF\xBD"
    inc i

proc respondProblem*(
  request: Request,
  statusCode: int,
  title: string,
  detail = "",
  problemType = "about:blank",
  instance = "",
  headers: sink HttpHeaders = emptyHttpHeaders()
) {.raises: [], gcsafe.} =
  ## Responds with an RFC 9457 `application/problem+json` document. Empty
  ## optional members (`detail`, `instance`) are omitted; every string is
  ## RFC 8259-escaped with invalid UTF-8 replaced by U+FFFD.
  var body = newStringOfCap(
    problemType.len + title.len + detail.len + instance.len + 64
  )
  body.add "{\"type\":\""
  body.appendJsonEscaped(problemType)
  body.add "\",\"title\":\""
  body.appendJsonEscaped(title)
  body.add "\",\"status\":"
  body.add $statusCode
  if detail.len > 0:
    body.add ",\"detail\":\""
    body.appendJsonEscaped(detail)
    body.add '"'
  if instance.len > 0:
    body.add ",\"instance\":\""
    body.appendJsonEscaped(instance)
    body.add '"'
  body.add '}'
  headers["Content-Type"] = "application/problem+json"
  request.respond(statusCode, headers, body)
