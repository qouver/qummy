## Trusted-proxy client IP resolution and WebSocket `Origin` validation.
##
## `request.remoteAddress` always stays the raw transport peer. `clientIp()`
## only looks at `X-Forwarded-For` when that peer is one of the configured
## proxies, and it walks the header right to left so a client cannot prepend a
## value to spoof its address.

import ./server_types, std/strutils, webby/httpheaders

export server_types.CidrBlock

proc parseV4Slice(
  text: string,
  start, stop: int,
  value: var uint32
): bool {.raises: [].} =
  ## Parses a dotted quad into host-order bits, rejecting leading zeros.
  var octets: array[4, int]
  var index = 0
  var current = -1
  var digits = 0
  for i in start ..< stop:
    let c = text[i]
    if c == '.':
      if current < 0 or index >= 3:
        return false
      octets[index] = current
      inc index
      current = -1
      digits = 0
    elif c in {'0'..'9'}:
      if digits > 0 and current == 0:
        return false
      current = (if current < 0: 0 else: current * 10) + (ord(c) - ord('0'))
      inc digits
      if current > 255:
        return false
    else:
      return false
  if index != 3 or current < 0:
    return false
  octets[3] = current
  value = 0'u32
  for i in 0 ..< 4:
    value = (value shl 8) or octets[i].uint32
  true

proc parseV4(text: string, value: var uint32): bool {.inline, raises: [].} =
  parseV4Slice(text, 0, text.len, value)

proc parseV6Groups(
  text: string,
  start, stop: int,
  groups: var array[8, uint16],
  count: var int,
  allowV4: bool
): bool {.raises: [].} =
  var pos = start
  while true:
    let
      colon = text.find(':', start = pos, last = stop - 1)
      partEnd = if colon >= 0: colon else: stop
      partLen = partEnd - pos
    if partLen == 0:
      return false
    if text.find('.', start = pos, last = partEnd - 1) >= 0:
      # A dotted quad is valid only as the final group of the full address.
      if not allowV4 or colon >= 0 or count + 2 > 8:
        return false
      var v4: uint32
      if not parseV4Slice(text, pos, partEnd, v4):
        return false
      groups[count] = uint16(v4 shr 16)
      groups[count + 1] = uint16(v4 and 0xFFFF)
      count += 2
    else:
      if partLen > 4 or count >= 8:
        return false
      var word = 0'u16
      for idx in pos ..< partEnd:
        let c = text[idx]
        word = word shl 4
        case c
        of '0'..'9': word = word or (ord(c) - ord('0')).uint16
        of 'a'..'f': word = word or (ord(c) - ord('a') + 10).uint16
        of 'A'..'F': word = word or (ord(c) - ord('A') + 10).uint16
        else: return false
      groups[count] = word
      inc count
    if colon < 0:
      break
    pos = colon + 1
    if pos == stop:
      return false
  true

proc parseV6(text: string, value: var array[16, uint8]): bool {.raises: [].} =
  ## Parses an IPv6 literal, including `::` compression and a trailing
  ## `a.b.c.d` group. Rejects zone indices such as `fe80::1%eth0`.
  if text.len == 0 or '%' in text:
    return false

  var all: array[8, uint16]
  let compressAt = text.find("::")
  if compressAt >= 0:
    if text.find("::", compressAt + 2) >= 0:
      return false
    var
      leftCount = 0
      right: array[8, uint16]
      rightCount = 0
    if compressAt > 0:
      if not parseV6Groups(text, 0, compressAt, all, leftCount, allowV4 = false):
        return false
    if compressAt + 2 < text.len:
      if not parseV6Groups(
        text, compressAt + 2, text.len, right, rightCount, allowV4 = true
      ):
        return false
    if leftCount + rightCount > 7:
      # `::` stands for at least one zero group.
      return false
    let rightBase = 8 - rightCount
    for k in 0 ..< rightCount:
      all[rightBase + k] = right[k]
  else:
    var count = 0
    if not parseV6Groups(text, 0, text.len, all, count, allowV4 = true):
      return false
    if count != 8:
      return false

  for k in 0 ..< 8:
    value[2 * k] = uint8(all[k] shr 8)
    value[2 * k + 1] = uint8(all[k] and 0xFF)
  true

proc parseIp*(
  text: string,
  isV6: var bool,
  v4: var uint32,
  v6: var array[16, uint8]
): bool {.raises: [], gcsafe.} =
  ## Parses one address, normalizing `::ffff:a.b.c.d` to IPv4.
  if ':' in text:
    var mapped: array[16, uint8]
    if not parseV6(text, mapped):
      return false
    # ::ffff:0:0/96 carries an IPv4 peer.
    var isMapped = true
    for k in 0 ..< 10:
      if mapped[k] != 0:
        isMapped = false
        break
    if isMapped and mapped[10] == 0xFF and mapped[11] == 0xFF:
      isV6 = false
      v4 = (uint32(mapped[12]) shl 24) or (uint32(mapped[13]) shl 16) or
        (uint32(mapped[14]) shl 8) or uint32(mapped[15])
      return true
    isV6 = true
    v6 = mapped
    return true
  isV6 = false
  parseV4(text, v4)

proc maskBits(prefix: int): array[16, uint8] {.raises: [].} =
  for k in 0 ..< 16:
    let base = k * 8
    if prefix >= base + 8:
      result[k] = 0xFF
    elif prefix > base:
      result[k] = uint8(0xFF shl (8 - (prefix - base)) and 0xFF)

proc parseCidr*(cidr: string): CidrBlock {.raises: [ValueError], gcsafe.} =
  ## Parses `10.0.0.0/8`, `::1/128`, or a bare address (a single host). A
  ## malformed block raises `ValueError`, which `newServer` turns into a
  ## `QummyError` so a typo in `trustedProxies` fails at startup.
  var
    address = cidr.strip()
    prefix = -1
  let
    slash = address.rfind('/')
    hasSlash = slash >= 0
  if hasSlash:
    let prefixText = address[slash + 1 .. ^1]
    address = address[0 ..< slash]
    try:
      prefix = parseInt(prefixText)
    except ValueError:
      raise newException(ValueError, "Invalid CIDR prefix: " & cidr)
    if prefix < 0:
      raise newException(ValueError, "Invalid CIDR prefix: " & cidr)
  var
    isV6: bool
    v4: uint32
    v6: array[16, uint8]
  if not parseIp(address, isV6, v4, v6):
    raise newException(ValueError, "Invalid CIDR address: " & cidr)
  let literalIsV6 = ':' in address
  if isV6:
    let bits = if hasSlash: prefix else: 128
    if bits < 0 or bits > 128:
      raise newException(ValueError, "Invalid IPv6 prefix length: " & cidr)
    result.isIpv6 = true
    result.v6Mask = maskBits(bits)
    for k in 0 ..< 16:
      result.v6Net[k] = v6[k] and result.v6Mask[k]
  elif literalIsV6:
    # An IPv4-mapped literal (`::ffff:a.b.c.d`): every peer normalizes to
    # IPv4 before matching, so the block must be IPv4 or it can never match
    # the peers it was written for. `/0`..`/32` is the IPv4 prefix directly
    # (`::ffff:10.0.0.0/8` means `10.0.0.0/8`); `/96`..`/128` counts the 96
    # mapped bits first. Anything in between is meaningless and rejected.
    let bits =
      if not hasSlash: 32
      elif prefix in 96..128: prefix - 96
      elif prefix in 0..32: prefix
      else: raise newException(ValueError, "Invalid IPv4-mapped prefix length: " & cidr)
    result.v4Mask = if bits == 0: 0'u32 else: high(uint32) shl (32 - bits)
    result.v4Net = v4 and result.v4Mask
  else:
    let bits = if hasSlash: prefix else: 32
    if bits < 0 or bits > 32:
      raise newException(ValueError, "Invalid IPv4 prefix length: " & cidr)
    result.v4Mask = if bits == 0: 0'u32 else: high(uint32) shl (32 - bits)
    result.v4Net = v4 and result.v4Mask

proc matchesParsedCidr(
  isV6: bool,
  v4: uint32,
  v6: array[16, uint8],
  cidrs: openArray[CidrBlock]
): bool {.raises: [], gcsafe.} =
  for cidr in cidrs:
    if cidr.isIpv6 != isV6:
      continue
    if isV6:
      var matched = true
      for k in 0 ..< 16:
        if (v6[k] and cidr.v6Mask[k]) != cidr.v6Net[k]:
          matched = false
          break
      if matched:
        return true
    elif (v4 and cidr.v4Mask) == cidr.v4Net:
      return true

proc matchesCidr*(ip: string, cidrs: openArray[CidrBlock]): bool {.raises: [], gcsafe.} =
  ## True when `ip` matches any block. Unparseable input matches nothing.
  var
    isV6: bool
    v4: uint32
    v6: array[16, uint8]
  if not parseIp(ip, isV6, v4, v6):
    return false
  matchesParsedCidr(isV6, v4, v6, cidrs)

proc resolveClientIp*(
  remoteAddress: string,
  headers: HttpHeaders,
  trustedCidrs: openArray[CidrBlock],
  trustUnixPeer = false
): string {.raises: [], gcsafe.} =
  ## The address to attribute the request to.
  ##
  ## `X-Forwarded-For` is only read when the transport peer is trusted, and it
  ## is walked from the right: each proxy appends, so the rightmost entry is
  ## the one nearest this server. The walk stops at the first entry the server
  ## does not trust. An empty or malformed entry anywhere in the chain fails
  ## closed to `remoteAddress` instead of skipping the garbage and trusting
  ## something an attacker wrote.
  ##
  ## Only `X-Forwarded-For` is supported; RFC 7239 `Forwarded` is not.
  if remoteAddress.len == 0:
    return remoteAddress
  let trusted =
    if remoteAddress == "unix": trustUnixPeer
    else: matchesCidr(remoteAddress, trustedCidrs)
  if not trusted:
    return remoteAddress
  var
    found = false
    entries: seq[string]
  for (k, v) in headers:
    if cmpIgnoreCase(k, "X-Forwarded-For") == 0:
      found = true
      for part in v.split(','):
        entries.add part.strip()
  if not found:
    return remoteAddress
  var lastValid = remoteAddress
  for k in countdown(entries.len - 1, 0):
    let entry = entries[k]
    if entry.len == 0:
      return remoteAddress
    var
      isV6: bool
      v4: uint32
      v6: array[16, uint8]
    if not parseIp(entry, isV6, v4, v6):
      return remoteAddress
    lastValid = entry
    if not matchesParsedCidr(isV6, v4, v6, trustedCidrs):
      return entry
  lastValid

proc clientIp*(request: Request): string {.raises: [], gcsafe.} =
  ## The resolved client address: `request.remoteAddress` unless the request
  ## arrived from a trusted proxy with a valid `X-Forwarded-For`. Resolved once
  ## per request and cached until the pooled request is reused.
  if request.impl.clientIpCached:
    return request.impl.cachedClientIp
  request.impl.clientIpCached = true
  if request.impl.server == nil:
    request.impl.cachedClientIp = request.remoteAddress
  else:
    request.impl.cachedClientIp = resolveClientIp(
      request.remoteAddress,
      request.headers,
      request.impl.server.impl.trustedCidrs,
      request.impl.server.impl.trustUnixPeer
    )
  request.impl.cachedClientIp

proc validateOrigin*(
  request: Request,
  allowedOrigins: openArray[string]
): bool {.raises: [], gcsafe.} =
  ## True when the request carries exactly one WebSocket `Origin` header and it
  ## matches one of `allowedOrigins` (case-insensitive). Exact match, never a
  ## prefix: a prefix check accepts `https://app.example.com.evil.test`.
  var
    origin = ""
    count = 0
  for (k, v) in request.headers:
    if cmpIgnoreCase(k, "Origin") == 0:
      inc count
      if count > 1:
        return false
      origin = v
  if count != 1 or origin.len == 0:
    return false
  for allowed in allowedOrigins:
    if cmpIgnoreCase(origin, allowed) == 0:
      return true
