## SEC4-09: an IPv4-mapped IPv6 CIDR literal (`::ffff:a.b.c.d/n`) must match
## the IPv4 range it names. Every mapped peer normalizes to IPv4 before
## matching, so the pre-fix behavior — building an IPv6 block for n in
## 0..95 — could never match the peers the operator wrote it for: XFF was
## silently ignored, `clientIp()` returned the proxy's address, and the
## rate limiter keyed every client identically.

import qummy, qummy/trusted_proxy, webby/httpheaders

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

echo "IPv4-mapped CIDR prefixes match their IPv4 range"
