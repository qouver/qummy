## Pure RFC 6455 WebSocket close-code validation and payload unmasking helpers.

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
