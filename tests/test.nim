import qummy {.all.}, qummy/private/http_parse, qummy/private/internal, qummy/private/server_types, std/[atomics, strutils]

block:
  var headers: HttpHeaders
  headers["0"] = "a"
  headers["1"] = "a,b"
  headers["2"] = "a, bbbb,cc  ,     dd   ,,"

  doAssert headers.headerContainsToken("0", "a")
  doAssert headers.headerContainsToken("0", "A")
  doAssert not headers.headerContainsToken("0", "b")

  doAssert headers.headerContainsToken("1", "a")
  doAssert headers.headerContainsToken("1", "A")
  doAssert headers.headerContainsToken("1", "b")
  doAssert headers.headerContainsToken("1", "B")
  doAssert not headers.headerContainsToken("1", "c")
  doAssert not headers.headerContainsToken("1", "C")

  doAssert headers.headerContainsToken("2", "a")
  doAssert headers.headerContainsToken("2", "bbbb")
  doAssert headers.headerContainsToken("2", "BbBB")
  doAssert headers.headerContainsToken("2", "cc")
  doAssert headers.headerContainsToken("2", "dd")
  doAssert headers.headerContainsToken("2", "DD")
  doAssert not headers.headerContainsToken("2", "d")

block:
  for i in 0 ..< 10_000:
    doAssert strictParseInt($i) == i

  doAssert strictParseInt("-1") == -1

  doAssert strictParseInt("9223372036854775807") == 9223372036854775807
  doAssert strictParseInt("-9223372036854775808") == -9223372036854775808

  doAssertRaises ValueError:
    discard strictParseInt("")

  doAssertRaises ValueError:
    discard strictParseInt("+")

  doAssertRaises ValueError:
    discard strictParseInt("-")

  doAssertRaises ValueError:
    discard strictParseInt("-0")

  doAssertRaises ValueError:
    discard strictParseInt("+1")

  doAssertRaises ValueError:
    discard strictParseInt("010")

  doAssertRaises ValueError:
    discard strictParseInt("10a")

  doAssertRaises ValueError:
    discard strictParseInt("9223372036854775808")

  doAssertRaises ValueError:
    discard strictParseInt("-9223372036854775809")

block:
  doAssertRaises ValueError:
    discard strictParseHex("")

  doAssertRaises ValueError:
    discard strictParseHex("00")

  doAssertRaises ValueError:
    discard strictParseHex("0f")

  doAssertRaises ValueError:
    discard strictParseHex("0x1")

  for i in 0 ..< 10_000:
    doAssert strictParseHex(toHexWithoutLeadingZeroes(i)) == i

  doAssert strictParseHex("7FFFFFFFFFFFFFFF") == 9223372036854775807

  doAssertRaises ValueError:
    discard strictParseHex("8FFFFFFFFFFFFFFF")

  discard strictParseHex("1111111111111111")
  doAssertRaises ValueError:
    discard strictParseHex("11111111111111111")

block: # P2-06: 64-bit WebSocket frame header length encoding & hex digit bound
  let hdr64 = encodeFrameHeader(0x2, 70_000)
  doAssert hdr64.len == 10
  doAssert hdr64[0].uint8 == 0x82'u8
  doAssert hdr64[1].uint8 == 127'u8
  var decoded: uint64
  for i in 2 ..< 10:
    decoded = (decoded shl 8) or hdr64[i].uint8.uint64
  doAssert decoded == 70_000'u64, $decoded
  doAssertRaises ValueError:
    discard strictParseHex("1" & "0".repeat(sizeof(uint) * 2))

var
  rateLimitStamp: Atomic[int64]
  rateLimitWins: Atomic[int]
  rateLimitThreads: array[4, Thread[void]]

proc rateLimitWorker() {.thread.} =
  for i in 0 ..< 1000:
    if shouldLogRateLimited(rateLimitStamp, 10_000_000_000'i64 + int64(i)):
      discard rateLimitWins.fetchAdd(1, moRelaxed)

block:
  var stamp: Atomic[int64]
  let t0 = 1_000_000_000'i64
  doAssert shouldLogRateLimited(stamp, t0)
  doAssert not shouldLogRateLimited(stamp, t0 + 4_999_999_999'i64)
  doAssert shouldLogRateLimited(stamp, t0 + 5_000_000_000'i64)

  rateLimitStamp.store(0, moRelaxed)
  rateLimitWins.store(0, moRelaxed)
  for i in 0 ..< rateLimitThreads.len:
    createThread(rateLimitThreads[i], rateLimitWorker)
  joinThreads(rateLimitThreads)
  doAssert rateLimitWins.load(moRelaxed) == 1
