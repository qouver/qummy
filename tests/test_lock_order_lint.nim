## Unit tests for tests/lock_order_lint.nim.

import std/[options, os, strutils, unittest]
import ./lock_order_lint

proc newTmpRoot(tag: string): string =
  result = getTempDir() / ("qummy_lol_" & tag & "_" & $getCurrentProcessId())
  removeDir(result)
  createDir(result)

proc writeFileAt(root, relPath, content: string) =
  let target = root / relPath
  createDir(target.parentDir)
  writeFile(target, content)

suite "lock order lint":
  test "detects ufcs call to indented func":
    let root = newTmpRoot("ufcs")
    writeFileAt(root, "src/qummy/a.nim", [
      "when defined(posix):",
      "  func enqueueResponse(r: int) =",
      "    withLock r.responseQueueLock:",
      "      discard",
      "proc sendPath(r: int) =",
      "  withLock r.sendQueueLock:",
      "    r.enqueueResponse()"].join("\n") & "\n")
    let (violations, sendSites, responseSites) = checkLockOrder(root, some(1), some(1))
    check (sendSites, responseSites) == (1, 1)
    check violations.len == 1
    check violations[0].startsWith("src/qummy/a.nim:7: call to enqueueResponse()")
    removeDir(root)

  test "preserves line numbers in sanctioned dispatch stream":
    let root = newTmpRoot("sanctioned")
    writeFileAt(root, "src/qummy/private/stream_registry.nim", [
      "proc takeSend() =",
      "  withLock r.sendQueueLock:",
      "    discard",
      "proc dispatchStream() =",
      "  withLock r.responseQueueLock:",
      "    if cond:",
      "      withLock r.sendQueueLock:",
      "        discard",
      "    takeSend()"].join("\n") & "\n")
    let (violations, sendSites, responseSites) = checkLockOrder(root, some(2), some(1))
    check (sendSites, responseSites) == (2, 1)
    check violations.len == 1
    check violations[0].startsWith(
      "src/qummy/private/stream_registry.nim:9: call to takeSend()")
    removeDir(root)

  test "sees a call after a triple-quoted string holding quotes and hash":
    let root = newTmpRoot("triple")
    writeFileAt(root, "src/qummy/a.nim", [
      "proc enqueueResponse(r: int) =",
      "  withLock r.responseQueueLock:",
      "    discard",
      "proc sendPath(r: int) =",
      "  withLock r.sendQueueLock:",
      "    let body = \"\"\"{\"a\":\"#\"}\"\"\"; r.enqueueResponse()"].join("\n") & "\n")
    let (violations, _, _) = checkLockOrder(root, some(1), some(1))
    check violations.len == 1 and
      violations[0].startsWith("src/qummy/a.nim:6: call to enqueueResponse()")
    removeDir(root)
