## OPS-1: the Prometheus text exposition and the JSON log format.
##
## The metrics assertions pin the wire format an operator's scraper depends on:
## `# HELP` then `# TYPE` then one sample line, LF only, and a `_total` suffix
## on every counter. The log assertions pin RFC 8259: one object per line, every
## control byte escaped, and invalid UTF-8 replaced rather than written through
## (one bad byte from a client must not turn every later line into invalid JSON).

import qummy, qummy/metrics, qummy/fileloggers, ./raw_tcp
import std/[json, os, sequtils, strutils]

# lfJson is deprecated in 0.14.0 but still supported; these tests pin its output.
{.push warning[Deprecated]: off.}

block formatIsPrometheusText004:
  let metrics = ServerMetrics(
    activeConnections: 3,
    activeWebSockets: 1,
    requestsTotal: 40,
    responses5xxTotal: 2,
    connectionsRejectedTotal: 7,
    retainedEventBytes: 512
  )
  let text = formatPrometheus(metrics, "qummy", "0.9.0")
  # LF only: a CR anywhere means the scraper's line parser sees a stray byte.
  doAssert '\r' notin text
  doAssert text.endsWith("\n")
  # Each metric is documented and typed before its sample.
  doAssert "# HELP qummy_active_connections " in text
  doAssert "# TYPE qummy_active_connections gauge" in text
  doAssert "\nqummy_active_connections 3\n" in text
  doAssert "# TYPE qummy_requests_total counter" in text
  doAssert "# TYPE qummy_responses_5xx_total counter" in text
  doAssert "\nqummy_connections_rejected_total 7\n" in text
  doAssert "\nqummy_retained_event_bytes 512\n" in text
  # The build-info gauge is labelled with the version, and its value is 1.
  doAssert "qummy_build_info{version=\"0.9.0\"} 1" in text

block versionLabelEscapesSpecialCharacters:
  let text = formatPrometheus(ServerMetrics(), "qummy", "0.9\"a\\b\nc")
  doAssert "qummy_build_info{version=\"0.9\\\"a\\\\b\\nc\"} 1\n" in text, text

block everyMetricHasHelpAndType:
  let text = formatPrometheus(ServerMetrics(), "svc")
  var
    helps = 0
    types = 0
  for line in text.split('\n'):
    if line.startsWith("# HELP "):
      inc helps
    elif line.startsWith("# TYPE "):
      inc types
  doAssert helps == types, "help " & $helps & " vs type " & $types
  doAssert helps >= 18, "expected every counter, got " & $helps

block countersExportedSoFarAreSane:
  let server = newServer(proc(request: Request) =
    request.respond(200, body = "ok")
  )
  defer: server.close()
  let text = prometheusMetrics(server)
  doAssert "qummy_requests_total 0" in text
  doAssert "qummy_active_connections 0" in text

block buildInfoLabelComesFromQummyVersion:
  # API-03: the live-server scrape must carry the exported constant, not a
  # hand-edited literal, so a stale version fails here instead of shipping.
  let server = newServer(proc(request: Request) =
    request.respond(200, body = "ok")
  )
  defer: server.close()
  let text = prometheusMetrics(server)
  doAssert "qummy_build_info{version=\"" & qummyVersion & "\"} 1" in text, text

block jsonLogLineIsOneValidObject:
  let path = getTempDir() / "qummy_jsonlog_" & $getCurrentProcessId() & ".log"
  removeFile(path)
  let logger = newFileLogger(path, format = lfJson)
  logger.info("hello \"world\"\nsecond line\ttab")
  logger.error("direct flush")
  logger.close()
  let lines = readFile(path).split('\n').filterIt(it.len > 0)
  removeFile(path)
  doAssert lines.len == 2, $lines.len
  for line in lines:
    # If this throws, the line is not RFC 8259: the whole point of the test.
    let obj = parseJson(line)
    doAssert obj["level"].getStr() in ["info", "error"]
    doAssert obj["ts"].getStr().len > 0
  # The error line is flushed by the calling thread and the info line by the
  # writer thread, so arrival order is not fixed: match by level instead.
  var byLevel: array[2, string]
  for line in lines:
    let obj = parseJson(line)
    byLevel[if obj["level"].getStr() == "info": 0 else: 1] = obj["msg"].getStr()
  doAssert byLevel[0] == "hello \"world\"\nsecond line\ttab", repr(byLevel[0])
  doAssert byLevel[1] == "direct flush"

block invalidUtf8BecomesReplacementCharacter:
  # 0xFF is never valid UTF-8. Written through verbatim it would make the line
  # unparseable, so it must be replaced.
  let path = getTempDir() / "qummy_jsonlog_bad_" & $getCurrentProcessId()
  removeFile(path)
  let logger = newFileLogger(path, format = lfJson)
  logger.info("before", "\xFF", "after")
  logger.close()
  let content = readFile(path)
  removeFile(path)
  let obj = parseJson(content.strip())
  # U+FFFD, built from its own literal so the comparison cannot depend on how
  # this file itself was escaped.
  doAssert obj["msg"].getStr() == "before" & "\uFFFD" & "after",
    repr(obj["msg"].getStr())

block textFormatIsStillTheDefault:
  let path = getTempDir() / "qummy_textlog_" & $getCurrentProcessId()
  removeFile(path)
  let logger = newFileLogger(path)
  logger.info("plain")
  logger.close()
  doAssert readFile(path) == "plain\n"
  removeFile(path)

const port = Port(8163)

var server: Server

proc clientProc() {.thread.} =
  server.waitUntilReady()
  discard exchange(port,
    "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
  let scrape = exchange(port,
    "GET /metrics HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
  doAssert scrape.startsWith("HTTP/1.1 200"), scrape
  # The `/metrics` request itself is counted in requests_total before its
  # handler builds the body, so that counter is only bounded from below. Its
  # own 2xx response is not counted yet, so 2xx is exactly the earlier GET.
  proc metricValue(name: string): int =
    for line in scrape.split('\n'):
      if line.startsWith(name & " "):
        return parseInt(line[name.len + 1 .. ^1])
    -1
  doAssert metricValue("qummy_requests_total") >= 1, scrape
  doAssert metricValue("qummy_responses_2xx_total") == 1, scrape

  # P2-13: HEAD /metrics returns 200 with empty body; POST/DELETE return 405 Allow: GET, HEAD.
  let headResp = exchange(port,
    "HEAD /metrics HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
  doAssert headResp.startsWith("HTTP/1.1 200"), headResp
  doAssert bodyOf(headResp).len == 0, headResp

  for badMethod in ["POST", "DELETE"]:
    let resp = exchange(port,
      badMethod & " /metrics HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\n" &
      "Connection: close\r\n\r\n")
    doAssert resp.startsWith("HTTP/1.1 405"), badMethod & ": " & resp
    doAssert resp.contains("Allow: GET, HEAD\r\n"), badMethod & ": " & resp

  echo "test_metrics: PASS"
  server.close()

server = newServer(proc(request: Request) =
  if request.uri == "/metrics":
    metricsHandler(server)(request)
  else:
    request.respond(200, body = "ok")
)

var clientThread: Thread[void]
createThread(clientThread, clientProc)
server.serve(port)
joinThread(clientThread)

{.pop.}
