## OPS-1/2: deterministic `503 Retry-After`, status-class counters, and the
## lock-free `ServerMetrics` snapshot.

import qummy, ./raw_tcp
import std/[atomics, nativesockets, strutils]

const port = Port(8161)

proc handler(request: Request) =
  case request.uri:
  of "/created":
    request.respond(201, body = "c")
  of "/moved":
    request.respond(301)
  of "/missing":
    request.respond(404)
  of "/boom":
    request.respond(500)
  of "/stream":
    var s = request.startStream(200)
    s.writeChunk("streamed")
    s.finish()
  else:
    request.respond(200, body = "ok")

block retryAfterAppearsOnEveryOverloadRejection:
  var cfg = defaultServerConfig()
  cfg.maxConnections = 1
  cfg.overloadRetryAfter = 5
  let server = newServer(handler, config = cfg)
  var clientThread: Thread[void]
  proc clientProc() {.thread.} =
    server.waitUntilReady()
    # Hold the only connection open, so the second is rejected.
    let held = openTcpSocket(port)
    sendAll(held, "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
    discard recvFor(held, 300)
    let refused = exchange(port,
      "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert refused.contains("HTTP/1.1 503"), refused
    doAssert refused.contains("Retry-After: 5"), refused
    doAssert refused.contains("Connection: close"), refused
    doAssert server.metrics().connectionsRejectedTotal >= 1
    doAssert server.metrics().responses5xxTotal >= 1,
      "503 rejectHttp must increment responses5xxTotal"
    held.close()
    server.close()
  createThread(clientThread, clientProc)
  server.serve(port)
  joinThread(clientThread)

block retryAfterCanBeDisabled:
  var cfg = defaultServerConfig()
  cfg.maxConnections = 1
  cfg.overloadRetryAfter = 0
  let server = newServer(handler, config = cfg)
  var clientThread: Thread[void]
  proc clientProc() {.thread.} =
    server.waitUntilReady()
    let held = openTcpSocket(port)
    sendAll(held, "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
    discard recvFor(held, 300)
    let refused = exchange(port,
      "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert refused.contains("HTTP/1.1 503"), refused
    doAssert not refused.contains("Retry-After"), refused
    held.close()
    server.close()
  createThread(clientThread, clientProc)
  server.serve(port)
  joinThread(clientThread)

block negativeRetryAfterIsRejected:
  var cfg = defaultServerConfig()
  cfg.overloadRetryAfter = -1
  doAssertRaises QummyError:
    discard newServer(handler, config = cfg)

block statusCountersAndSnapshot:
  let server = newServer(handler)
  var clientThread: Thread[void]
  proc clientProc() {.thread.} =
    server.waitUntilReady()
    for path in ["/", "/created", "/moved", "/missing", "/boom", "/stream"]:
      discard exchange(port,
        "GET " & path & " HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    let metrics = server.metrics()
    doAssert metrics.responses2xxTotal == 3, $metrics.responses2xxTotal
    doAssert metrics.responses3xxTotal == 1, $metrics.responses3xxTotal
    doAssert metrics.responses4xxTotal == 1, $metrics.responses4xxTotal
    doAssert metrics.responses5xxTotal == 1, $metrics.responses5xxTotal
    doAssert metrics.requestsTotal == 6
    doAssert metrics.bytesWrittenTotal > 0
    doAssert metrics.retainedEventBytes == 0
    server.close()
  createThread(clientThread, clientProc)
  server.serve(port)
  joinThread(clientThread)

block metricsIsReadableFromAnotherThreadWhileServing:
  # The point is that `metrics()` can be read from another thread while the
  # server handles HTTP traffic, without waiting on the reactors.
  let server = newServer(handler)
  var clientThread: Thread[void]
  var stopPolling {.global.}: Atomic[bool]
  var polls {.global.}: Atomic[int]
  polls.store(0)
  stopPolling.store(false)
  proc poller() {.thread.} =
    while not stopPolling.load():
      discard server.metrics()
      discard polls.fetchAdd(1)
  var pollThread: Thread[void]
  proc clientProc() {.thread.} =
    server.waitUntilReady()
    for _ in 0 ..< 50:
      discard exchange(port,
        "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    let snapshot = server.metrics()
    doAssert snapshot.responses2xxTotal == 50, $snapshot.responses2xxTotal
    stopPolling.store(true)
    joinThread(pollThread) # the poller calls metrics() until here; close frees the server
    server.close()
  createThread(pollThread, poller)
  createThread(clientThread, clientProc)
  server.serve(port)
  joinThread(clientThread)
  doAssert polls.load() > 0

echo "test_overload_shedding: PASS"
