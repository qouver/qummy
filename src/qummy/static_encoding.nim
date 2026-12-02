## Content negotiation and conditional-request validators for static file
## serving: RFC 9110 `Accept-Encoding` q-value ranking for precompressed
## `.br`/`.gz` sidecars, encoding-scoped weak `ETag`s, and the IMF-fixdate
## codec behind `Last-Modified`/`If-Modified-Since`. Split out of
## `static_files.nim` so both stay under the 600-line module ceiling.

import std/[strutils, times]

const
  httpDayNames = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
  httpMonthNames = [
    "Jan", "Feb", "Mar", "Apr", "May", "Jun",
    "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"
  ]

proc parseQValue(text: string): int {.raises: [], gcsafe.} =
  ## Parses an RFC 9110 qvalue into milli-units (0..1000). Malformed input
  ## returns -1 so the coding is excluded rather than guessed at.
  if text.len == 0:
    return -1
  if text[0] == '0':
    if text.len == 1:
      return 0
    if text[1] != '.' or text.len > 5:
      return -1
    var frac = 0
    for i in 2 ..< text.len:
      if text[i] notin '0'..'9':
        return -1
      frac = frac * 10 + (ord(text[i]) - ord('0'))
    case text.len
    of 3: frac * 100
    of 4: frac * 10
    else: frac
  elif text[0] == '1':
    # Only 1, 1., 1.0, 1.00 and 1.000 are valid per the qvalue grammar.
    if text.len == 1:
      return 1000
    if text[1] != '.' or text.len > 5:
      return -1
    for i in 2 ..< text.len:
      if text[i] != '0':
        return -1
    1000
  else:
    -1

proc negotiateEncodings*(
  acceptEncoding: string,
  allowBrotli, allowGzip: bool
): array[2, string] {.raises: [], gcsafe.} =
  ## Ranks the precompressed codings a client accepts, best first, padded
  ## with `""`. RFC 9110 12.5.3: explicit q-values win over `*`, a coding
  ## with q=0 (or a malformed q) is excluded, and `br` beats `gzip` on a
  ## tie. An absent or identity-only header yields no codings.
  ## `identity;q=0` is deliberately ignored: identity is still served when
  ## no precompressed coding is acceptable, matching nginx `gzip_static`
  ## practice — answering 406 is out of scope.
  var
    qBr, qGzip, qStar = -1
    hasBr, hasGzip, hasStar = false
  for item in acceptEncoding.split(','):
    let entry = item.strip()
    if entry.len == 0:
      continue
    var
      name = entry
      q = 1000
    let semi = entry.find(';')
    if semi >= 0:
      name = entry[0 ..< semi].strip()
      let param = entry[semi + 1 .. ^1].strip()
      if param.len >= 2 and (param[0] == 'q' or param[0] == 'Q') and
        param[1] == '=':
        q = parseQValue(param[2 .. ^1].strip())
    if name.len == 0:
      continue
    if cmpIgnoreCase(name, "br") == 0:
      hasBr = true
      qBr = max(qBr, q)
    elif cmpIgnoreCase(name, "gzip") == 0 or cmpIgnoreCase(name, "x-gzip") == 0:
      hasGzip = true
      qGzip = max(qGzip, q)
    elif name == "*":
      hasStar = true
      qStar = max(qStar, q)
  if not hasBr and hasStar:
    qBr = qStar
  if not hasGzip and hasStar:
    qGzip = qStar
  if not allowBrotli:
    qBr = -1
  if not allowGzip:
    qGzip = -1
  if qBr > 0 and qBr >= qGzip:
    result = ["br", if qGzip > 0: "gzip" else: ""]
  elif qGzip > 0:
    result = ["gzip", if qBr > 0: "br" else: ""]


proc httpDateOf*(epochSeconds: int64): string {.raises: [], gcsafe.} =
  ## Formats an RFC 9110 IMF-fixdate `Last-Modified` timestamp.
  let t = fromUnix(epochSeconds).utc
  let md = t.monthday.int
  result = httpDayNames[(ord(t.weekday) + 1) mod 7] & ", " &
    (if md < 10: "0" else: "") & $md & " " &
    httpMonthNames[t.month.ord - 1] & " " & $t.year & " " &
    (if t.hour < 10: "0" else: "") & $t.hour & ":" &
    (if t.minute < 10: "0" else: "") & $t.minute & ":" &
    (if t.second < 10: "0" else: "") & $t.second & " GMT"

proc parseTwoDigits(s: string, i: int): int {.inline, raises: [], gcsafe.} =
  if s[i] notin {'0'..'9'} or s[i + 1] notin {'0'..'9'}:
    return -1
  (ord(s[i]) - ord('0')) * 10 + (ord(s[i + 1]) - ord('0'))

proc findThreeChar(
  s: string,
  i: int,
  names: openArray[string]
): int {.inline, raises: [], gcsafe.} =
  for idx, lit in names:
    if s[i] == lit[0] and s[i + 1] == lit[1] and s[i + 2] == lit[2]:
      return idx
  -1

proc parseHttpDate*(value: string): int64 {.raises: [], gcsafe.} =
  ## Strict allocation-free RFC 9110 IMF-fixdate parser (`ddd, dd MMM yyyy HH:mm:ss GMT`).
  ## Malformed dates return -1, which never matches and so never answers 304.
  var lo = 0
  var hi = value.len - 1
  while lo <= hi and value[lo] in {' ', '\t', '\r', '\n'}: inc lo
  while hi >= lo and value[hi] in {' ', '\t', '\r', '\n'}: dec hi
  if hi - lo + 1 != 29 or
    value[lo + 3] != ',' or value[lo + 4] != ' ' or
    value[lo + 7] != ' ' or value[lo + 11] != ' ' or
    value[lo + 16] != ' ' or value[lo + 19] != ':' or
    value[lo + 22] != ':' or value[lo + 25] != ' ' or
    value[lo + 26] != 'G' or value[lo + 27] != 'M' or value[lo + 28] != 'T':
    return -1
  if findThreeChar(value, lo, httpDayNames) < 0:
    return -1
  let month = findThreeChar(value, lo + 8, httpMonthNames) + 1
  if month == 0:
    return -1
  let
    day = parseTwoDigits(value, lo + 5)
    yearHi = parseTwoDigits(value, lo + 12)
    yearLo = parseTwoDigits(value, lo + 14)
    hour = parseTwoDigits(value, lo + 17)
    minute = parseTwoDigits(value, lo + 20)
    second = parseTwoDigits(value, lo + 23)
  if day < 1 or yearHi < 0 or yearLo < 0 or
    hour < 0 or hour > 23 or minute < 0 or minute > 59 or
    second < 0 or second > 59:
    return -1
  let year = yearHi * 100 + yearLo
  if year < 1970:
    return -1
  let isLeap = (year mod 4 == 0 and year mod 100 != 0) or (year mod 400 == 0)
  const monthLengths = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
  let maxDay = if month == 2 and isLeap: 29 else: monthLengths[month - 1]
  if day > maxDay:
    return -1
  # Howard Hinnant days-from-civil algorithm (exact for year >= 1970).
  let
    y = int64(year - (if month <= 2: 1 else: 0))
    era = y div 400
    yoe = y - era * 400
    mAdj = int64(if month > 2: month - 3 else: month + 9)
    doy = (153 * mAdj + 2) div 5 + int64(day) - 1
    doe = yoe * 365 + yoe div 4 - yoe div 100 + doy
    days = era * 146097 + doe - 719468
  days * 86400 + int64(hour) * 3600 + int64(minute) * 60 + int64(second)

proc weakEtag*(size, mtime: int64, variant = ""): string {.raises: [], gcsafe.} =
  ## A weak validator built from the size and mtime: cheap, and correct for a
  ## file that is replaced rather than edited in place. `variant` scopes the
  ## validator to one representation (e.g. `br`), so caches keyed on a
  ## precompressed sidecar never collide with the identity entity-tag.
  "W/\"" & toHex(mtime, 16) & "-" & toHex(size, 16) &
    (if variant.len > 0: "-" & variant else: "") & "\""

proc unquoteEtag*(value: string): string {.raises: [], gcsafe.} =
  if value.startsWith("W/"):
    value[2 .. ^1]
  else:
    value

proc matchesIfNoneMatch*(headerValue, etag: string): bool {.raises: [], gcsafe.} =
  let target = unquoteEtag(etag)
  for part in headerValue.split(','):
    let candidate = part.strip()
    if candidate == "*" or (candidate.len > 0 and unquoteEtag(candidate) == target):
      return true
  false
