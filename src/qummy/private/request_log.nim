## Request-level helpers kept out of the facade, so bundled modules can use them
## without reading or writing request internals.

import common, server_types

proc log*(request: Request, level: LogLevel, args: varargs[string]) {.raises: [], gcsafe.} =
  ## Sends a line to the log handler of the server that owns `request`, so
  ## add-ons log the same way the bundled ones do. A nil handler drops it.
  request.impl.server.log(level, args)

proc setAllowedMethods*(request: Request, methods: string) {.inline, raises: [], gcsafe.} =
  ## Internal: sets the methods the 405 answer for `request` advertises.
  request.impl.allowMethods = methods

proc claimCookieParse*(request: Request): bool {.inline, raises: [], gcsafe.} =
  ## Internal: true on the first call per request, which also empties the cookie cache.
  result = not request.impl.cookiesParsed
  request.impl.cookiesParsed = true
  if result: request.impl.parsedCookies.setLen(0)

proc cookieCache*(request: Request): var seq[(string, string)] {.inline, raises: [], gcsafe.} =
  request.impl.parsedCookies

proc claimClientIp*(request: Request): bool {.inline, raises: [], gcsafe.} =
  ## Internal: true on the first call per request, which resolves the client address.
  result = not request.impl.clientIpCached
  request.impl.clientIpCached = true

proc clientIpCache*(request: Request): var string {.inline, raises: [], gcsafe.} =
  request.impl.cachedClientIp

proc proxyTrust*(request: Request): tuple[cidrs: seq[CidrBlock], unixPeer: bool] {.inline, raises: [], gcsafe.} =
  ## Internal: the trusted-proxy settings of the request's server; none without one.
  if request.impl.server != nil:
    result = (request.impl.server.impl.trustedCidrs, request.impl.server.impl.trustUnixPeer)
