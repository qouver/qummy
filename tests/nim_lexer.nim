## Shared Nim source lexer and Python-compatible text helpers for the lint and
## gate tools.
##
## Handles `#` and nested `#[ ... ]#` / `##[ ... ]##` comments, regular, raw
## and triple-quoted strings, and char literals without confusing numeric type
## suffixes (`10'i64`).

import std/[strutils, unicode]

# Python str helpers -------------------------------------------------------

proc pyIsSpace*(r: Rune): bool =
  ## Mirrors Python `str.isspace` (and `\s` in a str regex).
  let c = int(r)
  c in 9..13 or c in 0x1C..0x20 or c == 0x85 or c == 0xA0 or c == 0x1680 or
    c in 0x2000..0x200A or c == 0x2028 or c == 0x2029 or c == 0x202F or
    c == 0x205F or c == 0x3000

proc pyIsWord*(r: Rune): bool =
  ## Mirrors `\w` in a Python str regex closely enough for comment text.
  let c = int(r)
  if c < 128:
    char(c) in IdentChars
  else:
    r.isAlpha

proc pyStrip*(s: string): string =
  let rs = s.toRunes
  var a = 0
  var b = rs.len
  while a < b and rs[a].pyIsSpace: inc a
  while b > a and rs[b - 1].pyIsSpace: dec b
  for k in a ..< b: result.add rs[k]

proc pyLStrip*(s: string): string =
  ## Python `str.lstrip()`: drops leading code points that `pyIsSpace` accepts.
  var i = 0
  while i < s.len and s.runeAt(i).pyIsSpace: i += s.runeLenAt(i)
  s[i .. ^1]

proc pySplitLines*(text: string): seq[string] =
  ## Python `str.splitlines()`: no trailing empty element.
  var start = 0
  var i = 0
  while i < text.len:
    var brk = 0
    case text[i]
    of '\n', '\v', '\f', '\x1c', '\x1d', '\x1e': brk = 1
    of '\r': brk = (if i + 1 < text.len and text[i + 1] == '\n': 2 else: 1)
    of '\xC2':
      if i + 1 < text.len and text[i + 1] == '\x85': brk = 2
    of '\xE2':
      if i + 2 < text.len and text[i + 1] == '\x80' and text[i + 2] in {'\xA8', '\xA9'}:
        brk = 3
    else: discard # ordinary byte
    if brk > 0:
      result.add text[start ..< i]
      i += brk
      start = i
    else:
      inc i
  if start < text.len: result.add text[start .. ^1]

proc pyReadText*(path: string): string =
  ## Python `read_text(errors="ignore")`: invalid UTF-8 bytes are dropped.
  let raw = readFile(path)
  var i = 0
  while i < raw.len:
    let bad = validateUtf8(raw.toOpenArray(i, raw.high))
    if bad < 0:
      result.add raw[i .. ^1]
      break
    result.add raw[i ..< i + bad]
    i += bad + 1

proc cmpParts*(a, b: seq[string]): int =
  ## Python Path ordering: element-wise comparison of path parts.
  for k in 0 ..< min(a.len, b.len):
    let c = cmp(a[k], b[k])
    if c != 0: return c
  cmp(a.len, b.len)

# Line lexer ---------------------------------------------------------------

type
  ParsedLine* = object
    lineno*: int
    raw*, code*, maskedCode*, inlineComment*: string
    startedInMultilineStr*: bool

proc isCh*(s: seq[Rune], i: int, ch: char): bool =
  i >= 0 and i < s.len and int(s[i]) == ord(ch)

proc startsAt*(s: seq[Rune], i: int, pat: string): bool =
  if i < 0 or i + pat.len > s.len: return false
  for k, ch in pat:
    if int(s[i + k]) != ord(ch): return false
  true

proc isIdentRune(r: Rune): bool = int(r) < 128 and char(int(r)) in IdentChars

proc slice(s: seq[Rune], a, b: int): string =
  for k in a ..< min(b, s.len): result.add s[k]

proc tryConsumeCharLiteral(line: seq[Rune], idx: int): int =
  ## If line[idx] starts a Nim char literal, returns the index past the closing
  ## quote, else -1.
  if idx > 0 and line[idx - 1].isIdentRune:
    return -1 # type suffix such as 10'i64 or 0'u8, not a char literal
  let n = line.len
  if idx + 2 >= n: return -1
  if line.isCh(idx + 1, '\\'):
    var j = idx + 3 # skip the escaped char
    while j < n and not line.isCh(j, '\''):
      if line.isCh(j, '\r') or line.isCh(j, '\n'): return -1
      inc j
    return (if j < n: j + 1 else: -1)
  if not line.isCh(idx + 1, '\'') and line.isCh(idx + 2, '\''):
    return idx + 3
  -1

proc parseNimLines*(text: string): seq[ParsedLine] =
  ## Splits Nim source lines into code, string-masked code, and inline comments.
  ##
  ## Handles `#` comments, nested `#[ ... ]#` / `##[ ... ]##` block comments,
  ## regular, raw and triple-quoted strings, and char literals without
  ## confusing numeric type suffixes (`10'i64`).
  var blockCommentDepth = 0
  var inTripleStr = false
  for lineIdx, rawLine in pySplitLines(text):
    let raw = rawLine.toRunes
    let startedInMultilineStr = inTripleStr
    var code, masked, comment: string
    var i = 0
    let n = raw.len
    while i < n:
      if inTripleStr:
        if raw.startsAt(i, "\"\"\""):
          # Nim allows trailing quotes before the closing triple quote.
          var j = i
          while j < n and raw.isCh(j, '"'): inc j
          code.add raw.slice(i, j)
          masked.add "\"\""
          inTripleStr = false
          i = j
        else:
          code.add raw[i]
          inc i
        continue

      if blockCommentDepth > 0:
        if raw.startsAt(i, "##["):
          inc blockCommentDepth
          i += 3
        elif raw.startsAt(i, "#["):
          inc blockCommentDepth
          i += 2
        elif raw.startsAt(i, "]##"):
          dec blockCommentDepth
          if blockCommentDepth == 0: comment.add ' '
          i += 3
        elif raw.startsAt(i, "]#"):
          dec blockCommentDepth
          if blockCommentDepth == 0: comment.add ' '
          i += 2
        else:
          comment.add raw[i]
          inc i
        continue

      if raw.startsAt(i, "\"\"\""):
        inTripleStr = true
        code.add "\"\"\""
        masked.add "\"\""
        i += 3
        continue

      # Raw string literal: r"..." or R"..." (not preceded by an identifier char).
      if (raw.isCh(i, 'r') or raw.isCh(i, 'R')) and raw.isCh(i + 1, '"') and
          (i == 0 or not raw[i - 1].isIdentRune):
        var j = i + 2
        while j < n:
          if raw.isCh(j, '"'):
            if raw.isCh(j + 1, '"'):
              j += 2
              continue
            inc j
            break
          inc j
        code.add raw.slice(i, j)
        masked.add "\"\""
        i = j
        continue

      if raw.isCh(i, '"'):
        var j = i + 1
        while j < n:
          if raw.isCh(j, '\\') and j + 1 < n:
            j += 2
            continue
          if raw.isCh(j, '"'):
            inc j
            break
          inc j
        code.add raw.slice(i, j)
        masked.add "\"\""
        i = j
        continue

      if raw.isCh(i, '\''):
        let endIdx = tryConsumeCharLiteral(raw, i)
        if endIdx >= 0:
          code.add raw.slice(i, endIdx)
          masked.add "''"
          i = endIdx
          continue

      if raw.startsAt(i, "##["):
        inc blockCommentDepth
        i += 3
        continue
      if raw.startsAt(i, "#["):
        inc blockCommentDepth
        i += 2
        continue
      if raw.isCh(i, '#'):
        var j = i + 1
        while raw.isCh(j, '#'): inc j
        comment.add ' '
        comment.add raw.slice(j, n)
        break

      code.add raw[i]
      masked.add raw[i]
      inc i

    result.add ParsedLine(lineno: lineIdx + 1, raw: rawLine, code: code,
      maskedCode: masked, inlineComment: pyStrip(comment),
      startedInMultilineStr: startedInMultilineStr)

proc stripNimLine*(line: string): string =
  ## Remove comments and replace string and char literals on one line.
  let raw = line.toRunes
  let n = raw.len
  var blockDepth = 0
  var i = 0
  while i < n:
    if blockDepth > 0:
      if raw.startsAt(i, "##["):
        inc blockDepth
        i += 3
      elif raw.startsAt(i, "#["):
        inc blockDepth
        i += 2
      elif raw.startsAt(i, "]##"):
        dec blockDepth
        i += 3
      elif raw.startsAt(i, "]#"):
        dec blockDepth
        i += 2
      else:
        inc i
      continue

    if raw.startsAt(i, "\"\"\""):
      var j = i + 3
      var closed = false
      while j < n:
        if raw.startsAt(j, "\"\"\""):
          while j < n and raw.isCh(j, '"'): inc j
          closed = true
          break
        inc j
      result.add "\"\""
      if not closed: return
      i = j
      continue

    if (raw.isCh(i, 'r') or raw.isCh(i, 'R')) and raw.isCh(i + 1, '"') and
        (i == 0 or not raw[i - 1].isIdentRune):
      var j = i + 2
      var closed = false
      while j < n:
        if raw.isCh(j, '"'):
          if raw.isCh(j + 1, '"'):
            j += 2
            continue
          inc j
          closed = true
          break
        inc j
      result.add "\"\""
      if not closed: return
      i = j
      continue

    if raw.isCh(i, '"'):
      var j = i + 1
      var closed = false
      while j < n:
        if raw.isCh(j, '\\') and j + 1 < n:
          j += 2
          continue
        if raw.isCh(j, '"'):
          inc j
          closed = true
          break
        inc j
      result.add "\"\""
      if not closed: return
      i = j
      continue

    if raw.isCh(i, '\''):
      let endIdx = tryConsumeCharLiteral(raw, i)
      if endIdx >= 0:
        result.add "''"
        i = endIdx
        continue

    if raw.startsAt(i, "##["):
      inc blockDepth
      i += 3
      continue
    if raw.startsAt(i, "#["):
      inc blockDepth
      i += 2
      continue
    if raw.isCh(i, '#'):
      return
    result.add raw[i]
    inc i

# Whole-text lexing --------------------------------------------------------

proc isIdentBefore(s: string, i: int): bool =
  ## `ch.isalnum() or ch == "_"` for the code point ending before byte i.
  var a = i - 1
  while a > 0 and (ord(s[a]) and 0xC0) == 0x80: dec a
  if ord(s[a]) < 128: s[a] in IdentChars else: runeAt(s, a).isAlpha

proc skipString*(text: string, i: int): int =
  ## Index after the closing quote for the string at text[i].
  let n = text.len
  if text.continuesWith("\"\"\"", i):
    var j = i + 3
    while j < n:
      if text.continuesWith("\"\"\"", j):
        while j < n and text[j] == '"': inc j
        return j
      inc j
    return n
  if i > 0 and text[i - 1] in {'r', 'R'} and (i == 1 or not text.isIdentBefore(i - 1)):
    var j = i + 1
    while j < n:
      if text[j] == '"':
        if j + 1 < n and text[j + 1] == '"':
          j += 2
          continue
        return j + 1
      inc j
    return n
  var j = i + 1
  while j < n:
    if text[j] == '\\' and j + 1 < n:
      j += 2
      continue
    if text[j] == '"': return j + 1
    inc j
  n

proc trySkipChar*(text: string, i: int): int =
  ## Index after a Nim char literal at text[i], or -1.
  if i > 0 and text.isIdentBefore(i):
    return -1 # numeric type suffix such as 0'i64 or 0xff'u8
  let n = text.len
  if i + 1 >= n: return -1
  let second = i + 1 + runeLenAt(text, i + 1)
  if second >= n: return -1
  if text[i + 1] == '\\':
    var j = second + runeLenAt(text, second)
    while j < n and text[j] != '\'':
      if text[j] in {'\r', '\n'}: return -1
      inc j
    return (if j < n: j + 1 else: -1)
  if text[i + 1] notin {'\'', '\r', '\n'} and text[second] == '\'':
    return second + 1
  -1

proc skipBlockComment*(text: string, i: int): int =
  ## Index after a Nim block comment at text[i], or -1.
  var j: int
  if text.continuesWith("##[", i): j = i + 3
  elif text.continuesWith("#[", i): j = i + 2
  else: return -1
  var depth = 1
  while j < text.len and depth > 0:
    if text.continuesWith("##[", j):
      inc depth
      j += 3
    elif text.continuesWith("#[", j):
      inc depth
      j += 2
    elif text.continuesWith("]##", j):
      dec depth
      j += 3
    elif text.continuesWith("]#", j):
      dec depth
      j += 2
    else:
      inc j
  j

proc stripComments*(text: string): string =
  ## Remove `#` and `#[ ... ]#` comments outside string and char literals.
  var i = 0
  let n = text.len
  while i < n:
    let ch = text[i]
    if ch == '"':
      let stop = skipString(text, i)
      result.add text[i ..< stop]
      i = stop
      continue
    if ch == '\'':
      let stop = trySkipChar(text, i)
      if stop >= 0:
        result.add text[i ..< stop]
        i = stop
        continue
    if ch == '#':
      let stop = skipBlockComment(text, i)
      if stop >= 0:
        let newlines = text[i ..< stop].count('\n')
        result.add(if newlines > 0: repeat('\n', newlines) else: " ")
        i = stop
        continue
      while i < n and text[i] != '\n': inc i
      continue
    result.add ch
    inc i

proc matchQuoted*(s: string, i: int): int =
  ## `"(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])'` at s[i]: end index, or -1.
  let n = s.len
  if s[i] == '"':
    var j = i + 1
    while j < n:
      case s[j]
      of '\\':
        if j + 1 >= n or s[j + 1] == '\n': return -1
        j += 1 + runeLenAt(s, j + 1)
      of '"': return j + 1
      of '\n': return -1
      else: inc j
    return -1
  if s[i] == '\'':
    var j = i + 1
    if j >= n: return -1
    if s[j] == '\\':
      if j + 1 >= n or s[j + 1] == '\n': return -1
      j += 1 + runeLenAt(s, j + 1)
    elif s[j] in {'\'', '\n'}: return -1
    else: j += runeLenAt(s, j)
    if j < n and s[j] == '\'': return j + 1
  -1
