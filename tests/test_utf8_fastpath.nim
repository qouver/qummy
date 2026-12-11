## PERF-8: `validUtf8` skips eight ASCII bytes at a time. The fast path must
## accept and reject exactly the same strings as a plain byte-by-byte RFC 3629
## decoder, at every alignment and every length, or WebSocket text frames would
## change meaning depending on where in the buffer they start.

import qummy/private/internal
import std/strutils

proc referenceValidUtf8(s: string): bool =
  ## Byte-by-byte RFC 3629 decoder used as the differential oracle.
  var i = 0
  while i < s.len:
    let b = s[i].uint8
    if b < 0x80:
      inc i
      continue
    var
      need: int
      cp: uint32
    case b shr 4
    of 0xC, 0xD:
      need = 1
      cp = uint32(b and 0x1F)
    of 0xE:
      need = 2
      cp = uint32(b and 0x0F)
    of 0xF:
      need = 3
      cp = uint32(b and 0x07)
    else:
      return false
    if b >= 0xF5:
      return false
    if i + need >= s.len:
      return false
    for k in 1 .. need:
      let c = s[i + k].uint8
      if (c and 0xC0) != 0x80:
        return false
      cp = (cp shl 6) or uint32(c and 0x3F)
    if (need == 1 and cp < 0x80) or (need == 2 and cp < 0x800) or
      (need == 3 and cp < 0x10000):
      return false
    if cp >= 0xD800 and cp <= 0xDFFF:
      return false
    if cp > 0x10FFFF:
      return false
    i += need + 1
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
    var s: string
    if cp < 0x800:
      s.add char(0xC0 or (cp shr 6))
      s.add char(0x80 or (cp and 0x3F))
    elif cp < 0x10000:
      s.add char(0xE0 or (cp shr 12))
      s.add char(0x80 or ((cp shr 6) and 0x3F))
      s.add char(0x80 or (cp and 0x3F))
    else:
      s.add char(0xF0 or (cp shr 18))
      s.add char(0x80 or ((cp shr 12) and 0x3F))
      s.add char(0x80 or ((cp shr 6) and 0x3F))
      s.add char(0x80 or (cp and 0x3F))
    doAssert validUtf8(s), "rejected U+" & $cp
    check(s)
    # Padded, so the sequence is reached mid-word.
    check(repeat('a', 5) & s & repeat('a', 5))

block rejectsSurrogatesOverlongsAndOutOfRange:
  let invalid = [
    "\xED\xA0\x80",         # U+D800, encoded surrogate
    "\xED\xBF\xBF",         # U+DFFF
    "\xC0\x80",             # NUL, overlong
    "\xC1\xBF",             # U+007F, overlong
    "\xE0\x80\x80",         # overlong
    "\xF0\x80\x80\x80",     # overlong
    "\xF4\x90\x80\x80",     # U+110000
    "\xF5\x80\x80\x80",     # lead byte past U+10FFFF
    "\xF8\x88\x80\x80\x80", # five-byte sequence, never valid in UTF-8
    "\xFF",
    "\x80",                 # lone continuation byte
    "\xC2",                 # truncated
    "\xE2\x82",             # truncated
    "\xF0\x9F\x92",         # truncated
    "\xC2\x41",             # continuation byte is ASCII
  ]
  for s in invalid:
    doAssert not validUtf8(s), "accepted invalid sequence"
    doAssert validUtf8(s) == referenceValidUtf8(s)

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
