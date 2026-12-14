## Unit tests for tests/requirements_lint.nim.

import std/[os, strutils, tables, unittest]
import ./requirements_lint

suite "requirements lint":
  test "closes multiline docstring ending on text line":
    let dir = getTempDir() / ("qummy_rl_" & $getCurrentProcessId())
    createDir(dir)
    let sample = dir / "test_sample.py"
    writeFile(sample, "\"\"\"Checks QG-3.\nCloses on non-empty line.\"\"\"\nbody_ref = \"SEC-999\"\n")
    let families = idFamilies({"QG-3": "QG-3", "SEC-1": "SEC-1"}.toTable)
    check headerLines(sample).len == 2
    check citedIds(sample, families) == @[(1, "QG-3")]
    removeDir(dir)

  test "derives id families from registry":
    let lookup = loadRegistry(Root / "docs" / "REQUIREMENTS.md")
    check lookup.len == 91
    let families = idFamilies(lookup)
    check citations("AUD-SEC-04", families).len > 0
    check citations("SR-1", families).len == 0
    check citations("DRY-2", families).len == 0

  test "dependency pins agree with pins.txt":
    check pinMismatches().len == 0
    let dir = getTempDir() / ("qummy_pins_" & $getCurrentProcessId())
    createDir(dir / "docs")
    createDir(dir / PinsPath.parentDir)
    let sha = repeat('a', 40)
    writeFile(dir / PinsPath,
      "# list\nruntime zippy@1.2.3 " & sha & "\ntest jsony@1.1.6 0123abc\n")
    writeFile(dir / "docs" / "DEPENDENCIES.md", "| zippy | >= 1.2.3 | 1.2.3 | `" & sha &
      "` | MIT |\n| jsony (test-only) | >= 1 | 1.1.5 | `0123abc` | MIT |\n")
    writeFile(dir / "CONTRIBUTING.md", "nimble install \"zippy@1.2.2\" xzippy@9\n")
    check pinMismatches(dir) == @[
      PinsPath & ": jsony has no vetted commit SHA",
      "CONTRIBUTING.md:1: zippy@1.2.2 (pins.txt: 1.2.3)",
      "docs/DEPENDENCIES.md:2: CI pin jsony 1.1.5 (pins.txt: 1.1.6)"]
    writeFile(dir / "docs" / "DEPENDENCIES.md", "| zippy | >= 1 | 1.2.3 | `" &
      repeat('b', 40) & "` | MIT |\n| jsony | >= 1 | 1.1.6 | `0123abc` | MIT |\n")
    writeFile(dir / "CONTRIBUTING.md", "")
    check pinMismatches(dir) == @[
      PinsPath & ": jsony has no vetted commit SHA",
      "docs/DEPENDENCIES.md:1: vetted commit of zippy differs from pins.txt"]
    removeDir(dir)
