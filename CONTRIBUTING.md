# Contributing to Qummy

Qummy is a multithreaded HTTP/1.1 and WebSocket server in Nim, and the
maintained fork of [Mummy](https://github.com/guzba/mummy). Bug fixes, test
coverage and compatibility work are welcome. Qummy no longer keeps the
upstream API, and 0.14.0 accepts breaking changes. Feature requests are judged
against the restraint rule (standard, demanded, cheap to keep correct), and API
changes follow the policy in [MIGRATING.md](MIGRATING.md).

Read [SECURITY.md](SECURITY.md) before reporting anything that looks like a
vulnerability. Never open a public issue for one.

## Local setup

The Nim version policy is in the README's
[Requirements](README.md#requirements). Production runs on Alpine/musl,
so the musl build is a supported target. Install the same exact commits CI
pins, read from `.github/actions/setup-nim-deps/pins.txt` (the list, the
vetted commit SHAs and the licenses are in
[docs/DEPENDENCIES.md](docs/DEPENDENCIES.md)):

```
git clone https://github.com/qouver/qummy && cd qummy
nimble install -y $(sed -n 's/^[a-z]* \([a-z]*\)@[0-9.]* /\1@#/p' .github/actions/setup-nim-deps/pins.txt)
```

There is no committed `nimble.lock`: Nim's lock pins the compiler version and
turns off `nimblePath`, which conflicts with testing more than one Nim version. Do not add
one without changing the workflows in the same pull request.

## Running the tests

One command, from the repository root:

```
nimble test
```

It compiles and runs every `tests/test*.nim` file, and installs the test-only
packages `whisky` and `jsony` from the `taskRequires "test"` lines in
`qummy.nimble`. They stay out of the library's `requires`, so installing Qummy
never pulls them in. Check that with `nimble dump`: `requires` must list only
Nim, `zippy`, `webby` and `crunchy`.

`nimble test` skips `tests/fuzz_recv.nim`, `tests/fuzz_multipart.nim`, and
`tests/smoke_parsers.nim`, which are not `test_*.nim` suites. CI runs all three
separately:

```
nim c -r -d:qummyNoWorkers tests/fuzz_recv.nim
nim c -r -d:qummyNoWorkers tests/fuzz_multipart.nim
nim c -r -d:qummyNoWorkers tests/smoke_parsers.nim
```

Compile flags shared by every test live in `tests/config.nims`, which is why
`nimble test` and the sanitizer builds below agree on the allocator.

The receive-buffer and streaming-multipart regressions need AddressSanitizer.
The mutation gate finds every `# overlap-shift-guard` anchor in `src/`, reverts
each `moveMem` shift to `copyMem` in turn, and requires AddressSanitizer to
abort at every site. The `asan` CI job also runs the ThreadSanitizer suites:

```
ASAN_OPTIONS=detect_leaks=0 nim c -r -d:useMalloc \
  --passC:-fsanitize=address --passL:-fsanitize=address \
  tests/test_overlappingrecv.nim
ASAN_OPTIONS=detect_leaks=0 nim c -r -d:useMalloc \
  --passC:-fsanitize=address --passL:-fsanitize=address \
  tests/test_multipart_stream.nim
ASAN_OPTIONS=detect_leaks=0 bash tests/mutation_overlappingrecv.sh

bash tests/tsan_suite.sh
```

Run these on Linux or in Docker. For the mutation gate, a crash counts only
when the log contains `memcpy-param-overlap`; any other non-zero exit means the
mutant survived.

## Commit messages

Conventional Commits. CI checks the pull request title, which becomes the
squash subject on `main`, and every commit in the pull request
(`tests/commit_lint.sh`):

- Type: `feat`, `fix`, `perf`, `refactor`, `docs`, `test`, `build`, `ci`,
  `chore` or `revert`.
- Optional scope in parentheses, then a colon and a space:
  `fix(recv): move the overlapping tail instead of copying it`.
- Imperative summary, 72 characters or fewer, no trailing period.
- `!` before the colon marks a breaking change and needs a `BREAKING CHANGE:`
  footer.

## Sign-off (DCO)

Every commit must carry a `Signed-off-by: Name <email>` trailer, added with
`git commit -s`. The sign-off certifies the
[Developer Certificate of Origin v1.1](https://developercertificate.org/):
that you wrote the change or otherwise have the right to submit it under the
project's MIT license. The `api-surface` check fails a pull request whose
commits lack the trailer; it does not verify the certificate itself.

## Pull requests

- One topic per pull request, from a branch into `main`.
- `main` requires five checks: `test` on Nim 2.4.2, `asan`, `musl`,
  `mutation`, and `api-surface`. The branch must be up to date with `main`.
- No secrets, tokens, `.env` files or connection strings, ever. The repository
  is public, and secret scanning and push protection are on.
- Do not change [LICENSE](LICENSE), Mummy's MIT notice under Ryan Oldenburg's
  name. Modifications and the Qummy name are recorded in [NOTICE](NOTICE).
- Never cut a tag from a pull request; releases are in
  [docs/RELEASING.md](docs/RELEASING.md).
