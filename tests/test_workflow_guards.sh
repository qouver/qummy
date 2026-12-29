#!/usr/bin/env bash
# Guards for the workflow files: only pull requests cancel superseded runs,
# so a merge to main keeps its own record. Run: bash tests/test_workflow_guards.sh
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
workflows="$root/.github/workflows"
fail=0

# Read a workflow's concurrency cancel setting with Ruby's YAML parser.
cancel_in_progress() {
  ruby -ryaml -e 'puts YAML.load_file(ARGV[0]).dig("concurrency", "cancel-in-progress").to_s' "$1"
}

want="\${{ github.event_name == 'pull_request' }}"
for name in ci api-surface macos windows bsd-check soak; do
  got=$(cancel_in_progress "$workflows/$name.yml")
  if [ "$got" != "$want" ]; then
    echo "FAIL  $name.yml: cancel-in-progress is '$got', want '$want'" >&2
    fail=1
  fi
done

exit "$fail"
