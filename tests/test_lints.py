#!/usr/bin/env python3
"""Unit tests for the Python lints in tests/ (lock order)."""

from __future__ import annotations

from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import lock_order_lint as lol


def _write_file(root: Path, rel_path: str, content: str) -> None:
    target = root / rel_path
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(content, encoding="utf-8")


class LockOrderLintTest(unittest.TestCase):
    def test_detects_ufcs_call_to_indented_func(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_file(
                root,
                "src/qummy/a.nim",
                "\n".join(
                    [
                        "when defined(posix):",
                        "  func enqueueResponse(r: int) =",
                        "    withLock r.responseQueueLock:",
                        "      discard",
                        "proc sendPath(r: int) =",
                        "  withLock r.sendQueueLock:",
                        "    r.enqueueResponse()",
                    ]
                )
                + "\n",
            )
            violations, send_n, resp_n = lol.check_lock_order(root, 1, 1)
            self.assertEqual((send_n, resp_n), (1, 1))
            self.assertEqual(len(violations), 1)
            self.assertTrue(
                violations[0].startswith("src/qummy/a.nim:7: call to enqueueResponse()"),
                violations[0],
            )

    def test_preserves_line_numbers_in_sanctioned_dispatch_stream(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_file(
                root,
                "src/qummy/private/stream_registry.nim",
                "\n".join(
                    [
                        "proc takeSend() =",
                        "  withLock r.sendQueueLock:",
                        "    discard",
                        "proc dispatchStream() =",
                        "  withLock r.responseQueueLock:",
                        "    if cond:",
                        "      withLock r.sendQueueLock:",
                        "        discard",
                        "    takeSend()",
                    ]
                )
                + "\n",
            )
            violations, send_n, resp_n = lol.check_lock_order(root, 2, 1)
            self.assertEqual((send_n, resp_n), (2, 1))
            self.assertEqual(len(violations), 1)
            self.assertTrue(
                violations[0].startswith("src/qummy/private/stream_registry.nim:9: call to takeSend()"),
                violations[0],
            )


if __name__ == "__main__":
    unittest.main()
