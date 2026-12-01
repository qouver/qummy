#!/usr/bin/env bash
# Guards every overlapping receive/parser buffer shift in src/ that must use
# moveMem, not copyMem.
#
# Normal tests only prove the tree is correct. They cannot prove they would
# catch a moveMem turning back into copyMem. This script does:
# 1. Scans src/qummy.nim and src/qummy/*.nim and fails if ANY moveMem( lacks
#    the `# overlap-shift-guard` tag.
# 2. Reverts each tagged site to copyMem( one at a time, builds its targeted
#    test under AddressSanitizer, and requires an abort naming
#    `memcpy-param-overlap`. Any site that survives fails the gate.
#
# Usage: tests/mutation_overlappingrecv.sh   (from the repo root)
set -euo pipefail

shopt -s nullglob
src_files=(src/qummy.nim src/qummy/*.nim)
shopt -u nullglob

if [ "${#src_files[@]}" -eq 0 ]; then
  echo "FAIL: no source files found under src/" >&2
  exit 1
fi

# Reject any untagged moveMem( in src/ so a new overlapping shift cannot slip
# past the mutation gate.
untagged=()
for file in "${src_files[@]}"; do
  while IFS= read -r match; do
    if [ -n "$match" ]; then
      untagged+=("$file:$match")
    fi
  done < <(grep -n 'moveMem(' "$file" | grep -v '# overlap-shift-guard' || true)
done

if [ "${#untagged[@]}" -ne 0 ]; then
  echo "FAIL: found untagged moveMem( call(s) missing '# overlap-shift-guard':" >&2
  printf '  %s\n' "${untagged[@]}" >&2
  exit 1
fi

# Discover all tagged overlapping-shift sites across src/qummy.nim and
# src/qummy/*.nim rather than hardcoding line numbers that drift on edits.
site_files=()
site_lines=()
for file in "${src_files[@]}"; do
  while IFS= read -r line; do
    if [ -n "$line" ]; then
      site_files+=("$file")
      site_lines+=("$line")
    fi
  done < <(grep -n '# overlap-shift-guard' "$file" | cut -d: -f1 || true)
done

expected_sites=8
if [ "${#site_files[@]}" -ne "$expected_sites" ]; then
  echo "FAIL: expected $expected_sites '# overlap-shift-guard' sites across src/, found ${#site_files[@]}" >&2
  for i in "${!site_files[@]}"; do
    echo "  ${site_files[$i]}:${site_lines[$i]}" >&2
  done
  exit 1
fi

work=$(mktemp -d)
backup_srcs=()
backup_tmps=()

backup_file_once() {
  local src="$1"
  local i
  for i in "${!backup_srcs[@]}"; do
    if [ "${backup_srcs[$i]}" = "$src" ]; then
      return 0
    fi
  done
  local idx="${#backup_srcs[@]}"
  local tmp="$work/backup_${idx}.orig"
  cp "$src" "$tmp"
  backup_srcs+=("$src")
  backup_tmps+=("$tmp")
}

restore_file() {
  local src="$1"
  local i
  for i in "${!backup_srcs[@]}"; do
    if [ "${backup_srcs[$i]}" = "$src" ]; then
      if [ -f "${backup_tmps[$i]}" ]; then
        cp "${backup_tmps[$i]}" "$src"
      fi
      return 0
    fi
  done
}

# The loop mutates source files in place, so an interrupted run must restore
# every backed-up file before the work directory goes away.
cleanup() {
  local i
  for i in "${!backup_srcs[@]}"; do
    if [ -f "${backup_tmps[$i]}" ]; then
      cp "${backup_tmps[$i]}" "${backup_srcs[$i]}"
    fi
  done
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

for i in "${!site_files[@]}"; do
  backup_file_once "${site_files[$i]}"
done

survived=()

for i in "${!site_files[@]}"; do
  src="${site_files[$i]}"
  line="${site_lines[$i]}"

  if ! sed -n "${line}p" "$src" | grep -q 'moveMem('; then
    echo "FAIL: $src:$line no longer holds a moveMem call, check the '# overlap-shift-guard' anchor" >&2
    sed -n "${line}p" "$src" >&2
    exit 1
  fi

  case "$src" in
    */multipart.nim)
      test_target="tests/test_multipart_stream.nim"
      ;;
    *)
      test_target="tests/test_overlappingrecv.nim"
      ;;
  esac

  restore_file "$src"
  python3 - "$src" "$line" <<'PY'
import sys

path, line = sys.argv[1], int(sys.argv[2])
lines = open(path).read().splitlines(True)
lines[line - 1] = lines[line - 1].replace("moveMem(", "copyMem(", 1)
open(path, "w").write("".join(lines))
PY

  echo "== $src:$line with copyMem ($test_target)"
  if ! nim c -d:useMalloc \
      --passC:-fsanitize=address --passL:-fsanitize=address \
      -o:"$work/test_mutation" "$test_target" >"$work/build.log" 2>&1; then
    echo "FAIL: build failed at $src:$line" >&2
    tail -20 "$work/build.log" >&2
    restore_file "$src"
    exit 1
  fi

  set +e
  ASAN_OPTIONS=detect_leaks=0 "$work/test_mutation" >"$work/run.log" 2>&1
  code=$?
  set -e

  restore_file "$src"

  # A non-zero exit alone proves nothing: a port already in use or any other
  # crash looks identical. The site is only caught when the sanitizer named the
  # overlap and the process died from it.
  if grep -q 'memcpy-param-overlap' "$work/run.log"; then
    echo "caught (exit $code): memcpy-param-overlap"
  elif [ "$code" -eq 0 ]; then
    echo "SURVIVED: copyMem at $src:$line passed $test_target" >&2
    survived+=("$src:$line")
  else
    echo "SURVIVED: copyMem at $src:$line aborted (exit $code) without the overlap report" >&2
    tail -20 "$work/run.log" >&2
    survived+=("$src:$line")
  fi
done

if [ "${#survived[@]}" -ne 0 ]; then
  echo "FAIL: copyMem survived at site(s): ${survived[*]}" >&2
  exit 1
fi

echo "all $expected_sites overlapping shifts abort under ASan with copyMem"
