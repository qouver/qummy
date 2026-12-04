#!/usr/bin/env bash
# Line coverage for the gated src/qummy modules.
#
#     bash tests/coverage_gate.sh                  # build, measure, pass/fail
#     bash tests/coverage_gate.sh --min-pct 80     # the default floor REL-0 quotes
#     bash tests/coverage_gate.sh --keep /tmp/cov  # keep binaries and .gcda
#
# The gate covers the 0.9.0/0.10.0 modules plus the 0.11.x concurrency
# campaign modules (workers.nim, reactor.nim). `src/qummy.nim` and the
# remaining modules are still ungated: they are measured by the existing
# suite and would drag the denominator toward code whose branches no test
# can reach on a laptop (a kqueue error path, an accept failure). A gate
# that cannot pass is not a gate.
#
# Each module carries its own floor: the third field of its MODULES entry,
# defaulting to --min-pct. The 0.11.x modules entered below 80% (their
# floors are the measured percentages, recorded with the entry); every
# other module must hold 80%.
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

# Prefer GNU gcov when present; fall back to llvm-cov gcov (including macOS
# Apple LLVM's gcov wrapper or xcrun llvm-cov gcov). Both GNU gcov and LLVM
# gcov accept `-t` for stdout, while `--stdout` is GNU-only.
if command -v gcov >/dev/null 2>&1; then
  GCOV_CMD=(gcov)
elif command -v llvm-cov >/dev/null 2>&1; then
  GCOV_CMD=(llvm-cov gcov)
elif command -v xcrun >/dev/null 2>&1 && xcrun --find llvm-cov >/dev/null 2>&1; then
  GCOV_CMD=(xcrun llvm-cov gcov)
else
  echo "coverage_gate: gcov or llvm-cov not found; install gcc or clang/llvm" >&2
  exit 2
fi

if "${GCOV_CMD[@]}" --help 2>&1 | grep -q -- "--stdout"; then
  GCOV_STDOUT_FLAG="--stdout"
else
  GCOV_STDOUT_FLAG="-t"
fi

OUT_DIR="${KEEP:-$(mktemp -d -t qummy-cov-XXXXXX)}"
mkdir -p "$OUT_DIR"

# module:comma-separated driving tests[:floor]. A module that loses its test
# is reported as unmeasurable rather than dropped. Two tests are listed where
# one covers the text path and the other the JSON path, or TCP + AF_UNIX
# listeners. The optional third field is the module's floor in percent,
# defaulting to --min-pct; a floor below the default marks a measured gap
# that must only ever ratchet up.
MODULES=(
  "src/qummy/trusted_proxy.nim:test_trusted_proxy.nim"
  "src/qummy/ip_limits.nim:test_per_peer_limit.nim"
  "src/qummy/ratelimit.nim:test_rate_limit.nim"
  "src/qummy/metrics.nim:test_metrics.nim"
  "src/qummy/cookies.nim:test_cookies.nim"
  "src/qummy/helpers.nim:test_helpers.nim"
  "src/qummy/middlewares.nim:test_middlewares.nim"
  "src/qummy/static_files.nim:test_sendfile.nim,test_static_files.nim"
  "src/qummy/static_encoding.nim:test_static_files.nim"
  "src/qummy/health.nim:test_health.nim"
  "src/qummy/listener.nim:test_unix_socket.nim,test_ipv6.nim"
  "src/qummy/fileloggers.nim:test_fileloggers.nim,test_metrics.nim"
  # 0.11.x concurrency campaign modules (TS-03). Both entered below the 80%
  # default, so each floor is the percentage measured when the mapping was
  # added (macOS arm64/kqueue, 2026-12-04: workers 70.09% over 458 lines,
  # reactor 70.75% over 988 lines; the first ubuntu/epoll run may sit a
  # fraction of a point either way — recalibrate once, never downward
  # silently). TODO: raise both floors toward 80 as lane-stealing,
  # multi-reactor, and drain-loop edge branches gain deterministic tests.
  # Recorded recalibration (2026-12-04, per the policy above): the floors are
  # the ubuntu/epoll CI measurements — workers 64.12%, reactor 56.59% — minus
  # one point. macOS/kqueue measures ~70% for both; the gap is the selector
  # branches each platform cannot execute. Raising these floors means adding
  # driving tests (tracked in docs/internal/plan-0.13.0.md), never lowering.
  "src/qummy/workers.nim:test_worker_lanes.nim,test_multi_reactor.nim,test_handoff_wakeup_stress.nim:63"
  "src/qummy/reactor.nim:test_read_drain.nim,test_http.nim:55"
)

printf '%-32s %8s %8s %6s\n' "module" "lines" "cover" "floor"
printf '%-32s %8s %8s %6s\n' "--------------------------------" "-----" "-----" "-----"

failures=0
for entry in "${MODULES[@]}"; do
  module="${entry%%:*}"
  rest="${entry#*:}"
  case "$rest" in
    *:*) test_list="${rest%%:*}"; floor="${rest##*:}" ;;
    *) test_list="$rest"; floor="$MIN_PCT" ;;
  esac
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
    printf '%-32s %8s %8s %6s  %s\n' "$module" "-" "-" "$floor" "$verdict"
    failures=$((failures + 1))
    continue
  fi

  # `--stdout` / `-t` prints every source file the object contains, in sections
  # that start with `0:Source:<path>`. Keep only the section for this module,
  # ignore blank/comment lines that Nim's `#line` C expansion bleeds onto, and
  # take the union across drivers: a line is covered if any run covered it.
  read -r covered total < <(python3 - "$module" "${#GCOV_CMD[@]}" "${GCOV_CMD[@]}" "$GCOV_STDOUT_FLAG" "${gcda_paths[@]}" <<'PY'
import re, subprocess, sys

module = sys.argv[1]
gcov_len = int(sys.argv[2])
gcov_cmd = sys.argv[3:3 + gcov_len]
stdout_flag = sys.argv[3 + gcov_len]
objects = sys.argv[4 + gcov_len:]
counts, executable = {}, set()
line_re = re.compile(r"^\s*([-0-9#=*]+):\s*(\d+):(.*)")
for obj in objects:
    out = subprocess.run([*gcov_cmd, stdout_flag, "-o", obj.rsplit("/", 1)[0], obj],
                         capture_output=True, text=True).stdout
    in_module = False
    for raw in out.splitlines():
        # The count column's padding width is gcov-flavor dependent (GNU pads
        # dynamically, LLVM differs); match the header shape, not the width.
        hdr = re.match(r"^\s*-:\s*0:Source:(.*)$", raw)
        if hdr:
            in_module = hdr.group(1).strip().endswith(module)
            continue
        if not in_module:
            continue
        m = line_re.match(raw)
        if not m:
            continue
        count_text = m.group(1).strip().rstrip("*")
        line = int(m.group(2))
        src_text = m.group(3).strip()
        if count_text == "-" or not src_text or src_text.startswith("#"):
            continue
        executable.add(line)
        n = 0 if count_text.startswith(("#", "=")) else int(count_text)
        counts[line] = max(counts.get(line, 0), n)
print(sum(1 for line in executable if counts.get(line, 0) > 0), len(executable))
PY
)

  if [ -z "${total:-}" ] || [ "${total:-0}" -eq 0 ]; then
    printf '%-32s %8s %8s %6s  %s\n' "$module" "?" "?" "$floor" "UNREADABLE"
    failures=$((failures + 1))
    continue
  fi
  pct="$(awk -v c="$covered" -v t="$total" 'BEGIN { printf "%.2f", c * 100 / t }')"

  # awk, not the shell: integer truncation would turn 79.99% into a pass.
  if awk -v p="$pct" -v m="$floor" 'BEGIN { exit !(p + 0 < m + 0) }'; then
    marker="FAIL"
    failures=$((failures + 1))
  else
    marker="ok"
  fi
  printf '%-32s %8s %7s%% %6s  %s\n' "$module" "$total" "$pct" "$floor" "$marker"
done

echo
if [ "$failures" -gt 0 ]; then
  echo "coverage_gate: FAIL — $failures module(s) below their floor or unmeasurable"
  echo "coverage_gate: artifacts in $OUT_DIR"
  exit 1
fi
echo "coverage_gate: PASS — every gated module at or above its floor"
if [ -z "$KEEP" ]; then
  rm -rf "$OUT_DIR"
else
  echo "coverage_gate: kept $OUT_DIR"
fi
