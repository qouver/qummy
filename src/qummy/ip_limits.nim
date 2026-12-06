## SEC-2: per-transport-peer connection cap.
##
## Sharded to keep the accept path lock-light: each shard owns one lock and one
## table, so two peers that hash apart never contend. IPv6 peers are counted by
## their `/64`, which is the smallest block a single subscriber is normally
## given, so one host cannot open 2^64 connections past the cap.

import ./server_types, ./trusted_proxy, std/[
  locks, monotimes, sysrand, tables
]

proc generateShardSeed*(fallbackAddr: uint64): uint64 {.raises: [], gcsafe.} =
  ## Returns a per-instance random 64-bit seed for shard hashing, falling back
  ## to monotonic time mixed with the limiter pointer if OS randomness fails.
  var buf: array[8, byte]
  if urandom(buf):
    for i in 0 ..< 8:
      result = (result shl 8) or buf[i].uint64
  else:
    result = cast[uint64](getMonoTime().ticks) xor fallbackAddr

proc seededShardIndex*(
  key: string,
  seed: uint64,
  shardCount: uint64
): int {.inline, raises: [], gcsafe.} =
  ## FNV-1a with per-instance seed and splitmix64 finalizer so crafted keys
  ## cannot predictably target a single shard across instances.
  var h = 14695981039346656037'u64 xor seed
  for c in key:
    h = (h xor uint64(ord(c))) * 1099511628211'u64
  h = (h xor (h shr 30)) * 0xbf58476d1ce4e5b9'u64
  h = (h xor (h shr 27)) * 0x94d049bb133111eb'u64
  h = h xor (h shr 31)
  int(h mod shardCount)

proc normalizePeerKey*(ip: string): string {.raises: [], gcsafe.} =
  ## The key a peer is counted under. IPv4-mapped IPv6 addresses (including
  ## `::FFFF:a.b.c.d`, `0:0:0:0:0:ffff:a.b.c.d`, and hex-mapped
  ## `::ffff:0a01:0203`) collapse to `a.b.c.d`, an IPv6 address is truncated to
  ## its /64 (by its own bits, not its text, so `2001:0db8::1` and
  ## `2001:db8::1` agree), and `"unix"` or unparseable inputs are kept verbatim.
  if ip.len == 0 or ip == "unix" or ':' notin ip:
    return ip
  var
    isV6: bool
    v4: uint32
    v6: array[16, uint8]
  if not parseIp(ip, isV6, v4, v6):
    return ip
  if not isV6:
    return $((v4 shr 24) and 0xFF'u32) & "." &
      $((v4 shr 16) and 0xFF'u32) & "." &
      $((v4 shr 8) and 0xFF'u32) & "." &
      $(v4 and 0xFF'u32)
  # The /64 is the first four 16-bit groups, written in one canonical form so
  # the full and compressed spellings of one address produce one key.
  const hexDigits = "0123456789abcdef"
  result = newStringOfCap(24)
  for k in 0 ..< 4:
    if k > 0:
      result.add ':'
    let
      hi = v6[2 * k]
      lo = v6[2 * k + 1]
    result.add hexDigits[hi shr 4]
    result.add hexDigits[hi and 0x0F'u8]
    result.add hexDigits[lo shr 4]
    result.add hexDigits[lo and 0x0F'u8]
  result.add "::/64"

proc newPeerConnectionLimiter*(maxPerPeer: int): PeerConnectionLimiter {.raises: [].} =
  ## Allocates a limiter for `maxPerPeer` connections per peer. A value of `0`
  ## or less means unlimited and returns `nil`, so the accept path can skip the
  ## table entirely.
  if maxPerPeer <= 0:
    return nil
  result = cast[PeerConnectionLimiter](
    allocShared0(sizeof(PeerConnectionLimiterObj))
  )
  result.maxPerPeer = maxPerPeer
  result.seed = generateShardSeed(cast[uint64](result))
  for shard in result.shards.mitems:
    initLock(shard.lock)

proc destroy*(limiter: PeerConnectionLimiter) {.raises: [], gcsafe.} =
  ## Frees every shard. Safe on `nil`, so teardown does not need a branch.
  if limiter == nil:
    return
  for shard in limiter.shards.mitems:
    deinitLock(shard.lock)
    {.gcsafe.}:
      `=destroy`(shard.counts)
  deallocShared(limiter)

proc shardOf(
  limiter: PeerConnectionLimiter,
  key: string
): int {.inline, raises: [], gcsafe.} =
  seededShardIndex(key, limiter.seed, peerLimiterShards.uint64)

proc tryAcquire*(
  limiter: PeerConnectionLimiter,
  ip: string
): bool {.raises: [], gcsafe.} =
  ## Reserves one slot for `ip`. False means the peer is at its cap and the
  ## connection must be answered with 503 and closed. `nil` accepts everything.
  if limiter == nil:
    return true
  let key = normalizePeerKey(ip)
  let shard = addr limiter.shards[limiter.shardOf(key)]
  withLock shard.lock:
    let count = shard.counts.getOrDefault(key)
    if count >= limiter.maxPerPeer:
      return false
    shard.counts[key] = count + 1
  true

proc release*(
  limiter: PeerConnectionLimiter,
  ip: string
) {.raises: [], gcsafe.} =
  ## Gives back one slot. Called once per accepted connection that acquired
  ## one, from the same place that decrements `activeConnections`.
  if limiter == nil:
    return
  let key = normalizePeerKey(ip)
  let shard = addr limiter.shards[limiter.shardOf(key)]
  withLock shard.lock:
    let count = shard.counts.getOrDefault(key)
    if count <= 1:
      shard.counts.del(key)
    else:
      shard.counts[key] = count - 1
