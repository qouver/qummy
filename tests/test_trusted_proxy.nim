## SEC-1/4/5: trusted-proxy resolution and WebSocket `Origin` validation.
## The fail-closed rules carry the weight: a malformed entry in
## `X-Forwarded-For` must not fall back to trusting an attacker-authored value.

import qummy, qummy/trusted_proxy, ./raw_tcp
import std/[strutils]

block parseAndMatchIpv4:
  let cidrs = @[parseCidr("10.0.0.0/8"), parseCidr("192.168.1.0/24")]
  doAssert matchesCidr("10.1.2.3", cidrs)
  doAssert matchesCidr("192.168.1.255", cidrs)
  doAssert not matchesCidr("192.168.2.1", cidrs)
  doAssert not matchesCidr("11.0.0.1", cidrs)
  doAssert not matchesCidr("not-an-ip", cidrs)
  # A bare address is a single host.
  doAssert matchesCidr("127.0.0.1", @[parseCidr("127.0.0.1")])
  doAssert not matchesCidr("127.0.0.2", @[parseCidr("127.0.0.1")])
  # /0 matches everything of its family.
  doAssert matchesCidr("8.8.8.8", @[parseCidr("0.0.0.0/0")])

block parseAndMatchIpv6:
  let cidrs = @[parseCidr("::1/128"), parseCidr("2001:db8::/32")]
  doAssert matchesCidr("::1", cidrs)
  doAssert matchesCidr("2001:db8:1234::1", cidrs)
  doAssert not matchesCidr("2001:db9::1", cidrs)
  doAssert not matchesCidr("::2", cidrs)
  # A full-form and a compressed-form address are the same address.
  doAssert matchesCidr("2001:0db8:0000:0000:0000:0000:0000:0001", cidrs)
  # IPv4-mapped IPv6 is matched against IPv4 blocks.
  doAssert matchesCidr("::ffff:10.1.2.3", @[parseCidr("10.0.0.0/8")])

block malformedCidrRaises:
  for bad in ["", "10.0.0.0/33", "::1/129", "abc", "10.0.0.1/abc", "1.2.3"]:
    var raised = false
    try:
      discard parseCidr(bad)
    except ValueError:
      raised = true
    doAssert raised, "expected ValueError for " & repr(bad)

block untrustedPeerCannotSpoof:
  var headers: HttpHeaders
  headers["X-Forwarded-For"] = "1.2.3.4"
  doAssert resolveClientIp(
    "203.0.113.9", headers, @[parseCidr("10.0.0.0/8")]
  ) == "203.0.113.9"

block trustedProxyPeelsRightToLeft:
  var headers: HttpHeaders
  headers["X-Forwarded-For"] = "1.2.3.4, 10.0.0.7"
  # The rightmost entry is the peer nearest us, still inside the trusted block,
  # so the walk continues and returns the first untrusted address.
  doAssert resolveClientIp(
    "10.0.0.5", headers, @[parseCidr("10.0.0.0/8")]
  ) == "1.2.3.4"

block spoofedPrefixIsNotTrusted:
  var headers: HttpHeaders
  # An attacker prepared "9.9.9.9" on the left; the proxy appended real peer.
  headers["X-Forwarded-For"] = "9.9.9.9, 1.2.3.4"
  doAssert resolveClientIp(
    "10.0.0.5", headers, @[parseCidr("10.0.0.0/8")]
  ) == "1.2.3.4"

block malformedEntryFailsClosed:
  let trusted = @[parseCidr("10.0.0.0/8")]
  for bad in ["1.2.3.4, , 10.0.0.7", "1.2.3.4, garbage", "1.2.3.4,,10.0.0.7",
              "1.2.3.4, 999.1.1.1"]:
    var headers: HttpHeaders
    headers["X-Forwarded-For"] = bad
    doAssert resolveClientIp("10.0.0.5", headers, trusted) == "10.0.0.5",
      "chain " & repr(bad) & " must fail closed"

block unixPeerTrustIsExplicit:
  var headers: HttpHeaders
  headers["X-Forwarded-For"] = "1.2.3.4"
  let trusted = @[parseCidr("10.0.0.0/8")]
  doAssert resolveClientIp(
    "unix", headers, trusted, trustUnixPeer = false
  ) == "unix"
  doAssert resolveClientIp(
    "unix", headers, trusted, trustUnixPeer = true
  ) == "1.2.3.4"

block mappedPrefixIsTheV4Range:
  let mappedSlash8 = @[parseCidr("::ffff:10.0.0.0/8")]
  doAssert matchesCidr("10.1.2.3", mappedSlash8)
  doAssert matchesCidr("::ffff:10.1.2.3", mappedSlash8)
  doAssert not matchesCidr("11.0.0.1", mappedSlash8)
  doAssert not matchesCidr("2001:db8::1", mappedSlash8)

block mappedPrefix104StyleStillWorks:
  # /96..128 counts the 96 mapped bits first: /104 is the v4 /8.
  let mappedSlash104 = @[parseCidr("::ffff:10.0.0.0/104")]
  doAssert matchesCidr("10.1.2.3", mappedSlash104)
  doAssert not matchesCidr("11.0.0.1", mappedSlash104)
  let mappedSlash128 = @[parseCidr("::ffff:10.0.0.1/128")]
  doAssert matchesCidr("10.0.0.1", mappedSlash128)
  doAssert not matchesCidr("10.0.0.2", mappedSlash128)

block mappedPrefixDeadZoneRaises:
  for bad in ["::ffff:10.0.0.0/33", "::ffff:10.0.0.0/64", "::ffff:10.0.0.0/95"]:
    var raised = false
    try:
      discard parseCidr(bad)
    except ValueError:
      raised = true
    doAssert raised, bad & " must raise ValueError"

block mappedTrustedProxyHonorsXff:
  # The end-to-end shape from the finding: trustedProxies written in the
  # mapped /8 spelling must make clientIp() honor X-Forwarded-For.
  let trusted = @[parseCidr("::ffff:10.0.0.0/8")]
  var headers: HttpHeaders
  headers["X-Forwarded-For"] = "203.0.113.9"
  doAssert resolveClientIp("10.0.0.5", headers, trusted) == "203.0.113.9"
  doAssert resolveClientIp("::ffff:10.0.0.5", headers, trusted) == "203.0.113.9"
  # An untrusted peer's XFF is still ignored (fail closed).
  doAssert resolveClientIp("192.0.2.1", headers, trusted) == "192.0.2.1"

const port = Port(8311)

proc handler(request: Request) =
  case request.uri:
  of "/ip":
    request.respond(200, body = request.clientIp() & "|" & request.remoteAddress)
  of "/ws":
    if validateOrigin(request, ["https://app.test"]):
      let websocket = request.upgradeToWebSocket()
      websocket.send("accepted")
    else:
      request.respond(403)
  else:
    request.respond(404)

var cfg = defaultServerConfig()
cfg.trustedProxies = @["10.0.0.0/8", "::1/128"]
let server = newServer(
  handler,
  config = cfg
)

block invalidTrustedProxyIsRejectedAtStartup:
  var raised = false
  try:
    var cfg = defaultServerConfig()
    cfg.trustedProxies = @["nonsense"]
    discard newServer(handler, config = cfg)
  except QummyError:
    raised = true
  doAssert raised, "an invalid CIDR must fail at newServer"

proc clientProc() {.thread.} =
  server.waitUntilReady()

  block endToEndClientIp:
    # 127.0.0.1 is not in the trusted list, so the header is ignored.
    let untrusted = exchange(port,
      "GET /ip HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n" &
      "X-Forwarded-For: 8.8.8.8\r\n\r\n")
    doAssert bodyOf(untrusted) == "127.0.0.1|127.0.0.1", untrusted

  block validateOriginExactMatchOnly:
    let exact = exchange(port,
      "GET /ws HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n" &
      "Origin: https://app.test\r\n" &
      "Connection: Upgrade\r\nUpgrade: websocket\r\n" &
      "Sec-WebSocket-Version: 13\r\n" &
      "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n")
    doAssert exact.contains("HTTP/1.1 101"), exact
    let prefixSpoof = exchange(port,
      "GET /ws HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n" &
      "Origin: https://app.test.evil.example\r\n\r\n")
    doAssert prefixSpoof.contains("HTTP/1.1 403"), prefixSpoof
    let missing = exchange(port,
      "GET /ws HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert missing.contains("HTTP/1.1 403"), missing
    # Duplicate Origin headers must fail closed even when the first matches.
    let dupEvil = exchange(port,
      "GET /ws HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n" &
      "Origin: https://app.test\r\n" &
      "Origin: https://evil.example\r\n" &
      "Connection: Upgrade\r\nUpgrade: websocket\r\n" &
      "Sec-WebSocket-Version: 13\r\n" &
      "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n")
    doAssert dupEvil.contains("HTTP/1.1 403"), dupEvil
    let dupSame = exchange(port,
      "GET /ws HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n" &
      "Origin: https://app.test\r\n" &
      "origin: https://app.test\r\n" &
      "Connection: Upgrade\r\nUpgrade: websocket\r\n" &
      "Sec-WebSocket-Version: 13\r\n" &
      "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n")
    doAssert dupSame.contains("HTTP/1.1 403"), dupSame

  echo "test_trusted_proxy: PASS"
  server.close()

var clientThread: Thread[void]
createThread(clientThread, clientProc)
server.serve(port)
joinThread(clientThread)

block negativeCidrPrefixRaises:
  for bad in ["10.0.0.0/-1", "::1/-5", "10.0.0.0/"]:
    var raised = false
    try:
      discard parseCidr(bad)
    except ValueError:
      raised = true
    doAssert raised, "expected ValueError for " & repr(bad)

block multipleXffHeadersAreJoinedInWireOrder:
  let trusted = @[parseCidr("10.0.0.0/8")]
  # Attacker sent first X-Forwarded-For; trusted proxy appended a second line.
  var headers: HttpHeaders
  headers.add(("X-Forwarded-For", "1.2.3.4"))
  headers.add(("X-Forwarded-For", "203.0.113.9"))
  doAssert resolveClientIp("10.0.0.5", headers, trusted) == "203.0.113.9"

  # Case-insensitive matching with a trusted hop in the second header.
  var multiHop: HttpHeaders
  multiHop.add(("x-forwarded-for", "1.2.3.4"))
  multiHop.add(("X-FORWARDED-FOR", "203.0.113.9, 10.0.0.7"))
  doAssert resolveClientIp("10.0.0.5", multiHop, trusted) == "203.0.113.9"

  # An empty trailing X-Forwarded-For header fails closed to remoteAddress.
  var emptyTail: HttpHeaders
  emptyTail.add(("X-Forwarded-For", "1.2.3.4"))
  emptyTail.add(("X-Forwarded-For", ""))
  doAssert resolveClientIp("10.0.0.5", emptyTail, trusted) == "10.0.0.5"

block leadingZeroIpv4IsRejected:
  let trusted = @[parseCidr("10.0.0.0/8")]
  # Single-digit zero octets remain valid.
  doAssert matchesCidr("0.0.0.0", @[parseCidr("0.0.0.0/0")])
  doAssert matchesCidr("10.0.0.10", trusted)
  for bad in ["010.0.0.1", "00.0.0.1", "10.0.0.01", "01.2.3.4", "::ffff:010.0.0.1"]:
    doAssert not matchesCidr(bad, @[parseCidr("0.0.0.0/0")]),
      "leading-zero IP must not match: " & bad
    var headers: HttpHeaders
    headers["X-Forwarded-For"] = bad
    doAssert resolveClientIp("10.0.0.5", headers, trusted) == "10.0.0.5",
      "leading-zero IP in XFF must fail closed: " & bad

block ipv4MappedIpv6CidrHandling:
  let mappedSlash104 = @[parseCidr("::ffff:10.0.0.0/104")]
  doAssert matchesCidr("10.1.2.3", mappedSlash104)
  doAssert matchesCidr("::ffff:10.1.2.3", mappedSlash104)
  doAssert not matchesCidr("11.0.0.1", mappedSlash104)

  let mappedHost = @[parseCidr("::ffff:10.0.0.1")]
  doAssert matchesCidr("10.0.0.1", mappedHost)
  doAssert not matchesCidr("10.0.0.2", mappedHost)

  let mappedAllV4 = @[parseCidr("::ffff:0.0.0.0/96")]
  doAssert matchesCidr("8.8.8.8", mappedAllV4)

  # A mapped literal with prefix 0..32 is the IPv4 prefix of its v4 range
  # Every mapped peer normalizes to IPv4 before matching, so an
  # IPv6 block here could never match the peers it was written for.
  let mappedSlash0 = @[parseCidr("::ffff:10.0.0.1/0")]
  doAssert matchesCidr("8.8.8.8", mappedSlash0)
  doAssert matchesCidr("10.0.0.1", mappedSlash0)
  doAssert not matchesCidr("2001:db8::1", mappedSlash0)

  var raised = false
  try:
    discard parseCidr("::ffff:10.0.0.1/129")
  except ValueError:
    raised = true
  doAssert raised, "::ffff:10.0.0.1/129 must raise ValueError"

block ipv6DottedQuadBeforeCompressionRejected:
  let allV6 = @[parseCidr("::/0")]
  for bad in ["1.2.3.4::1", "1.2.3.4::", "2001:db8:1.2.3.4::1"]:
    doAssert not matchesCidr(bad, allV6), "invalid IPv6 accepted: " & bad
    var raised = false
    try:
      discard parseCidr(bad)
    except ValueError:
      raised = true
    doAssert raised, "expected ValueError for " & bad
