## Unit tests for tests/port_lint.nim.

import std/[os, sets, tables, unittest]
import ./port_lint

suite "port lint":
  test "ignores comments and strings but keeps code after hash in string":
    let dir = getTempDir() / ("qummy_pl_" & $getCurrentProcessId())
    createDir(dir)
    writeFile(dir / "a.nim", "## Defaults: port=8300\n" &
      "let msg = \"Port(8301)\"\n" &
      "let tag = \"a#b\"; let p = Port(8302)  # Port(8303)\n")
    writeFile(dir / "b.nim", "let p = Port(8300)\nlet q = Port(8301)\n")
    let (owners, outOfRange) = scanPorts(dir)
    check outOfRange.len == 0
    check owners == {8300: ["b.nim"].toHashSet, 8301: ["b.nim"].toHashSet,
      8302: ["a.nim"].toHashSet}.toTable
    removeDir(dir)

  test "keeps code after a triple-quoted string holding quotes and hash":
    let line = "let body = \"\"\"{\"a\":\"#\"}\"\"\"; let srv = Port(8123)"
    check findPorts(stripCode(line)) == @[8123]
    check findPorts(stripCode("let s = \"\"\"a\"\"\"\" # Port(8124)")).len == 0

  test "keeps the triple-quoted fixture port when scanning files":
    let dir = getTempDir() / ("qummy_pl_triple_" & $getCurrentProcessId())
    removeDir(dir)
    createDir(dir)
    writeFile(dir / "a.nim",
      "let body = \"\"\"{\"a\":\"#\"}\"\"\"; let srv = Port(8123)\n")
    let (owners, outOfRange) = scanPorts(dir)
    check outOfRange.len == 0
    check owners == {8123: ["a.nim"].toHashSet}.toTable
    removeDir(dir)

  test "ignores raw strings and char literals but keeps later code":
    let line = "let raw = r\"Port(8125)\"; let ch = '#'; let srv = Port(8126)"
    check findPorts(stripCode(line)) == @[8126]
