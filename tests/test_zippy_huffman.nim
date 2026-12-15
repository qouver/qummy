## DEP-001: qippy 0.10.20 counts Huffman code lengths in a uint8, so a block
## with more than 255 symbols at one length encodes an invalid stream
## (guzba/qippy#111, fixed in e41dfa36, untagged). Covers the PR #111 data
## shape at levels 6 and 9, and a BestSpeed sweep above the 2 KB compression
## threshold through `compressBody` (the server's own path) for gzip and zlib.
## Every gzip output is also checked by the system `gzip -t`, an independent
## decoder; the zlib deflate payload must equal the gzip one, so `gzip -t`
## covers it too.

import qummy/private/compression, qippy
import std/[bitops, os, osproc, strutils]

proc prShape(): string =
  ## The PR #111 test data: every byte value equally often between copies with
  ## geometric lengths, which puts 257 symbols at one code length.
  const lengths = [5, 6, 7, 8, 9, 10, 11, 13, 15]
  for k in 1 .. 1000:
    result.add char((k * (2 * (k shr 8) + 1)) and 255)
    if result.len > 7:
      let start = result.len - 7
      for i in 0 ..< lengths[min(countTrailingZeroBits(k), 8)]:
        result.add result[start + i]

proc next(s: var uint64): uint64 =
  ## splitmix64: fixed output on every Nim version, unlike std/random.
  s += 0x9E3779B97F4A7C15'u64
  var z = s
  z = (z xor (z shr 30)) * 0xBF58476D1CE4E5B9'u64
  z = (z xor (z shr 27)) * 0x94D049BB133111EB'u64
  z xor (z shr 31)

proc bestSpeedShape(total: int, seed: uint64): string =
  ## The same histogram shape for qippy's BestSpeed (snappy) matcher: one
  ## literal, then a copy that starts at an earlier literal position, which
  ## snappy has hashed, so it finds the copy at its intended length.
  const lengths = [6, 8, 10, 12, 16, 20, 24, 32]
  var
    s = seed
    lits: array[256, char]
    litLeft = 0
    litPos: seq[int]
  while result.len < total:
    if litLeft == 0:
      for v in 0 .. 255: lits[v] = char(v)
      for i in countdown(255, 1):
        swap(lits[i], lits[int(next(s) mod uint64(i + 1))])
      litLeft = 256
    dec litLeft
    litPos.add result.len
    result.add lits[litLeft]
    if litPos.len > 16:
      let lo = max(0, litPos.len - 65)
      let j = litPos[lo + int(next(s) mod uint64(litPos.len - 1 - lo))]
      for i in 0 ..< lengths[min(countTrailingZeroBits(litPos.len), 7)]:
        result.add result[j + i]

proc roundTrips(data: string, level: int, format: CompressedDataFormat): bool =
  try:
    uncompress(compress(data, level, format), format) == data
  except QippyError:
    false

block bestSpeedSweep:
  var
    gzipMembers: string
    failures: seq[string]
    cases = 0
  var inputs = @[prShape()]
  for total in countup(2500, 32500, 2000):
    for seed in 1'u64 .. 16:
      inputs.add bestSpeedShape(total, seed)
  for i, data in inputs:
    doAssert data.len > 2048
    let gz = compressBody(data, ceGzip)
    let zl = compressBody(data, ceDeflate)
    inc cases
    var ok = true
    try:
      ok = uncompress(gz, dfGzip) == data and uncompress(zl, dfZlib) == data
    except QippyError:
      ok = false
    # Same deflate payload: qippy's gzip header is 10 bytes plus a random
    # NUL-terminated FNAME, its trailer 8 bytes; zlib has a 2-byte header and
    # a 4-byte Adler-32 trailer.
    doAssert gz[gz.find('\0', 10) + 1 ..< gz.len - 8] == zl[2 ..< zl.len - 4]
    if not ok:
      failures.add "case " & $i & " (" & $data.len & " B)"
    gzipMembers.add gz
  echo "BestSpeed sweep: ", failures.len, "/", cases, " invalid round-trips"
  if failures.len > 0:
    echo "  ", failures.join(", ")

  # Independent decoder: gzip -t reads a multi-member file member by member.
  if findExe("gzip") == "":
    echo "SKIP gzip -t check: no gzip on PATH (round-trip check still ran)"
  else:
    let path = getTempDir() / ("qummy_qippy_" & $getCurrentProcessId() & ".gz")
    writeFile(path, gzipMembers)
    let (output, code) = execCmdEx(quoteShellCommand(["gzip", "-t", path]))
    removeFile(path)
    echo "gzip -t over ", cases, " members: exit ", code,
      (if output.len > 0: ": " & output.strip() else: "")
    doAssert code == 0, "gzip -t rejected a BestSpeed stream"
  doAssert failures.len == 0, "BestSpeed produced invalid streams"

block pr111Shape:
  let data = prShape()
  for level in [6, 9]:
    doAssert roundTrips(data, level, dfGzip), "PR #111 shape, level " & $level
