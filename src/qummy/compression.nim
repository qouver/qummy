## HTTP response content-coding negotiation, Vary merging, incompressible
## media-type detection, and zippy compression helpers.

import ./common, ./http_parse, webby/httpheaders, zippy
from std/strutils import find, cmpIgnoreCase

type
  CompressionEncoding* = enum
    ceNone, ceGzip, ceDeflate

proc parseQValue(v: string, start, stop: int): int {.raises: [], gcsafe.} =
  ## Parses an RFC 9110 qvalue into 0..1000, or -1 if malformed.
  var
    a = start
    b = stop
  while a < b and v[a] in whitespace: inc a
  while b > a and v[b - 1] in whitespace: dec b
  let n = b - a
  if n == 0:
    return -1
  if v[a] == '1':
    if n == 1:
      return 1000
    if v[a + 1] != '.' or n > 5:
      return -1
    for i in a + 2 ..< b:
      if v[i] != '0':
        return -1
    return 1000
  elif v[a] == '0':
    if n == 1:
      return 0
    if v[a + 1] != '.' or n > 5:
      return -1
    var
      q = 0
      mult = 100
    for i in a + 2 ..< b:
      if v[i] notin {'0'..'9'}:
        return -1
      q += (ord(v[i]) - ord('0')) * mult
      mult = mult div 10
    return q
  else:
    return -1

proc negotiateEncoding*(headers: HttpHeaders): CompressionEncoding {.raises: [], gcsafe.} =
  ## RFC 9110 12.5.3 Accept-Encoding negotiation with q-values, `identity`, and `*`.
  var
    gzipQ = -1
    deflateQ = -1
    identityQ = -1
    starQ = -1
  for (k, v) in headers:
    if cmpIgnoreCase(k, "Accept-Encoding") != 0:
      continue
    var first = 0
    while first < v.len:
      var comma = v.find(',', start = first)
      if comma == -1:
        comma = v.len
      if comma > first:
        let semi = v.find(';', start = first, last = comma - 1)
        let codingEnd = if semi == -1: comma else: semi
        var
          cStart = first
          cEnd = codingEnd
        while cStart < cEnd and v[cStart] in whitespace: inc cStart
        while cEnd > cStart and v[cEnd - 1] in whitespace: dec cEnd
        let cLen = cEnd - cStart
        if cLen > 0:
          var q = 1000
          var valid = true
          if semi != -1:
            var pStart = semi + 1
            while pStart < comma:
              var nextSemi = v.find(';', start = pStart, last = comma - 1)
              if nextSemi == -1:
                nextSemi = comma
              if nextSemi > pStart:
                let eq = v.find('=', start = pStart, last = nextSemi - 1)
                if eq != -1:
                  var
                    pnStart = pStart
                    pnEnd = eq
                  while pnStart < pnEnd and v[pnStart] in whitespace: inc pnStart
                  while pnEnd > pnStart and v[pnEnd - 1] in whitespace: dec pnEnd
                  if eqIgnoreCaseSlice(v, pnStart, pnEnd - pnStart, "q"):
                    q = parseQValue(v, eq + 1, nextSemi)
                    if q < 0:
                      valid = false
                      break
              pStart = nextSemi + 1
          if not valid:
            q = 0
          if eqIgnoreCaseSlice(v, cStart, cLen, "gzip"):
            if q == 0:
              gzipQ = 0
            elif gzipQ != 0 and q > gzipQ:
              gzipQ = q
          elif eqIgnoreCaseSlice(v, cStart, cLen, "deflate"):
            if q == 0:
              deflateQ = 0
            elif deflateQ != 0 and q > deflateQ:
              deflateQ = q
          elif eqIgnoreCaseSlice(v, cStart, cLen, "identity"):
            if q == 0:
              identityQ = 0
            elif identityQ != 0 and q > identityQ:
              identityQ = q
          elif cLen == 1 and v[cStart] == '*':
            if q == 0:
              starQ = 0
            elif starQ != 0 and q > starQ:
              starQ = q
      first = comma + 1
  let
    effGzip = if gzipQ >= 0: gzipQ elif starQ >= 0: starQ else: 0
    effDeflate = if deflateQ >= 0: deflateQ elif starQ >= 0: starQ else: 0
    effIdentity = if identityQ >= 0: identityQ elif starQ >= 0: starQ else: 0
  if effGzip <= 0 and effDeflate <= 0:
    return ceNone
  if effIdentity > max(effGzip, effDeflate):
    return ceNone
  if effGzip >= effDeflate:
    return ceGzip
  ceDeflate

proc isAlreadyCompressedContentType*(v: string): bool {.raises: [], gcsafe.} =
  ## True for media types that are already compressed on the wire and should
  ## not waste CPU or expand under gzip/deflate.
  var stop = v.find(';')
  if stop == -1:
    stop = v.len
  var start = 0
  while start < stop and v[start] in whitespace: inc start
  while stop > start and v[stop - 1] in whitespace: dec stop
  if stop <= start:
    return false
  let slash = v.find('/', start = start, last = stop - 1)
  if slash == -1:
    return false
  let
    typeLen = slash - start
    subStart = slash + 1
    subLen = stop - subStart
  if eqIgnoreCaseSlice(v, start, typeLen, "image"):
    return not eqIgnoreCaseSlice(v, subStart, subLen, "svg+xml")
  if eqIgnoreCaseSlice(v, start, typeLen, "video") or
    eqIgnoreCaseSlice(v, start, typeLen, "audio"):
    return true
  if eqIgnoreCaseSlice(v, start, typeLen, "application"):
    return eqIgnoreCaseSlice(v, subStart, subLen, "zip") or
      eqIgnoreCaseSlice(v, subStart, subLen, "gzip") or
      eqIgnoreCaseSlice(v, subStart, subLen, "zstd") or
      eqIgnoreCaseSlice(v, subStart, subLen, "br")
  if eqIgnoreCaseSlice(v, start, typeLen, "font"):
    return eqIgnoreCaseSlice(v, subStart, subLen, "woff2")
  false

proc ensureVaryAcceptEncoding*(headers: var HttpHeaders) {.raises: [], gcsafe.} =
  ## RFC 9110 12.5.5: caches must key compressed variants on Accept-Encoding.
  var firstVaryIdx = -1
  for i, (k, v) in headers:
    if cmpIgnoreCase(k, "Vary") == 0:
      if valueContainsToken(v, "*") or valueContainsToken(v, "Accept-Encoding"):
        return
      if firstVaryIdx == -1:
        firstVaryIdx = i
  if firstVaryIdx == -1:
    headers.add(("Vary", "Accept-Encoding"))
  elif headers.toBase[firstVaryIdx][1].len == 0:
    headers.toBase[firstVaryIdx][1] = "Accept-Encoding"
  else:
    headers.toBase[firstVaryIdx][1].add(", Accept-Encoding")

proc compressBody*(
  body: string,
  encoding: CompressionEncoding
): string {.raises: [QummyError], gcsafe.} =
  ## Compresses `body` using zippy at BestSpeed for the negotiated encoding.
  try:
    case encoding
    of ceGzip:
      compress(body.cstring, body.len, BestSpeed, dfGzip)
    of ceDeflate:
      # RFC 9110 8.4.1.2: HTTP "deflate" is the zlib format (RFC 1950), not raw DEFLATE.
      compress(body.cstring, body.len, BestSpeed, dfZlib)
    of ceNone:
      body
  except ZippyError as e:
    raise newException(QummyError, "Compression failed: " & e.msg, e)
