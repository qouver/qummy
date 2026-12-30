## RFC 6265 and RFC 6265bis cookie parsing and `Set-Cookie` formatting.
## `formatSetCookie` validates names, values, attributes, and prefix rules,
## raising `ValueError` on any input that would break or inject header lines.

import ./private/[http_parse, server_types], std/[sets, strutils], webby/httpheaders

const
  hostPrefix = "__host-"
  securePrefix = "__secure-"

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
    secure*: bool = true
      ## Defaults to true since 0.14.0; set false only for plain-HTTP use.
    sameSite*: SameSite

proc isCookieOctet(c: char): bool {.inline, raises: [].} =
  ## RFC 6265 4.1.1 `cookie-octet` (`%x21 / %x23-2B / %x2D-3A / %x3C-5B / %x5D-7E`).
  let o = ord(c)
  c == '!' or (o >= 0x23 and o <= 0x2B) or (o >= 0x2D and o <= 0x3A) or
    (o >= 0x3C and o <= 0x5B) or (o >= 0x5D and o <= 0x7E)

proc validCookieName(name: string): bool {.raises: [].} =
  if name.len == 0:
    return false
  for c in name:
    if c notin tchar:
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

var cookieNameChecks {.threadvar.}: int
  ## Counts dedupe lookups, so tests can pin the work to linear.

proc parseCookiesInto(
  cookieHeader: string,
  dst: var seq[(string, string)],
  seen: var HashSet[string]
) {.raises: [], gcsafe.} =
  for part in cookieHeader.split(';'):
    let pair = part.strip()
    let eq = pair.find('=')
    if eq <= 0:
      continue
    let name = pair[0 ..< eq].strip()
    var value = pair[eq + 1 .. ^1].strip()
    # RFC 6265 4.1.1 allows one pair of DQUOTEs around the value.
    if value.len >= 2 and value[0] == '"' and value[^1] == '"':
      value = value[1 .. ^2]
    if not validCookieName(name) or not validCookieValue(value):
      continue
    inc cookieNameChecks
    if name notin seen:
      seen.incl name
      dst.add((name, value))

proc parseCookies*(cookieHeader: string): seq[(string, string)] {.raises: [], gcsafe.} =
  ## Parses an RFC 6265 4.2 `Cookie` request header into name-value pairs.
  ## Skips pairs with no `=`, an invalid name, or a byte outside `cookie-octet`.
  ## A value wrapped in DQUOTEs is unwrapped before that check.
  ## Keeps the first occurrence of each cookie name.
  var seen = initHashSet[string]()
  parseCookiesInto(cookieHeader, result, seen)

proc cookies*(request: Request): seq[(string, string)] {.raises: [], gcsafe.} =
  ## The request's cookies, parsed once across all `Cookie` headers and cached
  ## on the request until the pooled request is reused.
  if request.impl.cookiesParsed:
    return request.impl.parsedCookies
  request.impl.cookiesParsed = true
  request.impl.parsedCookies.setLen(0)
  var seen = initHashSet[string]()
  for (k, v) in request.headers:
    if cmpIgnoreCase(k, "Cookie") == 0:
      parseCookiesInto(v, request.impl.parsedCookies, seen)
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
  if cookie.name.len >= hostPrefix.len and
      eqIgnoreCaseSlice(cookie.name, 0, hostPrefix.len, hostPrefix):
    if not cookie.secure or cookie.path != "/" or cookie.domain.len != 0:
      raise newException(
        ValueError,
        "__Host- cookies require Secure, Path=/ and no Domain"
      )
  elif cookie.name.len >= securePrefix.len and
      eqIgnoreCaseSlice(cookie.name, 0, securePrefix.len, securePrefix):
    if not cookie.secure:
      raise newException(ValueError, "__Secure- cookies require Secure")

  result = newStringOfCap(
    cookie.name.len + 1 + cookie.value.len +
    cookie.domain.len + cookie.path.len + 64
  )
  result.add cookie.name
  result.add '='
  result.add cookie.value
  if cookie.domain.len > 0:
    result.add "; Domain="
    result.add cookie.domain
  if cookie.path.len > 0:
    result.add "; Path="
    result.add cookie.path
  if cookie.maxAge >= 0:
    result.add "; Max-Age="
    result.addInt cookie.maxAge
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
  request.responseHeaders.setCookie(cookie)

proc newCookie*(
  name: string,
  value: string,
  path = "/",
  httpOnly = true,
  secure = true,
  sameSite = ssLax,
  maxAge = -1,
  domain = ""
): Cookie {.raises: [], gcsafe.} =
  ## Convenience constructor; `secure` defaults to true since 0.14.0.
  ## `formatSetCookie` rejects an invalid combination at the point the header
  ## is written, not here.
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
  secure = true
) {.raises: [ValueError], gcsafe.} =
  ## Expires a cookie immediately: `Max-Age=0` plus the epoch `Expires` from
  ## RFC 6265 5.3. `secure` defaults to true since 0.14.0; `__Host-` and
  ## `__Secure-` cookies get `Secure` even when it is false (RFC 6265bis).
  let needsSecure =
    secure or
    (name.len >= hostPrefix.len and
      eqIgnoreCaseSlice(name, 0, hostPrefix.len, hostPrefix)) or
    (name.len >= securePrefix.len and
      eqIgnoreCaseSlice(name, 0, securePrefix.len, securePrefix))
  headers.setCookie(newCookie(
    name,
    "",
    path = path,
    secure = needsSecure,
    maxAge = 0,
    domain = domain
  ))
