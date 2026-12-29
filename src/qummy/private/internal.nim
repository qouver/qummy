import common, ws_frames, webby/httpheaders
from http_date import copyHttpDate, httpDateLen
from http_parse import tchar
export ws_frames # WebSocket helpers keep their old import path

template currentExceptionAsQummyError*(): untyped =
  ## Internal: the current exception wrapped as a QummyError (trace + message).
  let e = getCurrentException()
  newException(QummyError, e.getStackTrace & e.msg, e)

proc hasCtl(s: string): bool =
  ## True if s holds a control character a field value may not carry. A bare CR
  ## or LF that reaches the encoder emits a second header line (RFC 9112 5.5).
  for c in s:
    if (c < ' ' and c != '\t') or c == '\x7F':
      return true

proc responseProblem*(
  statusCode: int,
  headers: HttpHeaders
): string {.raises: [], gcsafe.} =
  ## Why this status and header set cannot go on the wire, or "" when they can:
  ## status-code is 3DIGIT (RFC 9110 15), a field name is a token (RFC 9110
  ## 5.1), and a field value carries no CTL (RFC 9112 5.5).
  if statusCode < 100 or statusCode > 999:
    return "status code " & $statusCode & " is not 3 digits"
  for (k, v) in headers:
    if k.len == 0:
      return "empty header name"
    for c in k:
      if c notin tchar:
        return "header name is not a token"
    if hasCtl(v):
      return "control character in header " & k

proc encodeResponseTail*(
  statusCode: int,
  headers: HttpHeaders,
  body: openArray[char],
  withDate: bool,
  contentLength: int
): string {.raises: [], gcsafe.} =
  ## Encodes HTTP/1.1 status line, headers, and optional inline body into one
  ## pre-sized buffer. Common status lines avoid formatting allocations, and
  ## each header is scanned for CTL bytes once (RFC 9112 5.5). `withDate`
  ## and `contentLength >= 0` append Date and Content-Length after `headers`,
  ## in that order, without building them as strings first.
  let statusLine =
    case statusCode:
    of 101: "HTTP/1.1 101 Switching Protocols\r\n"
    of 200: "HTTP/1.1 200 \r\n"
    of 201: "HTTP/1.1 201 \r\n"
    of 204: "HTTP/1.1 204 \r\n"
    of 301: "HTTP/1.1 301 \r\n"
    of 302: "HTTP/1.1 302 \r\n"
    of 304: "HTTP/1.1 304 \r\n"
    of 400: "HTTP/1.1 400 \r\n"
    of 401: "HTTP/1.1 401 \r\n"
    of 403: "HTTP/1.1 403 \r\n"
    of 404: "HTTP/1.1 404 \r\n"
    of 405: "HTTP/1.1 405 \r\n"
    of 500: "HTTP/1.1 500 \r\n"
    of 503: "HTTP/1.1 503 \r\n"
    else: "HTTP/1.1 " & $statusCode & " \r\n"

  var
    totalLen = statusLine.len + 2 + body.len
    clDigits = 0
    validMask: uint64
    extraValid: seq[bool]

  if headers.len > 64:
    extraValid.setLen(headers.len - 64)

  var idx = 0
  for (k, v) in headers:
    if not (hasCtl(k) or hasCtl(v)):
      if idx < 64:
        validMask = validMask or (1'u64 shl idx)
      else:
        extraValid[idx - 64] = true
      # k + ": " + v + "\r\n"
      totalLen += k.len + 2 + v.len + 2
    inc idx
  if withDate:
    totalLen += "Date: ".len + httpDateLen + 2
  if contentLength >= 0:
    var n = contentLength
    while true:
      inc clDigits
      n = n div 10
      if n == 0: break
    totalLen += "Content-Length: ".len + clDigits + 2

  result = newString(totalLen)
  copyMem(result[0].addr, statusLine[0].unsafeAddr, statusLine.len)
  var pos = statusLine.len

  idx = 0
  for (k, v) in headers:
    let isValid =
      if idx < 64:
        (validMask and (1'u64 shl idx)) != 0
      else:
        extraValid[idx - 64]
    inc idx
    if not isValid:
      continue
    if k.len > 0:
      copyMem(result[pos].addr, k[0].unsafeAddr, k.len)
      pos += k.len
    result[pos + 0] = ':'
    result[pos + 1] = ' '
    pos += 2
    if v.len > 0:
      copyMem(result[pos].addr, v[0].unsafeAddr, v.len)
      pos += v.len
    result[pos + 0] = '\r'
    result[pos + 1] = '\n'
    pos += 2

  template addRaw(s: static string) =
    copyMem(result[pos].addr, s.cstring, s.len)
    pos += s.len
  if withDate:
    addRaw("Date: ")
    copyHttpDate(result, pos)
    pos += httpDateLen
    addRaw("\r\n")
  if contentLength >= 0:
    addRaw("Content-Length: ")
    var n = contentLength
    for i in countdown(clDigits - 1, 0):
      result[pos + i] = chr(ord('0') + n mod 10)
      n = n div 10
    pos += clDigits
    addRaw("\r\n")

  result[pos + 0] = '\r'
  result[pos + 1] = '\n'
  pos += 2

  if body.len > 0:
    copyMem(result[pos].addr, body[0].unsafeAddr, body.len)

proc encodeResponse*(
  statusCode: int,
  headers: HttpHeaders,
  body: openArray[char]
): string {.inline, raises: [], gcsafe.} =
  ## Internal: encodes a full HTTP/1.1 response (status line, headers, body).
  encodeResponseTail(statusCode, headers, body, false, -1)

proc encodeHeaders*(
  statusCode: int,
  headers: HttpHeaders
): string {.raises: [], gcsafe.} =
  ## Internal: encodes the status line and headers with an empty body.
  encodeResponse(statusCode, headers, "")

template integerOutOfRangeError() =
  raise newException(ValueError, "Parsed integer outside of valid range")

template invalidIntegerError() =
  raise newException(ValueError, "Invalid integer string")

template invalidHexError() =
  raise newException(ValueError, "Invalid hex string")

proc strictParseInt*(s: openArray[char]): int =
  ## Internal: strict decimal parse (optional `-`, no leading zeroes); raises ValueError.
  var
    sign = -1
    i = 0

  if i < s.len and s[i] == '-':
    inc i
    sign = 1

  if i == s.len: # "-"
    invalidIntegerError()

  if (i == 0 and s.len - i == 1 and s[i] == '0') or s[i] in {'1'..'9'}:
    result = 0
    while i < s.len and s[i] in {'0'..'9'}:
      let c = ord(s[i]) - ord('0')
      if result >= (int.low + c) div 10:
        result = result * 10 - c
      else:
        integerOutOfRangeError()
      inc i
    if sign == -1 and result == int.low:
      integerOutOfRangeError()
    else:
      result = result * sign

  if i != s.len:
    invalidIntegerError()

proc toHexWithoutLeadingZeroes*(i: int): string =
  ## Internal: uppercase hex of `i` without leading zeroes ("0" for 0).
  if i == 0:
    return "0"
  const hexChars = "0123456789ABCDEF"
  var
    v = cast[uint](i)
    buf: array[sizeof(uint) * 2, char]
    pos = buf.len
  while v != 0:
    dec pos
    buf[pos] = hexChars[int(v and 0xF'u)]
    v = v shr 4
  let n = buf.len - pos
  result = newString(n)
  copyMem(result[0].addr, buf[pos].addr, n)

proc strictParseHex*(s: openArray[char]): int =
  ## Internal: strict hex parse (no prefix, no leading zero); raises ValueError.
  var
    i = 0
    bits: uint

  if s.len > 1 and s[i] == '0':
    invalidHexError()

  if s.len > sizeof(uint) * 2:
    integerOutOfRangeError()

  while i < s.len:
    case s[i]
    of '0'..'9':
      bits = bits shl 4 or ord(s[i]).uint - ord('0').uint
    of 'a'..'f':
      bits = bits shl 4 or ord(s[i]).uint - ord('a').uint + 10.uint
    of 'A'..'F':
      bits = bits shl 4 or ord(s[i]).uint - ord('A').uint + 10.uint
    else:
      break
    inc i

  if i == 0 or i != s.len:
    invalidHexError()

  if bits > int.high.uint:
    integerOutOfRangeError()

  result = bits.int
