## Pure HTTP/1.1 header, framing, Host, and IMF-fixdate helpers.

import std/times, webby/httpheaders
from std/strutils import find, cmpIgnoreCase, toLowerAscii

const
  whitespace* = {' ', '\t'}
  # RFC 9110 5.6.2: tchar is everything a field-name may be built from.
  tchar* = {
    'a'..'z', 'A'..'Z', '0'..'9', '!', '#', '$', '%', '&', '\'', '*', '+',
    '-', '.', '^', '_', '`', '|', '~'
  }
  hostChars = {
    'a'..'z', 'A'..'Z', '0'..'9', '-', '.', '_', '~', '!', '$', '&', '\'',
    '(', ')', '*', '+', ',', ';', '=', '%'
  }
  # IMF-fixdate tokens (RFC 9110 5.6.7): `formatHttpDate` writes them and
  # `static_encoding.parseHttpDate` matches them.
  httpDayNames* = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
  httpMonthNames* = [
    "Jan", "Feb", "Mar", "Apr", "May", "Jun",
    "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"
  ]

proc findHeaderEnd*(s: string, start, last: int): int {.inline, raises: [], gcsafe.} =
  ## Equivalent to `s.find("\r\n\r\n", start, last)` without strutils's 256-byte
  ## Boyer-Moore table setup per call.
  if last < 3:
    return -1
  var pos = start
  let limit = last - 3
  while pos <= limit:
    let cr = s.find('\r', pos, limit)
    if cr < 0:
      return -1
    if s[cr + 1] == '\n' and s[cr + 2] == '\r' and s[cr + 3] == '\n':
      return cr
    pos = cr + 1
  -1

proc findCrLf*(s: string, start, last: int): int {.inline, raises: [], gcsafe.} =
  ## Equivalent to `s.find("\r\n", start, last)` without Boyer-Moore table setup.
  let limit = last - 1
  if limit < start:
    return -1
  var pos = start
  while pos <= limit:
    let cr = s.find('\r', pos, limit)
    if cr < 0:
      return -1
    if s[cr + 1] == '\n':
      return cr
    pos = cr + 1
  -1

proc eqIgnoreCaseSlice*(
  s: string,
  start, len: int,
  lit: static string
): bool {.inline, raises: [], gcsafe.} =
  ## Internal: ASCII case-insensitive match of `s[start ..< start+len]` against `lit`.
  if len != lit.len:
    return false
  for i in 0 ..< lit.len:
    if toLowerAscii(s[start + i]) != lit[i]:
      return false
  true

proc valueContainsToken*(v, token: string): bool {.inline, raises: [], gcsafe.} =
  ## Internal: true when comma-separated `v` holds `token`, ignoring ASCII case.
  var first = 0
  while first < v.len:
    var comma = v.find(',', start = first)
    if comma == -1:
      comma = v.len
    var len = comma - first
    while len > 0 and v[first] in whitespace:
      inc first
      dec len
    while len > 0 and v[first + len - 1] in whitespace:
      dec len
    if len > 0 and len == token.len:
      var matches = true
      for i in 0 ..< len:
        if toLowerAscii(v[first + i]) != toLowerAscii(token[i]):
          matches = false
          break
      if matches:
        return true
    first = comma + 1

proc headerContainsToken*(
  headers: HttpHeaders,
  key, token: string
): bool {.raises: [], gcsafe.} =
  ## Case-insensitive check for a comma-delimited token inside header `key`
  ## without heap allocations.
  for (k, v) in headers:
    if cmpIgnoreCase(k, key) == 0:
      if valueContainsToken(v, token):
        return true

proc transferEncodingIsChunkedOnly*(value: string): bool {.raises: [], gcsafe.} =
  ## True only for a Transfer-Encoding value whose coding list is exactly
  ## `chunked`. Qummy decodes no other transfer coding, so a list that names one
  ## (including `gzip, chunked`) cannot be framed and must not be read as
  ## identity framing. See RFC 9112 6.1.
  var
    first = 0
    codings = 0
  while first < value.len:
    var comma = value.find(',', start = first)
    if comma == -1:
      comma = value.len
    var
      start = first
      len = comma - start
    while len > 0 and value[start] in whitespace:
      inc start
      dec len
    while len > 0 and value[start + len - 1] in whitespace:
      dec len
    if len != 7:
      return false # Not `chunked`, or empty because of a stray comma
    for i in 0 ..< len:
      if toLowerAscii(value[start + i]) != "chunked"[i]:
        return false
    inc codings
    first = comma + 1
  result = codings == 1

proc trimOws*(v: string, a, b: var int) {.inline, raises: [], gcsafe.} =
  ## Trims leading and trailing HTTP OWS from the slice `a ..< b`.
  while a < b and v[a] in whitespace:
    inc a
  while b > a and v[b - 1] in whitespace:
    dec b

proc parseQValue*(v: string, start, stop: int): int {.raises: [], gcsafe.} =
  ## Parses an RFC 9110 qvalue into `0..1000`, or `-1` when invalid.
  var
    a = start
    b = stop
  trimOws(v, a, b)
  let n = b - a
  if n == 0:
    return -1
  if v[a] == '1':
    if n == 1:
      return 1000
    if v[a + 1] != '.' or n > 5:
      return -1
    for i in a + 2 ..< b:
      if v[i] != '0':
        return -1
    return 1000
  elif v[a] == '0':
    if n == 1:
      return 0
    if v[a + 1] != '.' or n > 5:
      return -1
    var
      q = 0
      mult = 100
    for i in a + 2 ..< b:
      if v[i] notin {'0'..'9'}:
        return -1
      q += (ord(v[i]) - ord('0')) * mult
      mult = mult div 10
    return q
  else:
    return -1

proc updateQ*(dst: var int, q: int) {.inline, raises: [], gcsafe.} =
  ## Merges `q` into `dst` (`-1` when unset), keeping explicit `0` sticky.
  if q == 0:
    dst = 0
  elif dst != 0 and q > dst:
    dst = q

proc qParam(v: string, semi, comma: int): int {.inline, raises: [], gcsafe.} =
  ## Returns the `q` of the parameters in `v[semi + 1 ..< comma]`: `1000`
  ## when absent, `0` once any `q` is `0` or invalid, else the last `q`.
  result = 1000
  var pStart = semi + 1
  while pStart < comma:
    var nextSemi = v.find(';', start = pStart, last = comma - 1)
    if nextSemi == -1:
      nextSemi = comma
    let eq = if nextSemi > pStart: v.find('=', start = pStart, last = nextSemi - 1) else: -1
    var
      pnStart = pStart
      pnEnd = eq
    if eq != -1:
      trimOws(v, pnStart, pnEnd)
    if eq != -1 and eqIgnoreCaseSlice(v, pnStart, pnEnd - pnStart, "q"):
      let parsed = parseQValue(v, eq + 1, nextSemi)
      if parsed <= 0:
        return 0
      result = parsed
    pStart = nextSemi + 1

iterator acceptEncodingItems*(
  v: string
): tuple[start, len, q: int] {.inline, raises: [], gcsafe.} =
  ## Yields each non-empty coding slice `(start, len)` and parsed q-value
  ## (`0..1000`; invalid `q` yields `0`) from an `Accept-Encoding` header.
  var first = 0
  while first < v.len:
    var comma = v.find(',', start = first)
    if comma == -1:
      comma = v.len
    let semi = if comma > first: v.find(';', start = first, last = comma - 1) else: -1
    var
      cStart = first
      cEnd = if semi == -1: comma else: semi
    trimOws(v, cStart, cEnd)
    if cEnd > cStart:
      yield (cStart, cEnd - cStart, if semi == -1: 1000 else: qParam(v, semi, comma))
    first = comma + 1

proc validIpv4Suffix(v: string, start, stop: int): bool {.raises: [], gcsafe.} =
  var
    i = start
    octets = 0
  while i < stop:
    if octets >= 4:
      return false
    let octetStart = i
    var val = 0
    while i < stop and v[i] in {'0'..'9'}:
      val = val * 10 + (ord(v[i]) - ord('0'))
      if val > 255:
        return false
      inc i
    let digits = i - octetStart
    if digits == 0 or digits > 3 or (digits > 1 and v[octetStart] == '0'):
      return false
    inc octets
    if i < stop:
      if v[i] != '.' or i + 1 == stop:
        return false
      inc i
  octets == 4

proc validIpv6Literal(v: string, start, stop: int): bool {.raises: [], gcsafe.} =
  if stop - start < 2:
    return false
  var
    i = start
    groups = 0
    compressed = false
    hasColon = false
  if v[i] == ':':
    if i + 1 >= stop or v[i + 1] != ':':
      return false
    compressed = true
    hasColon = true
    i += 2
    if i == stop:
      return true
  while i < stop:
    let segStart = i
    var
      hexLen = 0
      hasDot = false
    while i < stop and v[i] != ':':
      if v[i] == '.':
        hasDot = true
        break
      if v[i] notin {'0'..'9', 'a'..'f', 'A'..'F'}:
        return false
      inc hexLen
      inc i
    if hasDot:
      if not validIpv4Suffix(v, segStart, stop):
        return false
      groups += 2
      i = stop
      break
    if hexLen == 0 or hexLen > 4:
      return false
    inc groups
    if i == stop:
      break
    hasColon = true
    inc i
    if i == stop:
      return false
    if v[i] == ':':
      if compressed:
        return false
      compressed = true
      inc i
      if i == stop:
        break
      if v[i] == ':':
        return false
  if not hasColon:
    return false
  if compressed: groups < 8 else: groups == 8

proc validHost*(v: string): bool {.raises: [], gcsafe.} =
  ## RFC 3986 3.2.2: uri-host is a reg-name, an IPv4address or an IP-literal,
  ## followed by an optional `:port`. The comma is a legal sub-delim inside a
  ## reg-name; a space is not, which is why `Host: a, b` is two values and
  ## `Host: a,b` is one host.
  if v.len == 0:
    return false
  var hostEnd = v.len
  if v[0] == '[': # IP-literal
    let closing = find(v, ']')
    if closing < 0 or not validIpv6Literal(v, 1, closing):
      return false
    hostEnd = closing + 1
  else:
    var colon = -1
    for i in 0 ..< v.len:
      if v[i] == ':':
        if colon >= 0:
          return false # A reg-name carries no colon, and a port comes once
        colon = i
      elif v[i] notin hostChars:
        return false
    if colon == 0:
      return false # Empty host
    if colon > 0:
      hostEnd = colon
  if hostEnd < v.len: # `:port`, 1..5 DIGIT in 0..65535
    if v[hostEnd] != ':':
      return false
    let
      portStart = hostEnd + 1
      portLen = v.len - portStart
    if portLen == 0 or portLen > 5:
      return false
    var port = 0
    for i in portStart ..< v.len:
      if v[i] notin {'0'..'9'}:
        return false
      port = port * 10 + (ord(v[i]) - ord('0'))
    if port > 65535:
      return false
  true

proc targetAuthority*(
  uri: string, first, stop: var int
): bool {.raises: [], gcsafe.} =
  ## RFC 9112 3.2.2: for an absolute-form target (`scheme://authority...`)
  ## sets `uri[first ..< stop]` to the authority and returns true. Any other
  ## form (origin, asterisk, a scheme without `//`) returns false.
  if uri.len == 0 or uri[0] notin {'a'..'z', 'A'..'Z'}:
    return false
  var i = 1
  while i < uri.len and uri[i] in {'a'..'z', 'A'..'Z', '0'..'9', '+', '-', '.'}:
    inc i
  if i + 2 >= uri.len or uri[i] != ':' or uri[i + 1] != '/' or uri[i + 2] != '/':
    return false
  first = i + 3
  stop = first
  while stop < uri.len and uri[stop] notin {'/', '?', '#'}:
    inc stop
  true

proc formatHttpDate*(sec: int64): string {.raises: [], gcsafe.} =
  ## The IMF-fixdate of RFC 9110 5.6.7 for `sec` seconds since the Unix
  ## epoch: always 29 bytes, the year zero-padded to 4 digits. Shared by
  ## `httpDate` (Date response header) and static files' Last-Modified, so
  ## the two cannot drift apart.
  let
    dt = fromUnix(sec).utc
    wd = httpDayNames[(ord(dt.weekday) + 1) mod 7]
    mo = httpMonthNames[ord(dt.month) - 1]
    yr = dt.year
    day = dt.monthday
    hr = dt.hour
    mi = dt.minute
    sc = dt.second
  var buf = newString(29)
  buf[0] = wd[0]
  buf[1] = wd[1]
  buf[2] = wd[2]
  buf[3] = ','
  buf[4] = ' '
  buf[5] = chr(ord('0') + day div 10)
  buf[6] = chr(ord('0') + day mod 10)
  buf[7] = ' '
  buf[8] = mo[0]
  buf[9] = mo[1]
  buf[10] = mo[2]
  buf[11] = ' '
  buf[12] = chr(ord('0') + (yr div 1000) mod 10)
  buf[13] = chr(ord('0') + (yr div 100) mod 10)
  buf[14] = chr(ord('0') + (yr div 10) mod 10)
  buf[15] = chr(ord('0') + yr mod 10)
  buf[16] = ' '
  buf[17] = chr(ord('0') + hr div 10)
  buf[18] = chr(ord('0') + hr mod 10)
  buf[19] = ':'
  buf[20] = chr(ord('0') + mi div 10)
  buf[21] = chr(ord('0') + mi mod 10)
  buf[22] = ':'
  buf[23] = chr(ord('0') + sc div 10)
  buf[24] = chr(ord('0') + sc mod 10)
  buf[25] = ' '
  buf[26] = 'G'
  buf[27] = 'M'
  buf[28] = 'T'
  result = move buf

var
  cachedDateSec {.threadvar.}: int64
  cachedDateStr {.threadvar.}: string

const httpDateLen* = 29 ## formatHttpDate always returns this many bytes.

proc refreshHttpDate() {.inline, raises: [], gcsafe.} =
  ## Cached once per second per thread to avoid per-request timezone lookups
  ## and string allocations without cross-thread synchronization.
  let sec = getTime().toUnix()
  if cachedDateStr.len == 0 or cachedDateSec != sec:
    cachedDateSec = sec
    cachedDateStr = formatHttpDate(sec)

proc httpDate*(): string {.raises: [], gcsafe.} =
  ## The IMF-fixdate of RFC 9110 5.6.7, for the Date response header.
  refreshHttpDate()
  result = cachedDateStr

proc copyHttpDate*(dst: var string, pos: int) {.inline, raises: [], gcsafe.} =
  ## Writes the cached Date value into `dst[pos ..< pos + httpDateLen]`
  ## without the string copy `httpDate` returns.
  refreshHttpDate()
  copyMem(dst[pos].addr, cachedDateStr[0].addr, httpDateLen)
