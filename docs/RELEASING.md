# Releasing Qummy

## Branch flow

Long-lived branches are `main` and `gh-pages` only. Release work happens on
a short-lived `release/<version>` branch cut from `main` (scoped feature
branches merge into it), which is PR'd back to `main` and deleted after the
tag ships.

## Who cuts a tag

An organization admin. The `protect release tags` ruleset blocks creating,
deleting, and force-moving `refs/tags/0.*` for everyone except
`OrganizationAdmin`, and a pull request never carries a tag.

## Pre-flight

All true before the tag exists:

- `main` is green on every required check (see
  [Branch protection](#branch-protection)).
- The isolated `macos.yml`, `windows.yml` and `bsd-check.yml` workflows are
  green on the commit being tagged. They are not required checks, so look at
  them deliberately. `macos-retry.yml` re-runs a macOS run the hosted
  scheduler cancelled before any step ran, so a retried-then-green run counts.
- `soak.yml` has been dispatched on the commit being tagged and is green. Its
  weekly cron does not cover a mid-week tag.
- Upstream `guzba/mummy` is re-checked (`gh api repos/guzba/mummy/commits`)
  and the date is recorded in `docs/UPSTREAM.md`.
- The API reference on `gh-pages` is rebuilt from the commit being tagged
  (see [API reference](#api-reference)) in one commit named
  `docs: rebuild API reference for <version>`, pushed before the tag.
- The version moved everywhere `release.yml` checks it (see
  [What release.yml does](#what-releaseyml-does)): `qummy.nimble`,
  `qummyVersion` in `src/qummy/metrics.nim`, the `README.md` and `SECURITY.md`
  install pins, the `SECURITY.md` supported-versions line (the tag's minor,
  `0.12.x` for a `0.12.0` tag), and a `CHANGELOG.md` heading. Update
  "Last reviewed" in `SECURITY.md` while there.
- The tag is annotated and signed, and `git verify-tag` passes. 0.9.2 and
  0.10.0 were cut unsigned and stay as they are.

## Branch protection

Branch protection is invisible to CI. After changing the required checks on
`main`, read them back with `gh api` and confirm
`.required_status_checks.checks[].context` lists what you intended; the
read-back is the only evidence. A workflow not yet in that list is
required-ready, not required, and its header says so.

## Dependencies and advisories

The floors and CI pins are in [DEPENDENCIES.md](DEPENDENCIES.md). The next
upstream tag of any library dependency is the trigger to look.

- **Read the Nim release notes for every release, not only advisory feeds.**
  2.2.14 hardened `asynchttpserver` and `httpclient` against this server's
  framing class with no CVE id, so no advisory feed surfaced it. `src/`
  imports neither, but a later release may touch a module it does import.
- **Watch item: `--strings:sso` (Nim 2.4+).** The receive path uses the raw
  string-pointer pattern (`moveMem` shifts, `copyMem` header encode) that the
  2.4 porting guide flags. It compiles under the switch, but runtime behavior
  on SSO strings is untested: do not enable `--strings:sso` in a release or
  benchmark build. Port to `beginStore`/`readRawData` only if a consumer asks.

## API reference

`gh-pages` holds the generated reference. It has no `src/`, so run the loop
from the checkout being tagged and point `--outdir` at a `gh-pages` worktree.
The glob picks up new modules automatically:

```sh
for m in src/qummy.nim src/qummy/*.nim; do
  nim doc --outdir:<gh-pages worktree> --path:src --hints:off --warnings:off "$m"
done
```

Then run the post-build step on the same output. It takes the public module
list from the `src` argument, so one script serves every commit:

```sh
nim r --hints:off scripts/site_postbuild.nim <gh-pages worktree> src
```

The step publishes `index.html` from `qummy.html`, removes pages for modules
that are not public, drops the sidebar `Index` link, keeps links to unpublished
modules as plain text, and applies the template, stylesheet and `dochack.js`
changes that the stock nimdoc template does not carry. It stops when the pages
are not a fresh build, so run `nim doc` again before a second pass. The site
builds no index page, which is why the `Index` link is dropped.

`--index:on` is not usable on a stock Nim install: it tries to build
`tools/dochack/dochack.nim`, which the tarball does not ship, and the pages
still load the `dochack.js` already on the branch. Two builds of the same
commit differ only in the `Generated:` timestamp; if that is the whole diff,
do not commit it.

## Batch rule

A release batches whatever is on `main` when the changes are worth
installing; we do not tag per merge. A fix that cannot wait may ship as its
own patch tag the same day (0.9.1 followed 0.9.0 on 2026-12-02), but it still
goes through the full pre-flight.

Between releases, `CHANGELOG.md` carries an `## Unreleased` heading below the
intro lines, and merged work accumulates there; cutting a release renames it
to the version and date. The first merge that needs the heading opens it, so
its absence right after a release is not an error.

## A tag is permanent

The tag ruleset's bypass (`OrganizationAdmin`, mode `always`) means an org
admin can still delete or move a tag. Do not rely on that: a badly cut tag
ships the wrong version forever. If a release is wrong, cut the next patch
version; never reuse one. A force-moved tag must be recorded in the release
notes for the version it ships.

### Tag incidents

- **2026-12-02, 0.9.2.** The first push pointed at `1b2305d`, not an ancestor
  of `main`, and the ancestry gate refused the release (run 46836355465). The
  tag was then force-moved onto `main` through the admin bypass and re-cut
  unsigned; the release shipped with the README still pinning 0.9.1 and no
  gh-pages rebuild. That is why the pre-flight items it skipped are now
  checked by `release.yml`.

## What release.yml does

Pushing a `0.*` tag runs two jobs. `verify` checks out the tag and fails
closed unless all of these hold:

1. The tagged commit is an ancestor of `main`.
2. `version` in `qummy.nimble` equals the tag.
3. The `README.md` line `nimble install qummy@<tag>` matches the tag.
4. The `SECURITY.md` install pin and supported-versions line match the tag.
5. `CHANGELOG.md` has a `## <tag> - ` heading.
6. `qummyVersion` in `src/qummy/metrics.nim` equals the tag.
7. One of the 20 most recent `gh-pages` commit subjects contains
   `rebuild API reference for <tag>`.

It then requires the `asan` and mutation check runs that `ci.yml` recorded for
the tagged commit to have succeeded. If either run was cancelled or never ran,
re-run `ci.yml` on `main` first. Only when `verify` passes does `publish` run; it alone holds write
permission and runs `gh release create --verify-tag --generate-notes`. A red
`verify` means no release exists and the tag is unusable.

## Consumers

Projects depending on Qummy pin a tag, not a branch. Upgrading is a one-line
change in their `.nimble` plus a rebuild; announce a tag that changes behavior
in `CHANGELOG.md` before it is cut.
