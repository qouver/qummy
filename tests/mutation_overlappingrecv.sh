#!/usr/bin/env bash
# Guards the four receive-buffer shifts that must use moveMem, not copyMem.
#
# tests/test_overlappingrecv.nim only proves the tree is correct. It cannot
# prove that it would notice a moveMem turning back into copyMem. This script
# does: revert one site at a time, build the same test under AddressSanitizer
# and require it to abort. A site that stays green fails the gate.
#
# Under ASan a copyMem over an overlapping range aborts with
# "memcpy-param-overlap"; without ASan the same build exits 0, so the sanitizer
# is not optional here.
#
# Usage: tests/mutation_overlappingrecv.sh   (from the repo root)
set -euo pipefail

src=src/qummy.nim
test=tests/test_overlappingrecv.nim

# Discover the four overlapping-shift sites tagged with `# overlap-shift-guard`
# in src/qummy.nim rather than hardcoding line numbers that drift on edits.
# A plain copyMem in any of them is the 0.4.8 regression.
sites=()
while IFS= read -r line; do
  if [ -n "$line" ]; then
    sites+=("$line")
  fi
done < <(grep -n '# overlap-shift-guard' "$src" | cut -d: -f1)

if [ "${#sites[@]}" -ne 4 ]; then
  echo "FAIL: expected 4 '# overlap-shift-guard' sites in $src, found ${#sites[@]} (${sites[*]:-none})" >&2
  exit 1
fi

work=$(mktemp -d)

# The loop mutates $src in place, so an interrupted run must put the original
# back before the work directory goes away: Ctrl-C mid-build otherwise leaves a
# copyMem in the tree.
cleanup() {
  if [ -f "$work/qummy.nim.orig" ]; then
    cp "$work/qummy.nim.orig" "$src"
  fi
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

cp "$src" "$work/qummy.nim.orig"

survived=()

for line in "${sites[@]}"; do
  if ! sed -n "${line}p" "$src" | grep -q 'moveMem('; then
    echo "FAIL: $src:$line no longer holds a moveMem call, check the '# overlap-shift-guard' anchor" >&2
    sed -n "${line}p" "$src" >&2
    exit 1
  fi

  cp "$work/qummy.nim.orig" "$src"
  python3 - "$src" "$line" <<'PY'
import sys

path, line = sys.argv[1], int(sys.argv[2])
lines = open(path).read().splitlines(True)
lines[line - 1] = lines[line - 1].replace("moveMem(", "copyMem(", 1)
open(path, "w").write("".join(lines))
PY

  echo "== $src:$line with copyMem"
  if ! nim c -d:useMalloc \
      --passC:-fsanitize=address --passL:-fsanitize=address \
      -o:"$work/test_overlappingrecv" "$test" >"$work/build.log" 2>&1; then
    echo "FAIL: build failed at $line" >&2
    tail -20 "$work/build.log" >&2
    cp "$work/qummy.nim.orig" "$src"
    exit 1
  fi

  set +e
  ASAN_OPTIONS=detect_leaks=0 "$work/test_overlappingrecv" >"$work/run.log" 2>&1
  code=$?
  set -e

  # A non-zero exit alone proves nothing: a port already in use or any other
  # crash looks identical. The site is only caught when the sanitizer named the
  # overlap and the process died from it.
  if grep -q 'memcpy-param-overlap' "$work/run.log"; then
    echo "caught (exit $code): memcpy-param-overlap"
  elif [ "$code" -eq 0 ]; then
    echo "SURVIVED: copyMem at line $line passed the test" >&2
    survived+=("$line")
  else
    echo "SURVIVED: copyMem at line $line aborted (exit $code) without the overlap report" >&2
    survived+=("$line")
  fi
done

cp "$work/qummy.nim.orig" "$src"

if [ ${#survived[@]} -ne 0 ]; then
  echo "FAIL: copyMem survived at line(s) ${survived[*]}" >&2
  exit 1
fi

echo "all four overlapping shifts abort under ASan with copyMem"
