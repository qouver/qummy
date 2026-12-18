## Unit tests for tests/api_surface_gate.nim parser and diff classification.

import std/[json, sets, strutils, tables, unittest]
import ./api_surface_gate

proc keys(t: Table[string, string]): HashSet[string] =
  for k in t.keys: result.incl k

proc countHits(lines: seq[string], needle: string): int =
  for line in lines:
    if needle in line: inc result

proc anyHit(lines: seq[string], needles: varargs[string]): bool =
  for line in lines:
    var all = true
    for n in needles:
      if n notin line: all = false
    if all: return true

proc mods(pairs: varargs[(string, Surface)]): Modules =
  for (k, v) in pairs: result[k] = v

suite "api surface gate":
  test "comma grouped object fields":
    let old = parseModule("type\n  Obj* = object\n    a*, b*, c*: int\n")
    check old.types["Obj"].members.keys == toHashSet(["a", "b", "c"])
    let new = parseModule("type\n  Obj* = object\n    a*, b*, c*: string\n")
    check diffModule("m.nim", old, new).failures.countHits("field retyped Obj.") == 3

  test "unexported name in comma object field group stays private":
    let old = parseModule("type\n  Obj* = object\n    a, b*: int\n")
    check old.types["Obj"].members.keys == toHashSet(["b"])

  test "enum member value with spaces":
    let old = parseModule("type\n  Mode* = enum\n    mFast = foo(a, b)\n    mSlow\n")
    check old.types["Mode"].members.keys == toHashSet(["mFast", "mSlow"])
    let gone = parseModule("type\n  Mode* = enum\n    mSlow\n")
    check diffModule("m.nim", old, gone).failures.anyHit("removed Mode.mFast")

  test "routine deprecation lifecycle":
    let old = parseModule("proc foo*(x: int): int = x\n")
    let new = parseModule("proc foo*(x: int): int {.deprecated.} = x\n")
    var d = diffModule("m.nim", old, new)
    check d.failures.len == 0
    check d.deprecations.len == 1
    check "deprecation announced foo" in d.deprecations[0]

    d = diffModule("m.nim", new, old)
    check d.failures.len == 0
    check d.deprecations.len == 1
    check "deprecation lifted foo" in d.deprecations[0]

    let gone = parseModule("proc bar*() = discard\n")
    check diffModule("m.nim", new, gone).failures.anyHit("removed routine foo", "deprecation")

  test "type and value deprecation labels":
    let plain = parseModule("type\n  Foo* = object\n    x*: int\n")
    let marked = parseModule("type\n  Foo* {.deprecated.} = object\n    x*: int\n")
    let reworded = parseModule("type\n  Foo* {.deprecated: \"use Bar\".} = object\n    x*: int\n")
    check "Foo" in marked.types

    var d = diffModule("m.nim", plain, marked)
    check d.failures.len == 0
    check d.deprecations.len == 1
    check "deprecation announced Foo" in d.deprecations[0]

    d = diffModule("m.nim", marked, plain)
    check d.failures.len == 0
    check "deprecation lifted Foo" in d.deprecations[0]

    d = diffModule("m.nim", marked, reworded)
    check d.failures.len == 0
    check "deprecation changed Foo" in d.deprecations[0]

    d = diffModule("m.nim", marked, parseModule(""))
    check d.failures.anyHit("removed type Foo", "deprecation")

    let valPlain = parseModule("const\n  Limit* = 10\n")
    let valDep = parseModule("const\n  Limit* {.deprecated.} = 10\n")
    d = diffModule("m.nim", valPlain, valDep)
    check d.failures.len == 0
    check "deprecation announced Limit" in d.deprecations[0]
    d = diffModule("m.nim", valDep, valPlain)
    check d.failures.len == 0
    check "deprecation lifted Limit" in d.deprecations[0]

  test "deprecated note matches pragma tag only":
    let gone = parseModule("")
    let routine = parseModule("proc oldOne*(deprecatedX: int): int = deprecatedX\n")
    var d = diffModule("m.nim", routine, gone)
    check d.failures.countHits("removed routine oldOne") == 1
    check not d.failures.anyHit("removed routine oldOne", "deprecated at the baseline")

    let changed = parseModule("proc oldOne*(x: string): int = 1\n")
    d = diffModule("m.nim", routine, changed)
    check d.failures.countHits("signature changed oldOne") == 1
    check not d.failures.anyHit("signature changed oldOne", "deprecated at the baseline")

    let value = parseModule("const deprecatedLimit* = 1\n")
    d = diffModule("m.nim", value, gone)
    check d.failures.countHits("removed deprecatedLimit") == 1
    check not d.failures.anyHit("removed deprecatedLimit", "deprecated at the baseline")

    let typ = parseModule("type\n  deprecatedBox* = object\n    x*: int\n")
    d = diffModule("m.nim", typ, gone)
    check d.failures.countHits("removed type deprecatedBox") == 1
    check not d.failures.anyHit("removed type deprecatedBox", "deprecated at the baseline")

    let marked = parseModule("proc oldTwo*() {.deprecated.} = discard\n")
    d = diffModule("m.nim", marked, gone)
    check d.failures.anyHit("removed routine oldTwo", "deprecated at the baseline")

  test "qummy version exemption scoped to metrics":
    let verOld = parseModule("const qummyVersion* = \"0.11.2\"\n")
    let verNew = parseModule("const qummyVersion* = \"0.12.0\"\n")
    var d = diffModule(VersionModule, verOld, verNew)
    check d.failures.len == 0
    check d.additions.anyHit("version constant bumped")

    let retyped = parseModule("const qummyVersion* = 42\n")
    check diffModule(VersionModule, verOld, retyped).failures.anyHit("value changed")
    check diffModule("src/qummy/other.nim", verOld, retyped).failures.anyHit("value changed")

  test "fail closed unknown export shape":
    check parseModule("when defined(posix):\n  const hidden* = 1\n").unknown == @["hidden"]

  test "indented and top level ptr aliases":
    let watch = parseModule(
      "when defined(posix):\n" &
      "  type\n" &
      "    Watch* = ptr WatchObj\n" &
      "      ## doc line\n" &
      "    WatchObj = object\n" &
      "      x: int\n")
    check "Watch" in watch.types
    check watch.types["Watch"].kind == "alias"
    check watch.unknown.len == 0

    let watchRetyped = parseModule(
      "when defined(posix):\n  type\n    Watch* = ref WatchObj\n" &
      "    WatchObj = object\n      x: int\n")
    check diffModule("m.nim", watch, watchRetyped).failures.anyHit("type changed Watch")

    let topAlias = parseModule("type\n  Handle* = ptr HandleObj\n")
    check "Handle" in topAlias.types
    check topAlias.unknown.len == 0

  test "macros generic types and clean control":
    let shapes = parseModule(
      "macro twice*(x: typed): untyped = x\n" &
      "type\n  Box*[T] = object\n    v*: T\n")
    check "twice" in shapes.routines
    check "Box" in shapes.types
    check shapes.types["Box"].members.keys == toHashSet(["v"])

    let old = parseModule("proc foo*(x: int): int = x\n")
    let new = parseModule("proc foo*(x: int): int = x\n")
    let d = diffModule("m.nim", old, new)
    check d.failures.len == 0
    check d.additions.len == 0
    check d.defaultChanges.len == 0
    check d.deprecations.len == 0

  test "crlf line endings parse offsets":
    let surface = parseModule(
      "const A* = 1\r\n" &
      "type\r\n" &
      "  Box* = object\r\n" &
      "    v*: int\r\n" &
      "proc foo*(x: int): int = x\r\n")
    check surface.routines["foo"] == toHashSet(["proc foo*(x: int): int"])
    check surface.unknown.len == 0

  test "relocated symbols with and without reexport":
    let oldRouter = parseModule("type\n  Middleware* = proc(x: int) {.gcsafe.}\n")
    let newTypes = parseModule("type\n  Middleware* = proc(x: int) {.gcsafe.}\n")
    let newRouterReexp = parseModule("import ./server_types\nexport server_types.Middleware\n")
    var d = diffModule("src/qummy/routers.nim", oldRouter, newRouterReexp, mods(
      ("src/qummy/routers.nim", newRouterReexp),
      ("src/qummy/server_types.nim", newTypes)))
    check d.failures.len == 0
    check d.relocated.len == 1

    let newRouterNoExp = parseModule("import ./server_types\n")
    d = diffModule("src/qummy/routers.nim", oldRouter, newRouterNoExp, mods(
      ("src/qummy/routers.nim", newRouterNoExp),
      ("src/qummy/server_types.nim", newTypes)))
    check d.failures.anyHit("removed type Middleware")
    check d.relocated.len == 0

    let newTypesRetyped = parseModule("type\n  Middleware* = proc(x: string) {.gcsafe.}\n")
    d = diffModule("src/qummy/routers.nim", oldRouter, newRouterReexp, mods(
      ("src/qummy/routers.nim", newRouterReexp),
      ("src/qummy/server_types.nim", newTypesRetyped)))
    check d.failures.anyHit("type changed Middleware")
    check d.relocated.len == 0

    let oldMod = parseModule("proc helper*(x: int): int = x\n")
    let newLeaf = parseModule("proc helper*(x: int): int = x\n")
    let newModReexp = parseModule("import ./leaf\nexport helper\n")
    d = diffModule("src/mod.nim", oldMod, newModReexp, mods(
      ("src/mod.nim", newModReexp), ("src/leaf.nim", newLeaf)))
    check d.failures.len == 0
    check d.relocated.len == 1

  test "numeric type suffix does not swallow following proc":
    let surface = parseModule(
      "proc foo*(x: int64 = 0'i64): int = 1\n" &
      "proc bar*(y: int): int = 2\n" &
      "# proc commentedOut*(z: int) = 3\n")
    check surface.routines["foo"] == toHashSet(["proc foo*(x: int64 = 0'i64): int"])
    check surface.routines["bar"] == toHashSet(["proc bar*(y: int): int"])
    check "commentedOut" notin surface.routines
    check surface.unknown.len == 0

  test "header comments and char literals in routine header":
    let surface = parseModule(
      "proc foo*(\n" &
      "  x: int # item 1) foo\n" &
      "): int = 1\n" &
      "proc bar*(\n" &
      "  a: int64 = 0'i64, # default zero )\n" &
      "  #[ block ) comment ]#\n" &
      "  b: uint8 = 0xff'u8,\n" &
      "  c: char = ')',\n" &
      "  d: char = '\\''\n" &
      "): # returns int\n" &
      "  int = 2\n")
    check surface.routines["foo"] == toHashSet(["proc foo*( x: int ): int"])
    check surface.routines["bar"] == toHashSet([
      "proc bar*( a: int64 = 0'i64, b: uint8 = 0xff'u8, " &
      "c: char = ')', d: char = '\\'' ): int"])
    check surface.unknown.len == 0

  test "strip defaults skips quoted delimiters":
    check stripDefaults("proc foo*(sep: string = \", \", b: int = 1): int") ==
      "proc foo*(sep: string, b: int): int"
    check stripDefaults("proc foo*(msg: string = \"a)b\"): int") ==
      "proc foo*(msg: string): int"
    check stripDefaults("proc foo*(msg: string = \"a\\\"b, )c\", x: int64 = 0'i64): int") ==
      "proc foo*(msg: string, x: int64): int"
    check stripDefaults("proc foo*(a: char = ',', b: char = ')', c: char = '\\''): int") ==
      "proc foo*(a: char, b: char, c: char): int"
    check stripDefaults("proc foo*(x: int = 1) {.deprecated: \"use bar(a, b) = 1\".}") ==
      "proc foo*(x: int) {.deprecated: \"use bar(a, b) = 1\".}"

  test "diff module default string with comma and paren":
    let old = parseModule(
      "proc join*(sep: string = \", \", msg: string = \"a)b\", b: int = 1): int = 0\n")
    let newDefault = parseModule(
      "proc join*(sep: string = \"; \", msg: string = \"x)y\", b: int = 2): int = 0\n")
    var d = diffModule("m.nim", old, newDefault)
    check d.failures.len == 0
    check d.defaultChanges.len == 1

    let newRetyped = parseModule(
      "proc join*(sep: string = \", \", msg: string = \"a)b\", b: string = \"1\"): int = 0\n")
    d = diffModule("m.nim", old, newRetyped)
    check d.failures.len == 1
    check d.defaultChanges.len == 0

  test "object field default is not a retype":
    let old = parseModule("type\n  Obj* = object\n    a*: string\n    b*: int\n")
    let new = parseModule(
      "type\n  Obj* = object\n    a*: string = \"x = (y)\"\n    b*: int = 2\n")
    var d = diffModule("m.nim", old, new)
    check d.failures.len == 0
    check d.defaultChanges.len == 2

    let retyped = parseModule("type\n  Obj* = object\n    a*: string\n    b*: int8 = 2\n")
    d = diffModule("m.nim", new, retyped)
    check d.failures.countHits("field retyped Obj.b") == 1

  test "private modules are in scope":
    let public = toHashSet(["src/qummy.nim"])
    let old = mods(("src/qummy/private/common.nim", parseModule("proc a*() = discard\n")))
    let new = mods(("src/qummy/private/common.nim", parseModule("proc a*() = discard\n")))
    let (oldMods, newMods, unlisted) = scopeModules(old, new, public)
    check "src/qummy/private/common.nim" in oldMods
    check "src/qummy/private/common.nim" in newMods
    check unlisted.len == 0

  test "unlisted module present in both trees reported once":
    let public = toHashSet(["src/qummy.nim"])
    let old = mods(("src/qummy.nim", parseModule("")),
                   ("src/qummy/other.nim", parseModule("proc x*(): int = 1\n")))
    let new = mods(("src/qummy.nim", parseModule("")),
                   ("src/qummy/other.nim", parseModule("proc x*(): int = 1\n")))
    let (oldMods, newMods, unlisted) = scopeModules(old, new, public)
    check unlisted == @["src/qummy/other.nim"]
    check "src/qummy/other.nim" notin oldMods
    check "src/qummy/other.nim" notin newMods

  test "exact waivers scoped to baseline ref":
    let waivers = %*{"0.12.0": {"allow": ["m.nim: removed Obj.a"]}}
    var r = applyWaivers(@["m.nim: removed Obj.a"], "0.12.0", waivers)
    check r.remaining.len == 0
    check r.waived == @["m.nim: removed Obj.a"]

    r = applyWaivers(@["m.nim: removed Obj.a", "m.nim: removed Obj.b"], "0.12.0", waivers)
    check r.remaining == @["m.nim: removed Obj.b"]
    check r.waived == @["m.nim: removed Obj.a"]

    r = applyWaivers(@["m.nim: removed Obj.a"], "0.13.0", waivers)
    check r.remaining == @["m.nim: removed Obj.a"]
    check r.waived.len == 0
