## What changed and why

<!-- One or two sentences. Link the issue if there is one. -->

## Evidence

<!-- The command you ran and what it printed, or the failure this fixes. -->

## Checklist

- [ ] One topic, branched from current `main`
- [ ] Run tests locally (`nimble test`, `bash tests/tsan_suite.sh`, and ASan plus mutation gates for receive-buffer changes)
- [ ] Title is a Conventional Commit (`fix(recv): ...`), 72 characters or fewer
- [ ] No secrets, tokens, `.env` files or connection strings in the diff
- [ ] Sign off all commits (`git commit -s`, DCO; see CONTRIBUTING.md)
- [ ] No tag cut from this pull request
