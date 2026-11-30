# Releasing Qummy

## Who cuts a tag

An organization admin. The `0.*` ruleset blocks tag creation for everyone
except `OrganizationAdmin`, and a pull request never carries a tag.

## Pre-flight

All true before the tag exists:

- `main` is green on all five checks.
- `CHANGELOG.md` has a heading for the version being tagged.
- `version` in `qummy.nimble` equals the tag, without the `0.` prefix stripped
  or added: tag `0.6.1` needs `version = "0.6.1"`.
- The `nimble install` line in `README.md` names the version being tagged.
- The API reference on `gh-pages` has been rebuilt from the commit being
  tagged, one commit for the rebuild, pushed before the tag.

## API reference

`gh-pages` holds the generated reference, not a hand-written copy. It has no
`src/`, so run the loop from the checkout being tagged and point `--outdir` at
the `gh-pages` worktree:

```sh
for m in src/qummy.nim src/qummy/routers.nim src/qummy/multipart.nim \
         src/qummy/fileloggers.nim src/qummy/common.nim src/qummy/internal.nim; do
  nim doc --outdir:<gh-pages worktree> --path:src --hints:off --warnings:off "$m"
done
```

`--index:on` is not usable on a stock Nim install: it tries to build
`tools/dochack/dochack.nim`, which the tarball does not ship, and the pages it
writes then still load the `dochack.js` already on the branch. The only line
that differs between two builds of the same commit is the `Generated:`
timestamp; if the diff is only that, do not commit it.

## Batch rule

A tag ships a fix, not a pull request. Several merged pull requests may ride
one tag; we do not tag per merge. Hold the tag until the next version is worth
installing, then cut it once.

## A tag is permanent

Ruleset `protect release tags` blocks deleting and force-moving `refs/tags/0.*`,
but its bypass list is `OrganizationAdmin` with mode `always`: an org admin can
still do both. Treat a cut tag as permanent anyway, because the admin path is
not something the release process should rely on. A badly cut tag ships the
wrong version forever, so the pre-flight above is not optional. If a release is
wrong, cut the next patch version; never reuse one.

## What release.yml does

Pushing a `0.*` tag runs two jobs. `verify` checks out the tag and fails closed
unless the tagged commit is an ancestor of `main` (a tag on an orphaned
commit is refused) and the version in `qummy.nimble` matches the tag name; it
then rebuilds the tree and reruns the ASan and mutation gates. Only when
`verify` passes does `publish` run, and it holds write permission on its own
job alone: `gh release create --verify-tag` creates the GitHub release from the
tag that triggered the workflow. A red `verify` means no release exists and the
tag is unusable.

## Consumers

Projects depending on Qummy pin a tag, not a branch. Upgrading is a one-line
change in their `.nimble` plus a rebuild; announce a tag that changes behaviour
in `CHANGELOG.md` before it is cut.
