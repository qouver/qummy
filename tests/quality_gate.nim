## Deterministic quality gate for Qummy `src/` modules.
##
## Enforces SonarQube "Clean as You Code" rules with the Nim stdlib only:
##   QG-FILE-LENGTH  : Post-A4 baseline line ceilings and strict <= 600 limit on new modules.
##   QG-DUPLICATION  : < 3.0% duplicated normalized lines across >= 10-line sliding windows.
##   QG-TODO         : Zero TODO / FIXME / XXX markers in src/.
##   QG-BARE-DISCARD : Zero bare `discard` without inline `#` justification in new modules.
##   QG-COMPLEXITY   : Per-proc cyclomatic <= 25, cognitive <= 15, nesting <= 4;
##                     procs frozen in tests/complexity_baseline.txt may not
##                     exceed their recorded values (ratchet, D14).
##
## Failure lines follow:
##   rule_id | file:line | actual vs limit | new vs baseline
##
## Run: `nim r --hints:off tests/quality_gate.nim [--root <dir>] [--write-baseline]`.
## Text handling follows Python str semantics (code points, `splitlines`,
## `isspace`) so results match the former tests/quality_gate.py exactly.

import std/[algorithm, os, sequtils, sets, strutils, tables, unicode]

const
  NewModuleMaxLines* = 600
  DuplicationWindowLines* = 10
  DuplicationMaxPct* = 3.0
  CyclomaticLimit* = 25
  CognitiveLimit* = 15
  NestingLimit* = 4
  ComplexityBaselinePath* = "tests/complexity_baseline.txt"

# Legacy modules retain "baseline" scope (exempt from QG-BARE-DISCARD).
# Sub-600 legacy modules are capped at NewModuleMaxLines; the seven larger
# legacy modules keep ceilings equal to their size at 0.14.0 (CX-012: no
# growth; trade a line in the same file). Every other module is "new" and
# capped at NewModuleMaxLines. Never raise a ceiling to fit a change.
const BaselineFileLimits* = {
  "src/qummy.nim": NewModuleMaxLines,
  "src/qummy/private/reactor.nim": 1239,
  "src/qummy/private/common.nim": NewModuleMaxLines,
  "src/qummy/private/compression.nim": NewModuleMaxLines,
  "src/qummy/fileloggers.nim": NewModuleMaxLines,
  "src/qummy/private/http_conn.nim": 761,
  "src/qummy/private/http_parse.nim": NewModuleMaxLines,
  "src/qummy/private/internal.nim": NewModuleMaxLines,
  "src/qummy/multipart.nim": 749,
  "src/qummy/private/response_io.nim": 925,
  "src/qummy/routers.nim": 745,
  "src/qummy/private/server_types.nim": 897,
  "src/qummy/private/workers.nim": 832,
  "src/qummy/private/ws_conn.nim": NewModuleMaxLines,
  "src/qummy/private/ws_frames.nim": NewModuleMaxLines,
}.toTable

type
  Violation* = object
    ruleId*, location*, actualVsLimit*, scope*: string

  ParsedLine* = object
    lineno*: int
    raw*, code*, maskedCode*, inlineComment*: string
    startedInMultilineStr*: bool

  ProcMetrics* = object
    file*, name*, key*: string ## key: "<file> <name>[#n]", n = overload ordinal
    line*, lines*, cyclo*, cognitive*, nesting*: int

  GateReport* = object
    filesChecked*, totalCodeLines*, duplicatedLines*: int
    duplicationPct*: float
    violations*: seq[Violation]
    procs*: seq[ProcMetrics]
    procsFrozen*: int

  CliResult* = object
    code*: int
    stdout*, stderr*: string

proc format*(v: Violation): string =
  v.ruleId & " | " & v.location & " | " & v.actualVsLimit & " | " & v.scope

proc passed*(r: GateReport): bool = r.violations.len == 0

proc classifyFile*(relPath: string): tuple[scope: string, maxLines: int] =
  ## Returns (scope, max_lines) where scope is "baseline" or "new".
  if relPath in BaselineFileLimits:
    ("baseline", BaselineFileLimits[relPath])
  else:
    ("new", NewModuleMaxLines)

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

proc collapseSpaces(s: string): string =
  ## Python `re.sub(r"\s+", " ", s)`.
  var inSpace = false
  for r in s.runes:
    if r.pyIsSpace:
      if not inSpace: result.add ' '
      inSpace = true
    else:
      result.add r
      inSpace = false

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

proc isCh(s: seq[Rune], i: int, ch: char): bool =
  i >= 0 and i < s.len and int(s[i]) == ord(ch)

proc startsAt(s: seq[Rune], i: int, pat: string): bool =
  if i < 0 or i + pat.len > s.len: return false
  for k, ch in pat:
    if int(s[i + k]) != ord(ch): return false
  true

proc isIdentRune(r: Rune): bool = int(r) < 128 and char(int(r)) in IdentChars

proc slice(s: seq[Rune], a, b: int): string =
  for k in a ..< min(b, s.len): result.add s[k]

# Discovery ----------------------------------------------------------------

proc cmpParts*(a, b: seq[string]): int =
  ## Python Path ordering: element-wise comparison of path parts.
  for k in 0 ..< min(a.len, b.len):
    let c = cmp(a[k], b[k])
    if c != 0: return c
  cmp(a.len, b.len)

proc discoverSourceFiles*(root: string): seq[tuple[rel, abs: string]] =
  ## Sorted (posix_rel_path, abs_path) pairs for src/qummy.nim and src/qummy/**/*.nim.
  let entry = root / "src" / "qummy.nim"
  if fileExists(entry):
    result.add ("src/qummy.nim", entry)
  let pkgDir = root / "src" / "qummy"
  if dirExists(pkgDir):
    var found: seq[seq[string]]
    for path in walkDirRec(pkgDir, yieldFilter = {pcFile, pcLinkToFile}):
      if path.endsWith(".nim") and fileExists(path):
        found.add relativePath(path, pkgDir).split(DirSep)
    found.sort(cmpParts)
    for parts in found:
      result.add ("src/qummy/" & parts.join("/"), pkgDir / parts.join($DirSep))

# Lexer ----------------------------------------------------------------------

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

# Rules ----------------------------------------------------------------------

proc findTodoMarker(text: string): string =
  ## First `\b(TODO|FIXME|XXX)\b` match, or "".
  let rs = text.toRunes
  for i in 0 ..< rs.len:
    if i > 0 and rs[i - 1].pyIsWord: continue
    for marker in ["TODO", "FIXME", "XXX"]:
      if rs.startsAt(i, marker):
        let after = i + marker.len
        if after >= rs.len or not rs[after].pyIsWord:
          return marker
  ""

proc hasDiscardStmt(code: string): bool =
  ## `(?:^|[:;])\s*discard(?:\s|$)`
  let rs = code.toRunes
  for start in 0 .. rs.len:
    if start > 0 and not (rs.isCh(start - 1, ':') or rs.isCh(start - 1, ';')):
      continue
    var j = start
    while j < rs.len and rs[j].pyIsSpace: inc j
    if rs.startsAt(j, "discard"):
      let after = j + "discard".len
      if after >= rs.len or rs[after].pyIsSpace:
        return true
  false

proc checkFileLength(relPath: string, lineCount: int): seq[Violation] =
  let (scope, limit) = classifyFile(relPath)
  if lineCount > limit:
    result.add Violation(ruleId: "QG-FILE-LENGTH",
      location: relPath & ":" & $lineCount,
      actualVsLimit: $lineCount & " lines vs <= " & $limit, scope: scope)

proc checkTodoMarkers(relPath: string, lines: seq[ParsedLine]): seq[Violation] =
  let scope = classifyFile(relPath).scope
  for pl in lines:
    let marker = findTodoMarker(pl.inlineComment)
    if marker.len > 0:
      result.add Violation(ruleId: "QG-TODO", location: relPath & ":" & $pl.lineno,
        actualVsLimit: "found " & marker & " vs 0 allowed", scope: scope)

proc checkBareDiscard(relPath: string, lines: seq[ParsedLine]): seq[Violation] =
  let scope = classifyFile(relPath).scope
  if scope != "new": return
  for pl in lines:
    if pl.startedInMultilineStr: continue
    let code = pyStrip(pl.maskedCode)
    if code.len == 0: continue
    if hasDiscardStmt(code) and pyStrip(pl.inlineComment).len == 0:
      result.add Violation(ruleId: "QG-BARE-DISCARD",
        location: relPath & ":" & $pl.lineno,
        actualVsLimit: "bare discard without # justification vs 0 allowed",
        scope: scope)

proc pct(x: float, digits: int): string = formatFloat(x, ffDecimal, digits)

proc checkDuplication(files: seq[(string, seq[ParsedLine])]):
    tuple[total, duplicated: int, ratio: float, violations: seq[Violation]] =
  var normByFile: Table[string, seq[(int, string)]]
  var windows: Table[seq[string], seq[(string, int)]]
  for (relPath, lines) in files:
    var norm: seq[(int, string)]
    for pl in lines:
      let normalized = collapseSpaces(pyStrip(pl.code))
      if normalized.len > 0: norm.add (pl.lineno, normalized)
    normByFile[relPath] = norm
    result.total += norm.len
    if norm.len >= DuplicationWindowLines:
      for startIdx in 0 .. norm.len - DuplicationWindowLines:
        var key: seq[string]
        for k in startIdx ..< startIdx + DuplicationWindowLines: key.add norm[k][1]
        windows.mgetOrPut(key, @[]).add (relPath, startIdx)

  var dupIdx: Table[string, HashSet[int]]
  for locs in windows.values:
    if locs.len >= 2:
      for (relPath, startIdx) in locs:
        for idx in startIdx ..< startIdx + DuplicationWindowLines:
          dupIdx.mgetOrPut(relPath, initHashSet[int]()).incl idx

  for idxs in dupIdx.values: result.duplicated += idxs.len
  result.ratio = (if result.total > 0: result.duplicated / result.total * 100.0 else: 0.0)
  if result.ratio < DuplicationMaxPct: return

  var paths = toSeq(dupIdx.keys)
  paths.sort()
  for relPath in paths:
    var idxs = toSeq(dupIdx[relPath].items)
    if idxs.len == 0: continue
    idxs.sort()
    let scope = classifyFile(relPath).scope
    let norm = normByFile[relPath]
    # Merge contiguous duplicated normalized-line indices into spans.
    var spans: seq[(int, int)]
    var spanStart = idxs[0]
    var prev = idxs[0]
    for idx in idxs[1 .. ^1]:
      if idx == prev + 1:
        prev = idx
      else:
        spans.add (spanStart, prev)
        spanStart = idx
        prev = idx
    spans.add (spanStart, prev)
    for (s, e) in spans:
      let startLine = norm[s][0]
      let endLine = norm[e][0]
      result.violations.add Violation(ruleId: "QG-DUPLICATION",
        location: relPath & ":" & $startLine,
        actualVsLimit: pct(result.ratio, 2) & "% (" & $result.duplicated & "/" &
          $result.total & " lines; " & $(e - s + 1) & "-line block L" &
          $startLine & "-L" & $endLine & ") vs < " & pct(DuplicationMaxPct, 1) & "%",
        scope: scope)

# Complexity -----------------------------------------------------------------
# Port of the audit's cxscan (docs/internal/2026-12-11-audit/sector-CX.md):
# heuristic and indentation-based, not a Nim parser. Keep the numbers stable;
# the frozen baseline depends on them.

const
  defKeywords = ["proc", "func", "method", "iterator", "template", "macro", "converter"]
  nestKeywords = ["if", "when", "case", "for", "while", "try"]

proc cxStripLine(s: string): string =
  ## Drops string/char literals and trailing comments.
  var i = 0
  while i < s.len:
    let c = s[i]
    if c == '#': break
    if c == '"':
      if i + 2 < s.len and s[i + 1] == '"' and s[i + 2] == '"':
        let j = s.find("\"\"\"", i + 3)
        i = (if j < 0: s.len else: j + 3)
        result.add "\"\""
        continue
      inc i
      while i < s.len and s[i] != '"':
        if s[i] == '\\': inc i
        inc i
      inc i
      result.add "\"\""
      continue
    if c == '\'' and i + 2 < s.len and (s[i + 2] == '\'' or s[i + 1] == '\\'):
      let j = s.find('\'', i + 2)
      i = (if j < 0: s.len else: j + 1)
      result.add "' '"
      continue
    result.add c
    inc i

proc indentOf(s: string): int =
  while result < s.len and s[result] == ' ': inc result

proc cxWords(s: string): seq[string] =
  ## All `[A-Za-z_][A-Za-z0-9_]*` matches, left to right.
  var i = 0
  while i < s.len:
    if s[i] in {'A'..'Z', 'a'..'z', '_'}:
      var j = i + 1
      while j < s.len and s[j] in IdentChars: inc j
      result.add s[i ..< j]
      i = j
    else:
      inc i

proc defName(t: string): string =
  ## Returns the routine name if the stripped line starts a definition.
  let ws = t.strip.cxWords
  if ws.len >= 2 and ws[0] in defKeywords:
    let rest = t.strip[ws[0].len .. ^1].strip
    if rest.len > 0 and (rest[0].isAlphaAscii or rest[0] in {'`', '_'}):
      return ws[1]
  ""

proc analyzeProc(file: string, src: seq[string], body: seq[int], name: string,
                 defLine: int): ProcMetrics =
  result = ProcMetrics(file: file, name: name, line: defLine + 1, cyclo: 1)
  result.lines = (if body.len > 0: body[^1] - defLine + 1 else: 1)
  var stack: seq[int] # indents of enclosing control structures
  var lastBool = ""   # Sonar: a run of the same boolean operator counts once
  for k, ln in body:
    let t = src[ln]
    if t.strip.len == 0: continue
    let ind = t.indentOf
    while stack.len > 0 and stack[^1] >= ind: discard stack.pop # drop closed scopes
    let ws = t.cxWords
    let first = (if ws.len > 0: ws[0] else: "")
    if first in defKeywords and defName(t) != "": break # nested routine: stop
    for idx, w in ws:
      if w in ["if", "when", "for", "while", "try", "case", "elif", "return",
               "let", "var", "result"]:
        lastBool = ""
      case w
      of "if", "when", "for", "while", "try", "case":
        if w != "case": inc result.cyclo
        result.cognitive += 1 + stack.len
      of "elif":
        inc result.cyclo
        inc result.cognitive
      of "else":
        inc result.cognitive
      of "of":
        if idx == 0: inc result.cyclo
      of "except":
        inc result.cyclo
        inc result.cognitive
      of "and", "or":
        inc result.cyclo
        if w != lastBool: inc result.cognitive
        lastBool = w
      of "return":
        if k < body.len - 1: inc result.cyclo
      else: discard # not a complexity keyword
    if first in nestKeywords:
      stack.add ind
      result.nesting = max(result.nesting, stack.len)

proc scanComplexity*(relPath, text: string): seq[ProcMetrics] =
  ## Per-routine metrics for one file, in source order.
  var raw = text.splitLines
  if raw.len > 0 and raw[^1].len == 0: raw.setLen(raw.len - 1)
  var src = newSeq[string](raw.len)
  var inBlockComment = 0
  for i, l in raw:
    if l.strip.startsWith("#["): inc inBlockComment
    if inBlockComment > 0:
      if l.contains("]#"): dec inBlockComment
      continue
    src[i] = cxStripLine(l)
  # Crude triple-quoted multi-line string removal.
  var inTriple = false
  for i, l in raw:
    if inTriple: src[i] = ""
    if l.count("\"\"\"") mod 2 == 1: inTriple = not inTriple
  var seen: CountTable[string]
  var i = 0
  while i < src.len:
    let name = defName(src[i])
    if name == "":
      inc i
      continue
    let di = src[i].indentOf
    # The signature ends on a line ending with '=' (may span lines).
    var j = i
    while j < src.len and not src[j].strip(leading = false).endsWith("=") and
        (j == i or src[j].indentOf > di):
      inc j
    if j >= src.len or not src[j].strip(leading = false).endsWith("="):
      inc i
      continue
    var body: seq[int]
    var k = j + 1
    while k < src.len:
      if src[k].strip.len == 0:
        inc k
        continue
      if src[k].indentOf <= di: break
      body.add k
      inc k
    var m = analyzeProc(relPath, src, body, name, i)
    seen.inc name
    m.key = relPath & " " & name & (if seen[name] > 1: "#" & $seen[name] else: "")
    result.add m
    i = j + 1 # descend: nested routines are scanned separately

proc overLimit*(m: ProcMetrics): bool =
  m.cyclo > CyclomaticLimit or m.cognitive > CognitiveLimit or m.nesting > NestingLimit

proc loadBaseline*(path: string): Table[string, ProcMetrics] =
  ## Parses "<file> <name>[#n] <cyclomatic> <cognitive> <nesting>" lines.
  if not fileExists(path): return
  for line in readFile(path).splitLines:
    let s = line.strip
    if s.len == 0 or s.startsWith("#"): continue
    let f = strutils.splitWhitespace(s)
    if f.len != 5: continue
    result[f[0] & " " & f[1]] = ProcMetrics(file: f[0], key: f[0] & " " & f[1],
      cyclo: parseInt(f[2]), cognitive: parseInt(f[3]), nesting: parseInt(f[4]))

proc formatBaseline*(procs: seq[ProcMetrics]): string =
  result = "# Complexity ratchet (D14): procs over a limit when frozen, with their\n" &
    "# values. A listed proc may not exceed its values; every other proc must\n" &
    "# stay within cyclomatic " & $CyclomaticLimit & ", cognitive " &
    $CognitiveLimit & ", nesting " & $NestingLimit & ". Lower or delete rows,\n" &
    "# never raise them. Written by: nim r tests/quality_gate.nim --write-baseline\n" &
    "# file name cyclomatic cognitive nesting\n"
  for m in procs:
    if m.overLimit:
      result.add m.key & " " & $m.cyclo & " " & $m.cognitive & " " & $m.nesting & "\n"

proc checkComplexity(procs: seq[ProcMetrics],
                     baseline: Table[string, ProcMetrics]): seq[Violation] =
  for m in procs:
    let frozen = m.key in baseline
    let base = baseline.getOrDefault(m.key)
    for (metric, actual, limit, recorded) in [
        ("cyclomatic", m.cyclo, CyclomaticLimit, base.cyclo),
        ("cognitive", m.cognitive, CognitiveLimit, base.cognitive),
        ("nesting", m.nesting, NestingLimit, base.nesting)]:
      let allowed = (if frozen: max(limit, recorded) else: limit)
      if actual > allowed:
        result.add Violation(ruleId: "QG-COMPLEXITY",
          location: m.file & ":" & $m.line,
          actualVsLimit: m.name & " " & metric & " " & $actual & " vs <= " & $allowed &
            (if frozen: " (frozen)" else: ""),
          scope: (if frozen: "baseline" else: "new"))

proc runGate*(root: string): GateReport =
  ## Runs all deterministic quality-gate checks against `root`.
  let sources = discoverSourceFiles(root)
  if sources.len == 0:
    return GateReport(violations: @[Violation(ruleId: "QG-CONFIG",
      location: "src:1", actualVsLimit: "0 source files found vs >= 1",
      scope: "baseline")])
  var parsed: seq[(string, seq[ParsedLine])]
  for (relPath, absPath) in sources:
    let text = readFile(absPath)
    let lines = parseNimLines(text)
    parsed.add (relPath, lines)
    result.violations.add checkFileLength(relPath, lines.len)
    result.violations.add checkTodoMarkers(relPath, lines)
    result.violations.add checkBareDiscard(relPath, lines)
    result.procs.add scanComplexity(relPath, text)
  let dup = checkDuplication(parsed)
  result.violations.add dup.violations
  let baseline = loadBaseline(root / ComplexityBaselinePath)
  result.procsFrozen = baseline.len
  result.violations.add checkComplexity(result.procs, baseline)
  result.filesChecked = sources.len
  result.totalCodeLines = dup.total
  result.duplicatedLines = dup.duplicated
  result.duplicationPct = dup.ratio

# CLI ------------------------------------------------------------------------

const Usage = "usage: quality_gate [-h] [--root ROOT] [--write-baseline]\n"

proc runCli*(args: seq[string]): CliResult =
  ## Runs the gate for `args` and returns exit code and output text.
  var root = currentSourcePath().parentDir.parentDir
  var writeBaseline = false
  var i = 0
  while i < args.len:
    let a = args[i]
    if a in ["-h", "--help"]:
      return CliResult(code: 0, stdout: Usage &
        "\nQummy deterministic quality gate.\n\n" &
        "options:\n  --root ROOT       Repository root directory containing " &
        "src/qummy.nim and src/qummy/*.nim\n" &
        "  --write-baseline  Freeze today's over-limit procs into " &
        ComplexityBaselinePath & "\n")
    elif a == "--write-baseline":
      writeBaseline = true
    elif a == "--root" and i + 1 < args.len:
      root = args[i + 1]
      inc i
    elif a.startsWith("--root="):
      root = a["--root=".len .. ^1]
    else:
      return CliResult(code: 2, stderr: Usage &
        "quality_gate: error: unrecognized or incomplete argument: " & a & "\n")
    inc i

  let report = runGate(root)
  if writeBaseline:
    let text = formatBaseline(report.procs)
    createDir((root / ComplexityBaselinePath).parentDir)
    writeFile(root / ComplexityBaselinePath, text)
    return CliResult(stdout: "quality_gate: froze " &
      $report.procs.countIt(it.overLimit) & " procs in " & ComplexityBaselinePath & "\n")
  let complexityLine = "quality_gate complexity: " & $report.procs.len &
    " procs scanned, " & $report.procsFrozen & " frozen in " & ComplexityBaselinePath & "\n"
  if report.passed:
    result.stdout = complexityLine & "quality_gate PASS: " & $report.filesChecked & " files checked, " &
      $report.totalCodeLines & " code lines, " & pct(report.duplicationPct, 2) &
      "% duplication (" & $report.duplicatedLines & "/" & $report.totalCodeLines &
      "), 0 violations\n"
    return
  result.code = 1
  result.stderr = "rule_id | file:line | actual vs limit | new vs baseline\n"
  for v in report.violations: result.stderr.add v.format & "\n"
  result.stderr.add complexityLine
  result.stderr.add "quality_gate FAIL: " & $report.violations.len &
    " violation(s) across " & $report.filesChecked & " files (duplication " &
    pct(report.duplicationPct, 2) & "%)\n"

when isMainModule:
  let r = runCli(commandLineParams())
  stdout.write r.stdout
  stderr.write r.stderr
  quit r.code
