# Dependencies

What a build of qummy resolves, what CI tests, and which licenses apply.
Maintained by hand; the weekly dep-drift workflow
(`.github/workflows/dep-drift.yml`) opens an issue when an upstream tag moves
past a floor. What a bump involves is in
[RELEASING.md](RELEASING.md#dependencies-and-advisories).

## The five packages

| Package | Floor in `qummy.nimble` | CI pin | License | Upstream |
| --- | --- | --- | --- | --- |
| zippy | >= 0.10.20 | 0.10.20 | MIT | https://github.com/guzba/zippy |
| webby | >= 0.2.1 | 0.2.1 | MIT | https://github.com/treeform/webby |
| crunchy | >= 0.1.11 | 0.1.11 | MIT | https://github.com/guzba/crunchy |
| whisky (test-only) | >= 0.1.3 | 0.1.3 | MIT | https://github.com/guzba/whisky |
| jsony (test-only) | >= 1.1.6 | 1.1.6 | MIT | https://github.com/treeform/jsony |

Licenses come from the GitHub license API
(`gh api repos/<owner>/<repo>/license`). Upstream URLs match the Nimble
registry (`nim-lang/packages` `packages.json`), which is what a consumer's
`nimble install` resolves. For webby the registry points at
`treeform/webby`; `guzba/webby` is a fork mirror with no tags.

## Floors versus pins

- The floors in `qummy.nimble` are consumer minimums. `nimble install qummy`
  resolves the newest version satisfying each floor, so two consumers can
  build qummy against different dependency code.
- The CI pins are the tested set. Workflows install exact versions through
  `.github/actions/setup-nim-deps/action.yml` (the musl job in `ci.yml` pins
  the same versions inline), so a new upstream release cannot change a CI
  build on its own.
- Today every floor equals the latest upstream tag (checked 2026-12-11), so
  the tested set and the minimum set coincide. They drift apart when upstream
  tags a release; dep-drift is the control that notices.

## Not applicable

- **CodeQL: not applicable.** CodeQL does not support Nim; a scan would
  analyze only the workflow YAML. Checked against the supported-language list
  on 2026-12-02.
- **OpenSSF Scorecard: deferred.** It would mostly restate gates the
  repository already has (full-SHA-pinned actions, least-privilege
  `permissions:` blocks, a version-pinned, checksum-verified gitleaks). Revisit before 1.0;
  if adopted, run it weekly and add the badge to the README.
- **SBOM: this table is the lightweight form.** Five dependencies, all MIT. A
  generated SPDX or CycloneDX pipeline is out of proportion at this scale; if
  a machine-readable inventory is ever needed, render this table as a release
  asset.
