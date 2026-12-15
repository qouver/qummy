## HTTP response content-coding negotiation, Vary merging, incompressible
## media-type detection, and qippy compression helpers.

import ./common, ./http_parse, webby/httpheaders, qippy
from std/strutils import find, cmpIgnoreCase

type
  CompressionEncoding* = enum
    ceNone, ceGzip, ceDeflate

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
    for (cStart, cLen, q) in acceptEncodingItems(v):
      if eqIgnoreCaseSlice(v, cStart, cLen, "gzip") or
        eqIgnoreCaseSlice(v, cStart, cLen, "x-gzip"):
        updateQ(gzipQ, q)
      elif eqIgnoreCaseSlice(v, cStart, cLen, "deflate"):
        updateQ(deflateQ, q)
      elif eqIgnoreCaseSlice(v, cStart, cLen, "identity"):
        updateQ(identityQ, q)
      elif cLen == 1 and v[cStart] == '*':
        updateQ(starQ, q)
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
  trimOws(v, start, stop)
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
  ## Compresses `body` using qippy at BestSpeed for the negotiated encoding.
  try:
    case encoding
    of ceGzip:
      compress(body.cstring, body.len, BestSpeed, dfGzip)
    of ceDeflate:
      # RFC 9110 8.4.1.2: HTTP "deflate" is the zlib format (RFC 1950), not raw DEFLATE.
      compress(body.cstring, body.len, BestSpeed, dfZlib)
    of ceNone:
      body
  except QippyError as e:
    raise newException(QummyError, "Compression failed: " & e.msg, e)
