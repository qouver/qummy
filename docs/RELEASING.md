# Releasing Qummy

## Branch flow

Long-lived branches are `main` and `gh-pages` only. Release work happens on
a short-lived `release/<version>` branch cut from `main` (scoped feature
branches merge into it), which is PR'd back to `main` and **deleted after
the tag ships**. There is no permanent `release` branch; one existed until
0.11.1 and was removed in favor of this convention.

## Who cuts a tag

An organization admin. The `0.*` ruleset blocks tag creation for everyone
except `OrganizationAdmin`, and a pull request never carries a tag.

## Pre-flight

All true before the tag exists:

- `main` is green on all five checks.
- The isolated `macos.yml`, `windows.yml` and `bsd-check.yml` workflows are
  green on the commit being tagged. They are not required checks, so a red one
  does not block the merge; look at them deliberately. `macos-retry.yml`
  re-runs a macOS run the hosted scheduler cancelled with zero steps executed
  (bounded to two attempts), so a retried-then-green macOS run counts.
- `soak.yml` has been dispatched on the commit being tagged and is green.
  The workflow accepts `workflow_dispatch` (with an optional chaos-phase
  duration) exactly so a release can run it on demand; the Monday cron alone
  does not cover a tag cut mid-week.
- Upstream `guzba/mummy` is re-checked (`gh api repos/guzba/mummy/commits`:
  HEAD still the fork point, or the delta triaged); record the check date in
  `docs/UPSTREAM.md`.
- `CHANGELOG.md` has a heading for the version being tagged.
- `version` in `qummy.nimble` equals the tag, without the `0.` prefix stripped
  or added: tag `0.9.1` needs `version = "0.9.1"`.
- The tag is annotated and signed; `git verify-tag` passes. Signing lapsed at
  0.9.2 (see Tag incidents); the 0.7.1 through 0.9.1 practice is restored, and
  the unsigned 0.9.2 and 0.10.0 tags are historical, not re-cut.
- The `nimble install` line in `README.md` names the version being tagged.
- `SECURITY.md` moved with the release: the `nimble install qummy@<version>`
  upgrade pin names the tag, and the supported-versions line names the tag's
  minor (`0.12.x` for a `0.12.0` tag). `release.yml` refuses the tag
  otherwise; update "Last reviewed" while there.
- The API reference on `gh-pages` has been rebuilt from the commit being
  tagged, one commit for the rebuild, pushed before the tag. The commit
  message is `docs: rebuild API reference for <version>`; `release.yml`
  greps the 20 most recent `gh-pages` commit subjects for
  `rebuild API reference for <version>` and refuses the tag without it.

## 0.12.0 release checklist (one-time)

- After the 0.12.0 push, the release orchestrator flips `api-surface` to a
  required check on `main` via `gh api` and verifies with a read-back of
  `.required_status_checks.checks[].context` — branch protection is invisible
  to CI, so the read-back is the only evidence the flip happened. Until it
  shows `api-surface`, the workflow is required-ready, not required, and its
  header in `.github/workflows/api-surface.yml` says so.

## Dependencies and advisories

The three library floors in `qummy.nimble` (zippy, webby, crunchy) equal the
latest released tags as of 2026-11-30, so there is nothing to bump yet and no
lock file to update. The next tag of any of them is the trigger to look.

- **zippy is the first one worth taking.** 0.10.20 has a Huffman histogram
  overflow past 255 symbols, fixed upstream after the tag. Qummy compresses
  only at `BestSpeed`, which did not reproduce it in ~500 shaped inputs, so
  this is not an open bug here; it becomes a bump the moment a tag above
  0.10.20 exists.
- **Read the Nim release notes for every release, not only advisory feeds.**
  2.2.14 hardened `asynchttpserver` and `httpclient` against this server's
  framing class, and those fixes carry no CVE id, so no advisory feed surfaces
  them. `src/` imports neither, but the next release may touch a module we do.
- **Watch item: `--strings:sso` (Nim 2.4+).** The receive path is built on the
  raw string-pointer pattern (`moveMem` shifts, `copyMem` header encode) that
  the 2.4 porting guide flags for migration. It compiles under the switch, but
  runtime semantics on SSO strings are untested: never enable `--strings:sso`
  in a release or benchmark build assuming it is free. Port to
  `beginStore`/`readRawData` only if a consumer asks.

The audit behind those statements is not kept in the repository: it is a dated
snapshot, and this section is the part that has to stay true.

## API reference

`gh-pages` holds the generated reference, not a hand-written copy. It has no
`src/`, so run the loop from the checkout being tagged and point `--outdir` at
the `gh-pages` worktree:

```sh
for m in src/qummy.nim src/qummy/routers.nim src/qummy/multipart.nim \
         src/qummy/fileloggers.nim src/qummy/common.nim src/qummy/internal.nim \
         src/qummy/http_parse.nim src/qummy/compression.nim \
         src/qummy/ws_frames.nim src/qummy/static_files.nim \
         src/qummy/middlewares.nim src/qummy/cookies.nim src/qummy/helpers.nim \
         src/qummy/trusted_proxy.nim src/qummy/ip_limits.nim \
         src/qummy/listener.nim src/qummy/ratelimit.nim \
         src/qummy/metrics.nim src/qummy/static_encoding.nim \
         src/qummy/health.nim src/qummy/workers.nim src/qummy/reactor.nim \
         src/qummy/response_io.nim src/qummy/server_types.nim \
         src/qummy/http_conn.nim src/qummy/ws_conn.nim \
         src/qummy/log_escape.nim; do
  nim doc --outdir:<gh-pages worktree> --path:src --hints:off --warnings:off "$m"
done
```

`--index:on` is not usable on a stock Nim install: it tries to build
`tools/dochack/dochack.nim`, which the tarball does not ship, and the pages it
writes then still load the `dochack.js` already on the branch. The only line
that differs between two builds of the same commit is the `Generated:`
timestamp; if the diff is only that, do not commit it.

The loop names every module under `src/` (the facade plus all 25 modules);
a new module joins the loop in the same change that creates it, or the
published reference silently lacks its page.

The branch also carries a reference build for 0.7.0, though no 0.7.0 tag
exists: that work shipped as 0.7.1 (see `CHANGELOG.md`). The page is a
historical record; leave it in place.

## Batch rule

A release batches whatever is on `main` when the accumulated changes are worth
installing; we do not tag per merge. A fix that cannot wait may ship the same
day as its own patch tag (0.9.1 followed 0.9.0 by five hours on 2026-12-02),
but a same-day patch still goes through the full pre-flight.

The convention: between releases, `CHANGELOG.md` carries an `## Unreleased`
heading below the intro lines, and merged work that has no tag yet accumulates
there; cutting a release renames that heading to the version and date. The
heading is opened by the first merge that needs it, so it may be absent right
after a release; its absence is not a missing-release error.

## A tag is permanent

Ruleset `protect release tags` blocks deleting and force-moving `refs/tags/0.*`,
but its bypass list is `OrganizationAdmin` with mode `always`: an org admin can
still do both. Treat a cut tag as permanent anyway, because the admin path is
not something the release process should rely on. A badly cut tag ships the
wrong version forever, so the pre-flight above is not optional. If a release is
wrong, cut the next patch version; never reuse one.

## Tag incidents

A force-moved tag must be recorded in the release notes for the version it
ships. One incident so far:

- **2026-12-02, 0.9.2.** The first push pointed at `1b2305d`, not an ancestor
  of `main`, and the ancestry gate refused the release in 9 seconds (run
  46836355465). The tag was then force-moved onto `main` through the
  ruleset's OrganizationAdmin bypass and re-cut unsigned; the release shipped
  with the README still pinning 0.9.1 and no gh-pages rebuild. This is why
  the ancestry gate exists and why the pre-flight items it defeated are now
  machine-checked in `release.yml`.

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
