## Kubernetes-style liveness and readiness probe handlers.
##
## `healthHandler` answers "is the process alive"; `readinessHandler` answers
## "should traffic be sent here" and flips to 503 the moment `close()` begins
## draining, so a load balancer stops routing new requests while in-flight
## ones finish. Both are plain `RequestHandler`s: mount them on a `Router`
## like any other route.

import ./private/[server_types, response_io], std/atomics, webby/httpheaders

type
  ReadinessCheck* = proc(): bool {.gcsafe.}
    ## One dependency probe for `readinessHandler`: return true when the
    ## dependency is usable. A false result, a nil check, or a raised
    ## `CatchableError` all report not-ready.

proc probeMethodAllowed(request: Request): bool {.raises: [], gcsafe.} =
  ## Probes answer GET and HEAD only; anything else gets 405 with `Allow` and
  ## `no-store`, like every other probe response.
  if request.httpMethod != "GET" and request.httpMethod != "HEAD":
    var headers: HttpHeaders
    headers["Allow"] = "GET, HEAD"
    headers["Cache-Control"] = "no-store"
    request.respond(405, headers)
    return false
  true

proc healthHandler*(): RequestHandler {.raises: [], gcsafe.} =
  ## Liveness probe: 200 `{"status":"ok"}` for any serving process, `no-store`
  ## so an intermediary never caches a dead server's last answer.
  result = proc(request: Request) {.gcsafe.} =
    if not request.probeMethodAllowed():
      return
    var headers: HttpHeaders
    headers["Content-Type"] = "application/json; charset=utf-8"
    headers["Cache-Control"] = "no-store"
    request.respond(200, headers, "{\"status\":\"ok\"}")

proc readinessHandler*(
  server: Server,
  checks: openArray[ReadinessCheck] = @[]
): RequestHandler {.raises: [], gcsafe.} =
  ## Readiness probe: 503 with `Retry-After: 1` while the server is nil or
  ## draining, 503 `{"status":"not_ready"}` when a check fails or raises, and
  ## 200 `{"status":"ready"}` otherwise. The drain check is one atomic load;
  ## checks run per request, so keep them cheap.
  let checkSeq = @checks
  result = proc(request: Request) {.gcsafe.} =
    if not request.probeMethodAllowed():
      return
    var headers: HttpHeaders
    headers["Content-Type"] = "application/json; charset=utf-8"
    headers["Cache-Control"] = "no-store"
    if server == nil or server.impl.drainingFlag.load(moAcquire):
      headers["Retry-After"] = "1"
      request.respond(503, headers, "{\"status\":\"draining\"}")
      return
    for check in checkSeq:
      let ok =
        if check == nil:
          false
        else:
          try: check()
          except CatchableError: false
      if not ok:
        request.respond(503, headers, "{\"status\":\"not_ready\"}")
        return
    request.respond(200, headers, "{\"status\":\"ready\"}")
