import common, ws_frames, std/nativesockets, webby/httpheaders, std/endians
from http_date import copyHttpDate, httpDateLen
from http_parse import tchar
export unmaskPayload

template currentExceptionAsQummyError*(): untyped =
  ## Internal: the current exception wrapped as a QummyError (trace + message).
  let e = getCurrentException()
  newException(QummyError, e.getStackTrace & e.msg, e)

proc encodeFrameHeader*(
  opcode: uint8,
  payloadLen: int
): string {.raises: [], gcsafe.} =
  ## Internal: encodes a server (unmasked, FIN) WebSocket frame header.
  assert (opcode and 0b11110000) == 0

  let frameHeaderLen =
    if payloadLen <= 125: 2
    elif payloadLen <= uint16.high.int: 4
    else: 10

  result = newStringOfCap(frameHeaderLen)
  result.add cast[char](0b10000000 or opcode)

  if payloadLen <= 125:
    result.add payloadLen.char
  elif payloadLen <= uint16.high.int:
    result.add 126.char
    var l = cast[uint16](payloadLen).htons
    result.setLen(result.len + 2)
    copyMem(result[result.len - 2].addr, l.addr, 2)
  else:
    result.add 127.char
    var
      src = payloadLen.uint64
      l: uint64
    bigEndian64(l.addr, src.addr)
    result.setLen(result.len + 8)
    copyMem(result[result.len - 8].addr, l.addr, 8)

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

proc validUtf8*(s: string): bool {.raises: [].} =
  ## RFC 3629 well-formed UTF-8. `std/unicode.validateUtf8` accepts both
  ## encoded surrogates and code points past U+10FFFF, so RFC 6455 8.1 cannot
  ## be served by it: this rejects overlong forms, surrogates and anything
  ## above U+10FFFF.
  var i = 0
  while i < s.len:
    # Eight ASCII bytes per iteration: a word with no high bit set is all
    # ASCII, which is the common case for text messages. A word that holds a
    # non-ASCII byte stops on that byte and falls through to the decoder below.
    while i + 8 <= s.len:
      var word: uint64
      copyMem(addr word, s[i].unsafeAddr, 8)
      if (word and 0x8080808080808080'u64) != 0:
        while s[i].uint8 < 0x80:
          inc i
        break
      i += 8
    if i >= s.len:
      return true
    let b = s[i].uint8
    if b < 0x80:
      inc i
      continue
    var
      need: int
      cp: uint32
    case b shr 4
    of 0xC, 0xD:
      need = 1
      cp = uint32(b and 0x1F)
    of 0xE:
      need = 2
      cp = uint32(b and 0x0F)
    of 0xF:
      need = 3
      cp = uint32(b and 0x07)
    else:
      return false # A continuation byte out of place, or 0xF8..0xFF
    if b >= 0xF5:
      return false # Above U+10FFFF
    if i + need >= s.len:
      return false # Truncated sequence
    for k in 1 .. need:
      let c = s[i + k].uint8
      if (c and 0xC0) != 0x80:
        return false
      cp = (cp shl 6) or uint32(c and 0x3F)
    if (need == 1 and cp < 0x80) or (need == 2 and cp < 0x800) or
      (need == 3 and cp < 0x10000):
      return false # Overlong
    if cp >= 0xD800 and cp <= 0xDFFF:
      return false # A UTF-16 surrogate is not a character
    if cp > 0x10FFFF:
      # 0xF4 with a continuation above 0x8F still encodes past the last code
      # point (F4 90 80 80 is U+110000). The lead-byte check alone misses it.
      return false
    i += need + 1
  true
