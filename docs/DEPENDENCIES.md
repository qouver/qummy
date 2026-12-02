# Dependencies

What a build of qummy resolves, what CI tested, and which licences apply.
Recorded 2026-12-02. Maintained by hand; the dep-drift workflow
(`.github/workflows/dep-drift.yml`) opens an issue when an upstream tag moves
past a floor.

## The five packages

| Package | Floor in `qummy.nimble` | CI pin | Licence | Upstream |
| --- | --- | --- | --- | --- |
| zippy | >= 0.10.20 | 0.10.20 | MIT | https://github.com/guzba/zippy |
| webby | >= 0.2.1 | 0.2.1 | MIT | https://github.com/treeform/webby |
| crunchy | >= 0.1.11 | 0.1.11 | MIT | https://github.com/guzba/crunchy |
| whisky (test-only) | >= 0.1.3 | 0.1.3 | MIT | https://github.com/guzba/whisky |
| jsony (test-only) | >= 1.1.6 | 1.1.6 | MIT | https://github.com/treeform/jsony |

Licences verified 2026-12-02 via the GitHub licence API
(`gh api repos/<owner>/<repo>/license`). Upstream URLs match the Nimble
registry (`nim-lang/packages` `packages.json`), which is what a consumer's
`nimble install` resolves. Note webby: the registry points at
`treeform/webby`; `guzba/webby` is a fork mirror with no tags.

## Floors versus pins

The two columns answer different questions.

- The floors in `qummy.nimble` are consumer minimums. `nimble install qummy`
  resolves the newest version satisfying each floor, so two consumers can
  build qummy against different dependency code. That is the standard Nimble
  convention.
- The CI pins are the tested set. Every workflow installs exact versions
  (for example `ci.yml`, the `test` job's install step), so a new upstream
  release cannot change a CI build on its own, and a green run means the
  pinned versions work together.
- The pins equal the floors today. `docs/RELEASING.md` records that the
  library floors equal the latest released tags as of 2026-11-30, so the
  tested set and the minimum set currently coincide. They drift apart the
  moment upstream tags a release; the weekly dep-drift workflow is the
  control that notices.

## Not applicable

Recorded so future audits do not re-flag these.

- **CodeQL: not applicable.** CodeQL does not support Nim; a scan of this
  repository would analyze only the workflow YAML and produce no signal about
  the server code. Checked against the supported-language list on 2026-12-02.
- **OpenSSF Scorecard: deferred.** Scorecard would mostly restate gates the
  repository already has (full-SHA-pinned actions, least-privilege
  `permissions:` blocks, pinned gitleaks). Revisit before 1.0; if adopted,
  run it weekly and add the badge to the README.
- **SBOM: satisfied in lightweight form by this table.** Five dependencies,
  all MIT. A generated SPDX or CycloneDX pipeline is out of proportion at
  this scale. If a release-time machine-readable inventory is ever needed,
  render this table as a release asset rather than adding a generator.
