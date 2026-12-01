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

Nothing in the public API broke between 0.4.8 and 0.7.x beyond the 0.5.0 rename
and the additive options and fixes in [CHANGELOG.md](CHANGELOG.md) (zero
breaking API changes since 0.5.0). If you were running a vendored 0.4.8 with
the `copyMem` -> `moveMem` patches copied in by hand, delete the vendor
directory and install the package through Nimble:

```sh
nimble install qummy@0.7.0
```

Qummy carries those patches with regression and mutation gates that upstream's
tree does not have.

## Requirements change

Since 0.6.0 Qummy requires Nim 2.2.6 or newer, `--threads:on` and `--mm:orc`
(or `--mm:arc`). A project still on Nim 1.6.x cannot install it; raise the
toolchain first.

## What Qummy changes after the fork point

The upstream project stopped at 0.4.8, and Qummy preserves its API with
additive capabilities and hardening:

- **0.4.9**: four overlapping receive-buffer fixes, `copyMem` -> `moveMem`,
  with `tests/test_overlappingrecv.nim` as the regression test. It fails on the
  0.4.8 source under AddressSanitizer and passes here.
- **0.5.0**: the module and package are `qummy`. The API is unchanged apart
  from the import path and `MummyError` -> `QummyError`.
- **0.6.0**: Nim floor raised to 2.2.6, all tests plus fuzzers run in
  CI, and two gates keep the receive-buffer fix from regressing: ASan on
  `test_overlappingrecv`, and a mutation job that puts `copyMem` back at every
  fixed site and requires the abort.
- **0.7.0**: RFC 9110/9112/6455 and multipart security hardening, connection
  and queue bounds/timeouts, ThreadSanitizer CI coverage, hot-path performance
  optimizations (including O(1) static routing, multi-reactor `ioThreads`, and
  opt-in `inlineHandler`), plus additive IPv6/dual-stack listeners, chunked
  streaming/SSE, incremental multipart parsing/temp-file spilling, and atomic
  metrics getters. Zero breaking API changes.
- CI also builds and tests on Alpine/musl, which is what production runs.

Fork point, upstream commits and attribution: [NOTICE](NOTICE). Release notes:
[CHANGELOG.md](CHANGELOG.md).
