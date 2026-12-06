## RFC 6265 cookies: parsing the `Cookie` request header and formatting
## `Set-Cookie` response values. The validation is the point: a cookie value is
## attacker-controlled text that ends up in a response header, so anything that
## could break the header out of its line is rejected with `ValueError`.

import ./server_types, ./response_io, std/strutils, webby/httpheaders

type
  SameSite* = enum
    ssLax, ssStrict, ssNone, ssOmit

  Cookie* = object
    name*: string
    value*: string
    path*: string
    domain*: string
    maxAge*: int = -1
    httpOnly*: bool
    secure*: bool
    sameSite*: SameSite

proc isCookieOctet(c: char): bool {.inline, raises: [].} =
  ## RFC 6265 4.1.1 cookie-octet, minus `"` and `,`: those are legal in an
  ## RFC 6265 value but quoted/comma-joined values are exactly what this module
  ## exists to keep off the wire.
  let o = ord(c)
  c == '!' or (o >= 0x23 and o <= 0x2B) or (o >= 0x2D and o <= 0x3A) or
    (o >= 0x3C and o <= 0x5B) or (o >= 0x5D and o <= 0x7E)

proc isToken(c: char): bool {.inline, raises: [].} =
  ## RFC 9110 5.6.2 tchar, which is what a cookie name has to be.
  c in {'!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|',
    '~'} or c in {'0'..'9'} or c in {'a'..'z'} or c in {'A'..'Z'}

proc validCookieName(name: string): bool {.raises: [].} =
  if name.len == 0:
    return false
  for c in name:
    if not isToken(c):
      return false
  true

proc validCookieValue(value: string): bool {.raises: [].} =
  for c in value:
    if not isCookieOctet(c):
      return false
  true

proc validCookieAttrValue(value: string): bool {.raises: [].} =
  ## Rejects CTLs (`< 0x20`), non-ASCII (`>= 0x7F`), and `;` so Path/Domain
  ## cannot inject extra attributes or split the `Set-Cookie` header line.
  for c in value:
    let o = ord(c)
    if o < 0x20 or o >= 0x7F or c == ';':
      return false
  true

proc startsWithIgnoreAsciiCase(s, prefix: string): bool {.inline, raises: [].} =
  if s.len < prefix.len:
    return false
  for i in 0 ..< prefix.len:
    if toLowerAscii(s[i]) != toLowerAscii(prefix[i]):
      return false
  true

proc parseCookiesInto(
  cookieHeader: string,
  dst: var seq[(string, string)]
) {.raises: [], gcsafe.} =
  for part in cookieHeader.split(';'):
    let pair = part.strip()
    let eq = pair.find('=')
    if eq <= 0:
      continue
    let
      name = pair[0 ..< eq].strip()
      value = pair[eq + 1 .. ^1].strip()
    if not validCookieName(name) or not validCookieValue(value):
      continue
    var duplicate = false
    for (existing, _) in dst:
      if existing == name:
        duplicate = true
        break
    if not duplicate:
      dst.add((name, value))

proc parseCookies*(cookieHeader: string): seq[(string, string)] {.raises: [], gcsafe.} =
  ## Parses a `Cookie` header into name-value pairs. RFC 6265 5.2 is written to
  ## find the cookies a user agent should send, not to judge the sender, so a
  ## pair with no `=`, an empty name, or a bad octet is skipped rather than
  ## failing the whole header. The first occurrence of a name wins, as the RFC
  ## prescribes.
  parseCookiesInto(cookieHeader, result)

proc cookies*(request: Request): seq[(string, string)] {.raises: [], gcsafe.} =
  ## The request's cookies, parsed once across all `Cookie` headers and cached
  ## on the request until the pooled request is reused.
  if request.impl.cookiesParsed:
    return request.impl.parsedCookies
  request.impl.cookiesParsed = true
  request.impl.parsedCookies.setLen(0)
  for (k, v) in request.headers:
    if cmpIgnoreCase(k, "Cookie") == 0:
      parseCookiesInto(v, request.impl.parsedCookies)
  request.impl.parsedCookies

proc getCookie*(request: Request, name: string, default = ""): string {.raises: [], gcsafe.} =
  ## Returns the value of cookie `name`, or `default` when it was not sent.
  for (k, v) in request.cookies():
    if k == name:
      return v
  default

proc formatSetCookie*(cookie: Cookie): string {.raises: [ValueError], gcsafe.} =
  ## Formats one `Set-Cookie` value. Raises `ValueError` on a name or value that
  ## would not survive a round trip through the header, and on the prefix and
  ## `SameSite` combinations browsers silently reject.
  if not validCookieName(cookie.name):
    raise newException(ValueError, "Invalid cookie name: " & cookie.name)
  if not validCookieValue(cookie.value):
    raise newException(
      ValueError,
      "Cookie value contains a character outside RFC 6265 cookie-octet"
    )
  if not validCookieAttrValue(cookie.path):
    raise newException(
      ValueError,
      "Cookie path contains a control character or ';'"
    )
  if not validCookieAttrValue(cookie.domain):
    raise newException(
      ValueError,
      "Cookie domain contains a control character or ';'"
    )
  if cookie.sameSite == ssNone and not cookie.secure:
    # RFC 6265bis 4.1.2.7: browsers reject SameSite=None without Secure.
    raise newException(ValueError, "SameSite=None requires Secure")
  if startsWithIgnoreAsciiCase(cookie.name, "__Host-"):
    if not cookie.secure or cookie.path != "/" or cookie.domain.len != 0:
      raise newException(
        ValueError,
        "__Host- cookies require Secure, Path=/ and no Domain"
      )
  elif startsWithIgnoreAsciiCase(cookie.name, "__Secure-"):
    if not cookie.secure:
      raise newException(ValueError, "__Secure- cookies require Secure")

  result = cookie.name & "=" & cookie.value
  if cookie.domain.len > 0:
    result.add "; Domain=" & cookie.domain
  if cookie.path.len > 0:
    result.add "; Path=" & cookie.path
  if cookie.maxAge >= 0:
    result.add "; Max-Age=" & $cookie.maxAge
    if cookie.maxAge == 0:
      # RFC 6265 5.3 also wants Expires for agents that predate Max-Age.
      result.add "; Expires=Thu, 01 Jan 1970 00:00:00 GMT"
  if cookie.httpOnly:
    result.add "; HttpOnly"
  if cookie.secure:
    result.add "; Secure"
  case cookie.sameSite
  of ssLax: result.add "; SameSite=Lax"
  of ssStrict: result.add "; SameSite=Strict"
  of ssNone: result.add "; SameSite=None"
  of ssOmit: discard # An explicit opt-out: no SameSite attribute is written

proc setCookie*(headers: var HttpHeaders, cookie: Cookie) {.raises: [ValueError], gcsafe.} =
  ## Appends a `Set-Cookie` header line. Repeated calls emit separate lines,
  ## never one comma-joined value.
  headers.add(("Set-Cookie", formatSetCookie(cookie)))

proc setCookie*(request: Request, cookie: Cookie) {.raises: [ValueError], gcsafe.} =
  ## Queues a `Set-Cookie` header on the request's deferred response headers.
  var headers: HttpHeaders
  headers.setCookie(cookie)
  mergeResponseHeaders(request.responseHeaders, headers)

proc newCookie*(
  name: string,
  value: string,
  path = "/",
  httpOnly = true,
  secure = false,
  sameSite = ssLax,
  maxAge = -1,
  domain = ""
): Cookie {.raises: [], gcsafe.} =
  ## Convenience constructor: `formatSetCookie` rejects an invalid combination
  ## at the point the header is written, not here.
  Cookie(
    name: name,
    value: value,
    path: path,
    domain: domain,
    maxAge: maxAge,
    httpOnly: httpOnly,
    secure: secure,
    sameSite: sameSite
  )

proc deleteCookie*(
  headers: var HttpHeaders,
  name: string,
  path = "/",
  domain = "",
  secure = false
) {.raises: [ValueError], gcsafe.} =
  ## Expires a cookie immediately: `Max-Age=0` plus the epoch `Expires` from
  ## RFC 6265 5.3. Automatically enables `Secure` for `__Host-` and `__Secure-`
  ## cookie prefixes so deleting them satisfies RFC 6265bis.
  let needsSecure =
    secure or
    startsWithIgnoreAsciiCase(name, "__Host-") or
    startsWithIgnoreAsciiCase(name, "__Secure-")
  headers.setCookie(Cookie(
    name: name,
    value: "",
    path: path,
    domain: domain,
    maxAge: 0,
    httpOnly: true,
    secure: needsSecure,
    sameSite: ssLax
  ))
