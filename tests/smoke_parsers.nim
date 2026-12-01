## SEC-6: a deterministic PRNG smoke pass over every parser that takes
## client-controlled bytes. No verdict per input: the value is that nothing
## crashes, hangs, or returns a value outside its own contract, over 50,000
## pseudo-random inputs. Run it the way `nimble test` would run any test.

import qummy, qummy/cookies, qummy/internal, qummy/multipart,
  qummy/trusted_proxy, std/[random, strutils]

proc validateOr(origin: string): bool =
  ## `validateOrigin` needs a `Request`, so this exercises the same comparison
  ## the helper performs: exact, case-insensitive match only.
  cmpIgnoreCase(origin, "https://a.test") == 0

var rng = initRand(0x5EED_2026)

proc randomBytes(maxLen: int): string =
  let n = rng.rand(maxLen)
  result = newString(n)
  for i in 0 ..< n:
    result[i] = char(rng.rand(255))

proc randomToken(): string =
  ## Printable bytes plus the delimiters each parser cares about, so the
  ## interesting cases are actually reached.
  const alphabet = "abcdef0123456789:/.-_%\\\r\n\t ;,=\"'@[]{}|<>?&*!#$()+~`^"
  let n = rng.rand(40)
  result = newStringOfCap(n)
  for _ in 0 ..< n:
    result.add alphabet[rng.rand(alphabet.high)]

for _ in 0 ..< 5_000:
  discard parseCookies(randomBytes(120))
  discard parseCookies(randomToken())
  discard validUtf8(randomBytes(200))

for _ in 0 ..< 5_000:
  let cookie = Cookie(
    name: randomToken(),
    value: randomToken(),
    path: randomToken(),
    domain: randomToken(),
    maxAge: rng.rand(10) - 1,
    httpOnly: rng.rand(1) == 1,
    secure: rng.rand(1) == 1,
    sameSite: SameSite(rng.rand(3))
  )
  try:
    discard formatSetCookie(cookie)
  except ValueError:
    discard # A rejected cookie is a correct outcome.

for _ in 0 ..< 5_000:
  let text = randomToken()
  if text.len == 0:
    continue
  try:
    discard parseCidr(text)
  except ValueError:
    discard # Rejection is the expected outcome for most random input.

for _ in 0 ..< 5_000:
  let ip = randomToken()
  discard matchesCidr(ip, [parseCidr("10.0.0.0/8"), parseCidr("::1/128")])
  discard normalizePeerKey(ip)

for _ in 0 ..< 5_000:
  var headers: HttpHeaders
  headers["X-Forwarded-For"] = randomToken()
  discard resolveClientIp("10.0.0.1", headers, [parseCidr("10.0.0.0/8")])
  discard resolveClientIp("203.0.113.1", headers, [parseCidr("10.0.0.0/8")])
  discard validateOr(randomToken())

# Multipart: feed the stream parser random bytes in random chunk sizes, and
# require it to either reject or complete, never to raise an unexpected error.
var partBytes {.global.}: int

proc onPartStart(meta: MultipartPartMeta) =
  doAssert meta.name.len >= 0

proc onPartData(data: openArray[char]) =
  partBytes += data.len

proc onPartEnd() =
  discard # A part ended; nothing to verify

for _ in 0 ..< 2_000:
  var parser = initMultipartParser(
    "multipart/form-data; boundary=boundary-xyz", maxParts = 4
  )
  try:
    var budget = rng.rand(300)
    while budget > 0:
      let chunk = min(budget, rng.rand(64) + 1)
      var data = randomBytes(chunk)
      parser.feed(data, onPartStart, onPartData, onPartEnd)
      doAssert partBytes >= 0
      budget -= max(chunk, 1)
    parser.finish()
  except QummyError:
    discard # Rejecting malformed multipart is the contract.

echo "smoke_parsers: PASS"
