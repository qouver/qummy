## Docs voice lint: no em/en dashes, no marketing filler in tracked prose.
##
## Scope: tracked prose docs (README.md, CONTRIBUTING.md, SECURITY.md,
## MIGRATING.md, CHANGELOG.md, CODE_OF_CONDUCT.md, AGENTS.md, docs/*.md,
## .github/pull_request_template.md) and full-line `#` comments in tracked
## *.nim, *.py and *.sh files under src/, tests/, examples/ and bench/. Trailing
## comments and string literals are not scanned.
##
## Rules:
##   a. No em dashes or en dashes in prose. Fenced code blocks, inline code
##      spans, and table cells containing only a dash (empty markers) are exempt.
##   b. No marketing filler: the words in `MarketingWords` below (plus an
##      `-ly` suffix on the first two), case-insensitive, as whole words.
##
## Exit 1 lists each hit as `file:line: <rule>: <text>`.
##
## Run: `nim r --hints:off tests/docs_lint.nim`. Text handling follows Python
## str semantics so results match the former tests/docs_lint.py.

import std/[algorithm, os, sequtils, strutils, unicode]
from ./quality_gate import cmpParts, pyIsSpace, pyIsWord, pyReadText,
  pySplitLines, pyStrip

const
  Root* = currentSourcePath().parentDir.parentDir
  TopLevelDocs = ["README.md", "CONTRIBUTING.md", "SECURITY.md", "MIGRATING.md",
    "CHANGELOG.md", "CODE_OF_CONDUCT.md", "AGENTS.md",
    ".github/pull_request_template.md"]
  CodeDirs = ["src", "tests", "examples", "bench"]
  CodeSuffixes = [".nim", ".py", ".sh"]
  MarketingWords = ["seamless", "blazing", "cutting-edge", "state-of-the-art",
    "best-in-class"]
  EmDash = 0x2014
  EnDash = 0x2013

proc isCh(rs: seq[Rune], i: int, ch: char): bool =
  i >= 0 and i < rs.len and int(rs[i]) == ord(ch)

proc isDash(r: Rune): bool = int(r) in [EmDash, EnDash]

proc hasDash*(line: string): bool =
  ## Search for an em dash (U+2014) or an en dash (U+2013).
  for r in line.runes:
    if r.isDash: return true

proc pyLStrip(s: string): string =
  let rs = s.toRunes
  var a = 0
  while a < rs.len and rs[a].pyIsSpace: inc a
  $rs[a .. ^1]

proc pySuffix(path: string): string =
  ## Python `PurePath.suffix`.
  let name = path.extractFilename
  let dot = name.rfind('.')
  if dot > 0 and dot < name.high: name[dot .. ^1] else: ""

proc trackedDocs*(root = Root): seq[string] =
  var docs: seq[string]
  for name in TopLevelDocs: docs.add root / name
  var found: seq[string]
  for kind, path in walkDir(root / "docs"):
    if path.extractFilename.endsWith(".md"): found.add path
  found.sort(proc (a, b: string): int = cmp(a.extractFilename, b.extractFilename))
  docs.add found
  for path in docs:
    if fileExists(path): result.add path

proc codeFiles*(root = Root): seq[string] =
  for name in CodeDirs:
    let base = root / name
    var found: seq[seq[string]]
    for path in walkDirRec(base, yieldFilter = {pcFile, pcLinkToFile}):
      if path.pySuffix in CodeSuffixes and fileExists(path):
        found.add relativePath(path, base).split(DirSep)
    found.sort(cmpParts)
    for parts in found: result.add base / parts.join($DirSep)

proc commentLines*(path: string): seq[(int, string)] =
  ## Return full-line `#` comments, minus a shebang line.
  for idx, raw in pySplitLines(pyReadText(path)):
    let stripped = pyLStrip(raw)
    if stripped.startsWith("#") and not stripped.startsWith("#!"):
      result.add (idx + 1, stripped)

proc fenceOpen(rs: seq[Rune]): tuple[ch: char, len, stop: int] =
  ## `^\s*(`{3,}|~{3,})`; len 0 on no match.
  var i = 0
  while i < rs.len and rs[i].pyIsSpace: inc i
  for ch in ['`', '~']:
    var j = i
    while rs.isCh(j, ch): inc j
    if j - i >= 3: return (ch, j - i, j)

proc removeInlineCode*(line: string): string =
  ## `(?<!`)(`+)(?!`)(.+?)(?<!`)\1(?!`)` replaced by one space.
  let rs = line.toRunes
  var i = 0
  while i < rs.len:
    if rs.isCh(i, '`') and not rs.isCh(i - 1, '`'):
      var n = i
      while rs.isCh(n, '`'): inc n
      let width = n - i
      var stop = -1
      var j = n + 1
      while j + width <= rs.len:
        var closes = not rs.isCh(j - 1, '`') and not rs.isCh(j + width, '`')
        for k in j ..< j + width:
          if not rs.isCh(k, '`'): closes = false
        if closes:
          stop = j + width
          break
        inc j
      if n < rs.len and stop > 0:
        result.add ' '
        i = stop
        continue
    result.add rs[i]
    inc i

proc proseLines*(path: string): seq[(int, string)] =
  ## Return lines outside fenced code blocks, with inline code spans removed.
  var fenceChar = '\0'
  var fenceLen = 0
  for idx, raw in pySplitLines(pyReadText(path)):
    if fenceLen > 0:
      let stripped = pyStrip(raw).toRunes
      var closes = stripped.len >= fenceLen
      for r in stripped:
        if int(r) != ord(fenceChar): closes = false
      if closes: fenceLen = 0
      continue
    let rs = raw.toRunes
    let fence = fenceOpen(rs)
    if fence.len > 0:
      var backtickInInfo = false
      if fence.ch == '`':
        for k in fence.stop ..< rs.len:
          if rs.isCh(k, '`'): backtickInInfo = true
      if not backtickInInfo:
        fenceChar = fence.ch
        fenceLen = fence.len
        continue
    result.add (idx + 1, removeInlineCode(raw))

proc dropDashOnlyCells(line: string): string =
  ## A table cell holding only one em or en dash, collapsed to `|`.
  let rs = line.toRunes
  var i = 0
  while i < rs.len:
    if rs.isCh(i, '|'):
      var j = i + 1
      while j < rs.len and rs[j].pyIsSpace: inc j
      if j < rs.len and rs[j].isDash:
        inc j
        while j < rs.len and rs[j].pyIsSpace: inc j
        if rs.isCh(j, '|'):
          result.add '|'
          i = j
          continue
    result.add rs[i]
    inc i

proc marketingMatch*(line: string): string =
  ## First whole-word filler match (ASCII case-insensitive), or "".
  let rs = line.toRunes
  let lower = rs.mapIt(if int(it) < 128: Rune(ord(toLowerAscii(char(int(it))))) else: it)
  proc boundary(k: int): bool =
    (k > 0 and rs[k - 1].pyIsWord) != (k < rs.len and rs[k].pyIsWord)
  proc wordAt(k: int, word: string): bool =
    if k + word.len > lower.len: return false
    for m, ch in word:
      if int(lower[k + m]) != ord(ch): return false
    true
  for i in 0 ..< rs.len:
    if not boundary(i): continue
    for word in MarketingWords:
      if not wordAt(i, word): continue
      var stops = @[i + word.len]
      if word in ["seamless", "blazing"] and wordAt(i + word.len, "ly"):
        stops.insert(i + word.len + 2, 0)
      for stop in stops:
        if boundary(stop): return $rs[i ..< stop]
  ""

proc runLint*(root = Root): tuple[code: int, stdout: string] =
  var violations: seq[string]
  let docs = trackedDocs(root)
  let sources = codeFiles(root)
  var scanned: seq[(string, seq[(int, string)])]
  for path in docs: scanned.add (path, proseLines(path))
  for path in sources: scanned.add (path, commentLines(path))
  for (path, lines) in scanned:
    let rel = relativePath(path, root)
    for (number, line) in lines:
      if hasDash(dropDashOnlyCells(line)):
        violations.add rel & ":" & $number & ": dash: " & pyStrip(line)
      let marketing = marketingMatch(line)
      if marketing.len > 0:
        violations.add rel & ":" & $number & ": marketing (" & marketing & "): " &
          pyStrip(line)
  if violations.len > 0:
    result.code = 1
    result.stdout = "docs voice violations:\n"
    for violation in violations: result.stdout.add "  " & violation & "\n"
    return
  result.stdout = "docs lint: OK (" & $docs.len & " prose docs, " & $sources.len &
    " source files)\n"

when isMainModule:
  let r = runLint()
  stdout.write r.stdout
  quit r.code
