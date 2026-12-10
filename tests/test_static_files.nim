## Regression tests for `static_files.nim` (0.9.1 security & reliability fixes).

import qummy, qummy/static_files {.all.}, qummy/static_encoding {.all.}, ./raw_tcp
import std/[os, strutils]
when defined(posix):
  import std/posix

# Item 12: qummy/static_files must not accidentally re-export std/times.
static:
  doAssert not compiles(getTime())

const
  portDefault = Port(8171)
  portDotfiles = Port(8172)
  portPrecompressed = Port(8173)

let testDir = "/tmp/qummy_static_files_" & $getCurrentProcessId()

proc setupFixture() =
  if dirExists(testDir):
    removeDir(testDir)
  createDir(testDir / "private")
  createDir(testDir / ".hidden")
  createDir(testDir / "sub")
  writeFile(testDir / "hello.txt", "hello world")
  writeFile(testDir / "private" / "secret.txt", "TOP-SECRET")
  writeFile(testDir / "a%20b.txt", "literal percent twenty")
  writeFile(testDir / ".env", "DOTFILE-SECRET=1")
  writeFile(testDir / ".hidden" / "data.txt", "HIDDEN-DIR-SECRET")
  writeFile(testDir / "app.js", "console.log('identity')")
  writeFile(testDir / "app.js.br", "BR-APP-JS")
  writeFile(testDir / "app.js.gz", "GZ-APP-JS")
  writeFile(testDir / "only-gz.txt", "only-gz identity")
  writeFile(testDir / "only-gz.txt.gz", "GZ-ONLY")
  writeFile(testDir / "escape.txt", "escape identity")
  writeFile(testDir / "dotlink.txt", "dotlink identity")
  writeFile(testDir / "sub" / "index.html", "<h1>identity index</h1>")
  writeFile(testDir / "sub" / "index.html.br", "BR-INDEX")
  # A directory named like a sidecar must never be served as the coding.
  writeFile(testDir / "dirside.js", "dirside identity")
  createDir(testDir / "dirside.js.br")
  writeFile(testDir / "dirside.js.br" / "index.html", "NOT-BROTLI-INDEX")
  when defined(posix):
    discard symlink(".env".cstring, (testDir / "public.txt").cstring)
    discard symlink(
      (".hidden" / "data.txt").cstring, (testDir / "hidden-link").cstring
    )
    discard symlink("/dev/zero".cstring, (testDir / "dev-link").cstring)
    discard symlink("../../etc/hosts".cstring, (testDir / "rel-escape").cstring)
    discard symlink("loop-b".cstring, (testDir / "loop-a").cstring)
    discard symlink("loop-a".cstring, (testDir / "loop-b").cstring)
    # Sidecar symlinks: escaping the root or pointing at a dotfile must never
    # be served; the request falls back to the identity file.
    discard symlink("/etc/hosts".cstring, (testDir / "escape.txt.br").cstring)
    discard symlink(".env".cstring, (testDir / "dotlink.txt.br").cstring)

proc headerValue(resp, name: string): string =
  let headEnd = resp.find("\r\n\r\n")
  let head = if headEnd >= 0: resp[0 ..< headEnd] else: resp
  let prefix = name.toLowerAscii() & ":"
  for line in head.split("\r\n"):
    if line.toLowerAscii().startsWith(prefix):
      return line[prefix.len .. ^1].strip()
  ""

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

block negotiateEncodingsUnit:
  template ranked(header: string): array[2, string] =
    negotiateEncodings(header, allowBrotli = true, allowGzip = true)

  doAssert ranked("br, gzip") == ["br", "gzip"]
  doAssert ranked("gzip, br") == ["br", "gzip"] # tie broken for br
  doAssert ranked("BR, GZip") == ["br", "gzip"] # case-insensitive codings
  doAssert ranked("br;q=0, gzip;q=1") == ["gzip", ""]
  doAssert ranked("br;q=0.000, gzip") == ["gzip", ""]
  doAssert ranked("br;q=0.5, gzip;q=0.5") == ["br", "gzip"]
  doAssert ranked("gzip;q=0.8, br;q=0.5") == ["gzip", "br"]
  doAssert ranked("br;q=1.000, gzip;q=0.999") == ["br", "gzip"]
  doAssert ranked("*") == ["br", "gzip"]
  doAssert ranked("*;q=0") == ["", ""]
  doAssert ranked("gzip, *;q=0.1") == ["gzip", "br"]
  doAssert ranked("br;q=0, *") == ["gzip", ""]
  doAssert ranked("identity") == ["", ""]
  doAssert ranked("") == ["", ""]
  doAssert ranked("gzip;q=0") == ["", ""]
  doAssert ranked("x-gzip") == ["gzip", ""]
  doAssert ranked("br;q=bogus, gzip") == ["gzip", ""] # malformed q excludes
  doAssert ranked("br;q=1.5, gzip") == ["gzip", ""]
  doAssert ranked("br;q=2, gzip;q=0.1") == ["gzip", ""]
  doAssert ranked("br; q=0.7 , gzip ; q=0.9") == ["gzip", "br"]
  doAssert negotiateEncodings("br, gzip", true, false) == ["br", ""]
  doAssert negotiateEncodings("br, gzip", false, true) == ["gzip", ""]
  doAssert negotiateEncodings("br, gzip", false, false) == ["", ""]

var preCfg = defaultStaticDirConfig()
preCfg.precompressedBrotli = true
preCfg.precompressedGzip = true
let serverPrecompressed = newServer(staticDirHandler(testDir, "/static", preCfg))

proc clientPrecompressedProc() {.thread.} =
  serverPrecompressed.waitUntilReady()

  block brotliPreferredAndHeaders:
    let raw = exchange(portPrecompressed,
      "GET /static/app.js HTTP/1.1\r\nHost: localhost\r\n" &
      "Accept-Encoding: br, gzip\r\nConnection: close\r\n\r\n")
    doAssert raw.startsWith("HTTP/1.1 200"), raw
    doAssert headerValue(raw, "Content-Encoding") == "br", raw
    doAssert headerValue(raw, "Vary") == "Accept-Encoding", raw
    doAssert headerValue(raw, "Content-Type") ==
      "text/javascript; charset=utf-8", raw
    doAssert bodyOf(raw) == "BR-APP-JS", raw
    let etag = headerValue(raw, "ETag")
    doAssert etag.startsWith("W/\"") and etag.endsWith("-br\""), etag

    # The identity and br validators never collide, and 304 works per coding.
    let identity = exchange(portPrecompressed,
      "GET /static/app.js HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    let identityEtag = headerValue(identity, "ETag")
    doAssert identityEtag.len > 0 and identityEtag != etag, identity
    doAssert headerValue(identity, "Vary") == "Accept-Encoding", identity
    let notModified = exchange(portPrecompressed,
      "GET /static/app.js HTTP/1.1\r\nHost: localhost\r\n" &
      "Accept-Encoding: br\r\nIf-None-Match: " & etag &
      "\r\nConnection: close\r\n\r\n")
    doAssert notModified.startsWith("HTTP/1.1 304"), notModified
    let identityMiss = exchange(portPrecompressed,
      "GET /static/app.js HTTP/1.1\r\nHost: localhost\r\n" &
      "If-None-Match: " & etag & "\r\nConnection: close\r\n\r\n")
    doAssert identityMiss.startsWith("HTTP/1.1 200"), identityMiss

  block gzipWhenBrotliRefusedOrAbsent:
    let q0 = exchange(portPrecompressed,
      "GET /static/app.js HTTP/1.1\r\nHost: localhost\r\n" &
      "Accept-Encoding: br;q=0, gzip;q=1\r\nConnection: close\r\n\r\n")
    doAssert headerValue(q0, "Content-Encoding") == "gzip", q0
    doAssert bodyOf(q0) == "GZ-APP-JS", q0
    # br accepted but the .br sidecar is missing: fall to the .gz sidecar.
    let fallback = exchange(portPrecompressed,
      "GET /static/only-gz.txt HTTP/1.1\r\nHost: localhost\r\n" &
      "Accept-Encoding: br, gzip\r\nConnection: close\r\n\r\n")
    doAssert headerValue(fallback, "Content-Encoding") == "gzip", fallback
    doAssert bodyOf(fallback) == "GZ-ONLY", fallback
    doAssert headerValue(fallback, "Content-Type") ==
      "text/plain; charset=utf-8", fallback

  block identityAndMissingSidecarFallback:
    let identity = exchange(portPrecompressed,
      "GET /static/app.js HTTP/1.1\r\nHost: localhost\r\n" &
      "Accept-Encoding: identity\r\nConnection: close\r\n\r\n")
    doAssert headerValue(identity, "Content-Encoding") == "", identity
    doAssert bodyOf(identity) == "console.log('identity')", identity
    doAssert headerValue(identity, "Vary") == "Accept-Encoding", identity

    let noHeader = exchange(portPrecompressed,
      "GET /static/app.js HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    doAssert bodyOf(noHeader) == "console.log('identity')", noHeader

    let noSidecar = exchange(portPrecompressed,
      "GET /static/hello.txt HTTP/1.1\r\nHost: localhost\r\n" &
      "Accept-Encoding: br, gzip\r\nConnection: close\r\n\r\n")
    doAssert noSidecar.startsWith("HTTP/1.1 200"), noSidecar
    doAssert headerValue(noSidecar, "Content-Encoding") == "", noSidecar
    doAssert headerValue(noSidecar, "Vary") == "Accept-Encoding", noSidecar
    doAssert bodyOf(noSidecar) == "hello world", noSidecar

  block rangeAlwaysServedFromIdentity:
    let raw = exchange(portPrecompressed,
      "GET /static/app.js HTTP/1.1\r\nHost: localhost\r\n" &
      "Accept-Encoding: br, gzip\r\nRange: bytes=0-3\r\nConnection: close\r\n\r\n")
    doAssert raw.startsWith("HTTP/1.1 206"), raw
    doAssert headerValue(raw, "Content-Encoding") == "", raw
    doAssert headerValue(raw, "Vary") == "Accept-Encoding", raw
    doAssert bodyOf(raw) == "cons", raw

  block indexFileSidecar:
    let raw = exchange(portPrecompressed,
      "GET /static/sub/ HTTP/1.1\r\nHost: localhost\r\n" &
      "Accept-Encoding: br\r\nConnection: close\r\n\r\n")
    doAssert raw.startsWith("HTTP/1.1 200"), raw
    doAssert headerValue(raw, "Content-Encoding") == "br", raw
    doAssert bodyOf(raw) == "BR-INDEX", raw

  block sidecarDirectoryNeverServedAsCoding:
    # dirside.js.br/ is a directory with an index file; it must not be
    # resolved as the br sidecar of dirside.js.
    let raw = exchange(portPrecompressed,
      "GET /static/dirside.js HTTP/1.1\r\nHost: localhost\r\n" &
      "Accept-Encoding: br\r\nConnection: close\r\n\r\n")
    doAssert raw.startsWith("HTTP/1.1 200"), raw
    doAssert headerValue(raw, "Content-Encoding") == "", raw
    doAssert bodyOf(raw) == "dirside identity", raw

  block sidecarSymlinksNeverEscapeContainment:
    for path in ["/static/escape.txt", "/static/dotlink.txt"]:
      let raw = exchange(portPrecompressed,
        "GET " & path & " HTTP/1.1\r\nHost: localhost\r\n" &
        "Accept-Encoding: br\r\nConnection: close\r\n\r\n")
      doAssert raw.startsWith("HTTP/1.1 200"), path & " -> " & raw
      doAssert headerValue(raw, "Content-Encoding") == "", path & " -> " & raw
      doAssert not raw.contains("DOTFILE-SECRET"), path
      doAssert not raw.contains("root:"), path # /etc/hosts has no root: but be safe
      doAssert bodyOf(raw).endsWith("identity"), path & " -> " & raw

  block headOnSidecar:
    let raw = exchange(portPrecompressed,
      "HEAD /static/app.js HTTP/1.1\r\nHost: localhost\r\n" &
      "Accept-Encoding: br\r\nConnection: close\r\n\r\n")
    doAssert raw.startsWith("HTTP/1.1 200"), raw
    doAssert headerValue(raw, "Content-Encoding") == "br", raw
    doAssert headerValue(raw, "Content-Length") == $len("BR-APP-JS"), raw
    doAssert bodyOf(raw) == "", raw

  echo "  precompressed sidecars: ok"
  serverPrecompressed.close()

var precompressedThread: Thread[void]
createThread(precompressedThread, clientPrecompressedProc)
serverPrecompressed.serve(portPrecompressed)
joinThread(precompressedThread)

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

  block noVaryWhenPrecompressionDisabled:
    let raw = exchange(portDefault,
      "GET /static/app.js HTTP/1.1\r\nHost: localhost\r\n" &
      "Accept-Encoding: br, gzip\r\nConnection: close\r\n\r\n")
    doAssert raw.startsWith("HTTP/1.1 200"), raw
    doAssert headerValue(raw, "Vary") == "", raw
    doAssert headerValue(raw, "Content-Encoding") == "", raw
    doAssert bodyOf(raw) == "console.log('identity')", raw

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
