## Unit tests for tests/quality_gate.nim and the QG-3 unused-import compiler canary.

import std/[os, osproc, sequtils, strutils, tables, unittest]
import ./quality_gate
from ./nim_lexer import parseNimLines, pySplitLines

var tmpCounter = 0

proc newTmpRoot(): string =
  inc tmpCounter
  result = getTempDir() / ("qummy_qg_" & $getCurrentProcessId() & "_" & $tmpCounter)
  removeDir(result)
  createDir(result)

proc writeFileAt(root, relPath, content: string) =
  let target = root / relPath
  createDir(target.parentDir)
  writeFile(target, content)

proc uniqueLines(prefix: string, count: int): string =
  for i in 1 .. count:
    result.add "let " & prefix & "_" & $i & " = " & $i & "\n"

const RepeatedBlock = [
  "proc dupStep(x: int): int =",
  "  var acc = x + 1",
  "  acc = acc * 2",
  "  acc = acc - 3",
  "  acc = acc + 4",
  "  acc = acc * 5",
  "  acc = acc - 6",
  "  acc = acc + 7",
  "  acc = acc * 8",
  "  result = acc",
].join("\n")

proc locations(r: GateReport, rule: string): seq[string] =
  for v in r.violations:
    if v.ruleId == rule: result.add v.location

suite "quality gate rules":
  test "clean tree passes":
    let root = newTmpRoot()
    writeFileAt(root, "src/qummy.nim", uniqueLines("entry", 20))
    writeFileAt(root, "src/qummy/private/reactor.nim", uniqueLines("reactor", 20))
    writeFileAt(root, "src/qummy/private/listener.nim",
      "proc listenOk() =\n  discard # OS may reject IPV6_V6ONLY\n")
    let report = runGate(root)
    check report.passed
    check report.filesChecked == 3
    check report.duplicatedLines == 0
    check report.duplicationPct == 0.0
    removeDir(root)

  test "file length baseline and new ceilings":
    let qummyLimit = BaselineFileLimits["src/qummy.nim"]
    let reactorLimit = BaselineFileLimits["src/qummy/private/reactor.nim"]
    let routersLimit = BaselineFileLimits["src/qummy/routers.nim"]
    let newLimit = NewModuleMaxLines
    let root = newTmpRoot()
    # Exact ceiling values must pass.
    writeFileAt(root, "src/qummy.nim", uniqueLines("q", qummyLimit))
    writeFileAt(root, "src/qummy/private/reactor.nim", uniqueLines("r", reactorLimit))
    writeFileAt(root, "src/qummy/routers.nim", uniqueLines("rt", routersLimit))
    writeFileAt(root, "src/qummy/private/listener.nim", uniqueLines("l", newLimit))
    writeFileAt(root, "src/qummy/middlewares.nim", uniqueLines("mw", newLimit))
    check runGate(root).passed

    # One line over each ceiling must fail with matching scope.
    writeFileAt(root, "src/qummy.nim", uniqueLines("q", qummyLimit + 1))
    writeFileAt(root, "src/qummy/private/reactor.nim", uniqueLines("r", reactorLimit + 1))
    writeFileAt(root, "src/qummy/routers.nim", uniqueLines("rt", routersLimit + 1))
    writeFileAt(root, "src/qummy/private/listener.nim", uniqueLines("l", newLimit + 1))
    writeFileAt(root, "src/qummy/future_mod.nim", uniqueLines("fm", newLimit + 1))
    let report = runGate(root)
    check not report.passed
    var byLoc: Table[string, Violation]
    for v in report.violations:
      if v.ruleId == "QG-FILE-LENGTH": byLoc[v.location] = v
    let expected = {
      "src/qummy.nim:" & $(qummyLimit + 1): "baseline",
      "src/qummy/private/reactor.nim:" & $(reactorLimit + 1): "baseline",
      "src/qummy/routers.nim:" & $(routersLimit + 1): "baseline",
      "src/qummy/private/listener.nim:" & $(newLimit + 1): "new",
      "src/qummy/future_mod.nim:" & $(newLimit + 1): "new",
    }
    check byLoc.len == expected.len
    for (loc, scope) in expected:
      check loc in byLoc
      if loc in byLoc: check byLoc[loc].scope == scope
    removeDir(root)

  test "duplication breach at or above threshold":
    # Cross-file duplication >= 3.0% (20 duplicated lines out of 200 = 10.0%).
    let root = newTmpRoot()
    writeFileAt(root, "src/qummy.nim",
      uniqueLines("a", 90) & "\n# leading comment\n" & RepeatedBlock & "\n")
    # Re-indent and interleave blank/comment lines in the second copy: still matches.
    var spaced: seq[string]
    for idx, line in RepeatedBlock.splitLines.toSeq:
      spaced.add(if idx mod 2 == 0: "  " & line & "  # inline note" else: "\n    " & line)
    writeFileAt(root, "src/qummy/helpers.nim",
      uniqueLines("b", 90) & "\n" & spaced.join("\n") & "\n")
    let report = runGate(root)
    check not report.passed
    check report.duplicationPct >= 3.0
    let dups = report.violations.filterIt(it.ruleId == "QG-DUPLICATION")
    check dups.len == 2
    for v in dups:
      let parts = v.format.split(" | ")
      check parts.len == 4
      check parts[0] == "QG-DUPLICATION"
    removeDir(root)

  test "duplication passes below threshold":
    # Strictly below 3.0% (20 duplicated lines out of 720 = 2.78%) must pass.
    let root = newTmpRoot()
    writeFileAt(root, "src/qummy.nim", uniqueLines("p", 350) & "\n" & RepeatedBlock & "\n")
    writeFileAt(root, "src/qummy/helpers.nim",
      uniqueLines("q", 350) & "\n" & RepeatedBlock & "\n")
    let report = runGate(root)
    check report.passed
    check report.duplicationPct > 0.0
    check report.duplicationPct < 3.0
    removeDir(root)

  test "duplication excludes comment blocks":
    # Identical 12-line comment blocks must NOT count as duplicated code.
    let root = newTmpRoot()
    var commentBlock = ""
    for i in 0 ..< 12: commentBlock.add "# repeated doc line " & $i & "\n"
    writeFileAt(root, "src/qummy.nim", commentBlock & uniqueLines("c", 20))
    writeFileAt(root, "src/qummy/helpers.nim", commentBlock & uniqueLines("d", 20))
    let report = runGate(root)
    check report.passed
    check report.duplicatedLines == 0
    removeDir(root)

  test "empty source tree triggers QG-CONFIG":
    let root = newTmpRoot()
    let report = runGate(root)
    check not report.passed
    check report.filesChecked == 0
    check report.violations.mapIt(it.ruleId) == @["QG-CONFIG"]
    removeDir(root)

  test "nested block comments":
    let root = newTmpRoot()
    writeFileAt(root, "src/qummy/cookies.nim", [
      "#[ outer", "  #[ inner", "    discard", "  ]#", "  discard", "]#",
      "proc after() =", "  discard"].join("\n") & "\n")
    let report = runGate(root)
    check not report.passed
    check report.violations.mapIt((it.ruleId, it.location)) ==
      @[("QG-BARE-DISCARD", "src/qummy/cookies.nim:8")]
    removeDir(root)

  test "TODO FIXME XXX breach":
    let root = newTmpRoot()
    writeFileAt(root, "src/qummy.nim", [
      "# clean comment about methodology and prefix",
      "let literal = \"TODO FIXME XXX inside string\"",
      "# TODO: clean this up",
      "let a = 1 # FIXME handle edge case",
      "# XXX temporary workaround",
      "#[ TODO inside block comment ]#"].join("\n") & "\n")
    let report = runGate(root)
    check not report.passed
    let todos = report.violations.filterIt(it.ruleId == "QG-TODO")
    check todos.mapIt((it.location, it.actualVsLimit)) == @[
      ("src/qummy.nim:3", "found TODO vs 0 allowed"),
      ("src/qummy.nim:4", "found FIXME vs 0 allowed"),
      ("src/qummy.nim:5", "found XXX vs 0 allowed"),
      ("src/qummy.nim:6", "found TODO vs 0 allowed")]
    removeDir(root)

  test "discover source files recurses subdirectories":
    let root = newTmpRoot()
    writeFileAt(root, "src/qummy.nim", uniqueLines("entry", 5))
    writeFileAt(root, "src/qummy/sub/nested.nim", "proc f() =\n  discard\n")
    let report = runGate(root)
    check report.filesChecked == 2
    check not report.passed
    check report.violations.mapIt((it.ruleId, it.location)) ==
      @[("QG-BARE-DISCARD", "src/qummy/sub/nested.nim:2")]
    removeDir(root)

  test "bare discard on new modules only":
    let root = newTmpRoot()
    # A baseline module with a bare discard is exempt (rule applies to new modules).
    writeFileAt(root, "src/qummy/private/reactor.nim",
      "proc baselineOk() =\n  discard\n  discard helper()\n")
    writeFileAt(root, "src/qummy/cookies.nim", [
      "proc checkCases() =",
      "  discard",                                        # line 2: FAIL
      "  discard parseInt(\"1\")",                        # line 3: FAIL
      "  discard #   ",                                   # line 4: FAIL (empty)
      "  discard \"contains # hash inside string\"",      # line 5: FAIL
      "  if true: discard",                               # line 6: FAIL
      "  discard # intentional no-op on non-fatal error", # line 7: PASS
      "  discard parseInt(\"2\") # best-effort probe",    # line 8: PASS
      "  let discardCount = 10'i64",                      # line 9: PASS
      "  let msg = \"discard is allowed inside a string\"", # line 10: PASS
      "  # discard in a comment is fine",                 # line 11: PASS
      "  let multi = \"\"\"",                             # line 12: PASS
      "discard inside multiline string",                  # line 13: PASS
      "\"\"\"",                                           # line 14: PASS
    ].join("\n") & "\n")
    let report = runGate(root)
    check not report.passed
    let discards = report.violations.filterIt(it.ruleId == "QG-BARE-DISCARD")
    check discards.mapIt(it.location) == @[
      "src/qummy/cookies.nim:2", "src/qummy/cookies.nim:3",
      "src/qummy/cookies.nim:4", "src/qummy/cookies.nim:5",
      "src/qummy/cookies.nim:6"]
    for v in discards: check v.scope == "new"
    removeDir(root)

  test "cli exit codes and output format":
    let root = newTmpRoot()
    writeFileAt(root, "src/qummy.nim", uniqueLines("ok", 10))
    let ok = runCli(@["--root", root])
    check ok.code == 0
    check "quality_gate PASS" in ok.stdout
    writeFileAt(root, "src/qummy/private/listener.nim", "proc f() =\n  discard\n")
    let bad = runCli(@["--root=" & root])
    check bad.code == 1
    check "QG-BARE-DISCARD | src/qummy/private/listener.nim:2 |" in bad.stderr
    check "| new" in bad.stderr
    check runCli(@["--bogus"]).code == 2
    removeDir(root)

  test "python splitlines semantics":
    check pySplitLines("") == newSeq[string]()
    check pySplitLines("a\nb\n") == @["a", "b"]
    check pySplitLines("a\r\nb\rc") == @["a", "b", "c"]
    check parseNimLines("x\n").len == 1

proc branchyProc(name: string, branches: int, base = 0): string =
  ## A proc with `branches` sequential ifs: cyclomatic branches + 1,
  ## cognitive branches, nesting 1.
  result = "proc " & name & "(x: int): int =\n"
  for i in 1 .. branches:
    result.add "  if x == " & $(i + base) & ": result = " & $i & "\n"

suite "complexity ratchet":
  test "metrics match the cxscan counting rules":
    let procs = scanComplexity("src/qummy.nim", branchyProc("busy", 16) &
      "proc nested(x: int) =\n  if x > 0:\n    for i in 0 ..< x:\n" &
      "      if i > 1 and i < 5 and i != 3:\n        echo i\n")
    check procs.len == 2
    check (procs[0].cyclo, procs[0].cognitive, procs[0].nesting) == (17, 16, 1)
    # if(1) + for(2) + if(3) + one `and` run(1) = 7; cyclo 1 + 3 + 2.
    check (procs[1].cyclo, procs[1].cognitive, procs[1].nesting) == (6, 7, 3)

  test "a new over-limit proc fails and a frozen one passes":
    let root = newTmpRoot()
    writeFileAt(root, "src/qummy.nim", branchyProc("busy", 16))
    let fresh = runGate(root)
    check not fresh.passed
    check fresh.violations.mapIt(it.format) ==
      @["QG-COMPLEXITY | src/qummy.nim:1 | busy cognitive 16 vs <= 15 | new"]

    check runCli(@["--root", root, "--write-baseline"]).stdout ==
      "quality_gate: froze 1 procs in tests/complexity_baseline.txt\n" &
      "quality_gate: froze 0 test files in tests/duplication_baseline.txt\n"
    let frozen = runGate(root)
    check frozen.passed
    check frozen.procsFrozen == 1

    # A frozen proc may not grow past its recorded value.
    writeFileAt(root, "src/qummy.nim", branchyProc("busy", 17))
    check runGate(root).violations.mapIt(it.format) == @[
      "QG-COMPLEXITY | src/qummy.nim:1 | busy cognitive 17 vs <= 16 (frozen) | baseline"]

    # A second over-limit proc beside the frozen one is still new.
    writeFileAt(root, "src/qummy.nim",
      branchyProc("busy", 16) & branchyProc("busy", 16, 100) & branchyProc("other", 26, 200))
    check runGate(root).violations.mapIt(it.format) == @[
      "QG-COMPLEXITY | src/qummy.nim:18 | busy cognitive 16 vs <= 15 | new",
      "QG-COMPLEXITY | src/qummy.nim:35 | other cyclomatic 27 vs <= 25 | new",
      "QG-COMPLEXITY | src/qummy.nim:35 | other cognitive 26 vs <= 15 | new"]
    removeDir(root)

suite "test duplication ratchet":
  test "per-file tests duplication ratchets against baseline":
    let root = newTmpRoot()
    writeFileAt(root, "src/qummy.nim", uniqueLines("entry", 30))
    writeFileAt(root, "tests/test_a.nim",
      uniqueLines("t", 30) & "\n" & RepeatedBlock & "\n")
    var report = runGate(root)
    check report.passed
    check report.testDupCounts.len == 0

    # Duplicate the 10-line block in the same test file: 20 duplicated lines.
    writeFileAt(root, "tests/test_a.nim",
      uniqueLines("t", 30) & "\n" & RepeatedBlock & "\n" & RepeatedBlock & "\n")
    report = runGate(root)
    check not report.passed
    check report.testDupCounts["tests/test_a.nim"] == 20
    check report.violations.mapIt(it.format) == @[
      "QG-TEST-DUPLICATION | tests/test_a.nim:32 | 20 duplicated lines vs <= 0 | new"]

    let wrote = runCli(@["--root", root, "--write-baseline"])
    check wrote.code == 0
    check wrote.stdout ==
      "quality_gate: froze 0 procs in tests/complexity_baseline.txt\n" &
      "quality_gate: froze 1 test files in tests/duplication_baseline.txt\n"
    check "tests/test_a.nim 20\n" in readFile(root / DupBaselinePath)
    report = runGate(root)
    check report.passed

    # Growing past the frozen count fails as a baseline violation.
    writeFileAt(root, "tests/test_a.nim",
      uniqueLines("t", 30) & "\n" & RepeatedBlock & "\n" & RepeatedBlock & "\n" &
        RepeatedBlock & "\n")
    report = runGate(root)
    check not report.passed
    check report.violations.mapIt(it.format) == @[
      "QG-TEST-DUPLICATION | tests/test_a.nim:32 | 30 duplicated lines vs <= 20 (baseline) | baseline"]
    removeDir(root)

  test "tests pool does not share windows with src pool":
    let root = newTmpRoot()
    writeFileAt(root, "src/qummy.nim",
      uniqueLines("entry", 30) & "\n" & RepeatedBlock & "\n")
    writeFileAt(root, "tests/test_a.nim",
      uniqueLines("t", 30) & "\n" & RepeatedBlock & "\n")
    let report = runGate(root)
    check report.passed
    check report.duplicatedLines == 0
    check report.testDupCounts.len == 0
    removeDir(root)

suite "unused import canary":
  test "nim warningAsError UnusedImport is not a no-op":
    ## QG-3 canary: `--warningAsError:UnusedImport` fails on an unused import.
    let nimBin = findExe("nim")
    require nimBin.len > 0
    let root = newTmpRoot()
    let canary = root / "unused_import_canary.nim"
    writeFile(canary, "import std/os\n\nproc canary(): int =\n  42\n\necho canary()\n")
    let (output, code) = execCmdEx(quoteShellCommand([nimBin, "check", "--hints:off",
      "--warningAsError:UnusedImport", canary]))
    check code != 0
    check "UnusedImport" in output
    removeDir(root)
