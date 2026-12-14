# Dependencies

What a build of qummy resolves, what CI tests, and which licenses apply.
Maintained by hand; the weekly dep-drift workflow
(`.github/workflows/dep-drift.yml`) opens an issue when an upstream tag moves
past a floor. What a bump involves is in
[RELEASING.md](RELEASING.md#dependencies-and-advisories).

## The six packages

| Package | Floor in `qummy.nimble` | CI pin | Vetted commit (CI installs this) | License | Upstream |
| --- | --- | --- | --- | --- | --- |
| zippy | `#e41dfa36` (commit pin) | 0.10.20 | `e41dfa36a19d739a2be7493211decadbe451031d` | MIT | https://github.com/guzba/zippy |
| webby | >= 0.2.1 | 0.2.1 | `325d6ade0970562bee7d7d53961a2c3287f0c4bc` | MIT | https://github.com/treeform/webby |
| crunchy | >= 0.1.11 | 0.1.11 | `98eb6526982bb8aae8eec6e8781f4539fa19e049` | MIT | https://github.com/guzba/crunchy |
| nimsimd (transitive, via crunchy) | none (crunchy: >= 1.2.4) | 1.3.2 | `3f6b2668ffb0867d0bf786a658b817763e611350` | MIT | https://github.com/guzba/nimsimd |
| whisky (test-only) | >= 0.1.3 | 0.1.3 | `774f3274f5dc2c738f36e19d22291eca344b9f8e` | MIT | https://github.com/guzba/whisky |
| jsony (test-only) | >= 1.1.6 | 1.1.6 | `bb647e1ca21af25ffdc423bcb96feeeeae963ca2` | MIT | https://github.com/treeform/jsony |

Licenses come from the GitHub license API
(`gh api repos/<owner>/<repo>/license`). Upstream URLs match the Nimble
registry (`nim-lang/packages` `packages.json`), which is what a consumer's
`nimble install` resolves. For webby the registry points at
`treeform/webby`; `guzba/webby` is a fork mirror with no tags. nimsimd is
not in `qummy.nimble`; crunchy pulls it in, and its license also reads MIT
in `nimsimd.nimble` at the vetted commit.

## Floors versus pins

- The floors in `qummy.nimble` are consumer minimums. `nimble install qummy`
  resolves the newest version satisfying each floor, so two consumers can
  build qummy against different dependency code.
- The CI pins are the tested set, listed once in
  `.github/actions/setup-nim-deps/pins.txt`. The setup action, the musl job
  in `ci.yml` and the bench container install from that file, so a new
  upstream release cannot change a CI build on its own.
  `tests/requirements_lint.nim` fails when the CI pin column above, or any
  `name@version` in the workflows, bench scripts or CONTRIBUTING.md,
  disagrees with it.
- Each pin installs by commit (`nimble install <name>@#<sha>`), not by tag:
  every upstream here has a single maintainer, and a re-pointed tag would
  otherwise change what CI builds with no diff in this repository. The SHA
  is the commit the tag pointed at when vetted (zippy: the fix commit), read
  with `gh api repos/<owner>/<repo>/commits/<tag> --jq .sha` and matching the
  `vcsRevision` nimble records. The lint checks the column above against
  pins.txt, and dep-drift reports a tag that no longer resolves to its vetted
  commit. Consumers still resolve the `>=` floors, not these commits.
- No `nimble.lock`: nimble 0.26 can write one (`nimble lock`), but the lock
  pins the compiler and turns off `nimblePath` (see CONTRIBUTING.md), so the
  commit pins above are the lock for CI.
- Today every floor equals the latest upstream tag (checked 2026-12-11), so
  the tested set and the minimum set coincide. They drift apart when upstream
  tags a release; dep-drift is the control that notices.
- zippy is the exception: `qummy.nimble` requires the commit
  `e41dfa36a19d739a2be7493211decadbe451031d`, the merge of
  [guzba/zippy#111](https://github.com/guzba/zippy/pull/111) on `master`
  (2026-09-30). 0.10.20 counts Huffman code lengths in a `uint8`, so a body
  with more than 255 symbols at one code length compresses to an invalid
  gzip/zlib stream, also at the `BestSpeed` level Qummy uses
  (`tests/test_zippy_huffman.nim`). No tag contains the fix yet. The commit
  still reports version 0.10.20, and a commit requirement can conflict with
  another package's `zippy >= x` range in a consumer's dependency graph.
  When upstream tags 0.10.21, dep-drift reports it; return to
  `requires "zippy >= 0.10.21"` and pin that tag.

## Not applicable

- **CodeQL: not applicable.** CodeQL does not support Nim; a scan would
  analyze only the workflow YAML. Checked against the supported-language list
  on 2026-12-02.
- **OpenSSF Scorecard: deferred.** It would mostly restate gates the
  repository already has (full-SHA-pinned actions, least-privilege
  `permissions:` blocks, a version-pinned, checksum-verified gitleaks). Revisit before 1.0;
  if adopted, run it weekly and add the badge to the README.
- **SBOM: this table is the lightweight form.** Six dependencies, all MIT. A
  generated SPDX or CycloneDX pipeline is out of proportion at this scale; if
  a machine-readable inventory is ever needed, render this table as a release
  asset.
