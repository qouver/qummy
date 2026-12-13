#!/bin/sh
# One reproducible benchmark run.
#
# Writes bench/results/<commit>.md, named after the commit whose tree was
# built. Every number in the repository comes from a file this script wrote;
# nothing is typed by hand.
#
#   ./bench/run.sh
#
# Tune with WRK_ARGS, WRK_RUNS, PORT, QUMMY_WORKERS and QUMMY_IO_THREADS.
# Unset, qummy runs the library default (ioThreads = nproc, workerThreads =
# nproc * 10), plus a `qummy-inline` row (handlers on the reactor) for the
# plain workload. Results describe one machine at one moment. Do not compare
# them with measurements from other hardware.
#
# The run refuses to start at 1-minute loadavg >= 4; see the host load guard
# in bench/lib.sh for BENCH_LOADAVG_FORCE (writes a NOT QUOTABLE file).
set -eu

# bash prints 0m10.030s and dash 10.03; the parser below accepts both.
TIMEFORMAT='real %R user %U sys %S'
export TIMEFORMAT

WRK_ARGS=${WRK_ARGS:-"-t10 -c100 -d10s --latency"}
WRK_RUNS=${WRK_RUNS:-3}
PORT=${PORT:-8080}
export PORT
# shellcheck disable=SC1007
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
. "$ROOT/bench/lib.sh"
SHA=$(git -C "$ROOT" rev-parse HEAD)
OUT=$ROOT/bench/results/$SHA.md
BIN=${TMPDIR:-/tmp}/qummy-bench-$$
TABLE=$BIN/table.md
RAW=$BIN/raw.txt
SKIPPED=$BIN/skipped.md
CPU=$BIN/cpu.txt
SERVER_PID=
RSS_SAMPLER_PID=
LOG=

cleanup() {
  stop_rss_sampler
  if [ -n "$SERVER_PID" ]; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  rm -rf "$BIN"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

case $WRK_RUNS in
  ''|*[!0-9]*) die "WRK_RUNS must be a positive integer, got '$WRK_RUNS'" ;;
esac
[ "$WRK_RUNS" -ge 1 ] || die "WRK_RUNS must be at least 1"

command -v wrk >/dev/null 2>&1 || die "wrk not found.
  macOS:         brew install wrk
  Debian/Ubuntu: apt-get install wrk
This script does not skip the benchmark when wrk is missing."
command -v nim >/dev/null 2>&1 || die "nim not found: https://nim-lang.org/install.html"
command -v curl >/dev/null 2>&1 || die "curl not found: it verifies every server before a run is recorded"
load_gate_start
QUMMY_ENV="QUMMY_IO_THREADS=${QUMMY_IO_THREADS:-default} QUMMY_WORKERS=${QUMMY_WORKERS:-default}"

mkdir -p "$BIN" "$ROOT/bench/results"
: > "$TABLE"
: > "$RAW"
: > "$SKIPPED"
: > "$CPU"

# cpu_seconds <pid>: CPU time this process has used so far, in seconds. Both
# `ps` formats are handled: macOS "0:01.34" and Linux "00:00:01".
cpu_seconds() {
  ps -o time= -p "$1" 2>/dev/null | awk '
    NF {
      gsub(/[ \t]/, "")
      n = split($0, days, "-")
      n = split(days[n], parts, ":")
      sec = 0
      for (i = 1; i <= n; i++) sec = sec * 60 + parts[i]
      printf "%.2f", sec
      exit
    }
    END { if (!NF) printf "0" }'
}

# median_latency <token...>: median of wrk latency tokens (us/ms/s/m/h) sorted
# numerically in microseconds and formatted back, or "-" if none.
median_latency() {
  if [ $# -eq 0 ]; then
    printf '%s' "-"
    return
  fi
  printf '%s\n' "$@" | awk '
    function to_us(s) {
      if (s ~ /^[0-9.]+us$/) { sub(/us$/, "", s); return s + 0 }
      if (s ~ /^[0-9.]+ms$/) { sub(/ms$/, "", s); return (s + 0) * 1000 }
      if (s ~ /^[0-9.]+s$/)  { sub(/s$/,  "", s); return (s + 0) * 1000000 }
      if (s ~ /^[0-9.]+m$/)  { sub(/m$/,  "", s); return (s + 0) * 60000000 }
      if (s ~ /^[0-9.]+h$/)  { sub(/h$/,  "", s); return (s + 0) * 3600000000 }
      return -1
    }
    {
      u = to_us($1)
      if (u >= 0) printf "%.6f\n", u
    }' | sort -n | awk '
    { v[NR] = $1 }
    END {
      if (NR == 0) { printf "-"; exit }
      mid = int((NR + 1) / 2)
      med = (NR % 2 == 1) ? v[mid] : (v[mid] + v[mid + 1]) / 2
      if (med < 1000) printf "%.2fus", med
      else if (med < 1000000) printf "%.2fms", med / 1000
      else printf "%.2fs", med / 1000000
    }'
}

# seconds <real|user|sys> <timefile>: one figure out of `time`'s output.
# Handles both shapes this script meets: dash's three lines, each "real 10.03",
# and bash's TIMEFORMAT, one line "real 1.008 user 0.001 sys 0.002". The value
# is scanned by field name, never by position, so the shape does not matter.
seconds() {
  awk -v key="$1" '
    function toSec(v,  parts, n, i, sec) {
      sub(/s$/, "", v)
      n = split(v, parts, "m")
      sec = 0
      for (i = 1; i <= n; i++) sec = sec * 60 + parts[i]
      return sec
    }
    {
      for (i = 1; i < NF; i++) {
        if ($i == key) { value = $(i + 1); break }
      }
    }
    END { if (value != "") printf "%.2f", toSec(value); else printf "0" }' "$2"
}

# verify_server <label>: curls / once and asserts the 26-byte body, so a
# server that answers the wrong body never reaches the table.
verify_server() {
  label=$1
  hello=$(curl -sS "http://127.0.0.1:$PORT/") ||
    die "$label: GET / failed"
  [ "$hello" = "abcdefghijklmnopqrstuvwxyz" ] ||
    die "$label: GET / body mismatch, expected the 26-byte alphabet"
  echo "bench: $label verified (26B /)" >&2
}

# measure <label> <command...>
#
# Starts the server once and drives wrk $WRK_RUNS times against it, so the
# table shows the median with its min and max instead of a single noisy sample.
measure() {
  label=$1
  shift
  echo "bench: $label" >&2
  "$@" >"$LOG" 2>&1 &
  SERVER_PID=$!
  if ! wait_port_open; then
    stop_server
    echo "bench: $label did not open port $PORT; server output:" >&2
    cat "$LOG" >&2 || true
    exit 1
  fi
  sleep 1
  verify_server "$label"
  # Discarded 2 s warmup with the measured arguments, so run 1 is not a cold start.
  # shellcheck disable=SC2046
  wrk $(printf '%s\n' "$WRK_ARGS" | sed 's/-d[0-9][0-9]*s/-d2s/') \
    "http://127.0.0.1:$PORT/" >/dev/null 2>&1 || true
  rss_file=$BIN/rss.txt
  rss_init=$(rss_kb "$SERVER_PID")
  printf '%s\n' "$rss_init" > "$rss_file"
  sample_rss "$SERVER_PID" "$rss_file" "$rss_init" &
  # shellcheck disable=SC2034 # read by stop_rss_sampler in lib.sh
  RSS_SAMPLER_PID=$!
  runs=
  p50_runs=
  p99_runs=
  run=1
  while [ "$run" -le "$WRK_RUNS" ]; do
    srv_cpu_before=$(cpu_seconds "$SERVER_PID")
    # shellcheck disable=SC2086
    if ! { time wrk $WRK_ARGS "http://127.0.0.1:$PORT/" >"$BIN/wrk.out" 2>&1; } 2>"$BIN/time.txt"; then
      stop_server
      die "wrk failed against $label"
    fi
    srv_cpu_after=$(cpu_seconds "$SERVER_PID")
    raw=$(cat "$BIN/wrk.out")
    reject_non2xx "$raw" "$label: non-2xx responses; refusing to record numbers"
    real=$(seconds real "$BIN/time.txt")
    wrk_cpu=$(awk -v u="$(seconds user "$BIN/time.txt")" \
                  -v s="$(seconds sys "$BIN/time.txt")" \
                  'BEGIN { printf "%.2f", u + s }')
    srv_cpu=$(awk -v a="$srv_cpu_before" -v b="$srv_cpu_after" \
                  'BEGIN { printf "%.2f", b - a }')
    rps=$(printf '%s\n' "$raw" | awk '/Requests\/sec:/ {print $2}')
    [ -n "$rps" ] || { stop_server; die "wrk printed no Requests/sec for $label"; }
    p50=$(wrk_percentile "50%" "$raw")
    p99=$(wrk_percentile "99%" "$raw")
    [ -z "$p50" ] || p50_runs="$p50_runs $p50"
    [ -z "$p99" ] || p99_runs="$p99_runs $p99"
    # wrk prints this line only when at least one counter is non-zero, so an
    # absent line means a clean run and is recorded as such, not as a blank.
    sock=$(printf '%s\n' "$raw" | awk '/Socket errors:/ { sub(/^[ \t]+/, ""); print; exit }')
    [ -n "$sock" ] || sock="none"
    printf '%s|%s|%s|%s|%s|%s|%s\n' \
      "$label" "$workload" "$srv_cpu" "$real" "$wrk_cpu" "$sock" "$rps" \
      >> "$CPU"
    runs="$runs $rps"
    printf '\n=== %s run %s/%s ===\n%s\n' "$label" "$run" "$WRK_RUNS" "$raw" >> "$RAW"
    run=$((run+1))
  done
  stop_rss_sampler
  rss_now=$(rss_kb "$SERVER_PID")
  rss_sampled=$(cat "$rss_file" 2>/dev/null || echo 0)
  peak_rss=$(awk -v a="$rss_now" -v b="$rss_sampled" '
    BEGIN {
      m = (a + 0 > b + 0 ? a + 0 : b + 0)
      if (m > 0) printf "%.1f MB", m / 1024.0
      else printf "-"
    }')
  # shellcheck disable=SC2086
  stats=$(printf '%s\n' $runs | sort -n | awk '
    { v[NR] = $1 }
    END {
      mid = int((NR + 1) / 2)
      if (NR % 2 == 1) median = v[mid]
      else median = (v[mid] + v[mid + 1]) / 2
      printf "%.2f | %.2f | %.2f", median, v[1], v[NR]
    }')
  # shellcheck disable=SC2086
  p50_med=$(median_latency $p50_runs)
  # shellcheck disable=SC2086
  p99_med=$(median_latency $p99_runs)
  printf '| %s | %s | %s | %s | %s |\n' \
    "$label" "$stats" "$p50_med" "$p99_med" "$peak_rss" >> "$TABLE"
  stop_server
}

build_nim() {
  src=$1
  name=$2
  mm=$3
  threads=$4
  workload=$5
  # `-d:sleep10` is the only difference between the two workloads for a given
  # server: one source, built twice. Nothing else in the build changes.
  define=
  if [ "$workload" = sleep10 ]; then
    define="-d:sleep10"
  fi
  # httpbeast 0.4.1 dies with SIGSEGV at startup under -d:useMalloc, so every
  # benchmark build opts out explicitly. The tests, `nimble test` and the CI
  # sanitizer jobs keep their own -d:useMalloc from tests/config.nims.
  # shellcheck disable=SC2086
  nim c --hints:off -d:release $define --undef:useMalloc --mm:"$mm" \
    --threads:"$threads" -o:"$BIN/$name" "$src" >>"$BIN/build.log" 2>&1
}

# --- workloads -------------------------------------------------------------
#
# sleep10: the upstream benchmark. Every server sleeps 10 ms per request, so
#          this measures how many requests 100 connections can keep in flight,
#          not how fast the server itself is.
# plain:   no sleep, 26-byte body. This is the server-under-load number.

run_workload() {
  workload=$1
  dir=$ROOT/bench/servers
  echo "bench: workload $workload from $dir" >&2

  # One source per server, built once per workload; the table label keeps the
  # historical `wrk_` name for the sleep10 rows so old tables still line up.
  for spec in "qummy:orc:on" "asynchttpserver:orc:off" "httpbeast:orc:on" \
              "jester:orc:off" "prologue:orc:off"
  do
    name=${spec%%:*}
    rest=${spec#*:}
    mm=${rest%%:*}
    threads=${rest#*:}
    src=$dir/srv_$name.nim
    bin=${workload}_$name
    if [ "$workload" = sleep10 ]; then
      label="wrk_$name"
    else
      label="$name"
    fi
    if ! build_nim "$src" "$bin" "$mm" "$threads" "$workload"; then
      skip "$label ($workload)" "build failed on this machine"
      continue
    fi
    LOG=$BIN/$bin.log
    if [ "$name" != qummy ]; then
      measure "$label ($workload)" "$BIN/$bin"
      continue
    fi
    # shellcheck disable=SC2086 # QUMMY_ENV is a list of NAME=value words
    measure "$label ($workload)" env $QUMMY_ENV "$BIN/$bin"
    # Inline runs the handler on the reactor, so sleep10 would block it; only
    # the plain workload gets an inline row.
    if [ "$workload" = plain ]; then
      # shellcheck disable=SC2086
      measure "$label-inline ($workload)" env $QUMMY_ENV QUMMY_INLINE=1 "$BIN/$bin"
    fi
  done

  if [ "$workload" = sleep10 ]; then
    sleep_env=10
  else
    sleep_env=
  fi

  if command -v go >/dev/null 2>&1 &&
     (cd "$ROOT" && go build -o "$BIN/go_$workload" "$dir/bench_go.go") >>"$BIN/build.log" 2>&1; then
    LOG=$BIN/go_$workload.log
    BENCH_SLEEP_MS="$sleep_env" measure "go ($workload)" "$BIN/go_$workload"
  else
    skip "go ($workload)" "no working go toolchain here"
  fi

  if command -v node >/dev/null 2>&1; then
    LOG=$BIN/node_$workload.log
    BENCH_SLEEP_MS="$sleep_env" measure "node ($workload)" node "$dir/bench_node.js"
  else
    skip "node ($workload)" "no node here"
  fi

  # The fastify module must resolve from bench/servers (its node_modules or an
  # ancestor's); the check runs from that directory so it resolves exactly what
  # the ESM import in srv_fastify.mjs will.
  if command -v node >/dev/null 2>&1 &&
     (cd "$dir" && node -e "require.resolve('fastify')") >/dev/null 2>&1; then
    LOG=$BIN/fastify_$workload.log
    BENCH_SLEEP_MS="$sleep_env" measure "fastify ($workload)" node "$dir/srv_fastify.mjs"
  else
    skip "fastify ($workload)" "no node with a resolvable fastify module here"
  fi

  # cargo caches the build, so the second workload's build is a no-op. The
  # target dir lives under $BIN and the lock file cargo writes next to
  # Cargo.toml is gitignored, so the checkout stays clean.
  if command -v cargo >/dev/null 2>&1 &&
     (cd "$dir/srv_axum" && CARGO_TARGET_DIR="$BIN/axum-target" cargo build --release) >>"$BIN/build.log" 2>&1; then
    LOG=$BIN/axum_$workload.log
    BENCH_SLEEP_MS="$sleep_env" measure "axum ($workload)" "$BIN/axum-target/release/srv_axum"
  else
    skip "axum ($workload)" "no working cargo toolchain here"
  fi
}

run_workload sleep10
run_workload plain

# --- record the machine, then the table -----------------------------------

cpu=
if [ "$(uname -s)" = Darwin ]; then
  cpu=$(sysctl -n machdep.cpu.brand_string 2>/dev/null || true)
else
  cpu=$(awk -F': ' '/model name/ {print $2; exit}' /proc/cpuinfo 2>/dev/null || true)
fi
[ -n "$cpu" ] || cpu=unknown
nproc=$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo unknown)
subject=$(git -C "$ROOT" log -1 --format=%s "$SHA")
tree=clean
[ -z "$(git -C "$ROOT" status --porcelain -- src tests qummy.nimble bench/servers bench/api_mix.lua bench/lib.sh)" ] || tree=dirty

loadavg_end=$(loadavg_now)

{
  echo "# Benchmark results"
  echo
  echo "Generated by \`bench/run.sh\` at commit \`$SHA\`; the file is named after"
  echo "that commit. Do not edit by hand, re-run the script."
  echo
  quotable_banner
  echo "## Machine"
  echo
  echo "| Field | Value |"
  echo "| --- | --- |"
  echo "| date | $(date -u '+%Y-%m-%dT%H:%M:%SZ') |"
  echo "| commit | $SHA |"
  echo "| subject | $subject |"
  echo "| tree | $tree |"
  echo "| uname | $(uname -srm) |"
  echo "| cpu | $cpu |"
  echo "| cpus | $nproc |"
  echo "| nim | $(nim -v 2>/dev/null | head -1) |"
  echo "| wrk | $(wrk --version 2>&1 | head -1) |"
  echo "| loadavg at start | $LOADAVG_START (threshold $LOADAVG_MAX) |"
  echo "| loadavg at end | $loadavg_end |"
  echo "| command | WRK_ARGS=\"$WRK_ARGS\" WRK_RUNS=$WRK_RUNS $QUMMY_ENV ./bench/run.sh |"
  echo "| wrk args | $WRK_ARGS http://127.0.0.1:$PORT/ |"
  echo "| qummy config | $QUMMY_ENV (\`default\` is the library default: ioThreads = cpus, workerThreads = cpus * 10); qummy-inline adds QUMMY_INLINE=1 |"
  echo "| go | $(go version 2>/dev/null || echo 'not installed') |"
  echo "| node | $(node --version 2>/dev/null || echo 'not installed') |"
  echo "| cargo | $(cargo --version 2>/dev/null || echo 'not installed') |"
  [ -z "${BENCH_VIRT_NOTE:-}" ] || echo "| virtualization | $BENCH_VIRT_NOTE |"
  echo
  echo "## Requests per second"
  echo
  echo "Each server is started once and driven $WRK_RUNS times; the table shows the"
  echo "median req/s with its min-max spread, median p50/p99 latency (when"
  echo "\`--latency\` is enabled), and peak server RSS across the runs. Every server"
  echo "returns the same 26-byte body on \`GET /\`, verified with curl at each"
  echo "server start; a run whose wrk output reports non-2xx responses aborts"
  echo "the suite instead of being recorded."
  echo
  echo "- \`sleep10\`: the server sleeps 10 ms per request, as in the original"
  echo "  benchmark this project inherited. It measures how many requests 100"
  echo "  connections keep in flight."
  echo "- \`plain\`: no sleep. This is the number that separates the servers."
  echo
  echo "Files written before the PERF-007 fix ran qummy as 1 reactor and 100"
  echo "workers with no inline row; their qummy rows do not compare with these."
  echo
  echo "| Server | Median req/s | Min | Max | p50 | p99 | Peak RSS |"
  echo "| --- | --- | --- | --- | --- | --- | --- |"
  cat "$TABLE"
  if [ -s "$SKIPPED" ]; then
    echo
    echo "### Skipped"
    echo
    echo "| Server | Reason |"
    echo "| --- | --- |"
    cat "$SKIPPED"
  fi
  if [ -s "$CPU" ]; then
    echo
    echo "## CPU, per server and per client"
    echo
    echo "Both sides of the same run, as a percentage of one core. The server"
    echo "figure is the process's CPU time across the wrk run divided by that"
    echo "run's wall time; the wrk figure is user+sys out of \`time\`. A client"
    echo "above 100% used more than one core, which on this machine means it was"
    echo "measuring partly itself."
    echo
    echo "| Server | Server cpu | wrk cpu |"
    echo "| --- | --- | --- |"
    awk -F'|' '
      {
        server[$1] += $3
        client[$1] += $5
        real[$1] += $4
      }
      END {
        for (key in server) {
          printf "| %s | %.0f%% | %.0f%% |\n",
            key,
            (real[key] > 0 ? 100.0 * server[key] / real[key] : 0),
            (real[key] > 0 ? 100.0 * client[key] / real[key] : 0)
        }
      }' "$CPU" | sort

    echo
    echo "## wrk socket errors"
    echo
    echo "\`none\` means wrk printed no error line at all. Read errors are connections"
    echo "the client could not keep up with, not a server defect; see"
    echo "\`docs/benchmarks.md\` for the ceiling. A run with a large read-error"
    echo "count is a client-limited number and is published next to the others"
    echo "rather than dropped."
    echo
    echo '```'
    awk -F'|' '{ printf "%s: %s at %s req/s\n", $1, $6, $7 }' "$CPU"
    echo '```'
  fi

  echo
  echo "## Raw wrk output"
  echo
  echo '```'
  cat "$RAW"
  echo '```'
} > "$OUT.tmp"

mv "$OUT.tmp" "$OUT"
echo "bench: wrote $OUT" >&2
