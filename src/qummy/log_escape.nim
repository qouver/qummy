## Log-line escaping shared by `middlewares.nim` (access log) and
## `fileloggers.nim` (FileLogger): one RFC 3629 UTF-8 validator and one
## terminal-safety policy, so both log producers emit identical bytes for
## identical input and a C1/DEL fix can never land in only one of them.
##
## Std-only dependency leaf: importing it must never drag the middleware
## stack into a FileLogger user, and it must stay importable from any
## future log producer.

proc utf8SeqLen(text: string, i: int): int {.raises: [], gcsafe.} =
  ## Length of the valid UTF-8 sequence starting at `i`, or 0 when the lead or
  ## continuation bytes break RFC 3629 (overlong forms, surrogates, > U+10FFFF).
  let b0 = text[i].uint8
  template cont(j: int, lo = 0x80'u8, hi = 0xBF'u8): bool =
    i + j < text.len and text[i + j].uint8 >= lo and text[i + j].uint8 <= hi
  if b0 >= 0xC2 and b0 <= 0xDF:
    if cont(1): 2 else: 0
  elif b0 == 0xE0:
    if cont(1, 0xA0) and cont(2): 3 else: 0
  elif b0 == 0xED:
    if cont(1, 0x80, 0x9F) and cont(2): 3 else: 0
  elif b0 >= 0xE1 and b0 <= 0xEF:
    if cont(1) and cont(2): 3 else: 0
  elif b0 == 0xF0:
    if cont(1, 0x90) and cont(2) and cont(3): 4 else: 0
  elif b0 == 0xF4:
    if cont(1, 0x80, 0x8F) and cont(2) and cont(3): 4 else: 0
  elif b0 >= 0xF1 and b0 <= 0xF3:
    if cont(1) and cont(2) and cont(3): 4 else: 0
  else:
    0

proc utf8SeqCp(text: string, i, n: int): uint32 {.raises: [], gcsafe.} =
  ## Code point of the valid UTF-8 sequence of length `n` starting at `i`.
  result =
    case n
    of 2: uint32(text[i].uint8 and 0x1F)
    of 3: uint32(text[i].uint8 and 0x0F)
    else: uint32(text[i].uint8 and 0x07)
  for j in 1 ..< n:
    result = (result shl 6) or uint32(text[i + j].uint8 and 0x3F)

proc escapeControlChars*(text: string): string {.raises: [], gcsafe.} =
  ## Text-format escaper: renders C0 controls, DEL, C1 controls
  ## (U+0080..U+009F), and any byte that is not valid UTF-8 as `\xNN`, so a
  ## crafted path, User-Agent, or request ID cannot forge extra log lines or
  ## smuggle terminal escapes. Valid printable non-ASCII (>= U+00A0) passes
  ## through unchanged, so international paths stay readable.
  const hex = "0123456789abcdef"
  result = newStringOfCap(text.len)
  var i = 0
  while i < text.len:
    let b = text[i].uint8
    if b < 0x20 or b == 0x7F:
      result.add "\\x"
      result.add hex[b shr 4]
      result.add hex[b and 0x0F]
      inc i
    elif b < 0x80:
      result.add char(b)
      inc i
    else:
      let n = utf8SeqLen(text, i)
      if n == 0:
        result.add "\\x"
        result.add hex[b shr 4]
        result.add hex[b and 0x0F]
        inc i
      else:
        let cp = utf8SeqCp(text, i, n)
        if cp >= 0x80'u32 and cp <= 0x9F'u32:
          for j in i ..< i + n:
            let cb = text[j].uint8
            result.add "\\x"
            result.add hex[cb shr 4]
            result.add hex[cb and 0x0F]
        else:
          result.add text[i ..< i + n]
        i += n

proc jsonEscape*(text: string): string {.raises: [], gcsafe.} =
  ## JSON-format escaper: escapes one string for an RFC 8259 object. Every
  ## C0 control becomes the canonical `\u00XX` form (no `\n`-style short
  ## escapes), so both producers emit the same bytes for the same content;
  ## every JSON parser accepts this form. A byte that is not valid UTF-8
  ## becomes U+FFFD, so one bad byte from a client cannot turn the log line
  ## into invalid JSON. DEL and C1 controls (U+0080..U+009F) also become
  ## `\u00XX`: a terminal tailing the log must never execute them.
  const hex = "0123456789abcdef"
  result = newStringOfCap(text.len + 8)
  var i = 0
  while i < text.len:
    let b = text[i].uint8
    if b == 0x22:
      result.add "\\\""
      inc i
    elif b == 0x5C:
      result.add "\\\\"
      inc i
    elif b < 0x20:
      result.add "\\u00"
      result.add hex[b shr 4]
      result.add hex[b and 0x0F]
      inc i
    elif b == 0x7F:
      result.add "\\u007f"
      inc i
    elif b < 0x80:
      result.add char(b)
      inc i
    else:
      let n = utf8SeqLen(text, i)
      if n == 0:
        result.add "\\ufffd"
        inc i
      else:
        let cp = utf8SeqCp(text, i, n)
        if cp >= 0x80'u32 and cp <= 0x9F'u32:
          result.add "\\u00"
          result.add hex[cp shr 4]
          result.add hex[cp and 0x0F]
        else:
          result.add text[i ..< i + n]
        i += n
