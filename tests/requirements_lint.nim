## One-direction requirements lint: test-header IDs must resolve.
##
## Every requirement ID cited in a test file's header comment must exist in
## docs/REQUIREMENTS.md, either as the canonical ID or as a listed alias.
## Slash-compact citations (`SEC-1/4/5`, `AUD-SEC-03/04`) expand to one ID per
## number. Exit 1 lists each orphan as `file:line: ID`.
##
## One direction only, on purpose: the lint never requires an ID on a test.
## Tests for planned work carry an ID; opportunistic regression tests carry
## none (see the policy section of docs/REQUIREMENTS.md), so a reverse check would flag
## intentional ID-less files.
##
## It also checks that every copy of a tested dependency pin (docs table,
## workflows, bench scripts, docs) agrees with the single list in
## `.github/actions/setup-nim-deps/pins.txt` (DOC-003, DEP-007), and that
## every pin carries a vetted commit SHA the docs table repeats.
##
## Run: `nim r --hints:off tests/requirements_lint.nim`. Text handling follows
## Python str semantics so results match the former tests/requirements_lint.py.

import std/[algorithm, os, sequtils, sets, strutils, tables, unicode]
from ./quality_gate import pyReadText, pySplitLines, pyStrip

const
  Root* = currentSourcePath().parentDir.parentDir
  TestSuffixes = [".nim", ".py", ".sh"]
  CitePrefixChars = {'A'..'Z', 'a'..'z', '0'..'9', '_', '-'}

proc registryFamily*(id: string): string =
  ## Family of a full `([A-Z][A-Z0-9-]*)-(\d+)` match, or "" when `id` is not one.
  let k = id.rfind('-')
  if k < 1 or k == id.high or id[0] notin {'A'..'Z'}: return ""
  for c in id[k + 1 .. ^1]:
    if c notin Digits: return ""
  for c in id[1 ..< k]:
    if c notin {'A'..'Z', '0'..'9', '-'}: return ""
  id[0 ..< k]

proc loadRegistry*(path: string): Table[string, string] =
  ## Map each canonical ID and alias to the canonical ID.
  for line in pySplitLines(readFile(path)):
    if not line.startsWith("|"):
      continue
    var cells: seq[string]
    for cell in line.strip(chars = {'|'}).split('|'):
      cells.add pyStrip(cell)
    if cells.len < 2 or cells[0] in ["ID", "---"] or cells[0].startsWith("-"):
      continue
    let canonical = cells[0].strip(chars = {'`'})
    if registryFamily(canonical).len == 0:
      continue
    result[canonical] = canonical
    if cells[1].len > 0 and cells[1] != "—":
      for piece in cells[1].split(','):
        let alias = pyStrip(piece).strip(chars = {'`'})
        if alias.len > 0:
          result[alias] = canonical

proc idFamilies*(lookup: Table[string, string]): seq[string] =
  ## ID families present in `lookup`, longest first (regex alternation order).
  var families: HashSet[string]
  for key in lookup.keys:
    let family = registryFamily(key)
    if family.len > 0: families.incl family
  for family in families: result.add family
  result.sort(proc (a, b: string): int =
    result = cmp(b.len, a.len)
    if result == 0: result = cmp(a, b))

proc isAsciiDigit(rs: seq[Rune], i: int): bool =
  i < rs.len and int(rs[i]) < 128 and char(int(rs[i])) in Digits

proc digitRun(rs: seq[Rune], i: int): int =
  ## Index past the ASCII digit run starting at `i`.
  result = i
  while rs.isAsciiDigit(result): inc result

proc startsWithAt(rs: seq[Rune], i: int, pat: string): bool =
  if i + pat.len > rs.len: return false
  for k, ch in pat:
    if int(rs[i + k]) != ord(ch): return false
  true

proc citations*(line: string, families: seq[string]): seq[seq[string]] =
  ## Every citation in `line` as @[family, base, extra numbers...].
  let rs = line.toRunes
  var i = 0
  while i < rs.len:
    var matched = false
    let prevOk = i == 0 or int(rs[i - 1]) >= 128 or
      char(int(rs[i - 1])) notin CitePrefixChars
    if prevOk:
      for family in families:
        let dash = i + family.len
        if rs.startsWithAt(i, family) and dash < rs.len and int(rs[dash]) == ord('-') and
            rs.isAsciiDigit(dash + 1):
          var stop = rs.digitRun(dash + 1)
          var cite = @[family, $rs[dash + 1 ..< stop]]
          while stop < rs.len and int(rs[stop]) == ord('/') and rs.isAsciiDigit(stop + 1):
            let next = rs.digitRun(stop + 1)
            cite.add $rs[stop + 1 ..< next]
            stop = next
          result.add cite
          i = stop
          matched = true
          break
    if not matched: inc i

proc headerLines*(path: string): seq[(int, string)] =
  ## Return the leading `#` comment block and Python module docstring.
  var docQuote = ""
  let name = path.extractFilename
  let dot = name.rfind('.')
  let isPy = dot > 0 and dot < name.high and name[dot .. ^1] == ".py"
  for idx, line in pySplitLines(pyReadText(path)):
    let number = idx + 1
    let stripped = pyStrip(line)
    if docQuote.len > 0:
      result.add (number, line)
      if docQuote in stripped: docQuote = ""
      continue
    if isPy:
      let body = (if stripped.len == 0 or stripped[0] in {'r', 'R', 'u', 'U'}:
                    stripped.substr(1) else: stripped)
      if body.startsWith("\"\"\"") or body.startsWith("'''"):
        let quote = body[0 .. 2]
        result.add (number, line)
        if quote notin body.substr(3): docQuote = quote
        continue
    if stripped.startsWith("#"):
      result.add (number, line)
      continue
    if stripped.len == 0 and result.len == 0:
      continue
    break

proc citedIds*(path: string, families: seq[string]): seq[(int, string)] =
  for (number, line) in headerLines(path):
    for cite in citations(line, families):
      result.add (number, cite[0] & "-" & cite[1])
      for suffix in cite[2 .. ^1]:
        result.add (number, cite[0] & "-" & suffix)

proc testFiles(dir, suffix: string): seq[string] =
  ## Python `sorted(dir.glob("*" + suffix))`, regular files only.
  for kind, path in walkDir(dir):
    if kind in {pcFile, pcLinkToFile} and path.extractFilename.endsWith(suffix):
      result.add path
  result.sort(proc (a, b: string): int = cmp(a.extractFilename, b.extractFilename))

const
  PinsPath* = ".github/actions/setup-nim-deps/pins.txt"
  VersionChars = {'0'..'9', '.'}

proc loadPins*(path: string, sha = false): Table[string, string] =
  ## `name -> version`, or `name -> commit SHA` ("" when absent) with `sha`,
  ## from the `<kind> <name>@<version> <sha>` lines of pins.txt.
  for line in readFile(path).splitLines:
    let fields = strutils.splitWhitespace(line)
    if fields.len in 2 .. 3 and not fields[0].startsWith("#"):
      let at = fields[1].find('@')
      if at > 0:
        result[fields[1][0 ..< at]] = (if not sha: fields[1][at + 1 .. ^1]
                                       elif fields.len == 3: fields[2] else: "")

proc pinCopyFiles(root: string): seq[string] =
  ## Files that may mention a pinned `name@version`; each must agree.
  for pattern in [".github/workflows/*.yml", ".github/actions/*/action.yml",
                  "bench/*.sh", "*.md", "docs/*.md"]:
    for path in walkFiles(root / pattern):
      if path.extractFilename != "CHANGELOG.md": result.add path
  result.sort

proc pinMismatches*(root = Root): seq[string] =
  ## Every copy of a pin that disagrees with pins.txt: a `name@version` in a
  ## workflow, action, bench script or doc, or a CI pin cell (third column)
  ## of the docs/DEPENDENCIES.md table. Each pin needs a table row, and a
  ## 40-hex commit SHA in pins.txt that the row's fourth column repeats.
  let pins = loadPins(root / PinsPath)
  if pins.len == 0: return @[PinsPath & ": no pins parsed"]
  let shas = loadPins(root / PinsPath, sha = true)
  for name, sha in shas:
    if sha.len != 40 or not sha.allIt(it in {'0'..'9', 'a'..'f'}):
      result.add PinsPath & ": " & name & " has no vetted commit SHA"
  for path in pinCopyFiles(root):
    let rel = path.relativePath(root)
    for number, line in readFile(path).splitLines.toSeq:
      for name, version in pins:
        var at = line.find(name & "@")
        while at >= 0:
          let start = at + name.len + 1
          var stop = start
          while stop < line.len and line[stop] in VersionChars: inc stop
          let found = line[start ..< stop].strip(leading = false, chars = {'.'})
          if (at == 0 or line[at - 1] notin IdentChars) and found.len > 0 and
              found != version:
            result.add rel & ":" & $(number + 1) & ": " & name & "@" & found &
              " (pins.txt: " & version & ")"
          at = line.find(name & "@", stop)
  var rows: HashSet[string]
  for number, line in readFile(root / "docs" / "DEPENDENCIES.md").splitLines.toSeq:
    let cells = line.strip(chars = {'|', ' '}).split('|')
    if not line.startsWith("|") or cells.len < 3: continue
    let name = cells[0].strip.split(' ')[0]
    if name notin pins: continue
    rows.incl name
    if cells[2].strip != pins[name]:
      result.add "docs/DEPENDENCIES.md:" & $(number + 1) & ": CI pin " & name &
        " " & cells[2].strip & " (pins.txt: " & pins[name] & ")"
    if cells.len < 4 or cells[3].strip(chars = {' ', '`'}) != shas[name]:
      result.add "docs/DEPENDENCIES.md:" & $(number + 1) & ": vetted commit of " &
        name & " differs from pins.txt"
  for name in pins.keys:
    if name notin rows:
      result.add "docs/DEPENDENCIES.md: no table row for pin " & name

proc runLint*(root = Root): tuple[code: int, stdout, stderr: string] =
  let pinErrors = pinMismatches(root)
  if pinErrors.len > 0:
    result.code = 1
    result.stdout = "dependency pins disagree with " & PinsPath & ":\n"
    for e in pinErrors: result.stdout.add "  " & e & "\n"
    return
  let registry = root / "docs" / "REQUIREMENTS.md"
  let lookup = loadRegistry(registry)
  if lookup.len == 0:
    return (1, "", "no registry rows parsed from " & registry & "\n")
  let families = idFamilies(lookup)
  var orphans: seq[string]
  var checked = 0
  for suffix in TestSuffixes:
    for path in testFiles(root / "tests", suffix):
      let ids = citedIds(path, families)
      if ids.len > 0: inc checked
      for (number, requirement) in ids:
        if requirement notin lookup:
          orphans.add "tests/" & path.extractFilename & ":" & $number & ": " & requirement
  if orphans.len > 0:
    result.code = 1
    result.stdout = "orphan requirement IDs (no row in docs/REQUIREMENTS.md):\n"
    for orphan in orphans: result.stdout.add "  " & orphan & "\n"
    return
  result.stdout = "requirements lint: OK (" & $lookup.len & " resolvable IDs, " &
    $checked & " ID-bearing test files, dependency pins agree)\n"

when isMainModule:
  let r = runLint()
  stdout.write r.stdout
  stderr.write r.stderr
  quit r.code
