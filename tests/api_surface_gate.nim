## Export-surface gate: diff the public API of two refs, full declarations.
##
##     nim r --hints:off tests/api_surface_gate.nim 0.9.1 0.10.0
##     nim r --hints:off tests/api_surface_gate.nim 0.9.1 HEAD --repo /path/to/qummy
##
## Exit 1 on any removed export or structural signature change (params added,
## removed, reordered, or retyped; return types; pragma/effect tags; const
## values; object fields; enum members). A change that touches only a
## default-value expression is non-breaking under the compatibility policy in
## MIGRATING.md (every caller compiles unchanged): it is reported under
## `default-changed` and the gate exits 0. Adding or changing only the
## `{.deprecated.}` pragma is likewise reported under `deprecated`, not failed:
## the policy announces deprecation one minor release before removal. Removal
## itself stays breaking even for a deprecated symbol; the failure message says
## to confirm the deprecation window. Added symbols are reported, not failed.
## Read-only: `git archive` into a temp directory, never checks out.
##
## Fail-closed: any line that carries an export marker (`name*` followed by
## `:`/`=`/`{`/`[` or a routine keyword) whose symbol the parser did not record
## is reported as an unparsed export shape and fails the gate, so a future
## declaration shape the parser does not know cannot enter the surface
## silently.
##
##     nim r --hints:off tests/api_surface_gate.nim --self-test   # parser fixture checks
##
## Unlike a name-only or first-line diff, every exported declaration is parsed
## whole: routine headers span lines until the body `=` at paren depth 0, so a
## changed default (`permissions = 0o660`), a tightened `{.raises.}`, or a
## dropped `gcsafe` all count as signature changes. Object fields and enum
## members compare as sets: an added field or member is an addition (reported,
## not failed), a removed or retyped one fails the gate; a field that only
## gains or changes its default (`a*: int = 2`) is reported as `default-changed`.
##
## Modules are compared per file under src/, not via the facade's export lines:
## `export common` re-exports a whole module, so the module diff is the only
## view that sees every addition.
##
## Text handling follows Python str semantics (code points, Unicode `\s`) so
## results match the former tests/api_surface_gate.py byte for byte.

import std/[algorithm, json, os, osproc, sets, strutils, tables, tempfiles, unicode]
from ./quality_gate import cmpParts, pyIsSpace, pyReadText, pyStrip

const
  TestsDir = currentSourcePath().parentDir
  RoutineKeywords = ["proc", "func", "template", "iterator", "converter",
    "method", "macro"]
  ShapeKeywords = ["proc", "func", "method", "iterator", "converter",
    "template", "macro"]
  ValueKeywords = ["const", "var", "let"]
  SectionKeywords = ["type", "const", "var", "let"]
  ContinuationChars = {'(', ',', ':', '{', '[', '='}
  IdentStart = {'A'..'Z', 'a'..'z', '_'}
  PrivatePrefix* = "src/qummy/private/"
  VersionModule* = "src/qummy/metrics.nim"
  VersionPrefix = "const qummyversion* = \""
  DeprecationNote = " (deprecated at the baseline; MIGRATING.md requires " &
    "one minor release of deprecation notice before removal: confirm that " &
    "window has passed and record the removal in the changelog)"
  PublicNames = ["cookies", "fileloggers", "health", "helpers", "metrics",
    "middlewares", "multipart", "ratelimit", "routers", "static_files",
    "trusted_proxy"]

type
  TypeEntry* = object
    kind*, sig*: string
    hasMembers*: bool ## false mirrors Python `members is None` (aliases).
    members*: Table[string, string] ## object: field -> type; enum: member -> ""
  Surface* = object
    routines*: Table[string, HashSet[string]]
    values*: Table[string, string]
    types*: Table[string, TypeEntry]
    imports*: HashSet[string]
    exports*: seq[tuple[hasMod: bool, modStem, sym: string]]
    unknown*: seq[string] ## Export-marked names the parser could not classify.
  Modules* = OrderedTable[string, Surface]
  ModuleDiff* = object
    failures*, additions*, defaultChanges*, deprecations*, relocated*: seq[string]

proc publicModules(): HashSet[string] =
  result.incl "src/qummy.nim"
  for m in PublicNames: result.incl "src/qummy/" & m & ".nim"

# Python str helpers ---------------------------------------------------------

proc runeLen(s: string, i: int): int = runeLenAt(s, i)

proc isSpaceAt(s: string, i: int): bool = i < s.len and runeAt(s, i).pyIsSpace

proc skipWs(s: string, i: int): int =
  result = i
  while result < s.len and runeAt(s, result).pyIsSpace: result += s.runeLen(result)

proc pyLstrip(s: string): string = s[skipWs(s, 0) .. ^1]

proc pyRstrip(s: string): string =
  var b = s.len
  while b > 0:
    var a = b - 1
    while a > 0 and (ord(s[a]) and 0xC0) == 0x80: dec a
    if not runeAt(s, a).pyIsSpace: break
    b = a
  s[0 ..< b]

proc indentOf(s: string): int =
  ## `len(line) - len(line.lstrip())` in code points.
  var i = 0
  while i < s.len and runeAt(s, i).pyIsSpace:
    i += s.runeLen(i)
    inc result

proc head(s: string, n: int): string =
  ## Python `s[:n]` in code points.
  var i = 0
  var k = 0
  while i < s.len and k < n:
    i += s.runeLen(i)
    inc k
  s[0 ..< i]

proc collapseWs(s: string): string =
  ## Python `re.sub(r"\s+", " ", s)`.
  var i = 0
  while i < s.len:
    if s.isSpaceAt(i):
      result.add ' '
      i = skipWs(s, i)
    else:
      result.add s[i]
      inc i

proc isIdentBefore(s: string, i: int): bool =
  ## `ch.isalnum() or ch == "_"` for the code point ending before byte i.
  var a = i - 1
  while a > 0 and (ord(s[a]) and 0xC0) == 0x80: dec a
  if ord(s[a]) < 128: s[a] in IdentChars else: runeAt(s, a).isAlpha

proc identEnd(s: string, i: int): int =
  result = i
  while result < s.len and s[result] in IdentChars: inc result

proc splitLinesOffsets(text: string): tuple[lines: seq[string], offs: seq[int]] =
  ## Python `str.splitlines()` plus each line's start offset.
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
      result.lines.add text[start ..< i]
      result.offs.add start
      i += brk
      start = i
    else:
      inc i
  if start < text.len:
    result.lines.add text[start .. ^1]
    result.offs.add start

# Lexing ---------------------------------------------------------------------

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
  let second = i + 1 + text.runeLen(i + 1)
  if second >= n: return -1
  if text[i + 1] == '\\':
    var j = second + text.runeLen(second)
    while j < n and text[j] != '\'':
      if text[j] in {'\r', '\n'}: return -1
      inc j
    return (if j < n: j + 1 else: -1)
  if text[i + 1] notin {'\'', '\r', '\n'} and text[second] == '\'':
    return second + 1
  -1

proc skipBlockComment(text: string, i: int): int =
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

proc matchQuoted(s: string, i: int): int =
  ## `"(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])'` at s[i]: end index, or -1.
  let n = s.len
  if s[i] == '"':
    var j = i + 1
    while j < n:
      case s[j]
      of '\\':
        if j + 1 >= n or s[j + 1] == '\n': return -1
        j += 1 + s.runeLen(j + 1)
      of '"': return j + 1
      of '\n': return -1
      else: inc j
    return -1
  if s[i] == '\'':
    var j = i + 1
    if j >= n: return -1
    if s[j] == '\\':
      if j + 1 >= n or s[j + 1] == '\n': return -1
      j += 1 + s.runeLen(j + 1)
    elif s[j] in {'\'', '\n'}: return -1
    else: j += s.runeLen(j)
    if j < n and s[j] == '\'': return j + 1
  -1

proc foldIdents(piece: string): string =
  ## `IDENT.sub(fold, piece)`: drop `_`, lowercase all but the first letter.
  var i = 0
  while i < piece.len:
    if piece[i] in IdentStart:
      let stop = piece.identEnd(i)
      let token = piece[i ..< stop].replace("_", "")
      if token.len > 0: result.add token[0] & token[1 .. ^1].toLowerAscii
      i = stop
    else:
      result.add piece[i]
      inc i

proc normalize*(decl: string): string =
  ## Style-insensitive form: collapse whitespace, fold identifier case.
  ##
  ## Nim identifiers ignore case (past the first letter) and underscores, so
  ## `openarray` and `openArray` are the same type; normalizing both avoids
  ## false positives without hiding a real rename.
  var d = collapseWs(stripComments(decl)).pyStrip
  if d.endsWith("="): d = d[0 .. ^2].pyRstrip
  var pieces: seq[string]
  var last = 0
  var i = 0
  while i < d.len:
    let stop = (if d[i] in {'"', '\''}: matchQuoted(d, i) else: -1)
    if stop >= 0:
      pieces.add d[last ..< i]
      pieces.add d[i ..< stop]
      last = stop
      i = stop
    else:
      inc i
  pieces.add d[last .. ^1]
  for piece in pieces:
    if piece.len > 0 and piece[0] in {'"', '\''}: result.add piece
    else: result.add foldIdents(piece)

iterator pragmaBlocks(s: string): tuple[a, b, ga, gb: int] =
  ## `\{\.\s*(.*?)\s*\.\}` matches: span [a, b) and group 1 span [ga, gb).
  var p = 0
  while p + 1 < s.len:
    if s[p] == '{' and s[p + 1] == '.':
      let ga = skipWs(s, p + 2)
      var e = ga
      var found = -1
      while true:
        let k = skipWs(s, e)
        if s.continuesWith(".}", k):
          found = k + 2
          break
        if e >= s.len or s[e] == '\n': break
        e += s.runeLen(e)
      if found >= 0:
        yield (p, found, ga, e)
        p = found
        continue
    inc p

proc pragmaTags(group: string): seq[string] =
  for t in group.split(','): result.add t.pyStrip

proc isDeprecatedTag(t: string): bool = t == "deprecated" or t.startsWith("deprecated:")

proc stripDeprecated*(sig: string): string =
  ## Drop the `deprecated` tag from pragma blocks in a normalized signature.
  ##
  ## Two signatures equal after this strip differ only by the presence or
  ## wording of `{.deprecated.}`: the policy announces deprecation one minor
  ## before removal, so that delta is reported, not failed.
  var cleaned: string
  var last = 0
  for m in sig.pragmaBlocks:
    cleaned.add sig[last ..< m.a]
    var kept: seq[string]
    for t in pragmaTags(sig[m.ga ..< m.gb]):
      if t.len > 0 and not t.isDeprecatedTag: kept.add t
    if kept.len > 0: cleaned.add "{." & kept.join(", ") & ".}"
    last = m.b
  cleaned.add sig[last .. ^1]
  collapseWs(cleaned).pyStrip

proc hasDeprecatedPragma(sig: string): bool =
  for m in sig.pragmaBlocks:
    for t in pragmaTags(sig[m.ga ..< m.gb]):
      if t.isDeprecatedTag: return true

proc scanRoutineHeader*(text: string, start: int): string =
  ## Consume a routine header up to the body `=` or end of statement.
  var depth = 0
  var i = start
  let n = text.len
  while i < n:
    let ch = text[i]
    if ch == '"':
      i = skipString(text, i)
      continue
    if ch == '\'':
      let stop = trySkipChar(text, i)
      if stop >= 0:
        i = stop
        continue
    elif ch == '#':
      let stop = skipBlockComment(text, i)
      if stop >= 0:
        i = stop
        continue
      while i < n and text[i] != '\n': inc i
      continue
    elif ch in {'(', '[', '{'}:
      inc depth
    elif ch in {')', ']', '}'}:
      dec depth
    elif depth == 0 and ch == '=' and (i + 1 >= n or text[i + 1] != '='):
      if i > 0 and text[i - 1] notin {'<', '>', '!', '='}:
        break
    elif depth == 0 and ch == '\n':
      let rest = stripComments(text[start ..< i]).pyRstrip
      var k = i + 1
      while k < n and text[k] in {' ', '\t'}: inc k
      let cont = rest.len > 0 and rest[^1] in ContinuationChars
      if not cont and not (k < n and text[k] in {'.', '{'}):
        break
    inc i
  text[start ..< i]

# Line matchers (hand-written equivalents of the Python regexes) -------------

proc identAt(s: string, i: int): int =
  ## End of `[A-Za-z_][A-Za-z0-9_]*` at i, or -1.
  if i < s.len and s[i] in IdentStart: s.identEnd(i) else: -1

proc matchRoutine(line: string): string =
  ## ROUTINE: `^\s*(proc|...)\s+(ident)\*(?![A-Za-z0-9_])`; the name or "".
  let i = skipWs(line, 0)
  for kw in RoutineKeywords:
    if not line.continuesWith(kw, i): continue
    let j = skipWs(line, i + kw.len)
    let stop = line.identAt(j)
    if j > i + kw.len and stop >= 0 and stop < line.len and line[stop] == '*' and
        (stop + 1 >= line.len or line[stop + 1] notin IdentChars):
      return line[j ..< stop]
    return ""
  ""

proc matchSection(line: string): tuple[ok: bool, indent: int, kw: string] =
  ## SECTION: `^(\s*)(type|const|var|let)\s*(?:#.*)?$`.
  let i = skipWs(line, 0)
  for kw in SectionKeywords:
    if line.continuesWith(kw, i):
      let k = skipWs(line, i + kw.len)
      if k >= line.len or line[k] == '#':
        return (true, indentOf(line), kw)
  (false, 0, "")

proc matchInlineValue(line: string): string =
  ## INLINE_VALUE: `^(const|var|let)\s+(ident)\*(?=\s*[:=])`; the name or "".
  for kw in ValueKeywords:
    if not line.startsWith(kw): continue
    let j = skipWs(line, kw.len)
    let stop = line.identAt(j)
    if j > kw.len and stop >= 0 and stop < line.len and line[stop] == '*':
      let k = skipWs(line, stop + 1)
      if k < line.len and line[k] in {':', '='}: return line[j ..< stop]
  ""

proc matchMember(line: string): tuple[ok: bool, indent: int, name: string, exported: bool] =
  ## MEMBER: `^(\s+)(ident)(\*)?(\[[^\]]*\])?\s*(\{\.[^}]*\})?\s*(:[^=]*)?=(?!=)`.
  let i = skipWs(line, 0)
  let stop = line.identAt(i)
  if i == 0 or stop < 0: return
  var p = stop
  let exported = p < line.len and line[p] == '*'
  if exported: inc p
  if p < line.len and line[p] == '[':
    let q = line.find(']', p + 1)
    if q >= 0: p = q + 1
  p = skipWs(line, p)
  if line.continuesWith("{.", p):
    let q = line.find('}', p + 2)
    if q >= 0: p = q + 1
  p = skipWs(line, p)
  if p < line.len and line[p] == ':':
    p = line.find('=', p + 1)
    if p < 0: return
  if p < line.len and line[p] == '=' and (p + 1 >= line.len or line[p + 1] != '='):
    result = (true, indentOf(line), line[i ..< stop], exported)

proc restAfterWs(s: string, j: int): tuple[ok: bool, rest: string] =
  ## `\s*(.+)$` from j (the caller enforces any `\s+` minimum).
  let k = skipWs(s, j)
  if k < s.len: return (true, s[k .. ^1])
  if k > j:
    var a = k - 1
    while a > j and (ord(s[a]) and 0xC0) == 0x80: dec a
    return (true, s[a ..< k])
  (false, "")

proc matchObjectField(line: string): tuple[ok: bool, names, fieldType: string] =
  ## OBJECT_FIELD: `^(\s+)(ident\*?(?:\s*,\s*ident\*?)*)\*\s*:\s*(.+)$`.
  let i = skipWs(line, 0)
  var stop = line.identAt(i)
  if i == 0 or stop < 0: return
  var p = stop
  if p < line.len and line[p] == '*': inc p
  while true:
    let c = skipWs(line, p)
    if c >= line.len or line[c] != ',': break
    let s = skipWs(line, c + 1)
    stop = line.identAt(s)
    if stop < 0: break
    p = stop
    if p < line.len and line[p] == '*': inc p
  if line[p - 1] != '*': return
  let colon = skipWs(line, p)
  if colon >= line.len or line[colon] != ':': return
  let (ok, rest) = restAfterWs(line, colon + 1)
  if ok: result = (true, line[i ..< p - 1], rest)

proc matchEnumMember(line: string): string =
  ## ENUM_MEMBER: `^\s+(ident)\*?(?:\s*=\s*\S+)?\s*(?:#.*)?$`; the name or "".
  let i = skipWs(line, 0)
  let stop = line.identAt(i)
  if i == 0 or stop < 0: return ""
  var p = stop
  if p < line.len and line[p] == '*': inc p
  proc tailOk(k: int): bool =
    let t = skipWs(line, k)
    t >= line.len or line[t] == '#'
  let q = skipWs(line, p)
  if q < line.len and line[q] == '=':
    let r = skipWs(line, q + 1)
    var t = r
    while t < line.len and not line.isSpaceAt(t): t += line.runeLen(t)
    if t > r and (tailOk(t) or line.find('#', r + 1) in (r + 1) ..< t):
      return line[i ..< stop]
  if tailOk(p): return line[i ..< stop]
  ""

proc matchExportShape(line: string): string =
  ## EXPORT_SHAPE: routine keyword + `name*`, or `name*` before `:={[`.
  let i = skipWs(line, 0)
  for kw in ShapeKeywords:
    if line.continuesWith(kw, i):
      let j = skipWs(line, i + kw.len)
      let stop = line.identAt(j)
      if j > i + kw.len and stop >= 0 and stop < line.len and line[stop] == '*':
        return line[j ..< stop]
      break
  proc valueShape(j: int): string =
    let stop = line.identAt(j)
    if stop >= 0 and stop < line.len and line[stop] == '*':
      let k = skipWs(line, stop + 1)
      if k < line.len and line[k] in {':', '=', '{', '['}: return line[j ..< stop]
    ""
  for kw in ValueKeywords:
    if line.continuesWith(kw, i):
      let j = skipWs(line, i + kw.len)
      if j > i + kw.len:
        let name = valueShape(j)
        if name.len > 0: return name
  valueShape(i)

proc wordBoundaryAt(s: string, i: int): bool =
  ## `\b` after a word character ending at i.
  if i >= s.len: return true
  let r = runeAt(s, i)
  if int(r) < 128: char(int(r)) notin IdentChars else: not r.isAlpha

proc keywordLine(s, kw: string): tuple[ok: bool, rest: string] =
  ## `^\s*<kw>\s+(.+)$`.
  let i = skipWs(s, 0)
  if not s.continuesWith(kw, i): return
  let j = i + kw.len
  if not s.isSpaceAt(j): return
  restAfterWs(s, j + s.runeLen(j))

proc matchFromImport(s: string): string =
  ## FROM_IMPORT_LINE: `^\s*from\s+([^\s]+)\s+import\b`; group 1 or "".
  let i = skipWs(s, 0)
  if not s.continuesWith("from", i): return ""
  let j = skipWs(s, i + 4)
  var t = j
  while t < s.len and not s.isSpaceAt(t): t += s.runeLen(t)
  let k = skipWs(s, t)
  if j > i + 4 and t > j and k > t and s.continuesWith("import", k) and
      s.wordBoundaryAt(k + 6):
    return s[j ..< t]
  ""

# Module parsing -------------------------------------------------------------

proc knownNames(s: Surface): HashSet[string] =
  for k in s.routines.keys: result.incl k
  for k in s.values.keys: result.incl k
  for k, entry in s.types:
    result.incl k
    for m in entry.members.keys: result.incl m

proc total*(s: Surface): int = s.routines.len + s.values.len + s.types.len

proc parseObjectMembers(lines: seq[string], start, baseIndent: int): Table[string, string] =
  for line in lines[min(start, lines.len) .. ^1]:
    if line.pyStrip.len == 0 or line.pyLstrip.startsWith("#"): continue
    if indentOf(line) <= baseIndent: break
    let m = matchObjectField(line)
    if m.ok:
      let fieldType = normalize(m.fieldType)
      for piece in m.names.split(','):
        let name = piece.pyStrip.strip(leading = false, chars = {'*'})
        if name.len > 0: result[name] = fieldType

proc parseEnumMembers(lines: seq[string], start, baseIndent: int): Table[string, string] =
  for line in lines[min(start, lines.len) .. ^1]:
    if line.pyStrip.len == 0 or line.pyLstrip.startsWith("#"): continue
    if indentOf(line) <= baseIndent: break
    let name = matchEnumMember(line)
    if name.len > 0: result[name] = ""

proc makeTypeEntry(memberLine, full: string, lines: seq[string],
                   start, baseIndent: int): TypeEntry =
  let eq = memberLine.find('=')
  let rhs = (if eq >= 0: memberLine[eq + 1 .. ^1].pyStrip else: "")
  if rhs.startsWith("object") or rhs.startsWith("ref object"):
    return TypeEntry(kind: "object", sig: normalize(memberLine), hasMembers: true,
      members: parseObjectMembers(lines, start + 1, baseIndent))
  if rhs.startsWith("enum"):
    return TypeEntry(kind: "enum", sig: normalize(memberLine), hasMembers: true,
      members: parseEnumMembers(lines, start + 1, baseIndent))
  TypeEntry(kind: "alias", sig: full)

proc collectStatements(cleanLines: seq[string]): seq[string] =
  ## import/from/export statements, joining `,`/`[` continuation lines.
  var buf = ""
  var open = false
  for raw in cleanLines:
    let s = raw.pyStrip
    if open:
      if s.len == 0:
        result.add buf
        open = false
        continue
      buf.add " " & s
      if not (s.endsWith(",") or s.endsWith("[")):
        result.add buf
        open = false
    else:
      for kw in ["import", "from", "export"]:
        if s.startsWith(kw) and s.wordBoundaryAt(kw.len):
          if s.endsWith(",") or s.endsWith("["):
            buf = s
            open = true
          else:
            result.add s
          break
  if open: result.add buf

proc dropImportPragmas(s: string): string =
  ## `re.sub(r"\{\.[^}]*\.\}", "", s)`.
  var i = 0
  while i < s.len:
    if s.continuesWith("{.", i):
      let q = s.find('}', i + 2)
      if q >= i + 3 and s[q - 1] == '.':
        i = q + 1
        continue
    result.add s[i]
    inc i

proc expandGroups(s: string): string =
  ## `prefix/[a, b]` groups become `a,b`.
  var i = 0
  while i < s.len:
    var r = i
    while r < s.len and s[r] notin {',', '['} and not s.isSpaceAt(r): r += s.runeLen(r)
    if r > i and r < s.len and s[r] == '[':
      let q = s.find(']', r + 1)
      if q >= 0:
        var items: seq[string]
        for x in s[r + 1 ..< q].split(','): items.add x.pyStrip
        result.add items.join(",")
        i = q + 1
        continue
    let step = max(1, s.runeLen(i))
    result.add s[i ..< i + step]
    i += step

proc moduleStem(path: string): string = path.split('/')[^1].split('.')[0]

proc parseImports(surface: var Surface, text: string): seq[string] =
  ## Local import stems and `export` re-export entries, so moved+re-exported
  ## symbols can be verified against their new home module.
  result = stripComments(text).splitLinesOffsets.lines
  for st in collectStatements(result):
    let fromMod = matchFromImport(st)
    if fromMod.len > 0:
      let stem = fromMod.pyStrip.strip(chars = {'"'}).moduleStem
      if stem.len > 0: surface.imports.incl stem
      continue
    let imp = keywordLine(st, "import")
    if imp.ok:
      for item in imp.rest.dropImportPragmas.expandGroups.split(','):
        let tok = item.pyStrip.split(" as ")[0].pyStrip.strip(chars = {'"'})
        if tok.len == 0: continue
        let stem = tok.moduleStem
        if stem.len > 0: surface.imports.incl stem
      continue
    let exp = keywordLine(st, "export")
    if exp.ok:
      for item in exp.rest.split(','):
        let tok = item.pyStrip
        if tok.len == 0: continue
        if '.' in tok:
          let parts = tok.rsplit('.', maxsplit = 1)
          let modStem = parts[0].pyStrip.split('/')[^1]
          let symName = parts[1].pyStrip.strip(chars = {'`'})
          if modStem.len > 0 and symName.len > 0:
            surface.exports.add (true, modStem, symName)
        else:
          surface.exports.add (false, "", tok.strip(chars = {'`'}))

proc parseSection(surface: var Surface, lines: seq[string], i: int,
                  section: string, sectionIndent: int): int =
  ## Sections may be indented (inside `when defined(...)` blocks); members
  ## are lines indented deeper than the keyword, and the section ends at the
  ## first line back at the keyword's indent or shallower.
  var j = i + 1
  while j < lines.len:
    let memberLine = lines[j]
    if memberLine.pyStrip.len == 0:
      inc j
      continue
    if indentOf(memberLine) <= sectionIndent: break
    let member = matchMember(memberLine)
    if not member.ok:
      inc j
      continue
    # Member body: lines until the next member-shaped line at the same
    # indent or a dedent out of the section. Comment lines are skipped so a
    # doc edit is not a signature diff.
    var k = j + 1
    var body = @[memberLine]
    while k < lines.len:
      let nxt = lines[k]
      if nxt.pyStrip.len == 0:
        inc k
        continue
      let indent = indentOf(nxt)
      if indent <= sectionIndent: break
      if indent <= member.indent and matchMember(nxt).ok: break
      if not nxt.pyLstrip.startsWith("#"): body.add nxt
      inc k
    if member.exported:
      if section == "type":
        surface.types[member.name] = makeTypeEntry(normalize(memberLine),
          normalize(body.join("\n")), lines, j, member.indent)
      else:
        surface.values[member.name] = normalize(body.join("\n"))
    j = k
  j

proc parseModule*(text: string): Surface =
  let (lines, offsets) = splitLinesOffsets(text)
  var i = 0
  while i < lines.len:
    let line = lines[i]
    let routine = matchRoutine(line)
    if routine.len > 0:
      let header = normalize(scanRoutineHeader(text, offsets[i]))
      result.routines.mgetOrPut(routine, initHashSet[string]()).incl header
    else:
      let inline = matchInlineValue(line)
      if inline.len > 0:
        var body = @[line]
        var j = i + 1
        while j < lines.len and (lines[j].pyStrip.len == 0 or lines[j][0] in {' ', '\t'}):
          body.add lines[j]
          inc j
        result.values[inline] = normalize(body.join("\n"))
        i = j
        continue
      let section = matchSection(line)
      if section.ok:
        i = result.parseSection(lines, i, section.kw, section.indent)
        continue
    inc i
  let cleanLines = result.parseImports(text)
  # Fail closed on export shapes the parser did not classify: an export
  # marker whose name is nowhere in the recorded surface means a declaration
  # form this parser does not know (e.g. a const guarded by a `when` block),
  # and it must not enter the surface silently.
  let known = result.knownNames
  for line in cleanLines:
    let name = matchExportShape(line)
    if name.len > 0 and name notin known: result.unknown.add name

proc extract(repo, gitRef, dest: string): Modules =
  let tarPath = dest / "src.tar"
  let git = execCmdEx(quoteShellCommand(["git", "-C", repo, "archive",
    "--output=" & tarPath, gitRef, "src"]))
  if git.exitCode != 0:
    stderr.write git.output
    quit(1)
  let tar = execCmdEx(quoteShellCommand(["tar", "-x", "-f", tarPath, "-C", dest]))
  if tar.exitCode != 0:
    stderr.write tar.output
    quit(1)
  removeFile(tarPath)
  var found: seq[seq[string]]
  for path in walkDirRec(dest, yieldFilter = {pcFile, pcLinkToFile}):
    if path.endsWith(".nim"): found.add relativePath(path, dest).split(DirSep)
  found.sort(cmpParts)
  for parts in found:
    # read_text(errors="ignore") with universal newlines.
    let text = pyReadText(dest / parts.join($DirSep)).replace("\r\n", "\n").replace('\r', '\n')
    result[parts.join("/")] = parseModule(text)

# Diffing --------------------------------------------------------------------

proc stripDefaults*(sig: string): string =
  ## Drop default-value expressions from a normalized signature.
  ##
  ## A default-value change is non-breaking under the compatibility policy
  ## (every caller compiles unchanged), so two signatures equal after this
  ## strip differ only in defaults. Depth-aware: a default expression may
  ## itself contain commas and parens (`max(countProcessors(), 1)`).
  var outp: string
  var depth = 0
  var i = 0
  while i < sig.len:
    let ch = sig[i]
    if ch == '"':
      let stop = skipString(sig, i)
      outp.add sig[i ..< stop]
      i = stop
      continue
    if ch == '\'':
      let stop = trySkipChar(sig, i)
      if stop >= 0:
        outp.add sig[i ..< stop]
        i = stop
        continue
    if ch in {'(', '[', '{'}:
      inc depth
    elif ch in {')', ']', '}'}:
      dec depth
    elif ch == '=' and depth >= 1 and (i + 1 >= sig.len or sig[i + 1] != '=') and
        i > 0 and sig[i - 1] notin {'<', '>', '!', '='}:
      var inner = depth
      inc i
      while i < sig.len:
        let nxt = sig[i]
        if nxt == '"':
          i = skipString(sig, i)
          continue
        if nxt == '\'':
          let stop = trySkipChar(sig, i)
          if stop >= 0:
            i = stop
            continue
        if nxt in {'(', '[', '{'}:
          inc inner
        elif nxt in {')', ']', '}'}:
          if inner == depth: break
          dec inner
        elif nxt == ',' and inner == depth:
          break
        inc i
      continue
    outp.add ch
    inc i
  let collapsed = collapseWs(outp)
  var cleaned: string
  for k, c in collapsed:
    if c == ' ' and k + 1 < collapsed.len and collapsed[k + 1] in {',', ')'}: continue
    cleaned.add c
  cleaned.pyStrip

proc deprecationKind(oldSig, newSig: string): string =
  let oldDep = hasDeprecatedPragma(oldSig)
  let newDep = hasDeprecatedPragma(newSig)
  if newDep and not oldDep: return "deprecation announced"
  if oldDep and not newDep: return "deprecation lifted"
  "deprecation changed"

proc sortedItems(s: HashSet[string]): seq[string] =
  for k in s: result.add k
  result.sort

proc keySet[T](t: Table[string, T]): HashSet[string] =
  for k in t.keys: result.incl k

proc diffRoutineSym(d: var ModuleDiff, name, sym: string, oldSigs, newSigs: HashSet[string]) =
  let gone = sortedItems(oldSigs - newSigs)
  var depPool: OrderedTable[string, seq[string]]
  for sig in sortedItems(newSigs - oldSigs):
    depPool.mgetOrPut(stripDeprecated(sig), @[]).add sig
  var remainingGone: seq[string]
  for sig in gone:
    let key = stripDeprecated(sig)
    if depPool.getOrDefault(key).len > 0:
      let newSig = depPool[key][0]
      depPool[key].delete(0)
      d.deprecations.add name & ": " & deprecationKind(sig, newSig) & " " & sym &
        "\n    OLD " & sig & "\n    NEW " & newSig
    else:
      remainingGone.add sig
  var skeletons: OrderedTable[string, seq[string]]
  for sigs in depPool.values:
    for sig in sigs: skeletons.mgetOrPut(stripDefaults(sig), @[]).add sig
  for sig in remainingGone:
    let key = stripDefaults(sig)
    if skeletons.getOrDefault(key).len > 0:
      let newSig = skeletons[key][0]
      skeletons[key].delete(0)
      d.defaultChanges.add name & ": default changed " & sym &
        "\n    OLD " & sig & "\n    NEW " & newSig
    else:
      let note = (if "deprecated" in sig: DeprecationNote else: "")
      d.failures.add name & ": signature changed " & sym & note & "\n    OLD " & sig
  for sigs in skeletons.values:
    for sig in sigs: d.additions.add name & ": added overload " & sym & ": " & sig.head(120)

proc oldNew(name, label, sym, o, n: string, width: int): string =
  name & ": " & label & " " & sym & "\n    OLD " & o.head(width) & "\n    NEW " & n.head(width)

proc diffTypeSym(d: var ModuleDiff, name, sym: string, o, n: TypeEntry) =
  if o.kind != n.kind:
    d.failures.add oldNew(name, "type changed", sym, o.sig, n.sig, 160)
    return
  if o.sig != n.sig:
    if stripDeprecated(o.sig) == stripDeprecated(n.sig):
      d.deprecations.add oldNew(name, deprecationKind(o.sig, n.sig), sym, o.sig, n.sig, 160)
    else:
      d.failures.add oldNew(name, "type changed", sym, o.sig, n.sig, 160)
      return
  if not o.hasMembers or not n.hasMembers: return
  let oldKeys = o.members.keySet
  let newKeys = n.members.keySet
  for field in sortedItems(oldKeys - newKeys): d.failures.add name & ": removed " & sym & "." & field
  for field in sortedItems(newKeys - oldKeys): d.additions.add name & ": added " & sym & "." & field
  for field in sortedItems(oldKeys * newKeys):
    let oldT = o.members[field]
    let newT = n.members[field]
    if oldT == newT: continue
    # A field default (`a*: int = 2`) is a default-value change, not a
    # retype: wrapping in parens lets stripDefaults drop the `= ...`.
    if stripDefaults("(" & oldT & ")") == stripDefaults("(" & newT & ")"):
      d.defaultChanges.add oldNew(name, "default changed", sym & "." & field, oldT, newT, 120)
    else:
      d.failures.add oldNew(name, "field retyped", sym & "." & field, oldT, newT, 120)

type SymKind = enum skRoutines, skValues, skTypes

proc hasSym(s: Surface, kind: SymKind, sym: string): bool =
  case kind
  of skRoutines: sym in s.routines
  of skValues: sym in s.values
  of skTypes: sym in s.types

proc resolveReexported*(moduleName, sym: string, kind: SymKind, newModules: Modules): string =
  ## If `newModules[moduleName]` re-exports `sym` from another local module in
  ## `newModules`, that target module path; otherwise "".
  if newModules.len == 0 or moduleName notin newModules: return ""
  let surface = newModules[moduleName]
  var stemToMod: Table[string, string]
  for modPath in newModules.keys:
    stemToMod[modPath.splitFile.name] = modPath
  proc found(target: string): bool =
    target.len > 0 and target != moduleName and newModules[target].hasSym(kind, sym)
  for e in surface.exports:
    if e.hasMod:
      if e.sym == sym and e.modStem in stemToMod and found(stemToMod[e.modStem]):
        return stemToMod[e.modStem]
    else:
      if e.sym in stemToMod and e.sym in surface.imports and found(stemToMod[e.sym]):
        return stemToMod[e.sym]
      if e.sym == sym:
        for imp in sortedItems(surface.imports):
          if found(stemToMod.getOrDefault(imp)): return stemToMod[imp]
  ""

proc isVersionValue(v: string): bool =
  ## VERSION_VALUE.fullmatch: `const qummyversion\* = "[^"\n]*"`.
  v.startsWith(VersionPrefix) and v.len > VersionPrefix.len and v[^1] == '"' and
    '"' notin v[VersionPrefix.len ..< v.len - 1] and '\n' notin v

proc diffModule*(name: string, oldS, newS: Surface,
                 newModules: Modules = initOrderedTable[string, Surface]()): ModuleDiff =
  var d: ModuleDiff
  for sym in sortedItems(oldS.routines.keySet - newS.routines.keySet):
    let target = resolveReexported(name, sym, skRoutines, newModules)
    if target.len > 0:
      let before = d.failures.len
      d.diffRoutineSym(name, sym, oldS.routines[sym], newModules[target].routines[sym])
      if d.failures.len == before:
        d.relocated.add name & ": relocated routine " & sym & " -> " & target & " (re-exported)"
    else:
      var note = ""
      for s in oldS.routines[sym]:
        if "deprecated" in s: note = DeprecationNote
      d.failures.add name & ": removed routine " & sym & note
  for sym in sortedItems(newS.routines.keySet - oldS.routines.keySet):
    d.additions.add name & ": added routine " & sym
  for sym in sortedItems(oldS.routines.keySet * newS.routines.keySet):
    d.diffRoutineSym(name, sym, oldS.routines[sym], newS.routines[sym])

  for sym in sortedItems(oldS.values.keySet - newS.values.keySet):
    let target = resolveReexported(name, sym, skValues, newModules)
    if target.len > 0:
      let oldVal = oldS.values[sym]
      let newVal = newModules[target].values[sym]
      let moved = name & ": relocated " & sym & " -> " & target & " (re-exported)"
      if oldVal == newVal:
        d.relocated.add moved
      elif stripDeprecated(oldVal) == stripDeprecated(newVal):
        d.deprecations.add oldNew(name, deprecationKind(oldVal, newVal), sym, oldVal, newVal, 160)
        d.relocated.add moved
      else:
        d.failures.add oldNew(name, "value changed", sym, oldVal, newVal, 160)
    else:
      let note = (if "deprecated" in oldS.values[sym]: DeprecationNote else: "")
      d.failures.add name & ": removed " & sym & note
  for sym in sortedItems(newS.values.keySet - oldS.values.keySet):
    d.additions.add name & ": added " & sym
  for sym in sortedItems(oldS.values.keySet * newS.values.keySet):
    let o = oldS.values[sym]
    let n = newS.values[sym]
    if o == n: continue
    if stripDeprecated(o) == stripDeprecated(n):
      d.deprecations.add oldNew(name, deprecationKind(o, n), sym, o, n, 160)
      continue
    if name == VersionModule and sym.replace("_", "").toLowerAscii == "qummyversion" and
        o.isVersionValue and n.isVersionValue:
      d.additions.add name & ": version constant bumped " & sym & " (" & o & " -> " & n & ")"
      continue
    d.failures.add oldNew(name, "value changed", sym, o, n, 160)

  for sym in sortedItems(oldS.types.keySet - newS.types.keySet):
    let target = resolveReexported(name, sym, skTypes, newModules)
    if target.len > 0:
      let before = d.failures.len
      d.diffTypeSym(name, sym, oldS.types[sym], newModules[target].types[sym])
      if d.failures.len == before:
        d.relocated.add name & ": relocated type " & sym & " -> " & target & " (re-exported)"
    else:
      let note = (if "deprecated" in oldS.types[sym].sig: DeprecationNote else: "")
      d.failures.add name & ": removed type " & sym & note
  for sym in sortedItems(newS.types.keySet - oldS.types.keySet):
    d.additions.add name & ": added type " & sym
  for sym in sortedItems(oldS.types.keySet * newS.types.keySet):
    d.diffTypeSym(name, sym, oldS.types[sym], newS.types[sym])
  d

proc applyWaivers*(failures: seq[string], baselineRef: string,
                   waivers: JsonNode): tuple[remaining, waived: seq[string]] =
  ## Split `failures` into (unwaived, waived) by exact line match for `baselineRef`.
  let entry = (if waivers != nil and waivers.kind == JObject: waivers.getOrDefault(baselineRef) else: nil)
  if entry == nil or entry.kind != JObject or entry.len == 0:
    return (failures, @[])
  var allowed: HashSet[string]
  for item in entry.getOrDefault("allow").getElems: allowed.incl item.getStr
  for item in failures:
    if item in allowed: result.waived.add item
    else: result.remaining.add item

# CLI ------------------------------------------------------------------------

const
  Prog = "api_surface_gate.nim"
  Usage = "usage: " & Prog & " [-h] [--repo REPO] [--waivers WAIVERS] [--no-waivers]\n" &
    repeat(' ', 7 + Prog.len) & " [--self-test]\n" & repeat(' ', 7 + Prog.len) & " [old] [new]\n"

proc usageError(msg: string) {.noreturn.} =
  stderr.write Usage & Prog & ": error: " & msg & "\n"
  quit(2)

proc selfTest(): int =
  ## Run the companion unittest suite in tests/test_api_surface_gate.nim.
  let suite = TestsDir / "test_api_surface_gate.nim"
  if not fileExists(suite):
    stderr.write "self-test FAIL: no tests found in test_api_surface_gate.nim\n"
    return 1
  let code = execCmd(quoteShellCommand([getCurrentCompilerExe(), "r", "--hints:off", suite]))
  if code == 0: 0 else: 1

proc main(): int =
  var positional: seq[string]
  var repo = TestsDir.parentDir
  var waiversPath = TestsDir / "api_surface_waivers.json"
  var noWaivers, runSelfTest = false
  let args = commandLineParams()
  var i = 0
  while i < args.len:
    let arg = args[i]
    if arg in ["-h", "--help"]:
      stdout.write Usage & "\nExport-surface gate: diff the public API of two refs, full declarations.\n"
      quit(0)
    if arg.startsWith("--") and arg.len > 2:
      let eq = arg.find('=')
      let key = (if eq > 0: arg[0 ..< eq] else: arg)
      var hits: seq[string]
      for opt in ["--repo", "--waivers", "--no-waivers", "--self-test", "--help"]:
        if opt == key:
          hits = @[opt]
          break
        if opt.startsWith(key): hits.add opt
      if hits.len != 1:
        if hits.len == 0: usageError("unrecognized arguments: " & arg)
        usageError("ambiguous option: " & key & " could match " & hits.join(", "))
      case hits[0]
      of "--help":
        stdout.write Usage
        quit(0)
      of "--no-waivers": noWaivers = true
      of "--self-test": runSelfTest = true
      else:
        var value: string
        if eq > 0: value = arg[eq + 1 .. ^1]
        elif i + 1 < args.len:
          inc i
          value = args[i]
        else: usageError("argument " & hits[0] & ": expected one argument")
        if hits[0] == "--repo": repo = value else: waiversPath = value
    else:
      positional.add arg
    inc i
  if positional.len > 2: usageError("unrecognized arguments: " & positional[2 .. ^1].join(" "))
  if runSelfTest: return selfTest()
  if positional.len < 2 or positional[0].len == 0 or positional[1].len == 0:
    usageError("old and new refs are required unless --self-test is given")
  let (oldRef, newRef) = (positional[0], positional[1])

  var waivers = newJObject()
  if not noWaivers and waiversPath.len > 0 and fileExists(waiversPath):
    waivers = parseFile(waiversPath)

  let tmp = createTempDir("api_surface_", "")
  createDir(tmp / "old")
  createDir(tmp / "new")
  let allOld = extract(repo, oldRef, tmp / "old")
  let allNew = extract(repo, newRef, tmp / "new")
  removeDir(tmp)
  let public = publicModules()
  var oldMods, newMods: Modules
  var unlisted: seq[string]
  for p, s in allOld:
    if not p.startsWith(PrivatePrefix): oldMods[p] = s
  for p, s in allNew:
    if p in public: newMods[p] = s
    elif not p.startsWith(PrivatePrefix): unlisted.add p
  unlisted.sort

  var failures, additions, defaultChanges, deprecations, relocated: seq[string]
  var names: HashSet[string]
  for p in oldMods.keys: names.incl p
  for p in newMods.keys: names.incl p
  for module in sortedItems(names):
    if module notin newMods:
      failures.add module & ": module removed"
    elif module notin oldMods:
      additions.add module & ": added module (" & $newMods[module].total & " exported symbols)"
    else:
      let d = diffModule(module, oldMods[module], newMods[module], allNew)
      failures.add d.failures
      additions.add d.additions
      defaultChanges.add d.defaultChanges
      deprecations.add d.deprecations
      relocated.add d.relocated

  var waived: seq[string]
  (failures, waived) = applyWaivers(failures, oldRef, waivers)
  for module in unlisted:
    failures.add module & ": not in PUBLIC_MODULES; list it or move it under " & PrivatePrefix

  # Unparsed export shapes are never waivable (fail-closed).
  for (side, modules) in [("baseline", oldMods), ("candidate", newMods)]:
    var keys: seq[string]
    for k in modules.keys: keys.add k
    for module in keys.sorted:
      for sym in modules[module].unknown:
        failures.add module & ": unparsed export shape " & sym & " (" & side &
          "); the parser does not know this declaration form. Update the gate before merging"

  var oldTotal, newTotal = 0
  for s in oldMods.values: oldTotal += s.total
  for s in newMods.values: newTotal += s.total
  echo oldRef, ": ", oldTotal, " exported symbols in ", oldMods.len, " modules"
  echo newRef, ": ", newTotal, " exported symbols in ", newMods.len, " modules"
  for (label, items) in [("added", additions), ("relocated", relocated),
      ("default-changed", defaultChanges), ("deprecated", deprecations)]:
    echo label, " (", items.len, "):"
    for line in items: echo "  ", line
  if waived.len > 0:
    echo "waived (", waived.len, " for baseline ", oldRef, "):"
    for line in waived: echo "  ", line
  if failures.len > 0:
    stdout.flushFile
    stderr.writeLine "breaking (" & $failures.len & "):"
    for line in failures: stderr.writeLine "  " & line
    return 1
  echo "breaking (0): OK"
  0

when isMainModule:
  quit(main())
