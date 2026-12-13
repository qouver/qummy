#!/usr/bin/env python3
"""Unit tests for the Python lints in tests/ (lock order, requirements, ports, docs)."""

from __future__ import annotations

from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import docs_lint as dl
import lock_order_lint as lol
import port_lint as pl
import requirements_lint as rl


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


class RequirementsLintTest(unittest.TestCase):
    def test_closes_multiline_docstring_ending_on_text_line(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            sample = Path(tmp) / "test_sample.py"
            sample.write_text(
                '"""Checks QG-3.\n'
                'Closes on non-empty line."""\n'
                'body_ref = "SEC-999"\n',
                encoding="utf-8",
            )
            pattern = rl.build_id_pattern({"QG-3": "QG-3", "SEC-1": "SEC-1"})
            self.assertEqual(len(rl.header_lines(sample)), 2)
            self.assertEqual(rl.cited_ids(sample, pattern), [(1, "QG-3")])

    def test_derives_id_families_from_registry(self) -> None:
        lookup = rl.load_registry(rl.REGISTRY)
        self.assertEqual(len(lookup), 91)
        pattern = rl.build_id_pattern(lookup)
        self.assertIsNotNone(pattern.search("AUD-SEC-04"))
        self.assertIsNone(pattern.search("SR-1"))
        self.assertIsNone(pattern.search("DRY-2"))


class PortLintTest(unittest.TestCase):
    def test_ignores_comments_and_strings_but_keeps_code_after_hash_in_string(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tests_dir = Path(tmp)
            _write_file(
                tests_dir,
                "a.nim",
                '## Defaults: port=8300\n'
                'let msg = "Port(8301)"\n'
                'let tag = "a#b"; let p = Port(8302)  # Port(8303)\n',
            )
            _write_file(tests_dir, "b.nim", "let p = Port(8300)\nlet q = Port(8301)\n")
            owners, out_of_range = pl.scan_ports(tests_dir)
            self.assertEqual(out_of_range, [])
            self.assertEqual(
                owners,
                {8300: {"b.nim"}, 8301: {"b.nim"}, 8302: {"a.nim"}},
            )


class DocsLintTest(unittest.TestCase):
    def test_handles_nested_fences_and_double_backtick_spans(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            doc = Path(tmp) / "doc.md"
            doc.write_text(
                "````markdown\n"
                "```nim\n"
                'let x = "a — b"\n'
                "```\n"
                "~~~\n"
                "````\n"
                "Keep ``foo `bar` — baz`` clean.\n"
                "Real — dash.\n",
                encoding="utf-8",
            )
            prose = dl.prose_lines(doc)
            self.assertEqual([num for num, _ in prose], [7, 8])
            self.assertIsNone(dl.DASH.search(prose[0][1]))
            self.assertIsNotNone(dl.DASH.search(prose[1][1]))



if __name__ == "__main__":
    unittest.main()
