# Moving from Mummy to Qummy

Qummy 0.5.0 renamed the module. The API is otherwise unchanged: this is a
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

```sh
grep -rn "import mummy\|requires \"mummy\"" .
```

## One release at a time

Nothing else in the API changed between 0.4.8 and 0.7.x beyond the items in
[CHANGELOG.md](CHANGELOG.md). If you were running a vendored 0.4.8 with the
`copyMem` -> `moveMem` patches copied in by hand, delete the vendor directory
and depend on a Qummy tag instead: Qummy carries those patches with a
regression test that upstream's tree does not have.

## Requirements change

Since 0.6.0 Qummy requires Nim 2.2.6 or newer, `--threads:on` and `--mm:orc`
(or `--mm:arc`). A project still on Nim 1.6.x cannot install it; raise the
toolchain first.

## What Qummy changes after the fork point

The upstream project stopped at 0.4.8, and Qummy keeps its API. Only fixes that
upstream never shipped are added:

- **0.4.9**: four overlapping receive-buffer fixes, `copyMem` -> `moveMem`,
  with `tests/test_overlappingrecv.nim` as the regression test. It fails on the
  0.4.8 source under AddressSanitizer and passes here.
- **0.5.0**: the module and package are `qummy`. The API is unchanged apart
  from the import path and `MummyError` -> `QummyError`.
- **0.6.0**: Nim floor raised to 2.2.6, all nine tests plus the fuzzer run in
  CI, and two gates keep the receive-buffer fix from regressing: ASan on
  `test_overlappingrecv`, and a mutation job that puts `copyMem` back at every
  fixed site and requires the abort.
- CI also builds and tests on Alpine/musl, which is what production runs.

Fork point, upstream commits and attribution: [NOTICE](NOTICE). Release notes:
[CHANGELOG.md](CHANGELOG.md).
