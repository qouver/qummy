# Migrating from Mummy to Qummy

Qummy 0.5.0 renamed the module. The API is otherwise unchanged; this is a
mechanical rename plus a dependency swap.

## The rename

| Before | After |
| --- | --- |
| `import mummy` | `import qummy` |
| `import mummy/routers` | `import qummy/routers` |
| `import mummy/multipart` | `import qummy/multipart` |
| `import mummy/fileloggers` | `import qummy/fileloggers` |
| `MummyError` | `QummyError` |
| `requires "mummy"` (or a vendored path) | `requires "qummy"` |

## Never install both

Qummy ships no `mummy` module. A leftover `import mummy` therefore either fails
to compile (only Qummy installed) or silently resolves to upstream Mummy 0.4.8
(both installed), receive-buffer bug included. That second case compiles and
runs, which is why it is worth checking.

Remove `mummy` from your dependencies in the same change, then before you ship:

```
grep -rn "import mummy\|requires \"mummy\"" .
```

## One release at a time

Nothing else in the API changed between 0.4.8 and 0.6.x beyond the items in
[CHANGELOG.md](../CHANGELOG.md). If you were running a vendored 0.4.8 with the
`copyMem` -> `moveMem` patches copied in by hand, delete the vendor directory and
depend on a Qummy tag instead: Qummy carries those patches with a regression
test that upstream's tree does not have.

## Requirements change

Since 0.6.0 Qummy requires Nim 2.2.6 or newer, `--threads:on` and `--mm:orc`
(or `--mm:arc`). A project still on Nim 1.6.x cannot install it; raise the
toolchain first.
