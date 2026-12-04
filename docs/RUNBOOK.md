# Qummy operations runbook

How to size, supervise, and observe a Qummy deployment. Everything here
reflects the shipped defaults (`defaultServerConfig()`); override any of it
through `serverConfig(...)`.

## Sizing a deployment

**Threads.** `ioThreads` defaults to one reactor per core; each reactor
costs ~3 fds at startup (listener, shutdown pair). `workerThreads` defaults
to `10 x cores`, sized for handlers that block: throughput is capped at
`workers / handler-latency`. If no handler blocks, ~32 workers is enough
(measured: +6% throughput, -6 MB RSS vs the default at 32 cores). Worker
stacks dominate idle RSS: budget roughly `workerThreads x ~160 KB` plus
in-flight body buffers. Lanes = `min(ioThreads, workerThreads)`.

**File descriptors.** `ulimit -n >= maxConnections + 3 x ioThreads + 10`.
Startup fails fast with "Too many open files" below that; sustained
exhaustion at runtime shows up as rising `qummy_accept_failures_total`
plus rate-limited error lines.

**Memory.** Worst case is approximately:

```
maxConnections x maxBodyLen        (in-flight request bodies, RAM)
+ maxQueuedTasks x avg response    (bounded also by maxQueuedBytes)
+ maxQueuedEventBytes per WS conn  (slow-consumer event backlog)
```

At defaults, `4096 x 1 MiB` bodies (~4 GiB) is the number to check first:
lower `maxBodyLen`, or put a reverse proxy in front of upload routes.
`request.body` is always buffered in RAM before dispatch.

**The two canonical configurations.**

- Default (dispatched): handlers run on the worker pool and may block
  (database calls, `sleep`, blocking I/O) without stalling other
  connections. The shipped default and the safe choice.
- Inline: `serverConfig(inlineHandler = true)` runs handlers on the reactor
  threads, removing the dispatch handoff — the highest-throughput setup for
  strictly non-blocking handlers. Any blocking call inside an inline
  handler stalls every connection on that reactor until it returns; if a
  handler can block, keep the default.

## Running behind a reverse proxy

Qummy speaks plaintext HTTP/1.1 + WebSocket by design; TLS termination is
the proxy's job (nginx, HAProxy, a cloud LB). Two consequences an operator
must configure for:

- **Client IP attribution.** `request.remoteAddress` is always the raw
  transport peer — behind a proxy, that is the proxy. `clientIp()` honors
  `X-Forwarded-For` only when the peer is listed in `trustedProxies`, and
  walks the header right to left so a client cannot prepend a spoofed
  value. Nothing else is honored: the RFC 7239 `Forwarded` header and the
  PROXY protocol are not implemented. If `trustedProxies` is not set,
  every client collapses into the proxy's single address, and the default
  rate-limit key (`normalizePeerKey(clientIp())`) and
  `maxConnectionsPerPeer` become one global bucket — a self-DoS under any
  real load, visible only as rising
  `qummy_per_peer_connections_rejected_total`. Set the proxy's CIDRs:

  ```nim
  let server = newServer(handler, serverConfig(
    trustedProxies = @["10.0.0.0/8", "fd00::/8"] # the proxy's addresses
  ))
  ```

- **Scheme-dependent behavior.** Qummy never sees TLS, so it cannot infer
  the external scheme: build absolute redirect URLs in handlers
  (`helpers.redirect` deliberately ignores `X-Forwarded-Proto`/`-Host`),
  set the `Secure` cookie attribute explicitly, and deliver
  `Strict-Transport-Security` either from the proxy or via
  `securityHeadersMiddleware` — browsers ignore it over plaintext, so it
  only takes effect once the proxy serves HTTPS.

**Error taxonomy.** What a client sees when something fails before or
inside the handler:

| Failure | Client sees |
| --- | --- |
| Malformed request the parser identified as HTTP: request-line whitespace, obs-fold, bad field line, bad `Content-Length`/chunked framing, bad `Host`, malformed multipart | `400` with `Connection: close` |
| Body over `maxBodyLen` (or a route's `bodyLimitMiddleware`) | `413` |
| `Expect:` other than `100-continue` | `417` |
| WebSocket version the server does not speak | `426` naming version 13 |
| Handler raises (any exception, including defects) or returns without responding | `500` |
| Capacity: accept cap, per-peer cap, dispatch queue full, static-file fd exhaustion | `503` with `Retry-After` |
| Headers over `maxHeadersLen`, an empty request line, or a connection that goes quiet past its timeout | Silent close, no response (Debug-level log only) |

The silent closes are deliberate — a prober gets no oracle and a slow
client no free response — but it means malformed-traffic visibility lives
at Debug log level, not in status-code metrics.

## Signals and shutdown

On POSIX, `serve` and `serveUnix` install SIGTERM and SIGHUP handlers: either signal runs
the full `close()` drain — in-flight handlers finish, readiness flips to
503 the moment the drain begins, connections still open after
`shutdownDrainTimeout` are closed, and workers stuck past a further 1 s
grace are logged by name and abandoned rather than hanging the process.
The previously installed handlers are restored when `serve` returns.

There is no config reload: restart is the reload story. SIGHUP therefore
means "shut down gracefully", not "reload". On Windows the library installs
no console handler (`SetConsoleCtrlHandler` is out of scope); call
`close()` from application code.

## Probes

Mount `healthHandler` (liveness) and `readinessHandler` (readiness).
Readiness answers 503 from the moment `close()` begins, before the
reactors wind down, so a Kubernetes roll that sends SIGTERM (handled
above) stops routing new traffic before connections drain.

## Observability

`server.metrics()` returns a lock-free snapshot; `qummy/metrics` renders it
in Prometheus text format 0.0.4 (`metricsHandler`, unauthenticated — mount
it on an internal listener only). The first-read signals:

- `qummy_busy_workers` pinned at `workerThreads` with rising
  `qummy_queued_tasks` = workers saturated.
- `qummy_accept_failures_total` rising = fd exhaustion (check `ulimit -n`).
- `qummy_active_connections` at `maxConnections` with rising
  `qummy_connections_rejected_total` = accept cap reached; 503s carry
  `Retry-After`.
- Per-request lines come from `accessLogMiddleware`; pair `alfJson` with a
  `lfText` FileLogger (the `lfJson` x `alfJson` pairing double-encodes —
  see the `LogFormat` doc comment).
- The default `logHandler` (`echoLogger`) writes to stdout synchronously
  on reactor and worker threads; a stalled stdout stalls the server
  mid-pass. Production deployments should use `newFileLogger` or an async
  custom handler.
- Set `QUMMY_CLOSE_REASONS=1` to get a per-reactor close-reason tally on
  stderr at exit.

## Known gaps (deferred metrics and diagnostics)

Tracked for a future release; none are implemented yet, and each entry is
shaped to become an issue:

1. Per-lane queue gauges (`qummy_lane_queued_tasks{lane="N"}`) — a hot lane
   or cross-lane steal storm is currently invisible behind the aggregate
   `qummy_queued_tasks`. Source: `lanes[i].queue.len` under `lane.lock`.
2. `qummy_tasks_stolen_total` counter (steal pop in `workers.nim`) — tells
   whether lane affinity works or the 25 ms steal poll is on the critical
   path; an enqueue timestamp would upgrade it to a queue-wait histogram.
3. `qummy_request_duration_seconds` histogram around the handler call —
   today latency exists only as access-log `latency_ms`, which starts
   *after* the queue wait, so queue delay is invisible in every signal.
4. `qummy_connections_closed_total{reason="..."}` counter — the
   per-reactor `closeReasons` array is only printed at exit under
   `QUMMY_CLOSE_REASONS`; a running process cannot report why connections
   die.
5. `qummy_read_drain_deferred_total` counter at the 1 MiB per-event drain
   cap — distinguishes deferred-drain (working as designed) from a stalled
   read path under large uploads.
6. `qummy_config_info{worker_threads,io_threads,lanes}` gauge on the
   `build_info` pattern, so dashboards can correlate queue depth with the
   lane count the process actually started with.
7. Stuck-worker watchdog: a worker records the mono time it popped its
   current task into a per-worker atomic; the 500 ms sweep logs one
   rate-limited error past a threshold (e.g. 60 s). Today a deadlocked
   handler is indistinguishable from honest overload until shutdown.
8. EMFILE accept backoff: sustained fd exhaustion re-enters a readable
   listener immediately, spinning every reactor at 100% CPU; back off
   ~10-100 ms after consecutive accept failures.
9. Startup fd-exhaustion error context: the bare `Too many open files`
   should name the address/port, `ioThreads`, and the fd formula above.
10. Inline-mode HTTP streams bypass the `maxQueuedBytes` stream cap: the
    producer there is the reactor thread itself, so a runaway inline
    `writeChunk` loop grows `outgoingBuffers` unbounded (dispatched streams
    are capped). Related residual, covered by contract rather than code:
    retaining a `Request` past the handler's return is inert by design per
    the `RequestHandler` doc, but the inline `dispatchEncoded` path still
    reads the retained request's close flag.
