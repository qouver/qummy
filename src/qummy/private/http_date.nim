## IMF-fixdate formatting and the per-second cached Date header value.

import std/times

const
  # IMF-fixdate tokens (RFC 9110 5.6.7): `formatHttpDate` writes them and
  # `static_encoding.parseHttpDate` matches them.
  httpDayNames* = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
  httpMonthNames* = [
    "Jan", "Feb", "Mar", "Apr", "May", "Jun",
    "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"
  ]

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
