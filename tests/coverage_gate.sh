#!/usr/bin/env bash
# Line coverage for the gated src/qummy modules.
#
#     bash tests/coverage_gate.sh                  # build, measure, pass/fail
#     bash tests/coverage_gate.sh --min-pct 80     # default floor (REL-0)
#     bash tests/coverage_gate.sh --keep /tmp/cov  # keep binaries and .gcda
#
# Covers the modules listed in MODULES below. Each entry has an optional third
# field for a per-module percentage floor (default: --min-pct). Lower floors
# on workers.nim and reactor.nim reflect OS-specific selector branches and
# should only ratchet upward.
#
# Each driving test uses its own nimcache because gcov writes one .gcda per
# object file and a shared cache would overwrite earlier counts. Requires
# gcov(1) (or llvm-cov) and python3.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

MIN_PCT=80
KEEP=""
while [ $# -gt 0 ]; do
  case "$1" in
    --min-pct) MIN_PCT="${2:?--min-pct needs a number}"; shift 2 ;;
    --keep) KEEP="${2:?--keep needs a directory}"; shift 2 ;;
    -h|--help) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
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

if grep -q -- "--stdout" < <("${GCOV_CMD[@]}" --help 2>&1); then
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
  "src/qummy/private/ip_limits.nim:test_per_peer_limit.nim"
  "src/qummy/ratelimit.nim:test_rate_limit.nim"
  "src/qummy/metrics.nim:test_metrics.nim"
  "src/qummy/cookies.nim:test_cookies.nim"
  "src/qummy/helpers.nim:test_helpers.nim"
  "src/qummy/middlewares.nim:test_middlewares.nim"
  "src/qummy/static_files.nim:test_sendfile.nim,test_static_files.nim"
  "src/qummy/private/static_encoding.nim:test_static_files.nim"
  "src/qummy/health.nim:test_health.nim"
  "src/qummy/private/listener.nim:test_unix_socket.nim,test_ipv6.nim"
  "src/qummy/fileloggers.nim:test_fileloggers.nim,test_metrics.nim"
  "src/qummy/private/log_escape.nim:test_fileloggers.nim,test_middlewares.nim"
  "src/qummy/private/shutdown_signals.nim:test_sigterm.nim"
  "src/qummy/private/lifecycle.nim:test_server_lifecycle.nim,test_multi_reactor.nim,test_close_drain.nim,test_unix_socket.nim,test_reactor_safety.nim"
  "src/qummy/private/stream_registry.nim:test_stream_lifetime.nim,test_request_lifetime.nim,test_inline_stream_backpressure.nim,test_streaming_response.nim"
  # workers.nim (63%) and reactor.nim (55%) use ubuntu/epoll floors minus one
  # point because selector branches vary by OS. Only raise floors.
  "src/qummy/private/workers.nim:test_worker_lanes.nim,test_multi_reactor.nim,test_handoff_wakeup_stress.nim:63"
  "src/qummy/private/reactor.nim:test_read_drain.nim,test_http.nim:55"
)

run_test() {
  local test_file="$1"
  local cache="$OUT_DIR/nimcache-${test_file%.nim}"
  local binary="$OUT_DIR/${test_file%.nim}"
  if [ -f "$cache/status" ]; then
    return 0
  fi
  mkdir -p "$cache"

  if ! nim c --hints:off --warnings:off -d:useMalloc --debugger:native \
      --passC:--coverage --passL:--coverage \
      --nimcache:"$cache" -o:"$binary" "tests/$test_file" \
      >"$cache/build.log" 2>&1; then
    tail -4 "$cache/build.log" >&2
    printf '%s\n' "BUILD FAILED ($test_file)" >"$cache/status"
    return 0
  fi

  # A failing test is a coverage run that cannot be trusted: the code it
  # would have reached was never executed.
  if ! "$binary" >"$cache/run.log" 2>&1; then
    tail -6 "$cache/run.log" >&2
    printf '%s\n' "TEST FAILED ($test_file)" >"$cache/status"
    return 0
  fi

  printf 'ok\n' >"$cache/status"
}

# `--stdout` / `-t` prints every source file the object contains, in sections
# that start with `0:Source:<path>`. Keep only the section for this module,
# ignore blank/comment lines that Nim's `#line` C expansion bleeds onto, and
# take the union across drivers: a line is covered if any run covered it.
cat >"$OUT_DIR/measure.py" <<'PY'
import re, subprocess, sys

module = sys.argv[1]
floor = float(sys.argv[2])
gcov_len = int(sys.argv[3])
gcov_cmd = sys.argv[4:4 + gcov_len]
stdout_flag = sys.argv[4 + gcov_len]
objects = sys.argv[5 + gcov_len:]
counts, executable = {}, set()
line_re = re.compile(r"^\s*([-0-9#=*]+):\s*(\d+):(.*)")
for obj in objects:
    out = subprocess.run([*gcov_cmd, stdout_flag, "-o", obj.rsplit("/", 1)[0], obj],
                         capture_output=True, text=True).stdout
    in_module = False
    for raw in out.splitlines():
        # Count column padding varies by gcov flavor; match header shape only.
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
total = len(executable)
if total == 0:
    print("0 0.00 UNREADABLE")
else:
    covered = sum(1 for line in executable if counts.get(line, 0) > 0)
    pct = covered * 100.0 / total
    if pct < floor:
        # Name the lines that no driver executed, so a failing floor can be
        # fixed without rerunning the gate on a local machine.
        missing = sorted(line for line in executable if counts.get(line, 0) == 0)
        sys.stderr.write(f"uncovered {module}: {missing}\n")
    print(total, f"{pct:.2f}", "FAIL" if pct < floor else "ok")
PY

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

  gcno_paths=()
  verdict=""
  IFS=',' read -ra tests <<<"$test_list"
  for test_file in "${tests[@]}"; do
    cache="$OUT_DIR/nimcache-${test_file%.nim}"
    run_test "$test_file"
    status="$(cat "$cache/status")"
    if [ "$status" != "ok" ]; then
      verdict="$status"
      break
    fi
    if [ ! -f "$cache/$gcno" ]; then
      verdict="NOT COMPILED ($test_file)"
      break
    fi
    gcno_paths+=("$cache/$gcno")
  done

  if [ -n "$verdict" ]; then
    printf '%-32s %8s %8s %6s  %s\n' "$module" "-" "-" "$floor" "$verdict"
    failures=$((failures + 1))
    continue
  fi

  cov_out="$(python3 "$OUT_DIR/measure.py" "$module" "$floor" "${#GCOV_CMD[@]}" "${GCOV_CMD[@]}" "$GCOV_STDOUT_FLAG" "${gcno_paths[@]}")"
  read -r total pct marker <<<"$cov_out"

  if [ -z "${total:-}" ] || [ "${marker:-UNREADABLE}" = "UNREADABLE" ]; then
    printf '%-32s %8s %8s %6s  %s\n' "$module" "?" "?" "$floor" "UNREADABLE"
    failures=$((failures + 1))
    continue
  fi
  if [ "$marker" = "FAIL" ]; then
    failures=$((failures + 1))
  fi
  printf '%-32s %8s %7s%% %6s  %s\n' "$module" "$total" "$pct" "$floor" "$marker"
done

echo
if [ "$failures" -gt 0 ]; then
  echo "coverage_gate: FAIL: $failures module(s) below their floor or unmeasurable"
  echo "coverage_gate: artifacts in $OUT_DIR"
  exit 1
fi
echo "coverage_gate: PASS: every gated module at or above its floor"
if [ -z "$KEEP" ]; then
  rm -rf "$OUT_DIR"
else
  echo "coverage_gate: kept $OUT_DIR"
fi
