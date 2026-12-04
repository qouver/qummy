## Tests for the shared IMF-fixdate formatter: `http_parse.formatHttpDate`
## is the single core behind both `http_parse.httpDate` (Date response
## header, per-second cached) and `static_encoding.httpDateOf`
## (Last-Modified). Golden RFC 9110 vectors, cross-entry-point equality for
## the same instant, the always-4-digit zero-padded year, and the parser
## round trip.

import qummy/http_parse, qummy/static_encoding
import std/times

# Golden IMF-fixdate vectors (verified against a reference UTC clock).
const golden = [
  (0'i64, "Thu, 01 Jan 1970 00:00:00 GMT"),
  (784111777'i64, "Sun, 06 Nov 1994 08:49:37 GMT"), # RFC 9110's example date
  (946684799'i64, "Fri, 31 Dec 1999 23:59:59 GMT"),
  (946684800'i64, "Sat, 01 Jan 2000 00:00:00 GMT"),
  (1700000000'i64, "Tue, 14 Nov 2023 22:13:20 GMT"),
  (4102444800'i64, "Fri, 01 Jan 2100 00:00:00 GMT"),
]

block goldenVectorsMatchBothEntryPoints:
  for (sec, expected) in golden:
    doAssert formatHttpDate(sec) == expected,
      $sec & ": " & formatHttpDate(sec) & " != " & expected
    doAssert httpDateOf(sec) == expected,
      $sec & ": " & httpDateOf(sec) & " != " & expected
    doAssert httpDateOf(sec) == formatHttpDate(sec)
    doAssert parseHttpDate(expected) == sec, expected
    echo "  golden ", expected

block yearIsAlwaysFourDigitsZeroPadded:
  # The pre-dedup static_encoding formatter emitted `$t.year` unpadded, so a
  # year < 1000 produced a 28-char non-fixdate. Unreachable for real mtimes,
  # pinned now so the two entry points cannot drift back apart.
  let sec = dateTime(999, mJan, 2, 3, 4, 5).toTime.toUnix
  let formatted = formatHttpDate(sec)
  doAssert formatted.len == 29, formatted
  doAssert formatted[11 .. 15] == " 0999", formatted
  doAssert httpDateOf(sec) == formatted

block cachedHttpDateMatchesTheCore:
  # httpDate() reads the clock itself, so compare against formatHttpDate at
  # the same second; retry across a second boundary instead of flaking.
  var checked = false
  for _ in 0 ..< 10:
    let before = getTime().toUnix
    let cached = httpDate()
    let after = getTime().toUnix
    if before == after:
      doAssert cached == formatHttpDate(before), cached
      doAssert cached == httpDate(), "the per-second cache changed its answer"
      checked = true
      break
  doAssert checked, "could not observe two clock reads within one second"

echo "test_http_date: PASS"
