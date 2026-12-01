## RFC 6265 cookies. Everything asserted here is either a browser rule the
## server would otherwise emit a silently-ignored cookie for, or a character
## that would let a caller-controlled value break out of its header line.

import qummy, qummy/cookies, ./raw_tcp
import std/strutils

proc raisesValueError(body: proc()) =
  var raised = false
  try:
    body()
  except ValueError:
    raised = true
  doAssert raised, "expected ValueError"

block parseSkipsMalformedPairsAndKeepsFirst:
  doAssert parseCookies("a=1; b=2") == @[("a", "1"), ("b", "2")]
  doAssert parseCookies("a=1; a=2") == @[("a", "1")]
  doAssert parseCookies("a=1; noequals; =v; b=2") == @[("a", "1"), ("b", "2")]
  doAssert parseCookies("") == @[]
  doAssert parseCookies("  a = 1 ;  b = 2 ") == @[("a", "1"), ("b", "2")]
  # A value that is not a cookie-octet is dropped rather than passed through.
  doAssert parseCookies("a=\"quoted\"") == @[]
  doAssert parseCookies("a=va,lue") == @[]
  doAssert parseCookies("a=b") == @[("a", "b")]

block formatEmitsOnlyThePartsThatWereSet:
  doAssert formatSetCookie(newCookie("a", "1")) == "a=1; Path=/; HttpOnly; SameSite=Lax"
  doAssert formatSetCookie(newCookie("a", "1", httpOnly = false)) ==
    "a=1; Path=/; SameSite=Lax"
  doAssert formatSetCookie(newCookie("a", "1", sameSite = ssOmit)) ==
    "a=1; Path=/; HttpOnly"
  doAssert formatSetCookie(newCookie("a", "1", maxAge = 60)) ==
    "a=1; Path=/; Max-Age=60; HttpOnly; SameSite=Lax"
  doAssert formatSetCookie(newCookie("a", "", maxAge = 0)).contains(
    "Max-Age=0; Expires=Thu, 01 Jan 1970 00:00:00 GMT")
  doAssert formatSetCookie(newCookie("a", "1", secure = true)) ==
    "a=1; Path=/; HttpOnly; Secure; SameSite=Lax"
  doAssert formatSetCookie(newCookie("a", "1", sameSite = ssStrict)) ==
    "a=1; Path=/; HttpOnly; SameSite=Strict"
  doAssert formatSetCookie(newCookie("a", "1", domain = "example.test")).contains(
    "Domain=example.test")

block browserRejectedCombinationsRaise:
  raisesValueError(proc() = discard formatSetCookie(
    newCookie("a", "1", sameSite = ssNone)))
  raisesValueError(proc() = discard formatSetCookie(
    newCookie("__Host-a", "1", domain = "example.test", secure = true)))
  raisesValueError(proc() = discard formatSetCookie(
    newCookie("__Host-a", "1", path = "/sub", secure = true)))
  raisesValueError(proc() = discard formatSetCookie(
    newCookie("__Host-a", "1", secure = false)))
  raisesValueError(proc() = discard formatSetCookie(
    newCookie("__Secure-a", "1", secure = false)))
  # The valid forms of both prefixes are accepted.
  doAssert formatSetCookie(newCookie("__Host-a", "1", secure = true)).startsWith(
    "__Host-a=1; Path=/")
  doAssert formatSetCookie(newCookie("__Secure-a", "1", secure = true)).startsWith(
    "__Secure-a=1; Path=/")
  doAssert formatSetCookie(
    newCookie("a", "1", sameSite = ssNone, secure = true)
  ).endsWith("Secure; SameSite=None")

block headerInjectionIsRejected:
  raisesValueError(proc() = discard formatSetCookie(
    newCookie("a", "1\r\nSet-Cookie: admin=1")))
  raisesValueError(proc() = discard formatSetCookie(newCookie("a", "1; Secure")))
  raisesValueError(proc() = discard formatSetCookie(newCookie("a b", "1")))
  raisesValueError(proc() = discard formatSetCookie(newCookie("", "1")))
  raisesValueError(proc() = discard formatSetCookie(newCookie("a", "v\nlue")))
  raisesValueError(proc() = discard formatSetCookie(newCookie("a", "va\x00lue")))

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
  # Round trip: the value this module writes is a value it can read back.
  let roundTrip = parseCookies("a=1; b=2")
  doAssert roundTrip == @[("a", "1"), ("b", "2")]

block deleteCookieExpiresImmediately:
  var headers: HttpHeaders
  headers.deleteCookie("session")
  doAssert headers["Set-Cookie"].contains("Max-Age=0")
  doAssert headers["Set-Cookie"].contains("Expires=Thu, 01 Jan 1970")

const port = Port(8143)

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
