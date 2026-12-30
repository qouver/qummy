## RFC 6265 cookies. Everything asserted here is either a browser rule the
## server would otherwise emit a silently-ignored cookie for, or a character
## that would let a caller-controlled value break out of its header line.

import qummy, qummy/cookies {.all.}, ./raw_tcp
import std/strutils

template raisesValueError(expr: untyped) =
  doAssertRaises(ValueError):
    discard expr

block parseSkipsMalformedPairsAndKeepsFirst:
  doAssert parseCookies("a=1; b=2") == @[("a", "1"), ("b", "2")]
  doAssert parseCookies("a=1; a=2") == @[("a", "1")]
  doAssert parseCookies("a=1; noequals; =v; b=2") == @[("a", "1"), ("b", "2")]
  doAssert parseCookies("") == @[]
  doAssert parseCookies("  a = 1 ;  b = 2 ") == @[("a", "1"), ("b", "2")]
  # A value that is not a cookie-octet is dropped rather than passed through.
  doAssert parseCookies("a=va,lue") == @[]
  doAssert parseCookies("a=b") == @[("a", "b")]

block parseAcceptsQuotedValues:
  # DQUOTEs around a valid value are stripped and the value is kept.
  doAssert parseCookies("a=\"quoted\"") == @[("a", "quoted")]
  doAssert parseCookies("session=\"abc\"; b=2") == @[("session", "abc"), ("b", "2")]
  doAssert parseCookies("a=\"\"") == @[("a", "")]
  # Quotes do not widen the value: an inner space or a stray quote drops the pair.
  doAssert parseCookies("a=\"b c\"") == @[]
  doAssert parseCookies("a=\"b") == @[]
  doAssert parseCookies("a=b\"") == @[]
  # Formatting stays strict and never emits quotes.
  raisesValueError(formatSetCookie(newCookie("a", "\"abc\"")))

block dedupeChecksEachPairOnce:
  var header: string
  for i in 0 ..< 1200:
    header.add "c" & $i & "=" & $i & "; "
  cookieNameChecks = 0
  let parsed = parseCookies(header)
  doAssert parsed.len == 1200
  doAssert parsed[1199] == ("c1199", "1199")
  # One check per pair. The nested scan made about 720,000 checks here.
  doAssert cookieNameChecks <= 1200, $cookieNameChecks
  # A repeated name later in the header never replaces the first value.
  let withRepeat = parseCookies(header & "c5=late")
  doAssert withRepeat.len == 1200
  doAssert withRepeat[5] == ("c5", "5")

block formatEmitsOnlyThePartsThatWereSet:
  doAssert formatSetCookie(newCookie("a", "1")) ==
    "a=1; Path=/; HttpOnly; Secure; SameSite=Lax"
  doAssert formatSetCookie(newCookie("a", "1", httpOnly = false)) ==
    "a=1; Path=/; Secure; SameSite=Lax"
  doAssert formatSetCookie(newCookie("a", "1", sameSite = ssOmit)) ==
    "a=1; Path=/; HttpOnly; Secure"
  doAssert formatSetCookie(newCookie("a", "1", maxAge = 60)) ==
    "a=1; Path=/; Max-Age=60; HttpOnly; Secure; SameSite=Lax"
  doAssert formatSetCookie(newCookie("a", "", maxAge = 0)).contains(
    "Max-Age=0; Expires=Thu, 01 Jan 1970 00:00:00 GMT")
  doAssert formatSetCookie(newCookie("a", "1", secure = false)) ==
    "a=1; Path=/; HttpOnly; SameSite=Lax"
  doAssert formatSetCookie(newCookie("a", "1", sameSite = ssStrict)) ==
    "a=1; Path=/; HttpOnly; Secure; SameSite=Strict"
  doAssert formatSetCookie(newCookie("a", "1", domain = "example.test")).contains(
    "Domain=example.test")
  # Direct Cookie(...) defaults maxAge = -1 (no accidental Max-Age=0).
  let direct = Cookie(name: "sid", value: "abc")
  doAssert direct.maxAge == -1
  let directFormatted = formatSetCookie(direct)
  doAssert directFormatted == "sid=abc; Secure; SameSite=Lax", directFormatted
  doAssert not directFormatted.contains("Max-Age=0"), directFormatted

block defaultCookieIsSecure:
  # Every default cookie carries Secure; opting out is explicit.
  doAssert newCookie("a", "1").secure
  doAssert Cookie(name: "a", value: "1").secure
  doAssert formatSetCookie(newCookie("a", "1")).contains("; Secure")
  var deleted: HttpHeaders
  deleted.deleteCookie("a")
  doAssert deleted["Set-Cookie"].contains("; Secure")

block browserRejectedCombinationsRaise:
  raisesValueError(formatSetCookie(
    newCookie("a", "1", sameSite = ssNone, secure = false)))
  raisesValueError(formatSetCookie(
    newCookie("__Host-a", "1", domain = "example.test", secure = true)))
  raisesValueError(formatSetCookie(
    newCookie("__Host-a", "1", path = "/sub", secure = true)))
  raisesValueError(formatSetCookie(
    newCookie("__Host-a", "1", secure = false)))
  raisesValueError(formatSetCookie(
    newCookie("__Secure-a", "1", secure = false)))
  # RFC 6265bis ASCII case-insensitive prefix enforcement.
  raisesValueError(formatSetCookie(
    newCookie("__host-a", "1", secure = false)))
  raisesValueError(formatSetCookie(
    newCookie("__HOST-a", "1", path = "/sub", secure = true)))
  raisesValueError(formatSetCookie(
    newCookie("__hOsT-a", "1", domain = "example.test", secure = true)))
  raisesValueError(formatSetCookie(
    newCookie("__SECURE-a", "1", secure = false)))
  raisesValueError(formatSetCookie(
    newCookie("__secure-a", "1", secure = false)))
  doAssert formatSetCookie(newCookie("__host-a", "1", secure = true)).startsWith(
    "__host-a=1; Path=/")
  doAssert formatSetCookie(newCookie("__SECURE-a", "1", secure = true)).startsWith(
    "__SECURE-a=1; Path=/")
  # The valid forms of both prefixes are accepted.
  doAssert formatSetCookie(newCookie("__Host-a", "1", secure = true)).startsWith(
    "__Host-a=1; Path=/")
  doAssert formatSetCookie(newCookie("__Secure-a", "1", secure = true)).startsWith(
    "__Secure-a=1; Path=/")
  doAssert formatSetCookie(
    newCookie("a", "1", sameSite = ssNone, secure = true)
  ).endsWith("Secure; SameSite=None")

block headerInjectionIsRejected:
  raisesValueError(formatSetCookie(
    newCookie("a", "1\r\nSet-Cookie: admin=1")))
  raisesValueError(formatSetCookie(newCookie("a", "1; Secure")))
  raisesValueError(formatSetCookie(newCookie("a b", "1")))
  raisesValueError(formatSetCookie(newCookie("", "1")))
  raisesValueError(formatSetCookie(newCookie("a", "v\nlue")))
  raisesValueError(formatSetCookie(newCookie("a", "va\x00lue")))
  # Path and Domain must reject CTLs (< 0x20, 0x7F) and ';'.
  raisesValueError(formatSetCookie(
    newCookie("a", "1", path = "/\r\nSet-Cookie: evil=1")))
  raisesValueError(formatSetCookie(
    newCookie("a", "1", path = "/; Secure")))
  raisesValueError(formatSetCookie(
    newCookie("a", "1", path = "/\x7f")))
  raisesValueError(formatSetCookie(
    newCookie("a", "1", path = "/\x00")))
  raisesValueError(formatSetCookie(
    newCookie("a", "1", domain = "example.test\r\nX-Inject: 1")))
  raisesValueError(formatSetCookie(
    newCookie("a", "1", domain = "example.test; HttpOnly")))
  raisesValueError(formatSetCookie(
    newCookie("a", "1", domain = "example.test\x7f")))
  raisesValueError(formatSetCookie(
    newCookie("a", "1", domain = "example.test\t")))
  # Non-ASCII bytes (>= 0x80) in Path/Domain are rejected.
  raisesValueError(formatSetCookie(
    newCookie("a", "1", path = "/caf\xC3\xA9")))
  raisesValueError(formatSetCookie(
    newCookie("a", "1", domain = "ex\x80ample.test")))

block repeatedSetCookieIsSeparateLinesAndParsesBack:
  var headers: HttpHeaders
  headers.setCookie(newCookie("a", "1"))
  headers.setCookie(newCookie("b", "2"))
  var lines: seq[string]
  for (k, v) in headers:
    if k == "Set-Cookie":
      lines.add v
  doAssert lines.len == 2, $lines
  doAssert lines[0].startsWith("a=1")
  doAssert lines[1].startsWith("b=2")
  # Round trip: the `name=value` part written above must parse back.
  var pairs: seq[string]
  for line in lines:
    pairs.add line.split(';')[0]
  doAssert parseCookies(pairs.join("; ")) == @[("a", "1"), ("b", "2")]

block deleteCookieExpiresImmediately:
  var headers: HttpHeaders
  headers.deleteCookie("session")
  doAssert headers["Set-Cookie"].contains("Max-Age=0")
  doAssert headers["Set-Cookie"].contains("Expires=Thu, 01 Jan 1970")
  doAssert headers["Set-Cookie"].contains("; Secure")

  var plainHeaders: HttpHeaders
  plainHeaders.deleteCookie("session", secure = false)
  doAssert not plainHeaders["Set-Cookie"].contains("; Secure")

  # __Host- and __Secure- prefixes automatically get Secure so deletion works.
  var hostHeaders: HttpHeaders
  hostHeaders.deleteCookie("__Host-session", secure = false)
  doAssert hostHeaders["Set-Cookie"].startsWith("__Host-session=; Path=/")
  doAssert hostHeaders["Set-Cookie"].contains("; Secure")
  doAssert hostHeaders["Set-Cookie"].contains("Max-Age=0")

  var prefixedSecure: HttpHeaders
  prefixedSecure.deleteCookie("__Secure-token", path = "/app", secure = false)
  doAssert prefixedSecure["Set-Cookie"].startsWith("__Secure-token=; Path=/app")
  doAssert prefixedSecure["Set-Cookie"].contains("; Secure")

  # __Host- still rejects non-root path or Domain.
  var bad: HttpHeaders
  doAssertRaises(ValueError):
    bad.deleteCookie("__Host-session", domain = "example.test")
  doAssertRaises(ValueError):
    bad.deleteCookie("__Host-session", path = "/sub")
  # Case-insensitive __host- / __SECURE- auto-Secure in deleteCookie.
  var lowerHost: HttpHeaders
  lowerHost.deleteCookie("__host-session", secure = false)
  doAssert lowerHost["Set-Cookie"].contains("; Secure")
  var upperSecure: HttpHeaders
  upperSecure.deleteCookie("__SECURE-token", path = "/app", secure = false)
  doAssert upperSecure["Set-Cookie"].contains("; Secure")

const port = Port(8306)

proc handler(request: Request) =
  case request.uri:
  of "/read":
    request.respond(200, body = request.getCookie("session") & "|" &
      request.getCookie("missing", "default"))
  of "/all":
    var parts: seq[string]
    for (k, v) in request.cookies():
      parts.add(k & "=" & v)
    request.respond(200, body = parts.join(","))
  of "/write":
    request.setCookie(newCookie("session", "abc", secure = true))
    request.setCookie(newCookie("theme", "dark", httpOnly = false))
    request.respond(200, body = "written")
  else:
    request.respond(404)

let server = newServer(handler)

proc clientProc() {.thread.} =
  server.waitUntilReady()

  block getCookieReadsTheHeaderAndCaches:
    let raw = exchange(port,
      "GET /read HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n" &
      "Cookie: session=xyz; other=1\r\n\r\n")
    doAssert bodyOf(raw) == "xyz|default", raw

  block everyCookieIsParsedInOrder:
    let raw = exchange(port,
      "GET /all HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n" &
      "Cookie: a=1; b=2; c=3\r\n\r\n")
    doAssert bodyOf(raw) == "a=1,b=2,c=3", raw

  # Multiple Cookie header lines are all parsed with first-wins dedup.
  block multipleCookieHeadersAreAllParsed:
    let raw = exchange(port,
      "GET /all HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n" &
      "Cookie: a=1; b=2\r\n" &
      "cookie: b=override; c=3\r\n\r\n")
    doAssert bodyOf(raw) == "a=1,b=2,c=3", raw

  block setCookieReachesTheWireAsTwoLines:
    let raw = exchange(port,
      "GET /write HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    var cookies: seq[string]
    for line in raw.split("\r\n"):
      if line.startsWith("Set-Cookie: "):
        cookies.add line["Set-Cookie: ".len .. ^1]
    doAssert cookies.len == 2, raw
    doAssert cookies[0].startsWith("session=abc"), raw
    doAssert cookies[1].startsWith("theme=dark"), raw

  echo "test_cookies: PASS"
  server.close()

var clientThread: Thread[void]
createThread(clientThread, clientProc)
server.serve(port)
joinThread(clientThread)
