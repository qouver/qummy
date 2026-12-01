#!/usr/bin/env bash
# Line coverage for the modules that landed in 0.9.0.
#
#     bash tests/coverage_gate.sh                  # build, measure, pass/fail
#     bash tests/coverage_gate.sh --min-pct 80     # the number REL-0.9 quotes
#     bash tests/coverage_gate.sh --keep /tmp/cov  # keep binaries and .gcda
#
# Only the 0.9.0 modules are gated. `src/qummy.nim`, `reactor.nim`, and the rest
# are measured by the existing suite and would drag the denominator toward code
# whose branches no test can reach on a laptop (a kqueue error path, an accept
# failure). A gate that cannot pass is not a gate.
#
# One nimcache per driving test: gcov writes one .gcda per object file, and a
# shared cache has the last-linked binary overwrite what the earlier ones
# recorded. That costs a recompile per test, which is why this is a pre-release
# check and not a required PR job. It needs gcov(1) and python3.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

MIN_PCT=80
KEEP=""
while [ $# -gt 0 ]; do
  case "$1" in
    --min-pct) MIN_PCT="${2:?--min-pct needs a number}"; shift 2 ;;
    --keep) KEEP="${2:?--keep needs a directory}"; shift 2 ;;
    -h|--help) sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "coverage_gate: unknown argument '$1'" >&2; exit 2 ;;
  esac
done

command -v gcov >/dev/null 2>&1 || {
  echo "coverage_gate: gcov not found; install gcc (or run on Linux)" >&2
  exit 2
}

OUT_DIR="${KEEP:-$(mktemp -d -t qummy-cov-XXXXXX)}"
mkdir -p "$OUT_DIR"

# module:comma-separated driving tests. A module added in a later release does
# not belong here; a module that loses its test is reported as unmeasurable
# rather than dropped. Two tests are listed where one covers the text path and
# the other the JSON path.
MODULES=(
  "src/qummy/trusted_proxy.nim:test_trusted_proxy.nim"
  "src/qummy/ip_limits.nim:test_per_peer_limit.nim"
  "src/qummy/ratelimit.nim:test_rate_limit.nim"
  "src/qummy/metrics.nim:test_metrics.nim"
  "src/qummy/cookies.nim:test_cookies.nim"
  "src/qummy/helpers.nim:test_helpers.nim"
  "src/qummy/middlewares.nim:test_middlewares.nim"
  "src/qummy/static_files.nim:test_sendfile.nim"
  "src/qummy/fileloggers.nim:test_fileloggers.nim,test_metrics.nim"
)

printf '%-32s %8s %8s\n' "module" "lines" "cover"
printf '%-32s %8s %8s\n' "--------------------------------" "-----" "-----"

failures=0
for entry in "${MODULES[@]}"; do
  module="${entry%%:*}"
  test_list="${entry##*:}"
  # Nim drops `src/` from the object name because tests/config.nims puts it on
  # `--path`: `src/qummy/cookies.nim` becomes `@pqummy@scookies.nim.c.gcno`.
  objname="${module#src/}"
  objname="${objname%.nim}"
  gcno="@p${objname//\//@s}.nim.c.gcno"

  gcda_paths=()
  verdict=""
  IFS=',' read -ra tests <<<"$test_list"
  for test_file in "${tests[@]}"; do
    cache="$OUT_DIR/nimcache-${test_file%.nim}"
    binary="$OUT_DIR/${test_file%.nim}"
    mkdir -p "$cache"

    if ! nim c --hints:off --warnings:off -d:useMalloc --debugger:native \
        --passC:--coverage --passL:--coverage \
        --nimcache:"$cache" -o:"$binary" "tests/$test_file" \
        >"$cache/build.log" 2>&1; then
      verdict="BUILD FAILED ($test_file)"
      tail -4 "$cache/build.log" >&2
      break
    fi

    # A failing test is a coverage run that cannot be trusted: the code it
    # would have reached was never executed.
    if ! "$binary" >"$cache/run.log" 2>&1; then
      verdict="TEST FAILED ($test_file)"
      tail -6 "$cache/run.log" >&2
      break
    fi

    if [ ! -f "$cache/$gcno" ]; then
      verdict="NOT COMPILED ($test_file)"
      break
    fi
    gcda_paths+=("$cache/$gcno")
  done

  if [ -n "$verdict" ]; then
    printf '%-32s %8s %8s  %s\n' "$module" "-" "-" "$verdict"
    failures=$((failures + 1))
    continue
  fi

  # `--stdout` prints every source file the object contains, in sections that
  # start with `0:Source:<path>`. Keep only the section for this module, then
  # take the union across drivers: a line is covered if any run covered it.
  read -r covered total < <(python3 - "$module" "${gcda_paths[@]}" <<'PY'
import re, subprocess, sys

module, objects = sys.argv[1], sys.argv[2:]
counts, executable = {}, set()
line_re = re.compile(r"^\s*([-0-9#=]+):\s*(\d+):")
for obj in objects:
    out = subprocess.run(["gcov", "--stdout", "-o", obj.rsplit("/", 1)[0], obj],
                         capture_output=True, text=True).stdout
    in_module = False
    for raw in out.splitlines():
        if raw.startswith("        -:    0:Source:"):
            in_module = raw.endswith("Source:" + module)
            continue
        if not in_module:
            continue
        m = line_re.match(raw)
        if not m:
            continue
        count_text, line = m.group(1).strip(), int(m.group(2))
        if count_text == "-":
            continue
        executable.add(line)
        n = 0 if count_text.startswith("#") else int(count_text)
        counts[line] = max(counts.get(line, 0), n)
print(sum(1 for line in executable if counts.get(line, 0) > 0), len(executable))
PY
)

  if [ -z "${total:-}" ] || [ "${total:-0}" -eq 0 ]; then
    printf '%-32s %8s %8s  %s\n' "$module" "?" "?" "UNREADABLE"
    failures=$((failures + 1))
    continue
  fi
  pct="$(awk -v c="$covered" -v t="$total" 'BEGIN { printf "%.2f", c * 100 / t }')"

  # awk, not the shell: integer truncation would turn 79.99% into a pass.
  if awk -v p="$pct" -v m="$MIN_PCT" 'BEGIN { exit !(p + 0 < m + 0) }'; then
    marker="FAIL"
    failures=$((failures + 1))
  else
    marker="ok"
  fi
  printf '%-32s %8s %7s%%  %s\n' "$module" "$total" "$pct" "$marker"
done

echo
if [ "$failures" -gt 0 ]; then
  echo "coverage_gate: FAIL — $failures module(s) below ${MIN_PCT}% or unmeasurable"
  echo "coverage_gate: artifacts in $OUT_DIR"
  exit 1
fi
echo "coverage_gate: PASS — every gated module at or above ${MIN_PCT}%"
if [ -z "$KEEP" ]; then
  rm -rf "$OUT_DIR"
else
  echo "coverage_gate: kept $OUT_DIR"
fi
