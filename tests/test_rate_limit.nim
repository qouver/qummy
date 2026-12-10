## SEC-3: the O(1) LRU rate limiter. An injected clock makes every case exact:
## no test here sleeps, so a burst/refill assertion cannot flake.

import qummy, qummy/ratelimit {.all.}, qummy/routers, ./raw_tcp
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

  for badBurst in [1_000_000_001, high(int)]:
    var hugeBurst = defaultRateLimitConfig()
    hugeBurst.burst = badBurst
    raised = false
    try:
      discard newRateLimiter(hugeBurst)
    except QummyError:
      raised = true
    doAssert raised, "burst " & $badBurst & " must be rejected"

  var maxValidBurst = defaultRateLimitConfig()
  maxValidBurst.burst = 1_000_000_000
  let maxLimiter = newRateLimiter(maxValidBurst)
  maxLimiter.close()
  RateLimiter(nil).close()

  # Deprecated destroy alias still works through 0.13.x.
  {.push warning[Deprecated]: off.}
  let compatLimiter = newRateLimiter()
  compatLimiter.destroy()
  {.pop.}

block clockRewindNeverMintsTokens:
  var config = defaultRateLimitConfig()
  config.requestsPerSecond = 10.0
  config.burst = 2
  config.clock = fakeClock
  let limiter = newRateLimiter(config)
  defer: limiter.destroy()

  let t1 = 1_000_000_000'i64
  let tBack = 500_000_000'i64
  doAssert limiter.take("rewind", t1).allowed
  doAssert limiter.take("rewind", t1).allowed
  doAssert not limiter.take("rewind", t1).allowed
  # Out-of-order earlier timestamp must not rewind lastRefill.
  doAssert not limiter.take("rewind", tBack).allowed
  doAssert not limiter.take("rewind", t1).allowed
  # Advancing 100ms past t1 grants exactly one token (10/s).
  doAssert limiter.take("rewind", t1 + 100_000_000'i64).allowed
  doAssert not limiter.take("rewind", t1 + 100_000_000'i64).allowed

  # Extreme signed timestamp jump must not overflow or raise RangeDefect.
  doAssert limiter.take("span", low(int64)).allowed
  doAssert limiter.take("span", high(int64)).allowed

  # Two-arg take() with injected clock and with nil default monotonic clock.
  nowNs = t1 + 200_000_000'i64
  doAssert limiter.take("rewind").allowed
  var monoCfg = defaultRateLimitConfig()
  monoCfg.burst = 1
  monoCfg.requestsPerSecond = 0.001
  let monoLimiter = newRateLimiter(monoCfg)
  defer: monoLimiter.destroy()
  doAssert monoLimiter.take("mono-key").allowed
  doAssert not monoLimiter.take("mono-key").allowed

block seededShardDistributionVariesAcrossInstances:
  let a = newRateLimiter(defaultRateLimitConfig())
  let b = newRateLimiter(defaultRateLimitConfig())
  defer:
    a.destroy()
    b.destroy()
  var diffCount = 0
  for i in 0 ..< 64:
    let k = normalizePeerKey("2001:db8:abcd:" & toHex(i, 4) & "::1")
    if a.shardOf(k) != b.shardOf(k):
      inc diffCount
  doAssert diffCount > 0, "two rate limiter instances must not share shard mapping"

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

block maxKeys32StrictlyHonorsBound:
  # Pick 33 keys that would land in 33 distinct buckets mod 64. With 32 shards
  # and maxKeys = 32 (maxPerShard = 1), at least one must be evicted.
  proc hashMod64(s: string): int =
    var h = 0'u32
    for c in s:
      h = h * 31'u32 + uint32(ord(c))
    int(h mod 64'u32)

  var
    seen: array[64, bool]
    keys: seq[string]
    n = 0
  while keys.len < 33:
    let k = "k" & $n
    inc n
    let b = hashMod64(k)
    if not seen[b]:
      seen[b] = true
      keys.add k

  var config = defaultRateLimitConfig()
  config.requestsPerSecond = 1.0
  config.burst = 1
  config.maxKeys = 32
  config.clock = fakeClock
  let limiter = newRateLimiter(config)
  defer: limiter.destroy()

  for k in keys:
    doAssert limiter.take(k, nowNs).allowed
  var evictedAny = false
  for k in keys:
    if limiter.take(k, nowNs).allowed:
      evictedAny = true
      break
  doAssert evictedAny, "33 distinct keys must evict at least one when maxKeys = 32"

block tinyRateClampsRetryAfterWithoutOverflow:
  for rps in [1e-20, 1e-300, 1e-320]:
    var config = defaultRateLimitConfig()
    config.requestsPerSecond = rps
    config.burst = 1
    config.clock = fakeClock
    let limiter = newRateLimiter(config)
    doAssert limiter.take("slow", nowNs).allowed
    let refused = limiter.take("slow", nowNs)
    doAssert not refused.allowed
    doAssert refused.retryAfterMs >= 1
    doAssert refused.retryAfterMs <= 1_000_000_000
    limiter.destroy()

block destroyFreesMultiNodeShardsAndClosure:
  proc runDestroyTest(seed: int64) =
    let capturedPrefix = "tenant-" & $seed
    var config = defaultRateLimitConfig()
    config.requestsPerSecond = 10.0
    config.burst = 2
    config.maxKeys = 128
    config.clock = fakeClock
    config.keyExtractor = proc(request: Request): string {.gcsafe.} =
      capturedPrefix & request.remoteAddress
    let limiter = newRateLimiter(config)
    for i in 0 ..< 128:
      discard limiter.take("multi-" & $i, nowNs)
    # Promote middle nodes to exercise unlink/linkFront before destroy.
    for i in 0 ..< 64:
      discard limiter.take("multi-" & $i, nowNs)
    limiter.destroy()
  runDestroyTest(nowNs)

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
  for i in 0 ..< threads.len:
    joinThread(threads[i])
  doAssert granted.load() == 50, "granted " & $granted.load()
  limiter.destroy()

const port = Port(8159)

var
  limiter: RateLimiter
  slowLimiter: RateLimiter

proc handler(request: Request) =
  request.respond(200, body = "ok")

proc buildRouter(): Router =
  var config = defaultRateLimitConfig()
  config.requestsPerSecond = 2.0
  config.burst = 2
  config.keyExtractor = proc(request: Request): string {.gcsafe.} = "test-peer"
  limiter = newRateLimiter(config)

  var slowConfig = defaultRateLimitConfig()
  slowConfig.requestsPerSecond = 0.6 # 1 token every 1667 ms -> Retry-After: 2
  slowConfig.burst = 1
  slowConfig.keyExtractor = proc(request: Request): string {.gcsafe.} = "slow-peer"
  slowConfig.clock = fakeClock
  slowLimiter = newRateLimiter(slowConfig)

  var router: Router
  router.group("/limited", proc(g: var RouteGroup) =
    g.use(limiter.middleware())
    g.get("/hit", handler)
  )
  router.group("/slow", proc(g: var RouteGroup) =
    g.use(slowLimiter.middleware())
    g.get("/hit", handler)
  )
  router

let server = newServer(buildRouter())

proc clientProc() {.thread.} =
  server.waitUntilReady()
  proc ask(path: string): string =
    exchange(port,
      "GET " & path & " HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")

  let first = ask("/limited/hit")
  doAssert first.contains("HTTP/1.1 200"), first
  doAssert first.contains("X-RateLimit-Limit: 2"), first
  doAssert first.contains("X-RateLimit-Remaining: 1"), first
  let second = ask("/limited/hit")
  doAssert second.contains("HTTP/1.1 200"), second
  doAssert second.contains("X-RateLimit-Remaining: 0"), second
  let third = ask("/limited/hit")
  doAssert third.contains("HTTP/1.1 429"), third
  doAssert third.contains("Retry-After: 1"), third
  doAssert third.contains("X-RateLimit-Remaining: 0"), third

  # Retry-After rounds up via ceil: 1667 ms becomes 2 seconds, never 1.
  let slowFirst = ask("/slow/hit")
  doAssert slowFirst.contains("HTTP/1.1 200"), slowFirst
  let slowSecond = ask("/slow/hit")
  doAssert slowSecond.contains("HTTP/1.1 429"), slowSecond
  doAssert slowSecond.contains("Retry-After: 2"), slowSecond

  echo "test_rate_limit: PASS"
  limiter.destroy()
  limiter = nil
  slowLimiter.destroy()
  slowLimiter = nil
  server.close()

var clientThread: Thread[void]
createThread(clientThread, clientProc)
server.serve(port)
joinThread(clientThread)
