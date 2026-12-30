## RFC 6455 WebSocket helpers: close codes, frame headers, payload unmasking,
## and the UTF-8 check for text payloads.

import std/[endians, nativesockets]

proc validCloseCode*(code: int): bool {.inline, raises: [], gcsafe.} =
  ## RFC 6455 7.4.1: status codes valid on the wire.
  (code >= 1000 and code <= 1003) or
    (code >= 1007 and code <= 1014) or
    (code >= 3000 and code <= 4999)

proc unmaskPayload*(
  data: var openArray[char],
  mask: array[4, uint8]
) {.inline, raises: [], gcsafe.} =
  ## In-place RFC 6455 WebSocket payload unmasking, processing 8 bytes per
  ## iteration via endian-independent 64-bit word XOR with a byte-by-byte tail.
  var i = 0
  let n = data.len
  if n >= 8:
    var mask8: array[8, uint8]
    mask8[0] = mask[0]
    mask8[1] = mask[1]
    mask8[2] = mask[2]
    mask8[3] = mask[3]
    mask8[4] = mask[0]
    mask8[5] = mask[1]
    mask8[6] = mask[2]
    mask8[7] = mask[3]
    var mask64: uint64
    copyMem(mask64.addr, mask8[0].addr, 8)
    let limit = n - 7
    while i < limit:
      var word: uint64
      copyMem(word.addr, data[i].addr, 8)
      word = word xor mask64
      copyMem(data[i].addr, word.addr, 8)
      i += 8
  while i < n:
    data[i] = (data[i].uint8 xor mask[i and 3]).char
    inc i

proc encodeFrameHeader*(
  opcode: uint8,
  payloadLen: int
): string {.raises: [], gcsafe.} =
  ## Internal: encodes a server (unmasked, FIN) WebSocket frame header.
  assert (opcode and 0b11110000) == 0

  let frameHeaderLen =
    if payloadLen <= 125: 2
    elif payloadLen <= uint16.high.int: 4
    else: 10

  result = newStringOfCap(frameHeaderLen)
  result.add cast[char](0b10000000 or opcode)

  if payloadLen <= 125:
    result.add payloadLen.char
  elif payloadLen <= uint16.high.int:
    result.add 126.char
    var l = cast[uint16](payloadLen).htons
    result.setLen(result.len + 2)
    copyMem(result[result.len - 2].addr, l.addr, 2)
  else:
    result.add 127.char
    var
      src = payloadLen.uint64
      l: uint64
    bigEndian64(l.addr, src.addr)
    result.setLen(result.len + 8)
    copyMem(result[result.len - 8].addr, l.addr, 8)

proc validUtf8*(s: string): bool {.raises: [].} =
  ## RFC 3629 well-formed UTF-8. `std/unicode.validateUtf8` accepts both
  ## encoded surrogates and code points past U+10FFFF, so RFC 6455 8.1 cannot
  ## be served by it: this rejects overlong forms, surrogates and anything
  ## above U+10FFFF.
  var i = 0
  while i < s.len:
    # Eight ASCII bytes per iteration: a word with no high bit set is all
    # ASCII, which is the common case for text messages. A word that holds a
    # non-ASCII byte stops on that byte and falls through to the decoder below.
    while i + 8 <= s.len:
      var word: uint64
      copyMem(addr word, s[i].unsafeAddr, 8)
      if (word and 0x8080808080808080'u64) != 0:
        while s[i].uint8 < 0x80:
          inc i
        break
      i += 8
    if i >= s.len:
      return true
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
      return false # A continuation byte out of place, or 0xF8..0xFF
    if b >= 0xF5:
      return false # Above U+10FFFF
    if i + need >= s.len:
      return false # Truncated sequence
    for k in 1 .. need:
      let c = s[i + k].uint8
      if (c and 0xC0) != 0x80:
        return false
      cp = (cp shl 6) or uint32(c and 0x3F)
    if (need == 1 and cp < 0x80) or (need == 2 and cp < 0x800) or
      (need == 3 and cp < 0x10000):
      return false # Overlong
    if cp >= 0xD800 and cp <= 0xDFFF:
      return false # A UTF-16 surrogate is not a character
    if cp > 0x10FFFF:
      # 0xF4 with a continuation above 0x8F still encodes past the last code
      # point (F4 90 80 80 is U+110000). The lead-byte check alone misses it.
      return false
    i += need + 1
  true
