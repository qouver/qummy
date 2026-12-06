## OPS-1: Prometheus text exposition format 0.0.4.
##
## Version 0.0.4, not OpenMetrics 1.0: the two differ in escaping, the `# EOF`
## terminator, and exemplars, and claiming the newer one would be wrong.
## `metricsHandler` mounts the counters as a plain handler; that endpoint is
## unauthenticated, so it belongs behind a proxy or on an internal listener.

import ./server_types, ./response_io, webby/httpheaders

const metricsVersion* = "0.0.4"

const qummyVersion* = "0.13.0"
  ## The library version, kept in one place. `prometheusMetrics` labels its
  ## build-info gauge from it, `test_metrics` asserts that label, and the
  ## release pre-flight compares it against the tag, so a stale copy fails a
  ## test or the workflow instead of shipping.

proc escapeLabelValue(value: string): string {.raises: [], gcsafe.} =
  ## Escapes `\`, `"`, and `\n` per Prometheus text exposition format 0.0.4.
  result = newStringOfCap(value.len)
  for c in value:
    case c
    of '\\': result.add "\\\\"
    of '"': result.add "\\\""
    of '\n': result.add "\\n"
    else: result.add c

proc appendMetricHeader(
  dst: var string,
  prefix, suffix, help, kind: string
) {.inline, raises: [], gcsafe.} =
  dst.add "# HELP "
  dst.add prefix
  dst.add suffix
  dst.add ' '
  dst.add help
  dst.add "\n# TYPE "
  dst.add prefix
  dst.add suffix
  dst.add ' '
  dst.add kind
  dst.add '\n'

proc appendMetric(
  dst: var string,
  prefix, suffix, help, kind: string,
  value: int
) {.raises: [], gcsafe.} =
  dst.appendMetricHeader(prefix, suffix, help, kind)
  dst.add prefix
  dst.add suffix
  dst.add ' '
  dst.addInt value
  dst.add '\n'

proc formatPrometheus*(
  metrics: ServerMetrics,
  prefix = "qummy",
  version = ""
): string {.raises: [], gcsafe.} =
  ## Formats a snapshot in the Prometheus text exposition format 0.0.4. Lines
  ## are LF-only, every metric gets `# HELP` and `# TYPE`, and no label is
  ## high-cardinality (there is at most the one `version` label).
  result = newStringOfCap(2560)
  template addMetric(suffix, help, kind: string, value: int) =
    result.appendMetric(prefix, suffix, help, kind, value)
  addMetric("_active_connections",
    "Client connections currently open across all IO reactors.",
    "gauge", metrics.activeConnections)
  addMetric("_active_websockets",
    "WebSocket connections currently tracked as active.",
    "gauge", metrics.activeWebSockets)
  addMetric("_queued_tasks",
    "Tasks queued and waiting for a worker thread.",
    "gauge", metrics.queuedTasks)
  addMetric("_busy_workers",
    "Worker threads currently executing a task.",
    "gauge", metrics.busyWorkers)
  addMetric("_requests_total",
    "HTTP requests dispatched to handlers.",
    "counter", metrics.requestsTotal)
  addMetric("_responses_2xx_total",
    "Responses in the 2xx class.",
    "counter", metrics.responses2xxTotal)
  addMetric("_responses_3xx_total",
    "Responses in the 3xx class.",
    "counter", metrics.responses3xxTotal)
  addMetric("_responses_4xx_total",
    "Responses in the 4xx class.",
    "counter", metrics.responses4xxTotal)
  addMetric("_responses_5xx_total",
    "Responses in the 5xx class.",
    "counter", metrics.responses5xxTotal)
  addMetric("_bytes_read_total",
    "Bytes read from client sockets.",
    "counter", metrics.bytesReadTotal)
  addMetric("_bytes_written_total",
    "Bytes written to client sockets.",
    "counter", metrics.bytesWrittenTotal)
  addMetric("_connections_rejected_total",
    "Connections answered 503 because `maxConnections` was reached.",
    "counter", metrics.connectionsRejectedTotal)
  addMetric("_per_peer_connections_rejected_total",
    "Connections answered 503 because `maxConnectionsPerPeer` was reached.",
    "counter", metrics.perPeerConnectionsRejectedTotal)
  addMetric("_tasks_rejected_total",
    "Requests answered 503 because `maxQueuedTasks` was reached.",
    "counter", metrics.tasksRejectedTotal)
  addMetric("_accept_failures_total",
    "Calls to `accept` that failed.",
    "counter", metrics.acceptFailuresTotal)
  addMetric("_slow_consumers_closed_total",
    "WebSockets closed for not consuming their send queue.",
    "counter", metrics.slowConsumersClosedTotal)
  addMetric("_websockets_dropped_total",
    "WebSockets whose queued events were dropped.",
    "counter", metrics.websocketsDroppedTotal)
  addMetric("_retained_event_bytes",
    "Payload bytes of queued, undelivered WebSocket events.",
    "gauge", metrics.retainedEventBytes)
  addMetric("_event_bytes_dropped_total",
    "Payload bytes of WebSocket events dropped instead of delivered.",
    "counter", metrics.eventBytesDroppedTotal)
  # Build-info gauge lets dashboards distinguish deployments.
  result.appendMetricHeader(prefix, "_build_info", "Build information.", "gauge")
  result.add prefix
  result.add "_build_info{version=\""
  result.add escapeLabelValue(version)
  result.add "\"} 1\n"

proc prometheusMetrics*(
  server: Server,
  prefix = "qummy"
): string {.raises: [], gcsafe.} =
  ## `formatPrometheus` for a live server, reading one weak snapshot. The
  ## build-info label is `qummyVersion`, the single source of truth.
  formatPrometheus(server.metrics(), prefix, qummyVersion)

proc metricsHandler*(
  server: Server,
  prefix = "qummy"
): RequestHandler {.raises: [], gcsafe.} =
  ## A handler that answers with the current snapshot. Mounting this on a
  ## public listener exposes the counters without authentication: restrict it
  ## with a middleware allowlist, a reverse proxy rule, or a separate listener.
  result = proc(request: Request) {.gcsafe.} =
    var headers: HttpHeaders
    headers["Cache-Control"] = "no-store"
    if request.httpMethod != "GET" and request.httpMethod != "HEAD":
      headers["Allow"] = "GET, HEAD"
      request.respond(405, headers)
      return
    headers["Content-Type"] =
      "text/plain; version=" & metricsVersion & "; charset=utf-8"
    request.respond(200, headers, prometheusMetrics(server, prefix))
