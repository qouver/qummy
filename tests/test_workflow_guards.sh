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

# The macOS retry must leave a run alone once a newer push supersedes it, and
# for fork runs. A rerun would join the shared macOS group and cancel the head.
retry_script=$(ruby -ryaml -e '
  steps = YAML.load_file(ARGV[0]).dig("jobs", "retry", "steps")
  print steps.find { |s| s["name"] == "Rerun only when no step ever executed" }["run"]
' "$workflows/macos-retry.yml")

scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
printf '%s\n' "$retry_script" > "$scratch/retry.sh"
mkdir "$scratch/bin"
cat > "$scratch/bin/gh" <<'STUB'
#!/usr/bin/env bash
# Stub gh: answers the calls the retry step makes and records any rerun.
case "$*" in
  *"/jobs"*) echo "$STUB_STEPS" ;;
  *"/branches/"*) echo "$STUB_BRANCH_HEAD" ;;
  *"rerun-failed-jobs"*) echo rerun >> "$STUB_LOG" ;;
  *) echo "unexpected gh call: $*" >&2; exit 2 ;;
esac
STUB
chmod +x "$scratch/bin/gh"

# retry_case <description> <rerun|skip> <run head> <branch head> <head repo>
retry_case() {
  local what="$1" want="$2" head="$3" branch_head="$4" head_repo="$5" got
  : > "$scratch/log"
  if ! env -i PATH="$scratch/bin:$PATH" GH_TOKEN=test GITHUB_REPOSITORY=qouver/qummy \
      RUN_ID=1 ATTEMPT=1 HEAD_SHA="$head" HEAD_BRANCH=feature/x HEAD_REPO="$head_repo" \
      STUB_STEPS=0 STUB_BRANCH_HEAD="$branch_head" STUB_LOG="$scratch/log" \
      bash "$scratch/retry.sh" >/dev/null 2>&1; then
    echo "FAIL  retry, $what: step exited non-zero" >&2
    fail=1
    return
  fi
  if [ -s "$scratch/log" ]; then got=rerun; else got=skip; fi
  if [ "$got" != "$want" ]; then
    echo "FAIL  retry, $what: $got, want $want" >&2
    fail=1
  fi
}

retry_case "current head is rerun" rerun aaa aaa qouver/qummy
retry_case "superseded head is skipped" skip aaa bbb qouver/qummy
retry_case "fork run is skipped" skip aaa aaa someone/qummy
retry_case "deleted branch is skipped" skip aaa "" qouver/qummy

exit "$fail"
