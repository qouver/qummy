## SEC-2: per-peer connection cap. Counting is per `/64` for IPv6 and per
## address for IPv4, so one host cannot multiply its allowance by walking its
## own IPv6 space.

import qummy, qummy/private/ip_limits {.all.}, ./raw_tcp
import std/[atomics, nativesockets, os, strutils]

block peerKeyNormalization:
  # IPv4-mapped IPv6 collapses to the IPv4 address.
  doAssert normalizePeerKey("::ffff:10.1.2.3") == "10.1.2.3"
  doAssert normalizePeerKey("10.1.2.3") == "10.1.2.3"
  doAssert normalizePeerKey("unix") == "unix"
  doAssert normalizePeerKey("") == ""
  # Two addresses in the same /64 share a key; a different /64 does not.
  doAssert normalizePeerKey("2001:db8:1:2::1") ==
    normalizePeerKey("2001:db8:1:2:ffff::9")
  doAssert normalizePeerKey("2001:db8:1:2::1") !=
    normalizePeerKey("2001:db8:1:3::1")
  # The full form and the compressed form of the same address agree.
  doAssert normalizePeerKey("2001:0db8:0000:0000:0000:0000:0000:0001") ==
    normalizePeerKey("2001:db8::1")
  # Leading-zero IPv4-mapped IPv6 is malformed and kept verbatim.
  doAssert normalizePeerKey("::ffff:010.0.0.1") == "::ffff:010.0.0.1"

block seededShardDistributionVariesAcrossInstances:
  let a = newPeerConnectionLimiter(2)
  let b = newPeerConnectionLimiter(2)
  defer:
    a.destroy()
    b.destroy()
  var diffCount = 0
  for i in 0 ..< 64:
    let k = normalizePeerKey("2001:db8:abcd:" & toHex(i, 4) & "::1")
    if a.shardOf(k) != b.shardOf(k):
      inc diffCount
  doAssert diffCount > 0, "two peer limiter instances must not share shard mapping"

block limiterCountsAndReleases:
  let limiter = newPeerConnectionLimiter(3)
  doAssert limiter != nil
  doAssert limiter.tryAcquire("10.0.0.1")
  doAssert limiter.tryAcquire("10.0.0.1")
  doAssert limiter.tryAcquire("10.0.0.1")
  doAssert not limiter.tryAcquire("10.0.0.1"), "cap of 3 must hold"
  # A different peer is unaffected.
  doAssert limiter.tryAcquire("10.0.0.2")
  limiter.release("10.0.0.1")
  doAssert limiter.tryAcquire("10.0.0.1"), "a released slot is reusable"
  limiter.destroy()

block zeroMeansUnlimitedAndNilIsSafe:
  let unlimited = newPeerConnectionLimiter(0)
  doAssert unlimited == nil
  doAssert unlimited.tryAcquire("10.0.0.1")
  unlimited.release("10.0.0.1") # nil-safe
  unlimited.destroy() # nil-safe

block ipv6PeersShareTheSlashSixtyFour:
  let limiter = newPeerConnectionLimiter(2)
  doAssert limiter.tryAcquire("2001:db8:1:2::1")
  doAssert limiter.tryAcquire("2001:db8:1:2:aaaa::2")
  doAssert not limiter.tryAcquire("2001:db8:1:2:bbbb::3"),
    "two addresses in one /64 must share the cap"
  doAssert limiter.tryAcquire("2001:db8:1:3::1"), "another /64 is another peer"
  limiter.destroy()

block concurrentAcquireNeverExceedsTheCap:
  # Four threads race for slots on one peer. Only `maxPerPeer` may succeed.
  let limiter = newPeerConnectionLimiter(5)
  var granted {.global.}: Atomic[int]
  granted.store(0)

  proc worker() {.thread.} =
    for _ in 0 ..< 200:
      if limiter.tryAcquire("192.0.2.9"):
        discard granted.fetchAdd(1)

  var threads: array[4, Thread[void]]
  for t in threads.mitems:
    createThread(t, worker)
  for i in 0 ..< threads.len:
    joinThread(threads[i])
  doAssert granted.load() == 5, "granted " & $granted.load()
  limiter.destroy()

block releaseFreesTheKeyInsteadOfLeavingZero:
  let limiter = newPeerConnectionLimiter(1)
  doAssert limiter.tryAcquire("198.51.100.1")
  limiter.release("198.51.100.1")
  # A stale zero entry would still block; it must have been removed.
  doAssert limiter.tryAcquire("198.51.100.1")
  limiter.release("198.51.100.1")
  limiter.release("198.51.100.1") # Under-release must not go negative or crash.
  doAssert limiter.tryAcquire("198.51.100.1")
  limiter.destroy()

const port = Port(8157)

proc handler(request: Request) =
  request.respond(200, body = "ok")

var peerConfig = defaultServerConfig()
peerConfig.maxConnectionsPerPeer = 2
let server = newServer(handler, config = peerConfig)

block negativeCapIsRejected:
  var cfg = defaultServerConfig()
  cfg.maxConnectionsPerPeer = -1
  doAssertRaises QummyError:
    discard newServer(handler, config = cfg)

proc assertRejected(r: string, label: string) =
  when defined(windows):
    # Closing a socket with unread request bytes sends RST on Windows, which
    # can discard the queued 503; the perPeerConnectionsRejected counter
    # assertions below remain the strict proof of rejection there.
    doAssert r.contains("HTTP/1.1 503") or r.len == 0, label & ": " & r
  else:
    doAssert r.contains("HTTP/1.1 503"), label & ": " & r

proc clientProc() {.thread.} =
  server.waitUntilReady()
  # Hold two connections open on the peer (all local requests share 127.0.0.1)
  # and require the third to be refused with 503.
  let first = openTcpSocket(port)
  let second = openTcpSocket(port)
  sendAll(first, "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
  sendAll(second, "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
  discard recvFor(first, 500)
  discard recvFor(second, 500)

  let third = openTcpSocket(port)
  sendAll(third, "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
  let refused = recvUntilClose(third)
  third.close()
  assertRejected(refused, "third connection")
  doAssert server.metrics().perPeerConnectionsRejectedTotal >= 1

  # Several more per-peer rejections must never leak global activeConnections.
  for _ in 0 ..< 5:
    let extra = openTcpSocket(port)
    sendAll(extra, "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    let r = recvUntilClose(extra)
    extra.close()
    assertRejected(r, "extra rejected connection")
  doAssert server.metrics().perPeerConnectionsRejectedTotal >= 6

  # Releasing one held connection frees the slot for a new one.
  first.close()
  for _ in 0 ..< 200:
    if server.metrics().activeConnections <= 1:
      break
    sleep(10)
  let fourth = openTcpSocket(port)
  sendAll(fourth, "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
  let allowed = recvUntilClose(fourth)
  fourth.close()
  doAssert allowed.contains("HTTP/1.1 200"), "after release: " & allowed
  second.close()

  for _ in 0 ..< 40:
    if server.metrics().activeConnections == 0:
      break
    sleep(25)
  doAssert server.metrics().activeConnections == 0,
    "per-peer rejections leaked activeConnections: " & $server.metrics().activeConnections

  echo "test_per_peer_limit: PASS"
  server.close()

# The multi-reactor path hands an accepted connection to another reactor's
# queue. That reactor holds the per-peer slot from then on, so a connection
# closed there has to release it; otherwise the slot is lost and the peer is
# locked out after `maxConnectionsPerPeer` connections ever.
block slotSurvivesMultiReactorHandoff:
  const handoffPort = Port(8165)
  var handoffConfig = defaultServerConfig()
  handoffConfig.ioThreads = 2
  handoffConfig.maxConnectionsPerPeer = 1
  var handoffServer: Server
  handoffServer = newServer(
    proc(request: Request) =
      request.respond(200, body = "ok"),
    config = handoffConfig
  )
  var clientThread: Thread[void]
  proc handoffClient() {.thread.} =
    handoffServer.waitUntilReady()
    # Ten sequential connections with a cap of one. Each is closed before the
    # next, so every one of them must get a 200; a leaked slot would turn the
    # second into a 503.
    for i in 0 ..< 10:
      let sock = openTcpSocket(handoffPort)
      sendAll(sock, "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      let response = recvUntilClose(sock)
      sock.close()
      doAssert response.contains("HTTP/1.1 200"),
        "connection " & $i & " after handoff: " & response
    handoffServer.close()
  createThread(clientThread, handoffClient)
  handoffServer.serve(handoffPort)
  joinThread(clientThread)
  echo "test_per_peer_limit: multi-reactor handoff PASS"

var clientThread: Thread[void]
createThread(clientThread, clientProc)
server.serve(port)
joinThread(clientThread)
