#!/usr/bin/env bash
# Commit lint: every commit in the range must be a signed-off Conventional
# Commit. pr-title.yml calls --title on the PR title (the squash subject on main);
# default mode lints the commits themselves, so a branch of fixups cannot
# sneak past the title check.
#
# Usage:
#   tests/commit_lint.sh [git-range]
#   tests/commit_lint.sh --title <subject>
# Default range: origin/main..HEAD (commits not on origin/main), falling
# back to HEAD~5..HEAD when origin is unavailable (fresh clone, no remote).
# Merge commits are skipped: their subjects are generated, not authored.
set -euo pipefail

pattern='^(feat|fix|perf|refactor|docs|test|build|ci|chore|revert)(\([a-z0-9._/-]+\))?!?: .+$'

check_subject() {
  local subject="$1"
  [[ "$subject" != *$'\n'* ]] &&
    [ "${#subject}" -le 72 ] &&
    grep -Eq "$pattern" <<<"$subject" &&
    [ "${subject%.}" = "$subject" ]
}

if [ "${1:-}" = "--title" ]; then
  if [ "$#" -ne 2 ]; then
    echo "usage: tests/commit_lint.sh --title <subject>" >&2
    exit 1
  fi
  title="$2"
  if ! check_subject "$title"; then
    echo "PR title is not a Conventional Commit: $title" >&2
    echo "expected: type(scope): imperative summary, at most 72 characters, no trailing period" >&2
    exit 1
  fi
  echo "ok: $title"
  exit 0
fi

range="${1:-}"
if [ -z "$range" ]; then
  if git rev-parse --verify --quiet origin/main >/dev/null; then
    range="origin/main..HEAD"
  else
    range="HEAD~5..HEAD"
  fi
fi

commits=$(git rev-list --no-merges "$range")

fail=0
if [ -n "$commits" ]; then
  while IFS= read -r sha; do
    subject=$(git log -1 --format=%s "$sha")
    trailers=$(git log -1 --format='%(trailers:key=Signed-off-by)' "$sha")
    if ! check_subject "$subject"; then
      echo "bad subject  $sha  $subject" >&2
      fail=1
    fi
    if [ -z "$trailers" ]; then
      echo "no sign-off  $sha  $subject" >&2
      fail=1
    fi
  done <<< "$commits"
fi

if [ "$fail" -ne 0 ]; then
  echo "expected: type(scope): imperative summary, at most 72 characters," >&2
  echo "no trailing period, and a Signed-off-by trailer (git commit -s)" >&2
  exit 1
fi
echo "commit lint: OK ($range)"
