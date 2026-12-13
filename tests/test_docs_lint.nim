## Unit tests for tests/docs_lint.nim.

import std/[os, sequtils, unittest]
import ./docs_lint

suite "docs lint":
  test "handles nested fences and double backtick spans":
    let dir = getTempDir() / ("qummy_dl_" & $getCurrentProcessId())
    createDir(dir)
    let doc = dir / "doc.md"
    writeFile(doc, "````markdown\n" &
      "```nim\n" &
      "let x = \"a — b\"\n" &
      "```\n" &
      "~~~\n" &
      "````\n" &
      "Keep ``foo `bar` — baz`` clean.\n" &
      "Real — dash.\n")
    let prose = proseLines(doc)
    check prose.mapIt(it[0]) == @[7, 8]
    check not hasDash(prose[0][1])
    check hasDash(prose[1][1])
    removeDir(dir)
