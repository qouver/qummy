## A token-bucket rate limiter with an O(1) LRU bound.
##
## Every operation is hash lookup plus a fixed number of list-pointer updates:
## promoting a key to most-recently-used and evicting the least-recently-used
## key are both constant time. Inserting a new key does not sweep the table:
## it allocates one node and evicts from the LRU tail when its shard is full.

import ./private/[common, server_types, response_io, ip_limits],
  ./trusted_proxy, std/[
  locks, math, monotimes, tables
], webby/httpheaders

const
  limiterShards = 32
  noSlot = -1
  maxRetryAfterMs = 1_000_000_000 # ~11.5 days; fits in int32 with +999 headroom
  maxRateLimitBurst = 1_000_000_000 # well below float64 2^53 exact-integer bound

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

  BucketNode = object
    key: string
    tokens: float64
    lastRefill: int64
    prev, next: int

  Shard = object
    buckets: Table[string, int]
    nodes: seq[BucketNode]
    freeSlots: seq[int]
    head, tail: int # head = most recently used, noSlot = empty
    lock: Lock
    count: int

  RateLimiterObj = object
    config: RateLimitConfig
    shards: array[limiterShards, Shard]
    refillPerNs: float64
    maxPerShard: int
    seed: uint64

  RateLimiter* = ptr RateLimiterObj

proc defaultRateLimitConfig*(): RateLimitConfig {.raises: [], gcsafe.} =
  ## 100 requests per second with a burst of 200, keeping up to 65,536 keys.
  RateLimitConfig(
    requestsPerSecond: 100.0,
    burst: 200,
    maxKeys: 65_536,
    keyExtractor: nil,
    clock: nil
  )

proc unlink(shard: var Shard, idx: int) {.raises: [].} =
  let
    prevIdx = shard.nodes[idx].prev
    nextIdx = shard.nodes[idx].next
  if prevIdx != noSlot:
    shard.nodes[prevIdx].next = nextIdx
  else:
    shard.head = nextIdx
  if nextIdx != noSlot:
    shard.nodes[nextIdx].prev = prevIdx
  else:
    shard.tail = prevIdx
  shard.nodes[idx].prev = noSlot
  shard.nodes[idx].next = noSlot

proc linkFront(shard: var Shard, idx: int) {.raises: [].} =
  shard.nodes[idx].next = shard.head
  shard.nodes[idx].prev = noSlot
  if shard.head != noSlot:
    shard.nodes[shard.head].prev = idx
  shard.head = idx
  if shard.tail == noSlot:
    shard.tail = idx

proc evictTail(shard: var Shard) {.raises: [].} =
  let victim = shard.tail
  if victim == noSlot:
    return
  shard.unlink(victim)
  shard.buckets.del(shard.nodes[victim].key)
  shard.nodes[victim].key.setLen(0)
  shard.freeSlots.add(victim)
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
  if config.burst < 1 or config.burst > maxRateLimitBurst:
    raise newException(
      QummyError,
      "RateLimitConfig.burst must be between 1 and " & $maxRateLimitBurst
    )
  result = cast[RateLimiter](allocShared0(sizeof(RateLimiterObj)))
  result.config = config
  result.refillPerNs = config.requestsPerSecond / 1_000_000_000.0
  result.maxPerShard = max(config.maxKeys div limiterShards, 1)
  result.seed = generateShardSeed(cast[uint64](result))
  for shard in result.shards.mitems:
    initLock(shard.lock)
    shard.head = noSlot
    shard.tail = noSlot

proc close*(limiter: RateLimiter) {.raises: [], gcsafe.} =
  ## Frees every shard and stored config closures. Safe on `nil`.
  if limiter == nil:
    return
  for shard in limiter.shards.mitems:
    deinitLock(shard.lock)
    {.gcsafe.}:
      `=destroy`(shard.buckets)
      `=destroy`(shard.nodes)
      `=destroy`(shard.freeSlots)
  {.gcsafe.}:
    `=destroy`(limiter.config)
  deallocShared(limiter)

proc shardOf(limiter: RateLimiter, key: string): int {.inline, raises: [], gcsafe.} =
  seededShardIndex(key, limiter.seed, limiterShards.uint64)

proc takeImpl(
  limiter: RateLimiter,
  key: string,
  useMonoClock: bool,
  explicitNow: int64
): tuple[allowed: bool, remaining: int, retryAfterMs: int] {.raises: [], gcsafe.} =
  let shard = addr limiter.shards[limiter.shardOf(key)]
  let burst = limiter.config.burst.float64
  withLock shard.lock:
    let now = if useMonoClock: getMonoTime().ticks else: explicitNow
    var idx = shard.buckets.getOrDefault(key, noSlot)
    if idx != noSlot:
      # Refill only when time advances; out-of-order timestamps never rewind.
      if now > shard.nodes[idx].lastRefill:
        let elapsed = cast[uint64](now) - cast[uint64](shard.nodes[idx].lastRefill)
        shard.nodes[idx].tokens = min(
          burst,
          shard.nodes[idx].tokens + elapsed.float64 * limiter.refillPerNs
        )
        shard.nodes[idx].lastRefill = now
      if shard.head != idx:
        unlink(shard[], idx)
        linkFront(shard[], idx)
    else:
      # Evict before inserting so each shard never exceeds `maxPerShard`.
      while shard.count >= limiter.maxPerShard and shard.tail != noSlot:
        evictTail(shard[])
      let node = BucketNode(
        key: key,
        tokens: burst,
        lastRefill: now,
        prev: noSlot,
        next: noSlot
      )
      if shard.freeSlots.len > 0:
        idx = shard.freeSlots.pop()
        shard.nodes[idx] = node
      else:
        idx = shard.nodes.len
        shard.nodes.add(node)
      shard.buckets[key] = idx
      linkFront(shard[], idx)
      inc shard.count
    if shard.nodes[idx].tokens >= 1.0:
      shard.nodes[idx].tokens -= 1.0
      return (true, int(shard.nodes[idx].tokens), 0)
    # Time until one token is available, clamped to avoid float-to-int overflow.
    let missing = 1.0 - shard.nodes[idx].tokens
    let waitMs =
      if limiter.refillPerNs > 0.0:
        let rawMs = (missing / limiter.refillPerNs) / 1e6
        if rawMs.classify in {fcNan, fcInf} or rawMs >= maxRetryAfterMs.float64:
          maxRetryAfterMs
        else:
          max(int(ceil(rawMs)), 1)
      else:
        maxRetryAfterMs
    return (false, 0, waitMs)

proc take*(
  limiter: RateLimiter,
  key: string,
  now: int64
): tuple[allowed: bool, remaining: int, retryAfterMs: int] {.raises: [], gcsafe.} =
  ## Takes one token from `key`'s bucket at monotonic time `now` (ns); when
  ## the bucket is empty, `allowed` is false and `retryAfterMs` says how long to wait.
  takeImpl(limiter, key, useMonoClock = false, explicitNow = now)

proc take*(
  limiter: RateLimiter,
  key: string
): tuple[allowed: bool, remaining: int, retryAfterMs: int] {.raises: [], gcsafe.} =
  ## Takes one token from `key`'s bucket now, using `config.clock` when set
  ## and `getMonoTime()` otherwise.
  if limiter.config.clock != nil:
    takeImpl(limiter, key, useMonoClock = false, explicitNow = limiter.config.clock())
  else:
    takeImpl(limiter, key, useMonoClock = true, explicitNow = 0'i64)

proc middleware*(limiter: RateLimiter): Middleware {.raises: [], gcsafe.} =
  ## A middleware that answers `429 Too Many Requests` with `Retry-After` when
  ## the caller's bucket is empty, and otherwise adds `X-RateLimit-Limit` and
  ## `X-RateLimit-Remaining` to the response.
  let limit =
    if limiter.config.requestsPerSecond >= 1e9: 1_000_000_000
    else: max(int(limiter.config.requestsPerSecond.ceil), 1)
  result = proc(request: Request, next: RequestHandler) {.gcsafe.} =
    let key =
      if limiter.config.keyExtractor != nil:
        limiter.config.keyExtractor(request)
      else:
        normalizePeerKey(request.clientIp())
    let decision = limiter.take(key)
    var headers: HttpHeaders
    headers["X-RateLimit-Limit"] = $limit
    headers["X-RateLimit-Remaining"] = $decision.remaining
    mergeResponseHeaders(request.responseHeaders, headers)
    if not decision.allowed:
      # The rate-limit headers are on `responseHeaders`, which `respond` folds
      # into whatever headers it is given, so a 429 carries them too.
      var reject: HttpHeaders
      reject["Retry-After"] = $(max((decision.retryAfterMs + 999) div 1000, 1))
      request.respond(429, reject)
      return
    next(request)
