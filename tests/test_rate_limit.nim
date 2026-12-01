## SEC-3: the O(1) LRU rate limiter. An injected clock makes every case exact:
## no test here sleeps, so a burst/refill assertion cannot flake.

import qummy, qummy/ratelimit, qummy/routers, ./raw_tcp
import std/[atomics, strutils]

var nowNs {.global.}: int64
proc fakeClock(): int64 {.raises: [], gcsafe.} = nowNs

block validation:
  var bad = defaultRateLimitConfig()
  bad.maxKeys = 31
  var raised = false
  try:
    discard newRateLimiter(bad)
  except QummyError:
    raised = true
  doAssert raised, "maxKeys < 32 must be rejected"

  var zeroRate = defaultRateLimitConfig()
  zeroRate.requestsPerSecond = 0.0
  raised = false
  try:
    discard newRateLimiter(zeroRate)
  except QummyError:
    raised = true
  doAssert raised

  var zeroBurst = defaultRateLimitConfig()
  zeroBurst.burst = 0
  raised = false
  try:
    discard newRateLimiter(zeroBurst)
  except QummyError:
    raised = true
  doAssert raised

block burstThenRefill:
  var config = defaultRateLimitConfig()
  config.requestsPerSecond = 100.0
  config.burst = 3
  config.keyExtractor = proc(request: Request): string {.gcsafe.} = "k"
  config.clock = fakeClock
  nowNs = 1_000_000_000
  let limiter = newRateLimiter(config)
  defer: limiter.destroy()

  # Three immediate hits consume the burst.
  doAssert limiter.take("k", nowNs).allowed
  doAssert limiter.take("k", nowNs).allowed
  doAssert limiter.take("k", nowNs).allowed
  let refused = limiter.take("k", nowNs)
  doAssert not refused.allowed
  doAssert refused.retryAfterMs >= 1

  # 10 ms later exactly one token (100/s) is back.
  doAssert limiter.take("k", nowNs + 10_000_000).allowed
  doAssert not limiter.take("k", nowNs + 10_000_000).allowed

block kkVuBoundEvictsInConstantTime:
  var config = defaultRateLimitConfig()
  config.requestsPerSecond = 1.0
  config.burst = 1
  config.maxKeys = 32
  config.clock = fakeClock
  let limiter = newRateLimiter(config)
  defer: limiter.destroy()
  # A thousand distinct keys against a 32-key bound: this must stay fast, and
  # the table must never grow past the bound.
  for i in 0 ..< 1000:
    doAssert limiter.take("key" & $i, nowNs + i.int64).allowed
  # The keys inserted most recently are still tracked; the oldest are evicted.
  doAssert limiter.take("key999", nowNs + 2000).allowed == false,
    "a known key at its limit must be refused"
  doAssert limiter.take("key0", nowNs + 3000).allowed,
    "an evicted key is treated as new"

block ipv6AggregatesBySlashSixtyFour:
  var config = defaultRateLimitConfig()
  config.requestsPerSecond = 1.0
  config.burst = 1
  config.clock = fakeClock
  config.keyExtractor = proc(request: Request): string {.gcsafe.} =
    "ignored"
  let limiter = newRateLimiter(config)
  defer: limiter.destroy()
  # Direct key handling matches the normalized peer key.
  doAssert limiter.take(normalizePeerKey("2001:db8:1:2::1"), nowNs).allowed
  doAssert not limiter.take(
    normalizePeerKey("2001:db8:1:2:ffff::9"), nowNs
  ).allowed
  doAssert limiter.take(normalizePeerKey("2001:db8:1:3::1"), nowNs).allowed

block normalizePeerKeyHandlesAllMappedIpv4Forms:
  doAssert normalizePeerKey("::ffff:10.1.2.3") == "10.1.2.3"
  doAssert normalizePeerKey("::FFFF:10.1.2.3") == "10.1.2.3"
  doAssert normalizePeerKey("0:0:0:0:0:ffff:10.1.2.3") == "10.1.2.3"
  doAssert normalizePeerKey("0000:0000:0000:0000:0000:FFFF:10.1.2.3") == "10.1.2.3"
  doAssert normalizePeerKey("::ffff:0a01:0203") == "10.1.2.3"
  doAssert normalizePeerKey("::FFFF:a01:203") == "10.1.2.3"
  doAssert normalizePeerKey("0:0:0:0:0:ffff:0a01:0203") == "10.1.2.3"
  doAssert normalizePeerKey("2001:0db8::1") == normalizePeerKey("2001:db8::2")
  doAssert normalizePeerKey("unix") == "unix"
  doAssert normalizePeerKey("") == ""
  # Malformed IPv6 stays verbatim rather than crashing or matching valid keys.
  doAssert normalizePeerKey("::ffff:999.1.2.3") == "::ffff:999.1.2.3"
  doAssert normalizePeerKey("2001::1::2") == "2001::1::2"

block concurrentTakesNeverOverGrant:
  var config = defaultRateLimitConfig()
  config.requestsPerSecond = 0.001 # Effectively no refill within the test.
  config.burst = 50
  config.maxKeys = 4096
  config.clock = fakeClock
  nowNs = 5_000_000_000
  let limiter = newRateLimiter(config)
  var granted {.global.}: Atomic[int]
  granted.store(0)

  proc worker() {.thread.} =
    for _ in 0 ..< 100:
      if limiter.take("shared", nowNs).allowed:
        discard granted.fetchAdd(1)

  var threads: array[4, Thread[void]]
  for t in threads.mitems:
    createThread(t, worker)
  for t in threads:
    joinThread(t)
  doAssert granted.load() == 50, "granted " & $granted.load()
  limiter.destroy()

const port = Port(8159)

var limiter: RateLimiter

proc handler(request: Request) =
  request.respond(200, body = "ok")

proc buildRouter(): Router =
  var config = defaultRateLimitConfig()
  config.requestsPerSecond = 2.0
  config.burst = 2
  config.keyExtractor = proc(request: Request): string {.gcsafe.} = "test-peer"
  limiter = newRateLimiter(config)
  var router: Router
  router.use(limiter.middleware())
  router.get("/limited", handler)
  router

let server = newServer(buildRouter())

proc clientProc() {.thread.} =
  server.waitUntilReady()
  proc ask(): string =
    exchange(port,
      "GET /limited HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")

  let first = ask()
  doAssert first.contains("200"), first
  doAssert first.contains("X-RateLimit-Limit: 2"), first
  doAssert first.contains("X-RateLimit-Remaining: 1"), first
  let second = ask()
  doAssert second.contains("200"), second
  doAssert second.contains("X-RateLimit-Remaining: 0"), second
  let third = ask()
  doAssert third.contains("429"), third
  doAssert third.contains("Retry-After: "), third
  doAssert third.contains("X-RateLimit-Remaining: 0"), third

  echo "test_rate_limit: PASS"
  limiter.destroy()
  limiter = nil
  server.close()

var clientThread: Thread[void]
createThread(clientThread, clientProc)
server.serve(port)
joinThread(clientThread)
