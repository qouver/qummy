## `validUtf8` skips eight ASCII bytes at a time. The fast path must accept and
## reject exactly the same strings as the RFC 3629 table below, at every
## alignment and every length, or WebSocket text frames would change meaning
## depending on where in the buffer they start.

import qummy/private/ws_frames
import std/strutils
from std/unicode import Rune, toUTF8, validateUtf8

# Unicode Table 3-7, the well-formed UTF-8 byte sequences, written out as data.
# The first pair of each row is the lead byte, the rest are continuation bytes.
let wellFormed: seq[seq[(uint8, uint8)]] = @[
  @[(0x00'u8, 0x7F'u8)],
  @[(0xC2'u8, 0xDF'u8), (0x80'u8, 0xBF'u8)],
  @[(0xE0'u8, 0xE0'u8), (0xA0'u8, 0xBF'u8), (0x80'u8, 0xBF'u8)],
  @[(0xE1'u8, 0xEC'u8), (0x80'u8, 0xBF'u8), (0x80'u8, 0xBF'u8)],
  @[(0xED'u8, 0xED'u8), (0x80'u8, 0x9F'u8), (0x80'u8, 0xBF'u8)],
  @[(0xEE'u8, 0xEF'u8), (0x80'u8, 0xBF'u8), (0x80'u8, 0xBF'u8)],
  @[(0xF0'u8, 0xF0'u8), (0x90'u8, 0xBF'u8), (0x80'u8, 0xBF'u8),
    (0x80'u8, 0xBF'u8)],
  @[(0xF1'u8, 0xF3'u8), (0x80'u8, 0xBF'u8), (0x80'u8, 0xBF'u8),
    (0x80'u8, 0xBF'u8)],
  @[(0xF4'u8, 0xF4'u8), (0x80'u8, 0x8F'u8), (0x80'u8, 0xBF'u8),
    (0x80'u8, 0xBF'u8)],
]

proc referenceValidUtf8(s: string): bool =
  ## Matches the byte ranges above, so a bit-arithmetic bug in validUtf8 cannot repeat here.
  var i = 0
  while i < s.len:
    let lead = s[i].uint8
    var matched = false
    for row in wellFormed:
      if lead < row[0][0] or lead > row[0][1]:
        continue
      matched = true
      if i + row.len > s.len:
        return false # Truncated sequence
      for k in 1 ..< row.len:
        let c = s[i + k].uint8
        if c < row[k][0] or c > row[k][1]:
          return false
      i += row.len
      break
    if not matched:
      return false
  true

proc check(s: string) =
  doAssert validUtf8(s) == referenceValidUtf8(s), "disagreement on " & $s.len &
    " bytes starting " & $s[0 ..< min(s.len, 4)]

block pureAsciiEveryAlignmentAndLength:
  for alignment in 0 .. 15:
    for length in 0 .. 128:
      var s = repeat('a', alignment) & repeat('z', length)
      check(s)
      doAssert validUtf8(s)

block everySingleByteEveryAlignment:
  # A byte that is not ASCII must be decoded, never skipped as part of a word.
  for alignment in 0 .. 7:
    for length in 0 .. 24:
      for b in 0 .. 255:
        var s = repeat('a', alignment) & repeat('q', length) & char(b)
        check(s)
        # The same byte in the middle keeps the tail in the word-scan path.
        var mid = repeat('a', alignment) & repeat('q', length div 2) &
          char(b) & repeat('q', length)
        check(mid)

block validMultibyteSequences:
  for cp in 0x80 .. 0x10FFFF:
    # Skip the surrogate block: it is never a character.
    if cp >= 0xD800 and cp <= 0xDFFF:
      continue
    let s = toUTF8(Rune(cp))
    doAssert validUtf8(s), "rejected U+" & $cp
    doAssert validateUtf8(s) == -1, "std/unicode rejected U+" & $cp
    check(s)
    # Padded, so the sequence is reached mid-word.
    check(repeat('a', 5) & s & repeat('a', 5))

block rfc3629Cases:
  # Expected verdicts are written out here, so neither decoder supplies them.
  let cases = [
    ("", true),
    ("\x00", true),
    ("\x7F", true),
    ("\xC2\x80", true),              # U+0080, shortest two-byte form
    ("\xDF\xBF", true),              # U+07FF
    ("\xE0\xA0\x80", true),          # U+0800, shortest three-byte form
    ("\xED\x9F\xBF", true),          # U+D7FF, just below the surrogates
    ("\xEE\x80\x80", true),          # U+E000, just above the surrogates
    ("\xEF\xBF\xBF", true),          # U+FFFF
    ("\xF0\x90\x80\x80", true),      # U+10000, shortest four-byte form
    ("\xF4\x8F\xBF\xBF", true),      # U+10FFFF, last code point
    ("\xC0\x80", false),             # NUL, overlong
    ("\xC1\xBF", false),             # U+007F, overlong
    ("\xE0\x80\x80", false),         # overlong
    ("\xE0\x9F\xBF", false),         # U+07FF, overlong
    ("\xF0\x80\x80\x80", false),     # overlong
    ("\xF0\x8F\xBF\xBF", false),     # U+FFFF, overlong
    ("\xED\xA0\x80", false),         # U+D800, encoded surrogate
    ("\xED\xBF\xBF", false),         # U+DFFF, encoded surrogate
    ("\xED\xA0\xBD\xED\xB8\x80", false), # U+D83D U+DE00, a CESU-8 pair
    ("\xF4\x90\x80\x80", false),     # U+110000
    ("\xF5\x80\x80\x80", false),     # lead byte past U+10FFFF
    ("\xF7\xBF\xBF\xBF", false),     # U+1FFFFF
    ("\xF8\x88\x80\x80\x80", false), # five-byte sequence, never valid in UTF-8
    ("\xFE", false),
    ("\xFF", false),
    ("\x80", false),                 # lone continuation byte
    ("\xC2", false),                 # truncated
    ("\xE2\x82", false),             # truncated
    ("\xF0\x9F\x92", false),         # truncated
    ("\xC2\x41", false),             # continuation byte is ASCII
  ]
  for (s, expected) in cases:
    # ASCII padding keeps the verdict and moves the sequence into the word scan.
    for t in [s, repeat('a', 9) & s & repeat('a', 9)]:
      doAssert referenceValidUtf8(t) == expected, "oracle disagrees with RFC 3629 on case"
      doAssert validUtf8(t) == expected, "validUtf8 disagrees with RFC 3629 on case"
      doAssert validUtf8(t) == referenceValidUtf8(t)

block truncatedTailAtEveryAlignment:
  # A truncated sequence that lands in the 8-byte tail must still be rejected.
  for alignment in 0 .. 15:
    for truncated in ["\xC2", "\xE2\x82", "\xF0\x9F\x92"]:
      let s = repeat('a', alignment) & truncated
      doAssert not validUtf8(s)
      doAssert validUtf8(s) == referenceValidUtf8(s)

block longAsciiPayload:
  let payload = repeat('x', 64 * 1024)
  doAssert validUtf8(payload)
  var mixed = payload
  mixed[32 * 1024] = '\xC3'
  mixed[32 * 1024 + 1] = '\xA9' # é
  doAssert validUtf8(mixed)
  mixed[^2] = '\xC3' # A valid two-byte sequence at the very end
  mixed[^1] = '\xA9'
  doAssert validUtf8(mixed)
  mixed[^1] = '\x41' # The lead byte now has an ASCII continuation
  doAssert not validUtf8(mixed)
