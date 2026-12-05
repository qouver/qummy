#!/usr/bin/env bash
# Commit lint: every commit in the range must be a signed-off Conventional
# Commit. ci.yml lints the PR TITLE (it becomes the squash subject on main);
# this script lints the COMMITS themselves, so a branch of fixups cannot
# sneak past the title check.
#
# Usage: tests/commit_lint.sh [git-range]
# Default range: origin/main..HEAD (commits not on origin/main), falling
# back to HEAD~5..HEAD when origin is unavailable (fresh clone, no remote).
# Merge commits are skipped: their subjects are generated, not authored.
set -euo pipefail

range="${1:-}"
if [ -z "$range" ]; then
  if git rev-parse --verify --quiet origin/main >/dev/null; then
    range="origin/main..HEAD"
  else
    range="HEAD~5..HEAD"
  fi
fi

pattern='^(feat|fix|perf|refactor|docs|test|build|ci|chore|revert)(\([a-z0-9._/-]+\))?!?: .{1,72}$'

fail=0
while IFS= read -r sha; do
  subject=$(git log -1 --format=%s "$sha")
  trailers=$(git log -1 --format='%(trailers:key=Signed-off-by)' "$sha")
  if ! grep -Eq "$pattern" <<<"$subject" || [ "${subject%.}" != "$subject" ]; then
    echo "bad subject  $sha  $subject" >&2
    fail=1
  fi
  if [ -z "$trailers" ]; then
    echo "no sign-off  $sha  $subject" >&2
    fail=1
  fi
done < <(git rev-list --no-merges "$range")

if [ "$fail" -ne 0 ]; then
  echo "expected: type(scope): imperative summary, at most 72 characters," >&2
  echo "no trailing period, and a Signed-off-by trailer (git commit -s)" >&2
  exit 1
fi
echo "commit lint: OK ($range)"
