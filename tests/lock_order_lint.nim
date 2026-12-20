## Lock order lint: responseQueueLock -> sendQueueLock, never the reverse.
##
## Only `dispatchStream` in `src/qummy/private/stream_registry.nim` may nest
## `sendQueueLock` inside `responseQueueLock`. Every other `sendQueueLock`
## block must never acquire `responseQueueLock`, directly or via a called proc.
##
## Recorded site counts:
##   withLock ...sendQueueLock:        10
##   withLock ...responseQueueLock:     6
## When a count changes, audit docs/CONCURRENCY.md (Lock hierarchy) and update
## the constants below in the same commit.
##
## Scope: checks direct parenthesized calls (including UFCS) and withLock blocks.
## Transitive call chains, paren-free command syntax, and raw acquire()/tryAcquire()
## calls are out of scope.
##
## Exit 1 lists each violation as `file:line: <rule>`.
##
## Run: `nim r --hints:off tests/lock_order_lint.nim`. Text handling follows
## Python str semantics so results match the former tests/lock_order_lint.py.

import std/[algorithm, options, os, sets, strutils, unicode]
from ./quality_gate import cmpParts, pyIsSpace, pyIsWord, pyReadText,
  pyStrip
from ./nim_lexer import parseNimLines

const
  Root* = currentSourcePath().parentDir.parentDir
  ExpectedSendSites* = 10
  ExpectedResponseSites* = 6
  SanctionedProc = "dispatchStream"
  SanctionedFile = "stream_registry.nim"
  LockNames = ["sendQueueLock", "responseQueueLock"]
  ProcKeywords = ["proc", "func", "template", "method"]

type LockSite* = object
  line*, stop*: int ## 1-based withLock line; 0-based exclusive block end.
  lock*, owner*: string

proc indentOf(line: string): int =
  let rs = line.toRunes
  while result < rs.len and rs[result].pyIsSpace: inc result

proc startsWithAt(rs: seq[Rune], i: int, pat: string): bool =
  if i < 0 or i + pat.len > rs.len: return false
  for k, ch in pat:
    if int(rs[i + k]) != ord(ch): return false
  true

proc wordEnd(rs: seq[Rune], i: int): int =
  result = i
  while result < rs.len and rs[result].pyIsWord: inc result

proc withLockName*(line: string): string =
  ## `^\s*withLock\s+.*?\b(sendQueueLock|responseQueueLock)\b`: the lock, or "".
  let rs = line.toRunes
  var i = indentOf(line)
  if not rs.startsWithAt(i, "withLock"): return ""
  i += "withLock".len
  if i >= rs.len or not rs[i].pyIsSpace: return ""
  while i < rs.len:
    if i == 0 or not rs[i - 1].pyIsWord:
      for name in LockNames:
        let stop = i + name.len
        if rs.startsWithAt(i, name) and (stop == rs.len or not rs[stop].pyIsWord):
          return name
    inc i
  ""

proc procName(line: string): string =
  ## `^\s*(?:proc|func|template|method)\s+(\w+)`: the name, or "".
  let rs = line.toRunes
  let start = indentOf(line)
  for keyword in ProcKeywords:
    if not rs.startsWithAt(start, keyword): continue
    var i = start + keyword.len
    if i >= rs.len or not rs[i].pyIsSpace: continue
    while i < rs.len and rs[i].pyIsSpace: inc i
    let stop = rs.wordEnd(i)
    if stop > i: return $rs[i ..< stop]
  ""

proc calls*(code: string): seq[string] =
  ## `(?:\.|(?<![\w]))(\w+)\s*\(` names, left to right, non-overlapping.
  let rs = code.toRunes
  var i = 0
  while i < rs.len:
    var start = -1
    if int(rs[i]) == ord('.'): start = i + 1
    elif i == 0 or not rs[i - 1].pyIsWord: start = i
    if start >= 0:
      let stop = rs.wordEnd(start)
      var j = stop
      while j < rs.len and rs[j].pyIsSpace: inc j
      if stop > start and j < rs.len and int(rs[j]) == ord('('):
        result.add $rs[start ..< stop]
        i = j + 1
        continue
    inc i

proc blocks*(lines: seq[string]): seq[LockSite] =
  ## Every withLock site on these two locks, with its block line range.
  for index, line in lines:
    let lock = withLockName(line)
    if lock.len == 0: continue
    let base = indentOf(line)
    var stop = index + 1
    while stop < lines.len and
        (pyStrip(lines[stop]).len == 0 or indentOf(lines[stop]) > base):
      inc stop
    var owner = ""
    for back in countdown(index, 0):
      let name = procName(lines[back])
      if name.len > 0 and indentOf(lines[back]) < base:
        owner = name
        break
    result.add LockSite(line: index + 1, stop: stop, lock: lock, owner: owner)

proc expectedText(expected: Option[int]): string =
  if expected.isSome: $expected.get else: "None"

proc checkLockOrder*(root = Root, expectedSend = some(ExpectedSendSites),
    expectedResponse = some(ExpectedResponseSites)):
    tuple[violations: seq[string], sendSites, responseSites: int] =
  var perFile: seq[(string, seq[string], seq[string], seq[LockSite])]
  var found: seq[seq[string]]
  for path in walkDirRec(root / "src", yieldFilter = {pcFile, pcLinkToFile}):
    if path.endsWith(".nim"):
      found.add relativePath(path, root).split(DirSep)
  found.sort(cmpParts)
  for parts in found:
    let parsed = parseNimLines(pyReadText(root / parts.join($DirSep)))
    var lines, masked: seq[string]
    for line in parsed:
      lines.add line.raw
      masked.add line.maskedCode
    let sites = blocks(lines)
    if sites.len == 0: continue
    perFile.add (parts.join("/"), lines, masked, sites)
    for site in sites:
      if site.lock == "sendQueueLock": inc result.sendSites
      else: inc result.responseSites

  # Procs that acquire each lock, derived from the sites themselves.
  var sendProcs, responseProcs: HashSet[string]
  for (_, _, _, sites) in perFile:
    for site in sites:
      if site.owner.len == 0: continue
      if site.lock == "sendQueueLock": sendProcs.incl site.owner
      else: responseProcs.incl site.owner

  for (rel, lines, masked, sites) in perFile:
    for siteIdx, site in sites:
      var body: seq[(int, string)]
      for offset, line in lines[site.line ..< site.stop]:
        body.add (site.line + 1 + offset, line)
      var nested: seq[(int, string)]
      for (number, line) in body:
        if withLockName(line).len > 0: nested.add (number, line)
      var forbidden: HashSet[string]
      if site.lock == "sendQueueLock":
        for (number, line) in nested:
          if "responseQueueLock" in line:
            result.violations.add rel & ":" & $number &
              ": responseQueueLock nested inside sendQueueLock (inverts the lock order)"
        forbidden = responseProcs - [site.owner].toHashSet
      else:
        let sanctionedSite = site.owner == SanctionedProc and rel.endsWith(SanctionedFile)
        for (number, line) in nested:
          if not (sanctionedSite and "sendQueueLock" in line):
            result.violations.add rel & ":" & $number & ": " & pyStrip(line) &
              " nested inside responseQueueLock (only " & SanctionedProc &
              " may nest sendQueueLock)"
        forbidden = sendProcs - [site.owner].toHashSet
        if sanctionedSite:
          # Check calls inside the sanctioned nested block under
          # sendQueueLock rules, not here.
          var nestedRanges: seq[(int, int)]
          for otherIdx, other in sites:
            if otherIdx != siteIdx and other.lock == "sendQueueLock" and
                site.line < other.line and other.line <= site.stop:
              nestedRanges.add (other.line, other.stop)
          if nestedRanges.len > 0:
            var kept: seq[(int, string)]
            for (number, line) in body:
              var inside = false
              for (lo, hi) in nestedRanges:
                if number in lo..hi: inside = true
              if not inside: kept.add (number, line)
            body = kept
      for (number, _) in body:
        for name in calls(masked[number - 1]):
          if name in forbidden:
            let kind = (if site.lock == "sendQueueLock": "responseQueueLock"
                        else: "sendQueueLock")
            result.violations.add rel & ":" & $number & ": call to " & name &
              "() inside a " & site.lock & " block (it acquires " & kind & ")"

  if (expectedSend.isSome and result.sendSites != expectedSend.get) or
      (expectedResponse.isSome and result.responseSites != expectedResponse.get):
    result.violations.add "site count changed: sendQueueLock " & $result.sendSites &
      " (expected " & expectedText(expectedSend) & "), responseQueueLock " &
      $result.responseSites & " (expected " & expectedText(expectedResponse) &
      "); re-audit docs/CONCURRENCY.md (Lock hierarchy) and update expected counts"

proc runLint*(root = Root): tuple[code: int, stdout: string] =
  let (violations, sendSites, responseSites) = checkLockOrder(root)
  if violations.len > 0:
    result.code = 1
    result.stdout = "lock order violations:\n"
    for violation in violations: result.stdout.add "  " & violation & "\n"
    return
  result.stdout = "lock order lint: OK (" & $sendSites & " sendQueueLock sites, " &
    $responseSites & " responseQueueLock sites, 1 sanctioned nesting)\n"

when isMainModule:
  let r = runLint()
  stdout.write r.stdout
  quit r.code
