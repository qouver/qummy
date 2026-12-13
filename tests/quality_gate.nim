## Deterministic quality gate for Qummy `src/` modules.
##
## Enforces SonarQube "Clean as You Code" rules with the Nim stdlib only:
##   QG-FILE-LENGTH  : Post-A4 baseline line ceilings and strict <= 600 limit on new modules.
##   QG-DUPLICATION  : < 3.0% duplicated normalized lines across >= 10-line sliding windows.
##   QG-TODO         : Zero TODO / FIXME / XXX markers in src/.
##   QG-BARE-DISCARD : Zero bare `discard` without inline `#` justification in new modules.
##
## Failure lines follow:
##   rule_id | file:line | actual vs limit | new vs baseline
##
## Run: `nim r --hints:off tests/quality_gate.nim [--root <dir>]`.
## Text handling follows Python str semantics (code points, `splitlines`,
## `isspace`) so results match the former tests/quality_gate.py exactly.

import std/[algorithm, os, sequtils, sets, strutils, tables, unicode]

const
  NewModuleMaxLines* = 600
  DuplicationWindowLines* = 10
  DuplicationMaxPct* = 3.0

# Legacy modules retain "baseline" scope (exempt from QG-BARE-DISCARD).
# Sub-600 legacy modules are capped at NewModuleMaxLines; the seven larger
# legacy modules keep their locked ceilings. Every other module is "new" and
# capped at NewModuleMaxLines. Never raise a ceiling to fit a change.
const BaselineFileLimits* = {
  "src/qummy.nim": NewModuleMaxLines,
  "src/qummy/private/reactor.nim": 1240,
  "src/qummy/private/common.nim": NewModuleMaxLines,
  "src/qummy/private/compression.nim": NewModuleMaxLines,
  "src/qummy/fileloggers.nim": NewModuleMaxLines,
  "src/qummy/private/http_conn.nim": 900,
  "src/qummy/private/http_parse.nim": NewModuleMaxLines,
  "src/qummy/private/internal.nim": NewModuleMaxLines,
  "src/qummy/multipart.nim": 900,
  "src/qummy/private/response_io.nim": 925,
  "src/qummy/routers.nim": 900,
  "src/qummy/private/server_types.nim": 900,
  "src/qummy/private/workers.nim": 900,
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

  GateReport* = object
    filesChecked*, totalCodeLines*, duplicatedLines*: int
    duplicationPct*: float
    violations*: seq[Violation]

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

proc pyIsSpace(r: Rune): bool =
  ## Mirrors Python `str.isspace` (and `\s` in a str regex).
  let c = int(r)
  c in 9..13 or c in 0x1C..0x20 or c == 0x85 or c == 0xA0 or c == 0x1680 or
    c in 0x2000..0x200A or c == 0x2028 or c == 0x2029 or c == 0x202F or
    c == 0x205F or c == 0x3000

proc pyIsWord(r: Rune): bool =
  ## Mirrors `\w` in a Python str regex closely enough for comment text.
  let c = int(r)
  if c < 128:
    char(c) in IdentChars
  else:
    r.isAlpha

proc pyStrip(s: string): string =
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

proc cmpParts(a, b: seq[string]): int =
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

proc runGate*(root: string): GateReport =
  ## Runs all deterministic quality-gate checks against `root`.
  let sources = discoverSourceFiles(root)
  if sources.len == 0:
    return GateReport(violations: @[Violation(ruleId: "QG-CONFIG",
      location: "src:1", actualVsLimit: "0 source files found vs >= 1",
      scope: "baseline")])
  var parsed: seq[(string, seq[ParsedLine])]
  for (relPath, absPath) in sources:
    let lines = parseNimLines(readFile(absPath))
    parsed.add (relPath, lines)
    result.violations.add checkFileLength(relPath, lines.len)
    result.violations.add checkTodoMarkers(relPath, lines)
    result.violations.add checkBareDiscard(relPath, lines)
  let dup = checkDuplication(parsed)
  result.violations.add dup.violations
  result.filesChecked = sources.len
  result.totalCodeLines = dup.total
  result.duplicatedLines = dup.duplicated
  result.duplicationPct = dup.ratio

# CLI ------------------------------------------------------------------------

const Usage = "usage: quality_gate [-h] [--root ROOT]\n"

proc runCli*(args: seq[string]): CliResult =
  ## Runs the gate for `args` and returns exit code and output text.
  var root = currentSourcePath().parentDir.parentDir
  var i = 0
  while i < args.len:
    let a = args[i]
    if a in ["-h", "--help"]:
      return CliResult(code: 0, stdout: Usage &
        "\nQummy deterministic quality gate.\n\n" &
        "options:\n  --root ROOT  Repository root directory containing " &
        "src/qummy.nim and src/qummy/*.nim\n")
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
  if report.passed:
    result.stdout = "quality_gate PASS: " & $report.filesChecked & " files checked, " &
      $report.totalCodeLines & " code lines, " & pct(report.duplicationPct, 2) &
      "% duplication (" & $report.duplicatedLines & "/" & $report.totalCodeLines &
      "), 0 violations\n"
    return
  result.code = 1
  result.stderr = "rule_id | file:line | actual vs limit | new vs baseline\n"
  for v in report.violations: result.stderr.add v.format & "\n"
  result.stderr.add "quality_gate FAIL: " & $report.violations.len &
    " violation(s) across " & $report.filesChecked & " files (duplication " &
    pct(report.duplicationPct, 2) & "%)\n"

when isMainModule:
  let r = runCli(commandLineParams())
  stdout.write r.stdout
  stderr.write r.stderr
  quit r.code
