## OPS-1: Prometheus text exposition format 0.0.4.
##
## Version 0.0.4, not OpenMetrics 1.0: the two differ in escaping, the `# EOF`
## terminator, and exemplars, and claiming the newer one would be wrong.
## `metricsHandler` mounts the counters as a plain handler; that endpoint is
## unauthenticated, so it belongs behind a proxy or on an internal listener.

import ./server_types, ./response_io, webby/httpheaders

const metricsVersion* = "0.0.4"

const qummyVersion* = "0.10.0"
  ## The library version, kept in one place. `prometheusMetrics` labels its
  ## build-info gauge from it, `test_metrics` asserts that label, and the
  ## release pre-flight compares it against the tag, so a stale copy fails a
  ## test or the workflow instead of shipping.

type
  MetricLine = tuple[name, help, kind, value: string]

proc line(name, help, kind, value: string): MetricLine =
  (name, help, kind, value)

proc escapeLabelValue(value: string): string {.raises: [], gcsafe.} =
  ## Escapes `\`, `"`, and `\n` per Prometheus text exposition format 0.0.4.
  result = newStringOfCap(value.len)
  for c in value:
    case c
    of '\\': result.add "\\\\"
    of '"': result.add "\\\""
    of '\n': result.add "\\n"
    else: result.add c

proc metricLines(
  metrics: ServerMetrics,
  prefix: string
): seq[MetricLine] {.raises: [], gcsafe.} =
  result = @[
    line(prefix & "_active_connections",
      "Client connections currently open across all IO reactors.",
      "gauge", $metrics.activeConnections),
    line(prefix & "_active_websockets",
      "WebSocket connections currently tracked as active.",
      "gauge", $metrics.activeWebSockets),
    line(prefix & "_queued_tasks",
      "Tasks queued and waiting for a worker thread.",
      "gauge", $metrics.queuedTasks),
    line(prefix & "_busy_workers",
      "Worker threads currently executing a task.",
      "gauge", $metrics.busyWorkers),
    line(prefix & "_requests_total",
      "HTTP requests dispatched to handlers.",
      "counter", $metrics.requestsTotal),
    line(prefix & "_responses_2xx_total",
      "Responses in the 2xx class.",
      "counter", $metrics.responses2xxTotal),
    line(prefix & "_responses_3xx_total",
      "Responses in the 3xx class.",
      "counter", $metrics.responses3xxTotal),
    line(prefix & "_responses_4xx_total",
      "Responses in the 4xx class.",
      "counter", $metrics.responses4xxTotal),
    line(prefix & "_responses_5xx_total",
      "Responses in the 5xx class.",
      "counter", $metrics.responses5xxTotal),
    line(prefix & "_bytes_read_total",
      "Bytes read from client sockets.",
      "counter", $metrics.bytesReadTotal),
    line(prefix & "_bytes_written_total",
      "Bytes written to client sockets.",
      "counter", $metrics.bytesWrittenTotal),
    line(prefix & "_connections_rejected_total",
      "Connections answered 503 because `maxConnections` was reached.",
      "counter", $metrics.connectionsRejectedTotal),
    line(prefix & "_per_peer_connections_rejected_total",
      "Connections answered 503 because `maxConnectionsPerPeer` was reached.",
      "counter", $metrics.perPeerConnectionsRejectedTotal),
    line(prefix & "_tasks_rejected_total",
      "Requests answered 503 because `maxQueuedTasks` was reached.",
      "counter", $metrics.tasksRejectedTotal),
    line(prefix & "_accept_failures_total",
      "Calls to `accept` that failed.",
      "counter", $metrics.acceptFailuresTotal),
    line(prefix & "_slow_consumers_closed_total",
      "WebSockets closed for not consuming their send queue.",
      "counter", $metrics.slowConsumersClosedTotal),
    line(prefix & "_websockets_dropped_total",
      "WebSockets whose queued events were dropped.",
      "counter", $metrics.websocketsDroppedTotal),
    line(prefix & "_retained_event_bytes",
      "Payload bytes of queued, undelivered WebSocket events.",
      "gauge", $metrics.retainedEventBytes),
    line(prefix & "_event_bytes_dropped_total",
      "Payload bytes of WebSocket events dropped instead of delivered.",
      "counter", $metrics.eventBytesDroppedTotal)
  ]
  # A build-info gauge is how a dashboard tells two deployments apart.
  result.add line(prefix & "_build_info", "Build information.", "gauge", "")

proc formatPrometheus*(
  metrics: ServerMetrics,
  prefix = "qummy",
  version = ""
): string {.raises: [], gcsafe.} =
  ## Formats a snapshot in the Prometheus text exposition format 0.0.4. Lines
  ## are LF-only, every metric gets `# HELP` and `# TYPE`, and no label is
  ## high-cardinality (there is at most the one `version` label).
  for (name, help, kind, value) in metrics.metricLines(prefix):
    result.add "# HELP " & name & " " & help & "\n"
    result.add "# TYPE " & name & " " & kind & "\n"
    if name == prefix & "_build_info":
      result.add name & "{version=\"" & escapeLabelValue(version) & "\"} 1\n"
    else:
      result.add name & " " & value & "\n"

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
    if request.httpMethod != "GET" and request.httpMethod != "HEAD":
      headers["Allow"] = "GET, HEAD"
      request.respond(405, headers)
      return
    headers["Content-Type"] = "text/plain; version=0.0.4; charset=utf-8"
    headers["Cache-Control"] = "no-store"
    request.respond(200, headers, prometheusMetrics(server, prefix))
