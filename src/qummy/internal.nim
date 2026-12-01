import common, std/nativesockets, webby/httpheaders, std/endians, std/strutils

template currentExceptionAsQummyError*(): untyped =
  let e = getCurrentException()
  newException(QummyError, e.getStackTrace & e.msg, e)

proc encodeFrameHeader*(
  opcode: uint8,
  payloadLen: int
): string {.raises: [], gcsafe.} =
  assert (opcode and 0b11110000) == 0

  # Calculate the frame header buffer len in advance to just do one allocation
  var frameHeaderLen = 2
  if payloadLen <= 125:
    discard
  elif payloadLen <= uint16.high.int:
    frameHeaderLen += 2
  else:
    frameHeaderLen += 8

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
    var l: uint64
    bigEndian64(l.addr, payloadLen.unsafeAddr)
    result.setLen(result.len + 8)
    copyMem(result[result.len - 8].addr, l.addr, 8)

proc hasCtl(s: string): bool =
  ## True if s holds a control character a field value may not carry. A bare CR
  ## or LF that reaches the encoder emits a second header line (RFC 9112 5.5).
  for c in s:
    if (c < ' ' and c != '\t') or c == '\x7F':
      return true

proc encodeHeaders*(
  statusCode: int,
  headers: HttpHeaders
): string {.raises: [], gcsafe.} =
  let
    status =
      case statusCode:
      of 101:
        $statusCode & " Switching Protocols"
      else:
        # RFC 9112 4: the SP after the status code stays even when the reason
        # phrase is empty.
        $statusCode & " "
    statusLineLen = 9 + status.len + 2

  # Calculate the header buffer len in advance to just do one allocation
  var headersLen = statusLineLen
  for (k, v) in headers:
    if hasCtl(k) or hasCtl(v):
      continue # A header field with a CTL is never written, see RFC 9112 5.5
    # k + ": " + v + "\r\n"
    headersLen += k.len + 2 + v.len + 2
  # "\r\n"
  headersLen += 2

  result = newString(headersLen)
  result[0] = 'H'
  result[1] = 'T'
  result[2] = 'T'
  result[3] = 'P'
  result[4] = '/'
  result[5] = '1'
  result[6] = '.'
  result[7] = '1'
  result[8] = ' '

  var pos = 9
  copyMem(
    result[pos].addr,
    status[0].unsafeAddr,
    status.len
  )
  pos += status.len

  result[pos + 0] = '\r'
  result[pos + 1] = '\n'
  pos += 2

  for (k, v) in headers:
    if hasCtl(k) or hasCtl(v):
      continue # Dropped for the same reason its length was not counted
    copyMem(
      result[pos].addr,
      k.cstring,
      k.len
    )
    pos += k.len

    result[pos + 0] = ':'
    result[pos + 1] = ' '
    pos += 2

    copyMem(
      result[pos].addr,
      v.cstring,
      v.len
    )
    pos += v.len

    result[pos + 0] = '\r'
    result[pos + 1] = '\n'
    pos += 2

  result[pos + 0] = '\r'
  result[pos + 1] = '\n'
  pos += 2

proc encodeResponse*(
  statusCode: int,
  headers: HttpHeaders,
  body: openArray[char]
): string {.raises: [], gcsafe.} =
  ## Encodes HTTP/1.1 status line, headers, and optional inline body into one
  ## pre-sized buffer. Common status lines avoid formatting allocations, and
  ## each header is scanned for CTL bytes once (RFC 9112 5.5).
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

  result[pos + 0] = '\r'
  result[pos + 1] = '\n'
  pos += 2

  if body.len > 0:
    copyMem(result[pos].addr, body[0].unsafeAddr, body.len)

template integerOutOfRangeError() =
  raise newException(ValueError, "Parsed integer outside of valid range")

template invalidIntegerError() =
  raise newException(ValueError, "Invalid integer string")

template invalidHexError() =
  raise newException(ValueError, "Invalid hex string")

proc strictParseInt*(s: openArray[char]): int =
  var
    sign = -1
    i = 0

  if i < s.len and s[i] == '-':
    inc i
    sign = 1

  if i == s.len: # "-"
    invalidIntegerError()

  if i < s.len:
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

  if i == 0 or i != s.len:
    invalidIntegerError()

proc toHexWithoutLeadingZeroes*(i: int): string =
  if i == 0:
    return "0"
  result = toHex(i)
  for i, c in result:
    if c != '0':
      result = result[i .. ^1]
      break

proc strictParseHex*(s: openArray[char]): int =
  var
    i = 0
    bits: uint

  if s.len > 1 and s[i] == '0':
    invalidHexError()

  if s.len > 16:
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

proc unmaskPayload*(
  data: var openArray[char],
  mask: array[4, uint8]
) {.inline, raises: [], gcsafe.} =
  ## In-place RFC 6455 WebSocket payload unmasking, processing 8 bytes per
  ## iteration via endian-independent 64-bit word XOR with a byte-by-byte tail.
  var i = 0
  let n = data.len
  if n >= 8:
    var mask8: array[8, uint8]
    mask8[0] = mask[0]
    mask8[1] = mask[1]
    mask8[2] = mask[2]
    mask8[3] = mask[3]
    mask8[4] = mask[0]
    mask8[5] = mask[1]
    mask8[6] = mask[2]
    mask8[7] = mask[3]
    var mask64: uint64
    copyMem(mask64.addr, mask8[0].addr, 8)
    let limit = n - 7
    while i < limit:
      var word: uint64
      copyMem(word.addr, data[i].addr, 8)
      word = word xor mask64
      copyMem(data[i].addr, word.addr, 8)
      i += 8
  while i < n:
    data[i] = (data[i].uint8 xor mask[i and 3]).char
    inc i
