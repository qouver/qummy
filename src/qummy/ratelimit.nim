## SEC-3: a token-bucket rate limiter with an O(1) LRU bound.
##
## Every operation is hash lookup plus a fixed number of list-pointer updates:
## promoting a key to most-recently-used and evicting the least-recently-used
## key are both constant time. There is no sweep on insert, so a flood of new
## keys costs one allocation and one eviction each, never a scan.

import ./common, ./server_types, ./routers, ./response_io, ./ip_limits,
  ./trusted_proxy, std/[
  locks, math, monotimes, tables
], webby/httpheaders

type
  RateLimitKeyExtractor* = proc(request: Request): string {.gcsafe.}
  ClockProc* = proc(): int64 {.raises: [], gcsafe.}
    ## A monotonic clock in nanoseconds. `nil` uses `getMonoTime()`.

  RateLimitConfig* = object
    requestsPerSecond*: float64
    burst*: int
    maxKeys*: int
    keyExtractor*: RateLimitKeyExtractor
      ## `nil` keys by `normalizePeerKey(clientIp())`, i.e. per transport peer.
    clock*: ClockProc
      ## Injectable for deterministic tests; `nil` reads the real clock.

  Bucket = ref object
    key: string
    tokens: float64
    lastRefill: int64
    prev, next: Bucket

  Shard = object
    buckets: Table[string, Bucket]
    head, tail: Bucket # head = most recently used
    lock: Lock
    count: int

  RateLimiterObj = object
    config: RateLimitConfig
    shards: array[64, Shard]
    refillPerNs: float64
    maxPerShard: int

  RateLimiter* = ptr RateLimiterObj

const limiterShards = 64

proc defaultRateLimitConfig*(): RateLimitConfig {.raises: [], gcsafe.} =
  ## 100 requests per second with a burst of 200, keeping up to 65,536 keys.
  RateLimitConfig(
    requestsPerSecond: 100.0,
    burst: 200,
    maxKeys: 65_536,
    keyExtractor: nil,
    clock: nil
  )

proc shardOf(key: string): int {.inline, raises: [].} =
  var h = 0'u32
  for c in key:
    h = h * 31'u32 + uint32(ord(c))
  int(h mod limiterShards.uint32)

proc unlink(shard: var Shard, bucket: Bucket) {.raises: [].} =
  if bucket.prev != nil:
    bucket.prev.next = bucket.next
  else:
    shard.head = bucket.next
  if bucket.next != nil:
    bucket.next.prev = bucket.prev
  else:
    shard.tail = bucket.prev
  bucket.prev = nil
  bucket.next = nil

proc linkFront(shard: var Shard, bucket: Bucket) {.raises: [].} =
  bucket.next = shard.head
  bucket.prev = nil
  if shard.head != nil:
    shard.head.prev = bucket
  shard.head = bucket
  if shard.tail == nil:
    shard.tail = bucket

proc evictTail(shard: var Shard) {.raises: [].} =
  let victim = shard.tail
  if victim == nil:
    return
  shard.unlink(victim)
  shard.buckets.del(victim.key)
  dec shard.count

proc newRateLimiter*(
  config: RateLimitConfig = defaultRateLimitConfig()
): RateLimiter {.raises: [QummyError].} =
  ## Builds a limiter. Raises `QummyError` when `maxKeys` is below 32 (too few
  ## to be useful and a sign of a typo), when the rate is not positive, or when
  ## `burst` is below 1.
  if config.maxKeys < 32:
    raise newException(QummyError, "RateLimitConfig.maxKeys must be >= 32")
  if not (config.requestsPerSecond > 0.0) or config.requestsPerSecond == Inf:
    raise newException(
      QummyError, "RateLimitConfig.requestsPerSecond must be finite and > 0"
    )
  if config.burst < 1:
    raise newException(QummyError, "RateLimitConfig.burst must be >= 1")
  result = cast[RateLimiter](allocShared0(sizeof(RateLimiterObj)))
  result.config = config
  result.refillPerNs = config.requestsPerSecond / 1_000_000_000.0
  result.maxPerShard = max(config.maxKeys div limiterShards, 1)
  for shard in result.shards.mitems:
    initLock(shard.lock)

proc destroy*(limiter: RateLimiter) {.raises: [], gcsafe.} =
  ## Frees every shard. Safe on `nil`.
  if limiter == nil:
    return
  for shard in limiter.shards.mitems:
    deinitLock(shard.lock)
    {.gcsafe.}:
      `=destroy`(shard.buckets)
  deallocShared(limiter)

proc take*(
  limiter: RateLimiter,
  key: string,
  now: int64
): tuple[allowed: bool, remaining: int, retryAfterMs: int] {.raises: [].} =
  let shard = addr limiter.shards[shardOf(key)]
  let burst = limiter.config.burst.float64
  withLock shard.lock:
    var bucket = shard.buckets.getOrDefault(key)
    if bucket != nil:
      # Refill by elapsed time and promote to most recently used.
      let elapsed = max(now - bucket.lastRefill, 0'i64)
      bucket.tokens = min(burst, bucket.tokens + elapsed.float64 * limiter.refillPerNs)
      bucket.lastRefill = now
      if shard.head != bucket:
        unlink(shard[], bucket)
        linkFront(shard[], bucket)
    else:
      # A new key costs one allocation and, at the bound, one eviction.
      bucket = Bucket(key: key, tokens: burst, lastRefill: now)
      shard.buckets[key] = bucket
      linkFront(shard[], bucket)
      inc shard.count
      while shard.count > limiter.maxPerShard and shard.tail != nil and
        shard.tail != bucket:
        evictTail(shard[])
    if bucket.tokens >= 1.0:
      bucket.tokens -= 1.0
      return (true, int(bucket.tokens), 0)
    # Time until one token is available.
    let missing = 1.0 - bucket.tokens
    let waitNs =
      if limiter.refillPerNs > 0.0: missing / limiter.refillPerNs else: 1e9
    return (false, 0, max(int(waitNs / 1e6), 1))

proc middleware*(limiter: RateLimiter): Middleware {.raises: [], gcsafe.} =
  ## A middleware that answers `429 Too Many Requests` with `Retry-After` when
  ## the caller's bucket is empty, and otherwise adds `X-RateLimit-Limit` and
  ## `X-RateLimit-Remaining` to the response.
  let
    cfg = limiter.config
    limit = int(cfg.requestsPerSecond.ceil)
  result = proc(request: Request, next: RequestHandler) {.gcsafe.} =
    let key =
      if cfg.keyExtractor != nil: cfg.keyExtractor(request)
      else: normalizePeerKey(request.clientIp())
    let now = if cfg.clock != nil: cfg.clock() else: getMonoTime().ticks
    let decision = limiter.take(key, now)
    var headers: HttpHeaders
    headers["X-RateLimit-Limit"] = $limit
    headers["X-RateLimit-Remaining"] = $decision.remaining
    mergeResponseHeaders(request.responseHeaders, headers)
    if not decision.allowed:
      # The rate-limit headers are on `responseHeaders`, which `respond` folds
      # into whatever headers it is given, so a 429 carries them too.
      var reject: HttpHeaders
      reject["Retry-After"] = $(max(decision.retryAfterMs div 1000, 1))
      request.respond(429, reject)
      return
    next(request)
