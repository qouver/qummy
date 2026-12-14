## Port registry lint: fixed test ports must be unique and in range.
##
## Every fixed port literal in tests/*.nim (`Port(8xxx)`, `Port( 8xxx )`, or a
## `port = 8xxx`-style const) must be unique across test files and inside the
## registry range 8000-8999. Same-file reuse is allowed; reusing a port across
## files causes cross-worktree collisions. Assign new tests ports in 8300-8399.
##
## Exit 1 lists each collision as `port: file, file` and each out-of-range
## literal as `file:line: port`.
##
## Run: `nim r --hints:off tests/port_lint.nim`. Text handling follows Python
## str semantics so results match the former tests/port_lint.py.

import std/[algorithm, os, sets, strutils, tables, unicode]
from ./quality_gate import pyIsSpace, pyIsWord, pyReadText, pySplitLines

const
  Root* = currentSourcePath().parentDir.parentDir
  RangeLo* = 8000
  RangeHi* = 8999

proc stripCode*(line: string): string =
  ## Remove string literals and trailing `#` comments.
  var i = 0
  while i < line.len:
    if line.continuesWith("\"\"\"", i):
      # Triple-quoted: skip to the closing `"""` plus any trailing quotes;
      # an unterminated one runs to the end of the line.
      var j = line.find("\"\"\"", i + 3)
      result.add "\"\""
      if j < 0: return
      j += 3
      while j < line.len and line[j] == '"': inc j
      i = j
      continue
    if line[i] == '"':
      # `"(?:[^"\\]|\\.)*"`: an unterminated literal is left as is.
      var j = i + 1
      while j < line.len and line[j] != '"':
        j += (if line[j] == '\\': 2 else: 1)
      if j < line.len:
        result.add "\"\""
        i = j + 1
        continue
    if line[i] == '#': return
    result.add line[i]
    inc i

proc isCh(rs: seq[Rune], i: int, ch: char): bool =
  i >= 0 and i < rs.len and int(rs[i]) == ord(ch)

proc isDigitAt(rs: seq[Rune], i: int): bool =
  i < rs.len and int(rs[i]) < 128 and char(int(rs[i])) in Digits

proc skipSpace(rs: seq[Rune], i: int): int =
  result = i
  while result < rs.len and rs[result].pyIsSpace: inc result

proc portAt(rs: seq[Rune], i: int): tuple[stop, port: int] =
  ## `Port\(\s*(\d{4,5})\s*\)|\bport\s*=\s*(\d{4,5})\b` at `i`; stop 0 on no match.
  var literal = $rs[i ..< min(i + 5, rs.len)]
  var j: int
  if literal == "Port(":
    j = rs.skipSpace(i + 5)
  elif literal.startsWith("port") and (i == 0 or not rs[i - 1].pyIsWord):
    j = rs.skipSpace(i + 4)
    if not rs.isCh(j, '='): return
    j = rs.skipSpace(j + 1)
  else:
    return
  let start = j
  while rs.isDigitAt(j): inc j
  if j - start notin 4..5: return
  let port = parseInt($rs[start ..< j])
  if literal == "Port(":
    j = rs.skipSpace(j)
    if not rs.isCh(j, ')'): return
    return (j + 1, port)
  if j < rs.len and rs[j].pyIsWord: return
  (j, port)

proc findPorts*(code: string): seq[int] =
  ## Every port literal in `code`, left to right, non-overlapping.
  let rs = code.toRunes
  var i = 0
  while i < rs.len:
    let (stop, port) = rs.portAt(i)
    if stop > 0:
      result.add port
      i = stop
    else:
      inc i

proc scanPorts*(testsDir = Root / "tests"):
    tuple[owners: Table[int, HashSet[string]], outOfRange: seq[string]] =
  var files: seq[string]
  for kind, path in walkDir(testsDir):
    if kind in {pcFile, pcLinkToFile} and path.extractFilename.endsWith(".nim"):
      files.add path
  files.sort(proc (a, b: string): int = cmp(a.extractFilename, b.extractFilename))
  for path in files:
    let name = path.extractFilename
    for idx, line in pySplitLines(pyReadText(path)):
      for port in findPorts(stripCode(line)):
        if port notin RangeLo..RangeHi:
          result.outOfRange.add "tests/" & name & ":" & $(idx + 1) & ": " & $port
          continue
        result.owners.mgetOrPut(port, initHashSet[string]()).incl name

proc runLint*(testsDir = Root / "tests"): tuple[code: int, stdout: string] =
  let (owners, outOfRange) = scanPorts(testsDir)
  var collisions: seq[(int, seq[string])]
  for port, files in owners:
    if files.len > 1:
      var names: seq[string]
      for name in files: names.add name
      names.sort()
      collisions.add (port, names)
  collisions.sort(proc (a, b: (int, seq[string])): int = cmp(a[0], b[0]))
  if collisions.len > 0 or outOfRange.len > 0:
    result.code = 1
    if collisions.len > 0:
      result.stdout.add "port collisions (one port, several test files):\n"
      for (port, names) in collisions:
        result.stdout.add "  " & $port & ": " & names.join(", ") & "\n"
    if outOfRange.len > 0:
      result.stdout.add "ports outside the registry range " & $RangeLo & "-" &
        $RangeHi & ":\n"
      for entry in outOfRange: result.stdout.add "  " & entry & "\n"
    return
  result.stdout = "port lint: OK (" & $owners.len & " registered ports, no collisions)\n"

when isMainModule:
  let r = runLint()
  stdout.write r.stdout
  quit r.code
