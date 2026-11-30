#!/bin/sh
# One reproducible benchmark run.
#
# Writes bench/results/<commit>.md, named after the commit whose tree was
# built. Every number in the repository comes from a file this script wrote;
# nothing is typed by hand.
#
#   ./bench/run.sh
#
# Tune with WRK_ARGS, WRK_RUNS and PORT. Results describe one machine at one
# moment. Do not compare them with measurements from other hardware.
set -eu

WRK_ARGS=${WRK_ARGS:-"-t10 -c100 -d10s"}
WRK_RUNS=${WRK_RUNS:-3}
PORT=${PORT:-8080}
export PORT
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SHA=$(git -C "$ROOT" rev-parse HEAD)
OUT=$ROOT/bench/results/$SHA.md
BIN=${TMPDIR:-/tmp}/qummy-bench-$$
TABLE=$BIN/table.md
RAW=$BIN/raw.txt
SKIPPED=$BIN/skipped.md
SERVER_PID=
LOG=

cleanup() {
  if [ -n "$SERVER_PID" ]; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  rm -rf "$BIN"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

die() {
  echo "bench: $*" >&2
  exit 1
}

case $WRK_RUNS in
  ''|*[!0-9]*) die "WRK_RUNS must be a positive integer, got '$WRK_RUNS'" ;;
esac
[ "$WRK_RUNS" -ge 1 ] || die "WRK_RUNS must be at least 1"

command -v wrk >/dev/null 2>&1 || die "wrk not found.
  macOS:         brew install wrk
  Debian/Ubuntu: apt-get install wrk
This script does not skip the benchmark when wrk is missing."
command -v nim >/dev/null 2>&1 || die "nim not found: https://nim-lang.org/install.html"

mkdir -p "$BIN" "$ROOT/bench/results"
: > "$TABLE"
: > "$RAW"
: > "$SKIPPED"

port_open() {
  if command -v nc >/dev/null 2>&1; then
    nc -z 127.0.0.1 "$PORT" >/dev/null 2>&1
  else
    python3 -c "import socket,sys
s=socket.socket(); s.settimeout(0.2)
sys.exit(0 if s.connect_ex(('127.0.0.1',$PORT))==0 else 1)" 2>/dev/null
  fi
}

wait_port_open() {
  i=0
  while [ "$i" -lt 150 ]; do
    port_open && return 0
    i=$((i+1))
    sleep 0.2
  done
  return 1
}

wait_port_closed() {
  i=0
  while [ "$i" -lt 75 ]; do
    port_open || return 0
    i=$((i+1))
    sleep 0.2
  done
  echo "bench: port $PORT still open, quitting" >&2
  exit 1
}

stop_server() {
  if [ -n "$SERVER_PID" ]; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
    SERVER_PID=
  fi
  wait_port_closed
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
  runs=
  run=1
  while [ "$run" -le "$WRK_RUNS" ]; do
    raw=$(wrk $WRK_ARGS "http://127.0.0.1:$PORT/") || {
      stop_server
      die "wrk failed against $label"
    }
    rps=$(printf '%s\n' "$raw" | awk '/Requests\/sec:/ {print $2}')
    [ -n "$rps" ] || { stop_server; die "wrk printed no Requests/sec for $label"; }
    runs="$runs $rps"
    printf '\n=== %s run %s/%s ===\n%s\n' "$label" "$run" "$WRK_RUNS" "$raw" >> "$RAW"
    run=$((run+1))
  done
  stats=$(printf '%s\n' $runs | sort -n | awk '
    { v[NR] = $1 }
    END {
      mid = int((NR + 1) / 2)
      if (NR % 2 == 1) median = v[mid]
      else median = (v[mid] + v[mid + 1]) / 2
      printf "%.2f | %.2f | %.2f", median, v[1], v[NR]
    }')
  printf '| %s | %s |\n' "$label" "$stats" >> "$TABLE"
  stop_server
}

skip() {
  printf '| %s | %s |\n' "$1" "$2" >> "$SKIPPED"
}

build_nim() {
  src=$1
  name=$2
  mm=$3
  threads=$4
  # The sleep10 harness lives in tests/, whose config.nims defines useMalloc
  # for every file compiled there. httpbeast 0.4.1 dies with SIGSEGV at startup
  # under that flag, so each benchmark build opts out; the tests, `nimble test`
  # and the CI sanitizer jobs keep their own -d:useMalloc.
  # shellcheck disable=SC2086
  nim c --hints:off -d:release --undef:useMalloc --mm:"$mm" --threads:"$threads" \
    -o:"$BIN/$name" "$src" >>"$BIN/build.log" 2>&1
}

# --- workloads -------------------------------------------------------------
#
# sleep10: the upstream benchmark. Every server sleeps 10 ms per request, so
#          this measures how many requests 100 connections can keep in flight,
#          not how fast the server itself is.
# plain:   no sleep, 26-byte body. This is the server-under-load number.

run_workload() {
  workload=$1
  dir=$2
  echo "bench: workload $workload from $dir" >&2

  for spec in "qummy:orc:on" "asynchttpserver:orc:off" "httpbeast:orc:on" \
              "jester:orc:off" "prologue:orc:off"
  do
    name=${spec%%:*}
    rest=${spec#*:}
    mm=${rest%%:*}
    threads=${rest#*:}
    if [ "$workload" = sleep10 ]; then
      src=$ROOT/tests/wrk_$name.nim
      bin=wrk_$name
      label="wrk_$name"
    else
      # srv_ prefix so the file does not shadow src/qummy.nim on the search path.
      src=$dir/srv_$name.nim
      bin=${workload}_$name
      label="$name"
    fi
    if ! build_nim "$src" "$bin" "$mm" "$threads"; then
      skip "$label ($workload)" "build failed on this machine"
      continue
    fi
    LOG=$BIN/$bin.log
    measure "$label ($workload)" "$BIN/$bin"
  done

  if command -v go >/dev/null 2>&1 &&
     (cd "$ROOT" && go build -o "$BIN/go_$workload" "$dir/wrk_go.go") >>"$BIN/build.log" 2>&1; then
    LOG=$BIN/go_$workload.log
    measure "go ($workload)" "$BIN/go_$workload"
  else
    skip "go ($workload)" "no working go toolchain here"
  fi

  if command -v node >/dev/null 2>&1; then
    LOG=$BIN/node_$workload.log
    measure "node ($workload)" node "$dir/wrk_node.js"
  else
    skip "node ($workload)" "no node here"
  fi
}

run_workload sleep10 "$ROOT/tests"
run_workload plain "$ROOT/bench/servers"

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
[ -z "$(git -C "$ROOT" status --porcelain -- src tests qummy.nimble)" ] || tree=dirty

{
  echo "# Benchmark results"
  echo
  echo "Generated by \`bench/run.sh\` at commit \`$SHA\`; the file is named after"
  echo "that commit. Do not edit by hand, re-run the script."
  echo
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
  echo "| command | WRK_ARGS=\"$WRK_ARGS\" WRK_RUNS=$WRK_RUNS ./bench/run.sh |"
  echo "| wrk args | $WRK_ARGS http://127.0.0.1:$PORT/ |"
  echo
  echo "## Requests per second"
  echo
  echo "Each server is started once and driven $WRK_RUNS times; the table shows the"
  echo "median and the min-max spread. Every server returns the same 26-byte body"
  echo "on \`GET /\`."
  echo
  echo "- \`sleep10\`: the server sleeps 10 ms per request, as in the original"
  echo "  benchmark this project inherited. It measures how many requests 100"
  echo "  connections keep in flight; the servers converge near 100 / 0.010 s ="
  echo "  10,000 req/s and the differences are scheduling noise."
  echo "- \`plain\`: no sleep. This is the number that separates the servers."
  echo
  echo "| Server | Median req/s | Min | Max |"
  echo "| --- | --- | --- | --- |"
  cat "$TABLE"
  if [ -s "$SKIPPED" ]; then
    echo
    echo "### Skipped"
    echo
    echo "| Server | Reason |"
    echo "| --- | --- |"
    cat "$SKIPPED"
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
