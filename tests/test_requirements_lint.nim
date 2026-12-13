## Unit tests for tests/requirements_lint.nim.

import std/[os, tables, unittest]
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
