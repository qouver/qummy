#!/usr/bin/env bash
# Behavioural test for tests/commit_lint.sh: pins its verdicts on fixture
# subjects (via --title) and on a temp repo commit with and without a
# Signed-off-by trailer. Changes to the lint's rules must update these
# fixtures on purpose. Run: bash tests/test_commit_lint.sh
set -euo pipefail

lint="$(cd "$(dirname "$0")" && pwd)/commit_lint.sh"
fail=0

expect() {
  # expect <want-exit> <description> <command...>
  local want="$1" what="$2"
  shift 2
  local got=0
  "$@" >/dev/null 2>&1 || got=$?
  if [ "$got" -ne "$want" ]; then
    echo "FAIL  $what: exit $got, want $want" >&2
    fail=1
  fi
}

long_ok="feat: $(printf 'a%.0s' $(seq 1 66))"
long_bad="feat: $(printf 'a%.0s' $(seq 1 67))"

good=(
  "feat: add a thing"
  "fix(core): handle a closed socket"
  "refactor(ws/frames): split the parser"
  "build(deps)!: drop nim 2.0"
  "revert: feat: add a thing"
  "test(a.b_c-d): scope with every allowed char"
  "$long_ok"
)
bad=(
  ""
  "add a thing"
  "feat add a thing"
  "feat:add a thing"
  "feat: "
  "Feat: add a thing"
  "style: reformat"
  "feat(Core): uppercase scope"
  "feat(): empty scope"
  "feat: add a thing."
  "$long_bad"
  $'feat: two\nlines'
)

for s in "${good[@]}"; do expect 0 "good subject '$s'" bash "$lint" --title "$s"; done
for s in "${bad[@]}"; do expect 1 "bad subject '$s'" bash "$lint" --title "$s"; done
expect 1 "--title without a subject" bash "$lint" --title
expect 1 "--title with two subjects" bash "$lint" --title "feat: a" extra

repo=$(mktemp -d)
trap 'rm -rf "$repo"' EXIT
in_repo() { (cd "$repo" && "$@"); }
git -C "$repo" init -q
git -C "$repo" config user.name "Fixture"
git -C "$repo" config user.email "fixture@example.invalid"
git -C "$repo" config commit.gpgsign false
git -C "$repo" commit -q --allow-empty -s -m "chore: root"
git -C "$repo" commit -q --allow-empty -s -m "feat: signed"
expect 0 "signed-off commit" in_repo bash "$lint" HEAD~1..HEAD
git -C "$repo" commit -q --allow-empty -m "feat: unsigned"
expect 1 "commit without sign-off" in_repo bash "$lint" HEAD~1..HEAD
git -C "$repo" commit -q --allow-empty -s -m "Bad subject"
expect 1 "signed commit with a bad subject" in_repo bash "$lint" HEAD~1..HEAD

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "commit lint test: OK (${#good[@]} good, ${#bad[@]} bad subjects, 3 commits)"
