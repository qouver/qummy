## SEC-2: per-transport-peer connection cap.
##
## Sharded to keep the accept path lock-light: each shard owns one lock and one
## table, so two peers that hash apart never contend. IPv6 peers are counted by
## their `/64`, which is the smallest block a single subscriber is normally
## given, so one host cannot open 2^64 connections past the cap.

import ./server_types, std/[locks, strutils, tables]



proc parseHexGroup(part: string, value: var uint16): bool {.raises: [].} =
  if part.len == 0 or part.len > 4:
    return false
  var word = 0'u16
  for c in part:
    word = word shl 4
    case c
    of '0'..'9': word = word or (ord(c) - ord('0')).uint16
    of 'a'..'f': word = word or (ord(c) - ord('a') + 10).uint16
    of 'A'..'F': word = word or (ord(c) - ord('A') + 10).uint16
    else: return false
  value = word
  true

proc normalizePeerKey*(ip: string): string {.raises: [], gcsafe.} =
  ## The key a peer is counted under. `::ffff:a.b.c.d` becomes `a.b.c.d`, an
  ## IPv6 address is truncated to its /64 (by its own bits, not its text, so
  ## `2001:0db8::1` and `2001:db8::1` agree), and `"unix"` is kept verbatim.
  if ip.len == 0 or ip == "unix":
    return ip
  if ip.startsWith("::ffff:") and '.' in ip:
    return ip[7 .. ^1]
  if ':' notin ip:
    return ip
  var
    groups: array[8, uint16]
    count = 0
  let compressAt = ip.find("::")
  var
    leftText, rightText: string
  if compressAt >= 0:
    leftText = ip[0 ..< compressAt]
    rightText = ip[compressAt + 2 .. ^1]
  else:
    leftText = ip
  var
    left, right: seq[string]
  if leftText.len > 0:
    left = leftText.split(':')
  if rightText.len > 0:
    right = rightText.split(':')
  var
    leftWords, rightWords: seq[uint16]
  for part in left:
    var word: uint16
    if not parseHexGroup(part, word):
      return ip
    leftWords.add word
  for part in right:
    var word: uint16
    if not parseHexGroup(part, word):
      return ip
    rightWords.add word
  if compressAt >= 0:
    # `::` stands for at least one zero group, so the two sides together must
    # leave a gap. The right side is aligned to the end of the address: in
    # `2001:db8::1` the `1` is the eighth group, not the third.
    if leftWords.len + rightWords.len > 7:
      return ip
    for k in 0 ..< leftWords.len:
      groups[k] = leftWords[k]
    for k in 0 ..< rightWords.len:
      groups[8 - rightWords.len + k] = rightWords[k]
  else:
    if leftWords.len != 8:
      return ip
    for k in 0 ..< 8:
      groups[k] = leftWords[k]
  # The /64 is the first four groups, written in one canonical form so the
  # full and compressed spellings of one address produce one key.
  for k in 0 ..< 4:
    if k > 0:
      result.add ':'
    result.add toHex(groups[k]).toLowerAscii
  result.add "::/64"

proc shardIndex(key: string): int {.inline, raises: [].} =
  var h = 0'u32
  for c in key:
    h = h * 31'u32 + uint32(ord(c))
  int(h mod peerLimiterShards.uint32)

proc newPeerConnectionLimiter*(maxPerPeer: int): PeerConnectionLimiter {.raises: [].} =
  ## Allocates a limiter for `maxPerPeer` connections per peer. A value of `0`
  ## or less means unlimited and returns `nil`, so the accept path can skip the
  ## table entirely.
  if maxPerPeer <= 0:
    return nil
  result = cast[PeerConnectionLimiter](allocShared0(sizeof(PeerConnectionLimiterObj)))
  result.maxPerPeer = maxPerPeer
  for shard in result.shards.mitems:
    initLock(shard.lock)

proc destroy*(limiter: PeerConnectionLimiter) {.raises: [].} =
  ## Frees every shard. Safe on `nil`, so teardown does not need a branch.
  if limiter == nil:
    return
  for shard in limiter.shards.mitems:
    deinitLock(shard.lock)
    {.gcsafe.}:
      `=destroy`(shard.counts)
  deallocShared(limiter)

proc tryAcquire*(
  limiter: PeerConnectionLimiter,
  ip: string
): bool {.raises: [], gcsafe.} =
  ## Reserves one slot for `ip`. False means the peer is at its cap and the
  ## connection must be answered with 503 and closed. `nil` accepts everything.
  if limiter == nil:
    return true
  let key = normalizePeerKey(ip)
  let shard = addr limiter.shards[shardIndex(key)]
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
  let shard = addr limiter.shards[shardIndex(key)]
  withLock shard.lock:
    let count = shard.counts.getOrDefault(key)
    if count <= 1:
      shard.counts.del(key)
    else:
      shard.counts[key] = count - 1
