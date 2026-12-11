#!/usr/bin/env python3
"""Unit tests for tests/api_surface_gate.py parser and diff classification."""

from __future__ import annotations

from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import api_surface_gate as gate


class ApiSurfaceGateTest(unittest.TestCase):
    def test_comma_grouped_object_fields(self) -> None:
        old = gate.parse_module("type\n  Obj* = object\n    a*, b*, c*: int\n")
        self.assertEqual(set(old.types["Obj"].members), {"a", "b", "c"})

        new = gate.parse_module("type\n  Obj* = object\n    a*, b*, c*: string\n")
        failures, _, _, _ = gate.diff_module("m.nim", old, new)
        self.assertEqual(sum("field retyped Obj." in line for line in failures), 3)

    def test_routine_deprecation_lifecycle(self) -> None:
        old = gate.parse_module("proc foo*(x: int): int = x\n")
        new = gate.parse_module("proc foo*(x: int): int {.deprecated.} = x\n")
        failures, _, _, dep = gate.diff_module("m.nim", old, new)
        self.assertEqual(failures, [])
        self.assertEqual(len(dep), 1)
        self.assertIn("deprecation announced foo", dep[0])

        lifted_f, _, _, lifted_dep = gate.diff_module("m.nim", new, old)
        self.assertEqual(lifted_f, [])
        self.assertEqual(len(lifted_dep), 1)
        self.assertIn("deprecation lifted foo", lifted_dep[0])

        gone = gate.parse_module("proc bar*() = discard\n")
        failures, _, _, _ = gate.diff_module("m.nim", new, gone)
        self.assertTrue(
            any("removed routine foo" in line and "deprecation" in line for line in failures)
        )

    def test_type_and_value_deprecation_labels(self) -> None:
        plain = gate.parse_module("type\n  Foo* = object\n    x*: int\n")
        marked = gate.parse_module("type\n  Foo* {.deprecated.} = object\n    x*: int\n")
        reworded = gate.parse_module(
            'type\n  Foo* {.deprecated: "use Bar".} = object\n    x*: int\n'
        )
        self.assertIn("Foo", marked.types)

        failures, _, _, dep = gate.diff_module("m.nim", plain, marked)
        self.assertEqual(failures, [])
        self.assertEqual(len(dep), 1)
        self.assertIn("deprecation announced Foo", dep[0])

        failures, _, _, dep = gate.diff_module("m.nim", marked, plain)
        self.assertEqual(failures, [])
        self.assertIn("deprecation lifted Foo", dep[0])

        failures, _, _, dep = gate.diff_module("m.nim", marked, reworded)
        self.assertEqual(failures, [])
        self.assertIn("deprecation changed Foo", dep[0])

        failures, _, _, _ = gate.diff_module("m.nim", marked, gate.parse_module(""))
        self.assertTrue(
            any("removed type Foo" in line and "deprecation" in line for line in failures)
        )

        val_plain = gate.parse_module("const\n  Limit* = 10\n")
        val_dep = gate.parse_module("const\n  Limit* {.deprecated.} = 10\n")
        failures, _, _, dep = gate.diff_module("m.nim", val_plain, val_dep)
        self.assertEqual(failures, [])
        self.assertIn("deprecation announced Limit", dep[0])
        failures, _, _, dep = gate.diff_module("m.nim", val_dep, val_plain)
        self.assertEqual(failures, [])
        self.assertIn("deprecation lifted Limit", dep[0])

    def test_qummy_version_exemption_scoped_to_metrics(self) -> None:
        ver_old = gate.parse_module('const qummyVersion* = "0.11.2"\n')
        ver_new = gate.parse_module('const qummyVersion* = "0.12.0"\n')
        failures, additions, _, _ = gate.diff_module(gate.VERSION_MODULE, ver_old, ver_new)
        self.assertEqual(failures, [])
        self.assertTrue(any("version constant bumped" in line for line in additions))

        retyped = gate.parse_module("const qummyVersion* = 42\n")
        failures, _, _, _ = gate.diff_module(gate.VERSION_MODULE, ver_old, retyped)
        self.assertTrue(any("value changed" in line for line in failures))

        failures, _, _, _ = gate.diff_module("src/qummy/other.nim", ver_old, retyped)
        self.assertTrue(any("value changed" in line for line in failures))

    def test_fail_closed_unknown_export_shape(self) -> None:
        guarded = gate.parse_module("when defined(posix):\n  const hidden* = 1\n")
        self.assertEqual(guarded.unknown, ["hidden"])

    def test_indented_and_top_level_ptr_aliases(self) -> None:
        watch = gate.parse_module(
            "when defined(posix):\n"
            "  type\n"
            "    Watch* = ptr WatchObj\n"
            "      ## doc line\n"
            "    WatchObj = object\n"
            "      x: int\n"
        )
        self.assertIn("Watch", watch.types)
        self.assertEqual(watch.types["Watch"].kind, "alias")
        self.assertEqual(watch.unknown, [])

        watch_retyped = gate.parse_module(
            "when defined(posix):\n  type\n    Watch* = ref WatchObj\n"
            "    WatchObj = object\n      x: int\n"
        )
        failures, _, _, _ = gate.diff_module("m.nim", watch, watch_retyped)
        self.assertTrue(any("type changed Watch" in line for line in failures))

        top_alias = gate.parse_module("type\n  Handle* = ptr HandleObj\n")
        self.assertIn("Handle", top_alias.types)
        self.assertEqual(top_alias.unknown, [])

    def test_macros_generic_types_and_clean_control(self) -> None:
        shapes = gate.parse_module(
            "macro twice*(x: typed): untyped = x\n"
            "type\n  Box*[T] = object\n    v*: T\n"
        )
        self.assertIn("twice", shapes.routines)
        self.assertIn("Box", shapes.types)
        self.assertEqual(set(shapes.types["Box"].members), {"v"})

        old = gate.parse_module("proc foo*(x: int): int = x\n")
        new = gate.parse_module("proc foo*(x: int): int = x\n")
        failures, additions, defaults, dep = gate.diff_module("m.nim", old, new)
        self.assertEqual((failures, additions, defaults, dep), ([], [], [], []))

    def test_crlf_line_endings_parse_offsets(self) -> None:
        src = (
            "const A* = 1\r\n"
            "type\r\n"
            "  Box* = object\r\n"
            "    v*: int\r\n"
            "proc foo*(x: int): int = x\r\n"
        )
        surface = gate.parse_module(src)
        self.assertEqual(surface.routines["foo"], {"proc foo*(x: int): int"})
        self.assertEqual(surface.unknown, [])

    def test_relocated_symbols_with_and_without_reexport(self) -> None:
        old_router = gate.parse_module("type\n  Middleware* = proc(x: int) {.gcsafe.}\n")
        new_types = gate.parse_module("type\n  Middleware* = proc(x: int) {.gcsafe.}\n")
        new_router_reexp = gate.parse_module(
            "import ./server_types\nexport server_types.Middleware\n"
        )
        rel: list[str] = []
        failures, _, _, _ = gate.diff_module(
            "src/qummy/routers.nim",
            old_router,
            new_router_reexp,
            new_modules={
                "src/qummy/routers.nim": new_router_reexp,
                "src/qummy/server_types.nim": new_types,
            },
            relocated=rel,
        )
        self.assertEqual(failures, [])
        self.assertEqual(len(rel), 1)

        new_router_no_exp = gate.parse_module("import ./server_types\n")
        rel = []
        failures, _, _, _ = gate.diff_module(
            "src/qummy/routers.nim",
            old_router,
            new_router_no_exp,
            new_modules={
                "src/qummy/routers.nim": new_router_no_exp,
                "src/qummy/server_types.nim": new_types,
            },
            relocated=rel,
        )
        self.assertTrue(any("removed type Middleware" in line for line in failures))
        self.assertEqual(rel, [])

        new_types_retyped = gate.parse_module(
            "type\n  Middleware* = proc(x: string) {.gcsafe.}\n"
        )
        rel = []
        failures, _, _, _ = gate.diff_module(
            "src/qummy/routers.nim",
            old_router,
            new_router_reexp,
            new_modules={
                "src/qummy/routers.nim": new_router_reexp,
                "src/qummy/server_types.nim": new_types_retyped,
            },
            relocated=rel,
        )
        self.assertTrue(any("type changed Middleware" in line for line in failures))
        self.assertEqual(rel, [])

        old_mod = gate.parse_module("proc helper*(x: int): int = x\n")
        new_leaf = gate.parse_module("proc helper*(x: int): int = x\n")
        new_mod_reexp = gate.parse_module("import ./leaf\nexport helper\n")
        rel = []
        failures, _, _, _ = gate.diff_module(
            "src/mod.nim",
            old_mod,
            new_mod_reexp,
            new_modules={"src/mod.nim": new_mod_reexp, "src/leaf.nim": new_leaf},
            relocated=rel,
        )
        self.assertEqual(failures, [])
        self.assertEqual(len(rel), 1)

    def test_numeric_type_suffix_does_not_swallow_following_proc(self) -> None:
        src = (
            "proc foo*(x: int64 = 0'i64): int = 1\n"
            "proc bar*(y: int): int = 2\n"
            "# proc commentedOut*(z: int) = 3\n"
        )
        surface = gate.parse_module(src)
        self.assertEqual(surface.routines["foo"], {"proc foo*(x: int64 = 0'i64): int"})
        self.assertEqual(surface.routines["bar"], {"proc bar*(y: int): int"})
        self.assertNotIn("commentedOut", surface.routines)
        self.assertEqual(surface.unknown, [])

    def test_header_comments_and_char_literals_in_routine_header(self) -> None:
        src = (
            "proc foo*(\n"
            "  x: int # item 1) foo\n"
            "): int = 1\n"
            "proc bar*(\n"
            "  a: int64 = 0'i64, # default zero )\n"
            "  #[ block ) comment ]#\n"
            "  b: uint8 = 0xff'u8,\n"
            "  c: char = ')',\n"
            "  d: char = '\\''\n"
            "): # returns int\n"
            "  int = 2\n"
        )
        surface = gate.parse_module(src)
        self.assertEqual(surface.routines["foo"], {"proc foo*( x: int ): int"})
        self.assertEqual(
            surface.routines["bar"],
            {
                "proc bar*( a: int64 = 0'i64, b: uint8 = 0xff'u8, "
                "c: char = ')', d: char = '\\'' ): int"
            },
        )
        self.assertEqual(surface.unknown, [])

    def test_strip_defaults_skips_quoted_delimiters(self) -> None:
        self.assertEqual(
            gate.strip_defaults('proc foo*(sep: string = ", ", b: int = 1): int'),
            "proc foo*(sep: string, b: int): int",
        )
        self.assertEqual(
            gate.strip_defaults('proc foo*(msg: string = "a)b"): int'),
            "proc foo*(msg: string): int",
        )
        self.assertEqual(
            gate.strip_defaults(
                'proc foo*(msg: string = "a\\"b, )c", x: int64 = 0\'i64): int'
            ),
            "proc foo*(msg: string, x: int64): int",
        )
        self.assertEqual(
            gate.strip_defaults(
                "proc foo*(a: char = ',', b: char = ')', c: char = '\\''): int"
            ),
            "proc foo*(a: char, b: char, c: char): int",
        )
        self.assertEqual(
            gate.strip_defaults(
                'proc foo*(x: int = 1) {.deprecated: "use bar(a, b) = 1".}'
            ),
            'proc foo*(x: int) {.deprecated: "use bar(a, b) = 1".}',
        )

    def test_diff_module_default_string_with_comma_and_paren(self) -> None:
        old = gate.parse_module(
            'proc join*(sep: string = ", ", msg: string = "a)b", b: int = 1): int = 0\n'
        )
        new_default = gate.parse_module(
            'proc join*(sep: string = "; ", msg: string = "x)y", b: int = 2): int = 0\n'
        )
        failures, _, defaults, _ = gate.diff_module("m.nim", old, new_default)
        self.assertEqual(failures, [])
        self.assertEqual(len(defaults), 1)

        new_retyped = gate.parse_module(
            'proc join*(sep: string = ", ", msg: string = "a)b", b: string = "1"): int = 0\n'
        )
        failures, _, defaults, _ = gate.diff_module("m.nim", old, new_retyped)
        self.assertEqual(len(failures), 1)
        self.assertEqual(defaults, [])

    def test_object_field_default_is_not_a_retype(self) -> None:
        old = gate.parse_module('type\n  Obj* = object\n    a*: string\n    b*: int\n')
        new = gate.parse_module(
            'type\n  Obj* = object\n    a*: string = "x = (y)"\n    b*: int = 2\n'
        )
        failures, _, defaults, _ = gate.diff_module("m.nim", old, new)
        self.assertEqual(failures, [])
        self.assertEqual(len(defaults), 2)

        retyped = gate.parse_module('type\n  Obj* = object\n    a*: string\n    b*: int8 = 2\n')
        failures, _, defaults, _ = gate.diff_module("m.nim", new, retyped)
        self.assertEqual(sum("field retyped Obj.b" in line for line in failures), 1)

    def test_exact_waivers_scoped_to_baseline_ref(self) -> None:
        waivers = {"0.12.0": {"allow": ["m.nim: removed Obj.a"]}}
        rem, waived = gate.apply_waivers(["m.nim: removed Obj.a"], "0.12.0", waivers)
        self.assertEqual(rem, [])
        self.assertEqual(waived, ["m.nim: removed Obj.a"])

        rem, waived = gate.apply_waivers(
            ["m.nim: removed Obj.a", "m.nim: removed Obj.b"], "0.12.0", waivers
        )
        self.assertEqual(rem, ["m.nim: removed Obj.b"])
        self.assertEqual(waived, ["m.nim: removed Obj.a"])

        rem, waived = gate.apply_waivers(["m.nim: removed Obj.a"], "0.13.0", waivers)
        self.assertEqual(rem, ["m.nim: removed Obj.a"])
        self.assertEqual(waived, [])


if __name__ == "__main__":
    unittest.main()
