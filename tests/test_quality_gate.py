#!/usr/bin/env python3
"""Unit tests for tests/quality_gate.py and the QG-3 unused-import compiler canary."""

from __future__ import annotations

from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import docs_lint as dl
import lock_order_lint as lol
import port_lint as pl
import quality_gate as qg
import requirements_lint as rl


def _write_file(root: Path, rel_path: str, content: str) -> None:
    target = root / rel_path
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(content, encoding="utf-8")


def _unique_lines(prefix: str, count: int) -> str:
    return "\n".join(f"let {prefix}_{i} = {i}" for i in range(1, count + 1)) + "\n"


REPEATED_BLOCK = "\n".join(
    [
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
    ]
)


class QualityGateRulesTest(unittest.TestCase):
    def test_clean_tree_passes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_file(root, "src/qummy.nim", _unique_lines("entry", 20))
            _write_file(root, "src/qummy/private/reactor.nim", _unique_lines("reactor", 20))
            _write_file(
                root,
                "src/qummy/private/listener.nim",
                "proc listenOk() =\n  discard # OS may reject IPV6_V6ONLY\n",
            )

            report = qg.run_gate(root)
            self.assertTrue(report.passed, report.violations)
            self.assertEqual(report.files_checked, 3)
            self.assertEqual(report.duplicated_lines, 0)
            self.assertEqual(report.duplication_pct, 0.0)

    def test_file_length_baseline_and_new_ceilings(self) -> None:
        qummy_limit = qg.BASELINE_FILE_LIMITS["src/qummy.nim"]
        reactor_limit = qg.BASELINE_FILE_LIMITS["src/qummy/private/reactor.nim"]
        routers_limit = qg.BASELINE_FILE_LIMITS["src/qummy/routers.nim"]
        new_limit = qg.NEW_MODULE_MAX_LINES

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # Exact ceiling values must pass.
            _write_file(root, "src/qummy.nim", _unique_lines("q", qummy_limit))
            _write_file(root, "src/qummy/private/reactor.nim", _unique_lines("r", reactor_limit))
            _write_file(root, "src/qummy/routers.nim", _unique_lines("rt", routers_limit))
            _write_file(root, "src/qummy/private/listener.nim", _unique_lines("l", new_limit))
            _write_file(root, "src/qummy/middlewares.nim", _unique_lines("mw", new_limit))

            report = qg.run_gate(root)
            self.assertTrue(report.passed, report.violations)

            # One line over each ceiling must fail with matching scope.
            _write_file(root, "src/qummy.nim", _unique_lines("q", qummy_limit + 1))
            _write_file(root, "src/qummy/private/reactor.nim", _unique_lines("r", reactor_limit + 1))
            _write_file(root, "src/qummy/routers.nim", _unique_lines("rt", routers_limit + 1))
            _write_file(root, "src/qummy/private/listener.nim", _unique_lines("l", new_limit + 1))
            _write_file(root, "src/qummy/future_mod.nim", _unique_lines("fm", new_limit + 1))

            report = qg.run_gate(root)
            self.assertFalse(report.passed)
            by_loc = {v.location: v for v in report.violations if v.rule_id == "QG-FILE-LENGTH"}
            qummy_over = f"src/qummy.nim:{qummy_limit + 1}"
            reactor_over = f"src/qummy/private/reactor.nim:{reactor_limit + 1}"
            routers_over = f"src/qummy/routers.nim:{routers_limit + 1}"
            listener_over = f"src/qummy/private/listener.nim:{new_limit + 1}"
            future_over = f"src/qummy/future_mod.nim:{new_limit + 1}"
            self.assertEqual(
                set(by_loc.keys()),
                {
                    qummy_over,
                    reactor_over,
                    routers_over,
                    listener_over,
                    future_over,
                },
            )
            self.assertEqual(by_loc[qummy_over].scope, "baseline")
            self.assertEqual(by_loc[reactor_over].scope, "baseline")
            self.assertEqual(by_loc[routers_over].scope, "baseline")
            self.assertEqual(by_loc[listener_over].scope, "new")
            self.assertEqual(by_loc[future_over].scope, "new")

    def test_duplication_breach_at_or_above_threshold(self) -> None:
        # Cross-file duplication >= 3.0% (20 duplicated lines out of 200 = 10.0%).
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_file(
                root,
                "src/qummy.nim",
                _unique_lines("a", 90) + "\n# leading comment\n" + REPEATED_BLOCK + "\n",
            )
            # Re-indent and interleave blank/comment lines in second copy: still matches!
            spaced_copy = "\n".join(
                f"  {line}  # inline note" if idx % 2 == 0 else f"\n    {line}"
                for idx, line in enumerate(REPEATED_BLOCK.splitlines())
            )
            _write_file(
                root,
                "src/qummy/helpers.nim",
                _unique_lines("b", 90) + "\n" + spaced_copy + "\n",
            )

            report = qg.run_gate(root)
            self.assertFalse(report.passed)
            self.assertGreaterEqual(report.duplication_pct, 3.0)
            dup_violations = [v for v in report.violations if v.rule_id == "QG-DUPLICATION"]
            self.assertEqual(len(dup_violations), 2)
            for v in dup_violations:
                parts = v.format().split(" | ")
                self.assertEqual(len(parts), 4)
                self.assertEqual(parts[0], "QG-DUPLICATION")

    def test_duplication_passes_below_threshold(self) -> None:
        # Duplication strictly below 3.0% (20 duplicated lines out of 720 = 2.78%) must pass.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_file(
                root,
                "src/qummy.nim",
                _unique_lines("p", 350) + "\n" + REPEATED_BLOCK + "\n",
            )
            _write_file(
                root,
                "src/qummy/helpers.nim",
                _unique_lines("q", 350) + "\n" + REPEATED_BLOCK + "\n",
            )

            report = qg.run_gate(root)
            self.assertTrue(report.passed, report.violations)
            self.assertGreater(report.duplication_pct, 0.0)
            self.assertLess(report.duplication_pct, 3.0)

    def test_duplication_excludes_comment_blocks(self) -> None:
        # Identical 12-line comment blocks must NOT count as duplicated code.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            comment_block = "\n".join(f"# repeated doc line {i}" for i in range(12)) + "\n"
            _write_file(root, "src/qummy.nim", comment_block + _unique_lines("c", 20))
            _write_file(root, "src/qummy/helpers.nim", comment_block + _unique_lines("d", 20))

            report = qg.run_gate(root)
            self.assertTrue(report.passed, report.violations)
            self.assertEqual(report.duplicated_lines, 0)

    def test_empty_source_tree_triggers_qg_config(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            report = qg.run_gate(Path(tmp))
            self.assertFalse(report.passed)
            self.assertEqual(report.files_checked, 0)
            self.assertEqual([v.rule_id for v in report.violations], ["QG-CONFIG"])

    def test_nested_block_comments(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_file(
                root,
                "src/qummy/cookies.nim",
                "\n".join(
                    [
                        "#[ outer",
                        "  #[ inner",
                        "    discard",
                        "  ]#",
                        "  discard",
                        "]#",
                        "proc after() =",
                        "  discard",
                    ]
                )
                + "\n",
            )
            report = qg.run_gate(root)
            self.assertFalse(report.passed)
            self.assertEqual(
                [(v.rule_id, v.location) for v in report.violations],
                [("QG-BARE-DISCARD", "src/qummy/cookies.nim:8")],
            )

    def test_todo_fixme_xxx_breach(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_file(
                root,
                "src/qummy.nim",
                "\n".join(
                    [
                        "# clean comment about methodology and prefix",
                        'let literal = "TODO FIXME XXX inside string"',
                        "# TODO: clean this up",
                        "let a = 1 # FIXME handle edge case",
                        "# XXX temporary workaround",
                        "#[ TODO inside block comment ]#",
                    ]
                )
                + "\n",
            )

            report = qg.run_gate(root)
            self.assertFalse(report.passed)
            todo_violations = [v for v in report.violations if v.rule_id == "QG-TODO"]
            self.assertEqual(
                [(v.location, v.actual_vs_limit) for v in todo_violations],
                [
                    ("src/qummy.nim:3", "found TODO vs 0 allowed"),
                    ("src/qummy.nim:4", "found FIXME vs 0 allowed"),
                    ("src/qummy.nim:5", "found XXX vs 0 allowed"),
                    ("src/qummy.nim:6", "found TODO vs 0 allowed"),
                ],
            )

    def test_discover_source_files_recurses_subdirectories(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_file(root, "src/qummy.nim", _unique_lines("entry", 5))
            _write_file(root, "src/qummy/sub/nested.nim", "proc f() =\n  discard\n")

            report = qg.run_gate(root)
            self.assertEqual(report.files_checked, 2)
            self.assertFalse(report.passed)
            self.assertEqual(
                [(v.rule_id, v.location) for v in report.violations],
                [("QG-BARE-DISCARD", "src/qummy/sub/nested.nim:2")],
            )

    def test_bare_discard_on_new_modules_only(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # Baseline module with bare discard is exempt (rule applies to new modules).
            _write_file(
                root,
                "src/qummy/private/reactor.nim",
                "proc baselineOk() =\n  discard\n  discard helper()\n",
            )
            # New module mixing bad and good cases.
            _write_file(
                root,
                "src/qummy/cookies.nim",
                "\n".join(
                    [
                        "proc checkCases() =",
                        "  discard",  # line 2: FAIL
                        "  discard parseInt(\"1\")",  # line 3: FAIL
                        "  discard #   ",  # line 4: FAIL (empty explanation)
                        '  discard "contains # hash inside string"',  # line 5: FAIL
                        "  if true: discard",  # line 6: FAIL
                        "  discard # intentional no-op on non-fatal error",  # line 7: PASS
                        "  discard parseInt(\"2\") # best-effort probe",  # line 8: PASS
                        "  let discardCount = 10'i64",  # line 9: PASS
                        '  let msg = "discard is allowed inside a string"',  # line 10: PASS
                        "  # discard in a comment is fine",  # line 11: PASS
                        '  let multi = """',  # line 12: PASS
                        "discard inside multiline string",  # line 13: PASS
                        '"""',  # line 14: PASS
                    ]
                )
                + "\n",
            )

            report = qg.run_gate(root)
            self.assertFalse(report.passed)
            discard_violations = [
                v for v in report.violations if v.rule_id == "QG-BARE-DISCARD"
            ]
            self.assertEqual(
                [v.location for v in discard_violations],
                [
                    "src/qummy/cookies.nim:2",
                    "src/qummy/cookies.nim:3",
                    "src/qummy/cookies.nim:4",
                    "src/qummy/cookies.nim:5",
                    "src/qummy/cookies.nim:6",
                ],
            )
            for v in discard_violations:
                self.assertEqual(v.scope, "new")

    def test_cli_exit_codes_and_output_format(self) -> None:
        script = Path(__file__).resolve().parent / "quality_gate.py"
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_file(root, "src/qummy.nim", _unique_lines("ok", 10))
            ok = subprocess.run(
                [sys.executable, str(script), "--root", str(root)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(ok.returncode, 0, ok.stderr)
            self.assertIn("quality_gate PASS", ok.stdout)

            _write_file(root, "src/qummy/private/listener.nim", "proc f() =\n  discard\n")
            bad = subprocess.run(
                [sys.executable, str(script), "--root", str(root)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(bad.returncode, 1)
            self.assertIn("QG-BARE-DISCARD | src/qummy/private/listener.nim:2 |", bad.stderr)
            self.assertIn("| new", bad.stderr)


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


class UnusedImportCanaryTest(unittest.TestCase):
    def test_nim_warning_as_error_unused_import_is_not_a_noop(self) -> None:
        """QG-3 canary: prove `--warningAsError:UnusedImport` fails on an unused import."""
        nim_bin = shutil.which("nim")
        self.assertIsNotNone(nim_bin, "nim compiler must be on PATH for QG-3 canary test")

        with tempfile.TemporaryDirectory() as tmp:
            canary = Path(tmp) / "unused_import_canary.nim"
            canary.write_text(
                "import std/os\n\nproc canary(): int =\n  42\n\necho canary()\n",
                encoding="utf-8",
            )
            result = subprocess.run(
                [
                    nim_bin,
                    "check",
                    "--hints:off",
                    "--warningAsError:UnusedImport",
                    str(canary),
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            combined = result.stdout + "\n" + result.stderr
            self.assertNotEqual(
                result.returncode,
                0,
                f"Expected nim check to fail on unused import, got exit 0:\n{combined}",
            )
            self.assertIn(
                "UnusedImport",
                combined,
                f"Expected UnusedImport diagnostic in compiler output:\n{combined}",
            )


if __name__ == "__main__":
    unittest.main()
