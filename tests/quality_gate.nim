## Deterministic quality gate for Qummy `src/` modules.
##
## Enforces SonarQube "Clean as You Code" rules with the Nim stdlib only:
##   QG-FILE-LENGTH  : Post-A4 baseline line ceilings and strict <= 600 limit on new modules.
##   QG-DUPLICATION  : < 3.0% duplicated normalized lines across >= 10-line sliding windows.
##   QG-TEST-DUPLICATION : Per-file duplicated lines in tests/ may not exceed
##                     tests/duplication_baseline.txt (ratchet).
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
from ./nim_lexer import ParsedLine, isCh, parseNimLines, pyIsSpace,
  pySplitLines, pyStrip, startsAt
export ParsedLine, parseNimLines, pyIsSpace, pySplitLines, pyStrip

const
  NewModuleMaxLines* = 600
  DuplicationWindowLines* = 10
  DuplicationMaxPct* = 3.0
  CyclomaticLimit* = 25
  CognitiveLimit* = 15
  NestingLimit* = 4
  ComplexityBaselinePath* = "tests/complexity_baseline.txt"
  DupBaselinePath* = "tests/duplication_baseline.txt"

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

  ProcMetrics* = object
    file*, name*, key*: string ## key: "<file> <name>[#n]", n = overload ordinal
    line*, lines*, cyclo*, cognitive*, nesting*: int

  GateReport* = object
    filesChecked*, totalCodeLines*, duplicatedLines*: int
    duplicationPct*: float
    violations*: seq[Violation]
    procs*: seq[ProcMetrics]
    procsFrozen*: int
    testDupCounts*: Table[string, int]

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

proc pyIsWord*(r: Rune): bool =
  ## Mirrors `\w` in a Python str regex closely enough for comment text.
  let c = int(r)
  if c < 128:
    char(c) in IdentChars
  else:
    r.isAlpha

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

# Discovery ----------------------------------------------------------------

proc cmpParts*(a, b: seq[string]): int =
  ## Python Path ordering: element-wise comparison of path parts.
  for k in 0 ..< min(a.len, b.len):
    let c = cmp(a[k], b[k])
    if c != 0: return c
  cmp(a.len, b.len)

proc walkNimFiles(root, subdir, prefix: string): seq[tuple[rel, abs: string]] =
  ## Sorted (posix_rel_path, abs_path) pairs for *.nim under root/subdir.
  let base = root / subdir
  if not dirExists(base): return
  var found: seq[seq[string]]
  for path in walkDirRec(base, yieldFilter = {pcFile, pcLinkToFile}):
    if path.endsWith(".nim") and fileExists(path):
      found.add relativePath(path, base).split(DirSep)
  found.sort(cmpParts)
  for parts in found:
    result.add (prefix & parts.join("/"), base / parts.join($DirSep))

proc discoverSourceFiles*(root: string): seq[tuple[rel, abs: string]] =
  ## Sorted (posix_rel_path, abs_path) pairs for src/qummy.nim and src/qummy/**/*.nim.
  let entry = root / "src" / "qummy.nim"
  if fileExists(entry):
    result.add ("src/qummy.nim", entry)
  result.add walkNimFiles(root, "src/qummy", "src/qummy/")

proc discoverTestFiles*(root: string): seq[tuple[rel, abs: string]] =
  ## Sorted (posix_rel_path, abs_path) pairs for tests/**/*.nim.
  result = walkNimFiles(root, "tests", "tests/")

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

type DupScan = object
  normByFile: Table[string, seq[(int, string)]]
  dupIdx: Table[string, HashSet[int]]
  total, duplicated: int

proc scanDuplication(files: seq[(string, seq[ParsedLine])]): DupScan =
  var windows: Table[seq[string], seq[(string, int)]]
  for (relPath, lines) in files:
    var norm: seq[(int, string)]
    for pl in lines:
      let normalized = collapseSpaces(pyStrip(pl.code))
      if normalized.len > 0: norm.add (pl.lineno, normalized)
    result.normByFile[relPath] = norm
    result.total += norm.len
    if norm.len >= DuplicationWindowLines:
      for startIdx in 0 .. norm.len - DuplicationWindowLines:
        var key: seq[string]
        for k in startIdx ..< startIdx + DuplicationWindowLines: key.add norm[k][1]
        windows.mgetOrPut(key, @[]).add (relPath, startIdx)

  for locs in windows.values:
    if locs.len >= 2:
      for (relPath, startIdx) in locs:
        for idx in startIdx ..< startIdx + DuplicationWindowLines:
          result.dupIdx.mgetOrPut(relPath, initHashSet[int]()).incl idx

  for idxs in result.dupIdx.values: result.duplicated += idxs.len

proc checkDuplication(files: seq[(string, seq[ParsedLine])]):
    tuple[total, duplicated: int, ratio: float, violations: seq[Violation]] =
  let scan = scanDuplication(files)
  result.total = scan.total
  result.duplicated = scan.duplicated
  result.ratio = (if result.total > 0: result.duplicated / result.total * 100.0 else: 0.0)
  if result.ratio < DuplicationMaxPct: return

  var paths = toSeq(scan.dupIdx.keys)
  paths.sort()
  for relPath in paths:
    var idxs = toSeq(scan.dupIdx[relPath].items)
    if idxs.len == 0: continue
    idxs.sort()
    let scope = classifyFile(relPath).scope
    let norm = scan.normByFile[relPath]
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
# Port of the audit's cxscan:
# heuristic and indentation-based, not a Nim parser. Keep the numbers stable;
# the frozen baseline depends on them.

const
  defKeywords = ["proc", "func", "method", "iterator", "template", "macro", "converter"]
  nestKeywords = ["if", "when", "case", "for", "while", "try"]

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
  var src: seq[string]
  for line in parseNimLines(text):
    src.add line.maskedCode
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

# Test duplication ratchet -------------------------------------------------

proc countTestDuplication(root: string):
    tuple[counts, firstLine: Table[string, int]] =
  let testFiles = discoverTestFiles(root)
  if testFiles.len == 0: return
  var parsed: seq[(string, seq[ParsedLine])]
  for (relPath, absPath) in testFiles:
    parsed.add (relPath, parseNimLines(readFile(absPath)))
  let scan = scanDuplication(parsed)
  for relPath, idxs in scan.dupIdx:
    if idxs.len == 0: continue
    result.counts[relPath] = idxs.len
    var minIdx = high(int)
    for idx in idxs:
      if idx < minIdx: minIdx = idx
    result.firstLine[relPath] = scan.normByFile[relPath][minIdx][0]

proc loadDupBaseline*(path: string): Table[string, int] =
  ## Parses "<file> <duplicated-lines>" lines.
  if not fileExists(path): return
  for line in readFile(path).splitLines:
    let s = line.strip
    if s.len == 0 or s.startsWith("#"): continue
    let f = strutils.splitWhitespace(s)
    if f.len == 2:
      result[f[0]] = parseInt(f[1])

proc formatDupBaseline*(counts: Table[string, int]): string =
  result = "# Test duplication ratchet: duplicated normalized lines per test file\n" &
    "# over >= " & $DuplicationWindowLines & "-line sliding windows within tests/\n" &
    "# only. A listed file may not exceed its count; every other file must have 0.\n" &
    "# Lower or delete rows, never raise them. Written by:\n" &
    "# nim r tests/quality_gate.nim --write-baseline\n" &
    "# file duplicated-lines\n"
  var paths = toSeq(counts.keys)
  paths.sort()
  for relPath in paths:
    if counts[relPath] > 0:
      result.add relPath & " " & $counts[relPath] & "\n"

proc checkTestDuplication(counts, firstLine: Table[string, int],
                          baseline: Table[string, int]): seq[Violation] =
  var paths = toSeq(counts.keys)
  paths.sort()
  for relPath in paths:
    let actual = counts[relPath]
    let recorded = baseline.getOrDefault(relPath, 0)
    if actual > recorded:
      let frozen = relPath in baseline
      result.add Violation(ruleId: "QG-TEST-DUPLICATION",
        location: relPath & ":" & $firstLine[relPath],
        actualVsLimit: $actual & " duplicated lines vs <= " & $recorded &
          (if frozen: " (baseline)" else: ""),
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
  let testDup = countTestDuplication(root)
  result.testDupCounts = testDup.counts
  result.violations.add checkTestDuplication(testDup.counts, testDup.firstLine,
    loadDupBaseline(root / DupBaselinePath))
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
        "  --write-baseline  Freeze today's over-limit procs and test duplication " &
        "counts into " & ComplexityBaselinePath & " and " & DupBaselinePath & "\n")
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
    let dupText = formatDupBaseline(report.testDupCounts)
    createDir((root / DupBaselinePath).parentDir)
    writeFile(root / DupBaselinePath, dupText)
    return CliResult(stdout: "quality_gate: froze " &
      $report.procs.countIt(it.overLimit) & " procs in " & ComplexityBaselinePath &
      "\nquality_gate: froze " & $report.testDupCounts.len &
      " test files in " & DupBaselinePath & "\n")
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
