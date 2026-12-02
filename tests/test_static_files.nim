## Regression tests for `static_files.nim` (0.9.1 security & reliability fixes).

import qummy, qummy/static_files {.all.}, qummy/static_encoding {.all.}, ./raw_tcp
import std/[os, strutils]
when defined(posix):
  import std/posix

const
  portDefault = Port(8171)
  portDotfiles = Port(8172)
  testDir = "/tmp/qummy_static_files_test"

proc setupFixture() =
  if dirExists(testDir):
    removeDir(testDir)
  createDir(testDir / "private")
  createDir(testDir / ".hidden")
  writeFile(testDir / "hello.txt", "hello world")
  writeFile(testDir / "private" / "secret.txt", "TOP-SECRET")
  writeFile(testDir / "a%20b.txt", "literal percent twenty")
  writeFile(testDir / ".env", "DOTFILE-SECRET=1")
  writeFile(testDir / ".hidden" / "data.txt", "HIDDEN-DIR-SECRET")
  when defined(posix):
    discard symlink(".env".cstring, (testDir / "public.txt").cstring)
    discard symlink(
      (".hidden" / "data.txt").cstring, (testDir / "hidden-link").cstring
    )
    discard symlink("/dev/zero".cstring, (testDir / "dev-link").cstring)
    discard symlink("../../etc/hosts".cstring, (testDir / "rel-escape").cstring)
    discard symlink("loop-b".cstring, (testDir / "loop-a").cstring)
    discard symlink("loop-a".cstring, (testDir / "loop-b").cstring)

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

let serverDefault = newServer(staticDirHandler(testDir, "/static"))

proc clientDefaultProc() {.thread.} =
  serverDefault.waitUntilReady()

  block malformedDateHeadersNeverCrashOrLeakFds:
    let badHeaders = [
      "If-Modified-Since: Sun,",
      "Range: bytes=0-4\r\nIf-Range: Sun,",
      "If-Modified-Since: Sun, 01 Jan +9999999999999999 00:00:00 GMT",
      "Range: bytes=0-4\r\nIf-Range: Sun, 01 Jan +9999999999999999 00:00:00 GMT",
    ]
    let warmup = exchange(portDefault,
      "GET /static/hello.txt HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert warmup.startsWith("HTTP/1.1 200"), warmup
    let before = countOpenFds()

    for i in 0 ..< 50:
      let hdr = badHeaders[i mod badHeaders.len]
      let raw = exchange(portDefault,
        "GET /static/hello.txt HTTP/1.1\r\nHost: localhost\r\n" &
        hdr & "\r\nConnection: close\r\n\r\n")
      doAssert raw.startsWith("HTTP/1.1 200"), hdr & " -> " & raw
      doAssert bodyOf(raw) == "hello world", hdr & " -> " & raw

    sleep(200)
    let after = countOpenFds()
    doAssert after <= before + 4,
      "FD leak on malformed date headers: " & $before & " -> " & $after

  block singleUrlDecodePreventsBypassAndPreservesLiteralPercent:
    # Double-encoded `%2570` must stay `%70` and never resolve to `private/secret.txt`.
    let doubleEnc = exchange(portDefault,
      "GET /static/%2570rivate/secret.txt HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert doubleEnc.startsWith("HTTP/1.1 404"), doubleEnc
    doAssert not doubleEnc.contains("TOP-SECRET"), doubleEnc

    # Literal filename `a%20b.txt` is requested as `/static/a%2520b.txt`.
    let literalPct = exchange(portDefault,
      "GET /static/a%2520b.txt HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert literalPct.startsWith("HTTP/1.1 200"), literalPct
    doAssert bodyOf(literalPct) == "literal percent twenty", literalPct

  block symlinksRespectAllowDotfilesFalseAndBlockEscapes:
    for blocked in ["/static/public.txt", "/static/hidden-link",
                    "/static/dev-link", "/static/rel-escape", "/static/loop-a"]:
      let raw = exchange(portDefault,
        "GET " & blocked & " HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      doAssert raw.startsWith("HTTP/1.1 404"), blocked & " -> " & raw
      doAssert not raw.contains("DOTFILE-SECRET"), blocked
      doAssert not raw.contains("HIDDEN-DIR-SECRET"), blocked

  serverDefault.close()

var defaultThread: Thread[void]
createThread(defaultThread, clientDefaultProc)
serverDefault.serve(portDefault)
joinThread(defaultThread)

var allowDotCfg = defaultStaticDirConfig()
allowDotCfg.allowDotfiles = true
let serverDotfiles = newServer(staticDirHandler(testDir, "/static", allowDotCfg))

proc clientDotfilesProc() {.thread.} =
  serverDotfiles.waitUntilReady()

  block symlinksToDotfilesAllowedWhenConfigured:
    let pub = exchange(portDotfiles,
      "GET /static/public.txt HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert pub.startsWith("HTTP/1.1 200"), pub
    doAssert bodyOf(pub) == "DOTFILE-SECRET=1", pub

    let hidden = exchange(portDotfiles,
      "GET /static/hidden-link HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert hidden.startsWith("HTTP/1.1 200"), hidden
    doAssert bodyOf(hidden) == "HIDDEN-DIR-SECRET", hidden

    # Out-of-root symlinks remain blocked even when allowDotfiles = true.
    let esc = exchange(portDotfiles,
      "GET /static/rel-escape HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert esc.startsWith("HTTP/1.1 404"), esc

  echo "test_static_files: PASS"
  serverDotfiles.close()

var dotfilesThread: Thread[void]
createThread(dotfilesThread, clientDotfilesProc)
serverDotfiles.serve(portDotfiles)
joinThread(dotfilesThread)
removeDir(testDir)
