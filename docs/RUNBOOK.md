# Qummy operations runbook

How to size, supervise, and observe a Qummy deployment. Everything here
reflects the shipped defaults (`defaultServerConfig()`); override any of it
by starting from `defaultServerConfig()` and setting fields.

## Sizing a deployment

### Threads

`ioThreads` defaults to one reactor per core. `workerThreads` defaults to
`10 x cores`, sized for handlers that block: throughput is capped at
`workers / handler-latency`. If no handler blocks, ~32 workers is enough
(+6% throughput and about 6 MB less RSS than 80 workers on an 8-core host;
see [Worker count](benchmarks.md#worker-count-throughput-vs-memory); noisy
host, end loadavg 9.13, recorded before the load guard). In
those runs each extra worker added about 125 KB of peak RSS; budget for that
plus in-flight body buffers. Lanes = `min(ioThreads, workerThreads)`.

Handlers run on the blocking-safe worker pool by default;
`inlineHandler = true` runs them on the reactor threads and suits only
non-blocking handlers.
See [Choosing a configuration](../README.md#choosing-a-configuration).

### File descriptors

Each reactor opens a listener, a selector, and three or four wakeup events
at startup. A wakeup event is one eventfd on Linux and a pipe pair on
macOS/BSD, so a reactor holds about 6 fds on Linux (from the code) and 10 on
macOS (measured 2026-12-11: 9, 19, 39, 79 fds for 1, 2, 4, 8 reactors). Size
`ulimit -n >= maxConnections + 10 x ioThreads + 10` to cover both.

Startup fails fast with "Too many open files" below that; sustained
exhaustion at runtime shows up as rising `qummy_accept_failures_total`
plus rate-limited error lines. After an accept failure the reactor
backs off 100 ms rather than spinning on the readable listener.

Accepted TCP sockets set SO_KEEPALIVE, but the kernel's default probe
interval (often two hours) still lets a half-open WebSocket hold its fd and
`maxConnections` slot that long; `websocketIdleTimeout` (default 0, off)
closes a WebSocket that has been silent for that many seconds, so set it
when clients can vanish (mobile, NAT) and the app pings or sends often enough.

### Memory

Worst case is approximately:

```
maxConnections x maxBodyLen        (in-flight request bodies, RAM)
+ maxQueuedTasks x avg response    (bounded also by maxQueuedBytes)
+ maxQueuedEventBytes per WS conn  (slow-consumer event backlog)
```

At defaults, `4096 x 1 MiB` bodies (~4 GiB) is the number to check first:
lower `maxBodyLen`, or put a reverse proxy in front of upload routes.
`request.body` is always buffered in RAM before dispatch.

## Running behind a reverse proxy

Qummy speaks plaintext HTTP/1.1 + WebSocket by design; TLS termination is
the proxy's job (nginx, HAProxy, a cloud LB). Two consequences an operator
must configure for:

- **Client IP attribution.** `request.remoteAddress` is always the raw
  transport peer; behind a proxy, that is the proxy. `clientIp()` honors
  `X-Forwarded-For` only when the peer is listed in `trustedProxies`, and
  walks the header right to left so a client cannot prepend a spoofed
  value. Nothing else is honored: the RFC 7239 `Forwarded` header and the
  PROXY protocol are not implemented. If `trustedProxies` is not set,
  every client collapses into the proxy's single address, and the default
  rate-limit key (`normalizePeerKey(clientIp())`) and, if you set it,
  `maxConnectionsPerPeer` (off by default) become one global bucket, a self-DoS under any
  real load, visible only as rising
  `qummy_per_peer_connections_rejected_total`. Set the proxy's CIDRs:

  ```nim
  var cfg = defaultServerConfig()
  cfg.trustedProxies = @["10.0.0.0/8", "fd00::/8"] # the proxy's addresses
  let server = newServer(handler, config = cfg)
  ```

- **Scheme-dependent behavior.** Qummy never sees TLS, so it cannot infer
  the external scheme: build absolute redirect URLs in handlers
  (`helpers.redirect` deliberately ignores `X-Forwarded-Proto`/`-Host`),
  keep the default `Secure` cookie attribute (on since 0.14.0), and deliver
  `Strict-Transport-Security` either from the proxy or via
  `securityHeadersMiddleware`; browsers ignore it over plaintext, so it
  only takes effect once the proxy serves HTTPS.

### Error taxonomy

What a client sees when something fails before or inside the handler:

| Failure | Client sees |
| --- | --- |
| Malformed request the parser identified as HTTP: request-line whitespace, obs-fold, bad field line, bad `Content-Length`/chunked framing, bad `Host`, malformed multipart | `400` with `Connection: close` |
| Body over `maxBodyLen` (or a route's `bodyLimitMiddleware`) | `413` |
| `Expect:` other than `100-continue` | `417` |
| WebSocket version the server does not speak | `426` naming version 13 |
| Handler raises (any exception, including defects) or returns without responding | `500` |
| Capacity: accept cap, per-peer cap, dispatch queue full, static-file fd exhaustion | `503` with `Retry-After` |
| Headers over `maxHeadersLen`, an empty request line, or a connection that goes quiet past its timeout | Silent close, no response (Debug-level log only) |

The silent closes are deliberate (a prober gets no oracle and a slow
client no free response), but it means malformed-traffic visibility lives
at Debug log level, not in status-code metrics.

## Signals and shutdown

On POSIX, `serve` and `serveUnix` install SIGTERM and SIGHUP handlers, and
either signal runs the full `close()` drain (set `installSignalHandlers` to
`false` to keep both signals for the application): in-flight handlers finish,
readiness answers 503 (see [Probes](#probes)), connections still open after
`shutdownDrainTimeout` are closed, and workers stuck past a further 1 s grace
are logged (count only) and left allocated rather than hanging the process.
The previous handlers are restored when `serve` or `serveUnix` returns.

There is no config reload: restart is the reload. SIGHUP therefore
means "shut down gracefully", not "reload". On Windows the library installs
no console handler (`SetConsoleCtrlHandler` is out of scope); call
`close()` from application code.

## Overlapping restarts

On Linux, set `ServerConfig.reusePort = true` when `ioThreads = 1` so a new
process can bind the port before the old process exits. Both processes must
enable it (or use `ioThreads > 1`), and the kernel distributes new
connections across them. The trade-off is that any process of the same user
can bind the port while the option is on, so enable it only where overlapping
restarts need it. Send SIGTERM to the old process after the new process is
ready. Readiness then answers 503 and the old process drains.

## Probes

Mount `healthHandler` (liveness) and `readinessHandler` (readiness).
Readiness answers 503 from the moment `close()` begins, before the
reactors wind down, so a Kubernetes roll that sends SIGTERM (handled
above) stops routing new traffic before connections drain.

## Observability

`server.metrics()` returns a lock-free snapshot; `qummy/metrics` renders it
in Prometheus text format 0.0.4 (`metricsHandler`, unauthenticated; mount
it on an internal listener only). The first-read signals:

- `qummy_busy_workers` pinned at `workerThreads` with rising
  `qummy_queued_tasks` = workers saturated.
- `qummy_accept_failures_total` rising = fd exhaustion (check `ulimit -n`).
- `qummy_active_connections` at `maxConnections` with rising
  `qummy_connections_rejected_total` = accept cap reached; 503s carry
  `Retry-After`.
- Per-request lines come from `accessLogMiddleware`; pair `alfJson` with a
  `lfText` FileLogger (the `lfJson` x `alfJson` pairing double-encodes;
  see the `LogFormat` doc comment).
- The default `logHandler` (`echoLogger`) writes to stdout synchronously
  on reactor and worker threads; a stalled stdout stalls the server
  mid-pass. It drops `DebugLevel` lines; pass a custom handler to see
  them. Production deployments should use `newFileLogger` or an async
  custom handler.
- Set `QUMMY_CLOSE_REASONS=1` to get a per-reactor close-reason tally on
  stderr at exit.

## Response compression

Responses larger than `ServerConfig.compressionThreshold` (2048 bytes by
default) are compressed when the client accepts gzip or deflate. The
compressed size depends on the body, so a response that mixes a secret, such
as a CSRF token, with text an attacker can influence can leak the secret
through its length (the BREACH attack).

Keep a response uncompressed in either of these ways:

- Set a `Content-Length` header on that response. The compressor skips a
  response that already carries one.
- Set `compressionThreshold` to `0` in `ServerConfig` to turn compression off
  for the whole server.

Qummy has no per-response flag for this.

## WebSocket origin checks

Qummy does not check the `Origin` header on a WebSocket upgrade unless the
handler does. An app that authenticates with a token in the URL or a header
accepts connections from any site unless its upgrade route checks the origin.
Cookie-authenticated sockets also depend on the cookie's `SameSite` attribute.

Check the origin in the route that upgrades the request:

```nim
if validateOrigin(request, ["https://app.example.com"]):
  let websocket = request.upgradeToWebSocket()
else:
  request.respond(403)
```

`validateOrigin` returns true only when the request has one `Origin` header
and it matches an allowed value. Qummy does not reject unknown origins by
default.

## Detached responses

`detach` takes a request out of its handler, so the worker returns to the
pool while the reply waits. Any thread can then answer it with `answer`, or
stream it with `answerStream`. `examples/sse_detach.nim` streams
server-sent events this way: one broadcaster thread writes to every open
client.

- Call `detach` before the handler returns. It returns nil when the request
  already has a response, is not live, or the server is closing. A nil handle
  answers nothing.
- The first `answer` or `answerStream` wins. A later call returns false (or a
  closed stream) and writes nothing, so racing answers is safe.
- A detached request counts as in flight. Shutdown drains it like any other
  request, up to `shutdownDrainTimeout` (10 s by default).
- `ServerConfig.detachTimeout` (seconds, default 30.0) bounds the wait for the
  first answer. At the deadline the request gets a 503 with `Retry-After` taken
  from `overloadRetryAfter`. Set it to 0.0 only when every path answers the
  request, because nothing else answers one that is forgotten.
- The timeout does not cut a stream that has started. A detached stream stays
  open after the handler returns, until `finish` is called or the peer
  disconnects. This differs from a stream started by the handler, which the
  server closes when the handler returns.
- Keep one writer per stream. Writes from several threads are memory safe,
  but their chunks can interleave.
- When `sendEvent` or `writeChunk` returns false, call `finish` to release the
  request. `finish` is idempotent.
- An open stream holds shutdown until it finishes. When `isDraining` turns
  true, finish the streams. Otherwise the server closes them after
  `shutdownDrainTimeout`.

## Known gaps (deferred metrics and diagnostics)

Tracked for a future release; none are implemented yet, and each entry is
shaped to become an issue:

1. Per-lane queue gauges (`qummy_lane_queued_tasks{lane="N"}`): a hot lane
   or cross-lane steal storm is currently invisible behind the aggregate
   `qummy_queued_tasks`. Source: `lanes[i].queue.len` under `lane.lock`.
2. `qummy_tasks_stolen_total` counter (steal pop in `workers.nim`): tells
   whether lane affinity works or the 25 ms steal poll is on the critical
   path; an enqueue timestamp would upgrade it to a queue-wait histogram.
3. `qummy_request_duration_seconds` histogram around the handler call.
   Today latency exists only as access-log `latency_ms`, which starts
   *after* the queue wait, so queue delay is invisible in every signal.
4. `qummy_connections_closed_total{reason="..."}` counter: the
   per-reactor `closeReasons` array is only printed at exit under
   `QUMMY_CLOSE_REASONS`; a running process cannot report why connections
   die.
5. `qummy_read_drain_deferred_total` counter at the 1 MiB per-event drain
   cap, which distinguishes deferred-drain (working as designed) from a stalled
   read path under large uploads.
6. `qummy_config_info{worker_threads,io_threads,lanes}` gauge on the
   `build_info` pattern, so dashboards can correlate queue depth with the
   lane count the process actually started with.
7. Stuck-worker watchdog: a worker records the mono time it popped its
   current task into a per-worker atomic; the 500 ms sweep logs one
   rate-limited error past a threshold (e.g. 60 s). Today a deadlocked
   handler is indistinguishable from honest overload until shutdown.
8. Startup fd-exhaustion error context: the bare `Too many open files`
   should name the address/port, `ioThreads`, and the fd formula above.
