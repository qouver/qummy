# Contributing to Qummy

Qummy is the maintained fork of [Mummy](https://github.com/guzba/mummy). It is
a small project: bug fixes, test coverage and compatibility work are welcome.
Feature requests are considered against the upstream API, which Qummy keeps.

Read [SECURITY.md](SECURITY.md) before reporting anything that looks like a
vulnerability. Never open a public issue for one.

## Toolchain

- Nim 2.2.6 or newer. CI tests 2.2.6 and 2.4.2.
- Production runs on Alpine/musl. CI builds and tests the musl target on
  `nimlang/nim:2.2.6-alpine-regular`, pinned by digest, because there is no
  2.4.x Alpine image.
- `qummy.nimble` holds version floors. CI and the release workflow install
  exact versions on top of them: `zippy@0.10.20`, `webby@0.2.1`,
  `crunchy@0.1.11`, plus `whisky@0.1.3` and `jsony@1.1.6` for the tests.
- There is no committed `nimble.lock`. Nim's lock pins the compiler version,
  which conflicts with the two-version matrix and the musl job, and it turns
  off nimblePath. Do not add one without changing the workflows in the same
  pull request.

## Build and test

```
nimble install -y "zippy@0.10.20" "webby@0.2.1" "crunchy@0.1.11" \
                 "whisky@0.1.3" "jsony@1.1.6"
nim c -r -d:useMalloc tests/test.nim
```

Run each file in `tests/` that way: `test`, `test_http`, `test_http2`,
`test_websockets`, `test_routers`, `test_multipart`, `test_requestsmuggling`,
`test_sleep`, `test_overlappingrecv`. `tests/fuzz_recv.nim` runs with
`-d:qummyNoWorkers`.

The receive-buffer regression test needs AddressSanitizer:

```
ASAN_OPTIONS=detect_leaks=0 nim c -r -d:useMalloc \
  --passC:-fsanitize=address --passL:-fsanitize=address \
  tests/test_overlappingrecv.nim
```

The mutation gate reverts each of the four `moveMem` shifts to `copyMem` on a
copy of the tree and requires the sanitizer to abort at every site:

```
ASAN_OPTIONS=detect_leaks=0 bash tests/mutation_overlappingrecv.sh
```

Run the sanitizer steps on Linux or in Docker. A crash is only counted when
the log contains `memcpy-param-overlap`; any other non-zero exit means the
mutant survived.

## Pull requests

- One topic per pull request, from a branch into `master`.
- `master` requires five checks: `test` on Nim 2.2.6 and 2.4.2, `asan`,
  `musl`, and `mutation`. The branch must be up to date with `master`.
- Do not force-push or delete `master`, and do not move or delete a `0.*` tag.
  Both are enforced on the remote.
- No secrets, tokens, `.env` files or connection strings, ever. The repository
  is public, and secret scanning and push protection are on.
- Do not change [LICENSE](LICENSE). It is Mummy's MIT notice under Ryan
  Oldenburg's name. Modifications and the Qummy name are recorded in
  [NOTICE](NOTICE), which is where new ones belong.
- Keep upstream tags as they are. The fork never rewrites upstream history.

## Release

1. Set `version` in `qummy.nimble` and add the CHANGELOG entry.
2. Merge to `master`, then tag that commit: `git tag -a 0.6.1 -m "..."`.
3. Push the tag. The Release workflow verifies the tag (the `qummy.nimble`
   version must match, ASan and the mutation gate must pass) and only then
   creates the GitHub release. A red verify job means the tag is not usable.
