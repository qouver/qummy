## QW-2: Kubernetes-style probes. Liveness answers 200 for any serving
## process; readiness answers 200 only while the server is up, not draining,
## and every registered check passes. The drain flip is what lets a load
## balancer stop routing before the listener closes, so it is pinned both over
## the wire (flag stored, probe answers 503) and through `close()` itself
## (`isDraining()` is true the moment the call begins the shutdown).

import qummy, qummy/server_types, ./raw_tcp
import std/[atomics, monotimes, nativesockets, os, strutils]

const port = Port(8181)

var checksRun: Atomic[int]

proc passingCheck(): bool {.gcsafe.} =
  discard checksRun.fetchAdd(1, moRelaxed) # count, not a side effect
  true

proc failingCheck(): bool {.gcsafe.} =
  false

proc raisingCheck(): bool {.gcsafe.} =
  raise newException(ValueError, "dependency probe blew up")

proc headerValues(raw: string, name: string): seq[string] =
  ## Every header line with this name, in wire order, values trimmed.
  for line in raw.split("\r\n"):
    let idx = line.find(':')
    if idx > 0 and cmpIgnoreCase(line[0 ..< idx], name) == 0:
      result.add line[idx + 1 .. ^1].strip()

proc headerValue(raw: string, name: string): string =
  let values = headerValues(raw, name)
  if values.len > 0: values[0] else: ""

proc ask(requestLine: string, extra = ""): string =
  exchange(
    port,
    requestLine & "\r\nHost: localhost\r\nConnection: close\r\n" & extra & "\r\n"
  )

# The readiness handlers close over the server, so it is created first with a
# placeholder handler and the probes are installed before serve. The wiring
# lives in a proc so the dispatch closure captures locals, not GC'd globals.
proc wireProbes(server: Server) =
  let
    health = healthHandler()
    ready = readinessHandler(server, [ReadinessCheck(passingCheck)])
    readyNoChecks = readinessHandler(server)
    readyFail = readinessHandler(server, [ReadinessCheck(failingCheck)])
    readyRaise = readinessHandler(server, [ReadinessCheck(raisingCheck)])
    readyNil = readinessHandler(server, [ReadinessCheck(nil)])

  # Plain dispatch, not a Router: the probe handlers own their method gate
  # (GET/HEAD, 405 otherwise), and only a dispatcher that forwards every
  # method lets the tests see it.
  server.impl.handler = proc(request: Request) {.gcsafe.} =
    case request.path
    of "/healthz": health(request)
    of "/readyz": ready(request)
    of "/readyz-no-checks": readyNoChecks(request)
    of "/readyz-fail": readyFail(request)
    of "/readyz-raise": readyRaise(request)
    of "/readyz-nil": readyNil(request)
    else: request.respond(404)

let server = newServer(proc(request: Request) {.gcsafe.} =
  request.respond(404)
)
wireProbes(server)

proc clientProc() {.thread.} =
  server.waitUntilReady()

  block livenessGet:
    let raw = ask("GET /healthz HTTP/1.1")
    doAssert raw.contains("HTTP/1.1 200"), raw
    doAssert bodyOf(raw) == "{\"status\":\"ok\"}", raw
    doAssert headerValue(raw, "Content-Type") ==
      "application/json; charset=utf-8", raw
    doAssert headerValue(raw, "Cache-Control") == "no-store", raw

  block livenessHead:
    let raw = ask("HEAD /healthz HTTP/1.1")
    doAssert raw.contains("HTTP/1.1 200"), raw
    doAssert bodyOf(raw) == "", raw
    doAssert headerValue(raw, "Content-Length") == "15", raw

  block livenessRejectsOtherMethods:
    let raw = ask("POST /healthz HTTP/1.1", "Content-Length: 0\r\n")
    doAssert raw.contains("HTTP/1.1 405"), raw
    doAssert headerValue(raw, "Allow") == "GET, HEAD", raw
    doAssert headerValue(raw, "Cache-Control") == "no-store", raw

  block readinessWhileServing:
    let raw = ask("GET /readyz HTTP/1.1")
    doAssert raw.contains("HTTP/1.1 200"), raw
    doAssert bodyOf(raw) == "{\"status\":\"ready\"}", raw
    doAssert headerValue(raw, "Cache-Control") == "no-store", raw
    doAssert checksRun.load(moRelaxed) > 0, "the readiness check never ran"

  block readinessHeadAndNoChecks:
    let raw = ask("HEAD /readyz HTTP/1.1")
    doAssert raw.contains("HTTP/1.1 200"), raw
    doAssert bodyOf(raw) == "", raw
    let noChecks = ask("GET /readyz-no-checks HTTP/1.1")
    doAssert noChecks.contains("HTTP/1.1 200"), noChecks
    doAssert bodyOf(noChecks) == "{\"status\":\"ready\"}", noChecks

  block readinessRejectsOtherMethods:
    let raw = ask("DELETE /readyz HTTP/1.1")
    doAssert raw.contains("HTTP/1.1 405"), raw
    doAssert headerValue(raw, "Allow") == "GET, HEAD", raw
    doAssert headerValue(raw, "Cache-Control") == "no-store", raw

  block readinessFailingCheckIs503:
    let raw = ask("GET /readyz-fail HTTP/1.1")
    doAssert raw.contains("HTTP/1.1 503"), raw
    doAssert bodyOf(raw) == "{\"status\":\"not_ready\"}", raw
    doAssert headerValue(raw, "Cache-Control") == "no-store", raw

  block readinessRaisingCheckIs503:
    let raw = ask("GET /readyz-raise HTTP/1.1")
    doAssert raw.contains("HTTP/1.1 503"), raw
    doAssert bodyOf(raw) == "{\"status\":\"not_ready\"}", raw

  block readinessNilCheckIs503:
    let raw = ask("GET /readyz-nil HTTP/1.1")
    doAssert raw.contains("HTTP/1.1 503"), raw
    doAssert bodyOf(raw) == "{\"status\":\"not_ready\"}", raw

  block readinessFlipsTo503WhileDraining:
    # The drain flag is the same one close() stores before its wait; storing
    # it here exercises the wire behavior without tearing the server down.
    server.impl.drainingFlag.store(true, moRelease)
    doAssert server.isDraining()
    let raw = ask("GET /readyz HTTP/1.1")
    doAssert raw.contains("HTTP/1.1 503"), raw
    doAssert bodyOf(raw) == "{\"status\":\"draining\"}", raw
    doAssert headerValue(raw, "Retry-After") == "1", raw
    doAssert headerValue(raw, "Cache-Control") == "no-store", raw
    # Liveness stays 200 while draining: the process is alive, it is only
    # refusing new traffic.
    let live = ask("GET /healthz HTTP/1.1")
    doAssert live.contains("HTTP/1.1 200"), live
    server.impl.drainingFlag.store(false, moRelease)
    let after = ask("GET /readyz HTTP/1.1")
    doAssert after.contains("HTTP/1.1 200"), after

  server.close()

var clientThread: Thread[void]
createThread(clientThread, clientProc)
server.serve(port)
joinThread(clientThread)

# `close()` stores the drain flag before the drain wait: with an in-flight
# request holding the drain open, isDraining() is already true while serve is
# still running.
const drainPort = Port(8182)

var
  drainServer: Server
  drainServeFinished: Atomic[bool]
  drainServeThread: Thread[void]

proc slowHandler(request: Request) {.gcsafe.} =
  if request.path == "/slow":
    sleep(1000)
  request.respond(200, body = "ok")

proc drainServeProc() {.thread.} =
  try:
    drainServer.serve(drainPort)
  except Exception:
    discard # serve raising on shutdown is not what this block measures
  drainServeFinished.store(true, moRelaxed)

block closeFlipsIsDrainingImmediately:
  drainServer = newServer(slowHandler)
  drainServeFinished.store(false, moRelaxed)
  createThread(drainServeThread, drainServeProc)
  drainServer.waitUntilReady()

  let client = openTcpSocket(drainPort)
  client.sendAll("GET /slow HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
  sleep(300) # The handler is inside its 1 s sleep: the drain will wait on it.
  doAssert not drainServer.isDraining(), "draining before close() was called"
  drainServer.close()
  # The in-flight /slow holds the drain window open, so the flag must already
  # be visible here, long before serve returns.
  doAssert drainServer.isDraining(),
    "isDraining() was false while close() held the drain window open"
  let response = client.recvUntilClose()
  client.close()
  doAssert response.contains("HTTP/1.1 200"), response

  let deadline = getMonoTime().ticks + 11_000_000_000'i64
  while not drainServeFinished.load(moRelaxed) and
    getMonoTime().ticks < deadline:
    sleep(5)
  doAssert drainServeFinished.load(moRelaxed),
    "serve did not return after the in-flight request finished"
  joinThread(drainServeThread)

echo "test_health: PASS"
