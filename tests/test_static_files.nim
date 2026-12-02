## Regression tests for `static_files.nim` (0.9.1 security & reliability fixes).

import qummy, qummy/static_files {.all.}, ./raw_tcp
import std/[os, strutils]

const
  port = Port(8171)
  testDir = "/tmp/qummy_static_files_test"

proc setupFixture() =
  if dirExists(testDir):
    removeDir(testDir)
  createDir(testDir)
  writeFile(testDir / "hello.txt", "hello world")

proc countOpenFds(): int =
  let dir = if dirExists("/proc/self/fd"): "/proc/self/fd" else: "/dev/fd"
  for _, _ in walkDir(dir):
    inc result

block parseHttpDateEdgeCases:
  # Valid epoch and leap-year boundary dates.
  doAssert parseHttpDate("Thu, 01 Jan 1970 00:00:00 GMT") == 0'i64
  doAssert parseHttpDate("  Thu, 01 Jan 1970 00:00:00 GMT\t") == 0'i64
  doAssert parseHttpDate("Tue, 29 Feb 2000 00:00:00 GMT") == 951_782_400'i64
  doAssert parseHttpDate("Wed, 01 Mar 2000 00:00:00 GMT") == 951_868_800'i64
  doAssert parseHttpDate("Fri, 31 Dec 9999 23:59:59 GMT") == 253_402_300_799'i64
  # Round-trip with httpDateOf across representative timestamps.
  for ts in [0'i64, 86_400'i64, 951_782_400'i64, 1_700_000_000'i64, 1_900_000_000'i64]:
    doAssert parseHttpDate(httpDateOf(ts)) == ts

  # Malformed, truncated, out-of-range, non-leap, and overflow inputs must return -1.
  for bad in [
    "",
    "Sun,",
    "Sun, 01 Jan +9999999999999999 00:00:00 GMT",
    "Sun, 01 Jan 1969 23:59:59 GMT",
    "Mon, 29 Feb 2001 00:00:00 GMT",
    "Mon, 29 Feb 1900 00:00:00 GMT",
    "Mon, 31 Apr 2024 00:00:00 GMT",
    "Mon, 00 Jan 2024 00:00:00 GMT",
    "Mon, 01 Jan 2024 24:00:00 GMT",
    "Mon, 01 Jan 2024 00:60:00 GMT",
    "Mon, 01 Jan 2024 00:00:60 GMT",
    "Foo, 01 Jan 2024 00:00:00 GMT",
    "Mon, 01 Foo 2024 00:00:00 GMT",
    "Mon, 01 Jan 2024 00:00:00 UTC",
    "Mon- 01 Jan 2024 00:00:00 GMT",
    "Mon, 01 Jan 2024 00:00:00 GMT extra",
  ]:
    doAssert parseHttpDate(bad) == -1'i64, "expected -1 for " & repr(bad)

setupFixture()
let server = newServer(staticDirHandler(testDir, "/static"))

proc clientProc() {.thread.} =
  server.waitUntilReady()

  block malformedDateHeadersNeverCrashOrLeakFds:
    let badHeaders = [
      "If-Modified-Since: Sun,",
      "Range: bytes=0-4\r\nIf-Range: Sun,",
      "If-Modified-Since: Sun, 01 Jan +9999999999999999 00:00:00 GMT",
      "Range: bytes=0-4\r\nIf-Range: Sun, 01 Jan +9999999999999999 00:00:00 GMT",
    ]
    # Warm up one request before sampling FD baseline.
    let warmup = exchange(port,
      "GET /static/hello.txt HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert warmup.startsWith("HTTP/1.1 200"), warmup
    let before = countOpenFds()

    for i in 0 ..< 50:
      let hdr = badHeaders[i mod badHeaders.len]
      let raw = exchange(port,
        "GET /static/hello.txt HTTP/1.1\r\nHost: localhost\r\n" &
        hdr & "\r\nConnection: close\r\n\r\n")
      doAssert raw.startsWith("HTTP/1.1 200"), hdr & " -> " & raw
      doAssert bodyOf(raw) == "hello world", hdr & " -> " & raw

    sleep(200)
    let after = countOpenFds()
    doAssert after <= before + 4,
      "FD leak on malformed date headers: " & $before & " -> " & $after

  echo "test_static_files: PASS"
  server.close()

var clientThread: Thread[void]
createThread(clientThread, clientProc)
server.serve(port)
joinThread(clientThread)
removeDir(testDir)
