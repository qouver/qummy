#!/bin/sh
# One reproducible API-mix benchmark run.
#
# Writes bench/results/api-<commit>-<date>.md. Every API-mix number in
# docs/benchmarks.md comes from a file this script wrote; nothing is typed by
# hand.
#
#   ./bench/run_api.sh
#
# Tune with WRK_RUNS, PORT and QUMMY_WORKERS. BENCH_QUMMY_MODE selects which
# qummy configuration(s) run: `dispatched` (default, the shipped blocking-safe
# config), `inline` (QUMMY_INLINE=1, handler on the reactor thread) or `both`
# (two qummy rows, labeled by mode). BENCH_QUMMY_IO, when set, is passed to
# every qummy row as QUMMY_IO_THREADS (reactor count). Results describe one machine at
# one moment over loopback. Do not compare them with measurements from other
# hardware, and do not compare them with the Linux container table: different
# kernel, different numbers. BENCH_VIRT_NOTE, when set (bench/
# run_linux_container.sh sets it), is recorded as a `virtualization` row in
# the machine table so container numbers cannot be mistaken for bare metal.
# The run refuses to start at 1-minute loadavg >= 4 and records the start and
# end load; see the host load guard in bench/lib.sh for BENCH_LOADAVG_FORCE.
set -eu

WRK_RUNS=${WRK_RUNS:-3}
PORT=${PORT:-8090}
export PORT
SCENARIOS="hello json echo mix pipeline churn"
# shellcheck disable=SC1007
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
. "$ROOT/bench/lib.sh"
SHA=$(git -C "$ROOT" rev-parse HEAD)
DATE=$(date -u '+%Y%m%d')
OUT=$ROOT/bench/results/api-$SHA-$DATE.md
BIN=${TMPDIR:-/tmp}/qummy-api-bench-$$
RAW=$BIN/raw.txt
SKIPPED=$BIN/skipped.md
TABLE=$BIN/table.md
LUA=$ROOT/bench/api_mix.lua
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

QUMMY_MODE=${BENCH_QUMMY_MODE:-dispatched}
case $QUMMY_MODE in
  dispatched|inline|both) ;;
  *) die "BENCH_QUMMY_MODE must be dispatched, inline or both, got '$QUMMY_MODE'" ;;
esac
if [ -n "${BENCH_QUMMY_IO:-}" ]; then
  case $BENCH_QUMMY_IO in
    ''|*[!0-9]*) die "BENCH_QUMMY_IO must be a positive integer, got '$BENCH_QUMMY_IO'" ;;
  esac
  [ "$BENCH_QUMMY_IO" -ge 1 ] || die "BENCH_QUMMY_IO must be at least 1"
fi

command -v wrk >/dev/null 2>&1 || die "wrk not found.
  macOS:         brew install wrk
  Debian/Ubuntu: apt-get install wrk
This script does not skip the benchmark when wrk is missing."
command -v nim >/dev/null 2>&1 || die "nim not found: https://nim-lang.org/install.html"
command -v curl >/dev/null 2>&1 || die "curl not found; it verifies every endpoint before benchmarking."
load_gate_start

mkdir -p "$BIN" "$ROOT/bench/results"
: > "$RAW"
: > "$SKIPPED"
: > "$TABLE"

# start_server <command...>: starts the server and waits for the port. On a
# collision or a failed start it retries once before giving up.
start_server() {
  attempt=1
  while [ "$attempt" -le 2 ]; do
    if port_open; then
      echo "bench: port $PORT already open before start, waiting" >&2
      wait_port_closed || true
    fi
    "$@" >"$LOG" 2>&1 &
    SERVER_PID=$!
    if wait_port_open; then
      return 0
    fi
    echo "bench: server did not open port $PORT (attempt $attempt)" >&2
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
    SERVER_PID=
    attempt=$((attempt+1))
    sleep 1
  done
  echo "bench: server output:" >&2
  cat "$LOG" >&2 || true
  die "server never opened port $PORT"
}

# measure_scenario <label> <verify:yes|no> <scenario> <command...>
#
# Starts the server once, warms it up with a discarded 2 s wrk run, then
# drives $WRK_RUNS measured runs. The table row shows the median req/s with
# its min-max spread, p50/p99 from the median run, and peak RSS sampled every
# 200 ms during the median run.
measure_scenario() {
  label=$1
  verify=$2
  scen=$3
  shift 3
  conns=128
  if [ "$scen" = churn ]; then
    conns=64
  fi
  echo "bench: $label / $scen" >&2
  start_server "$@"
  if [ "$verify" = yes ]; then
    verify_api "$label"
  fi
  if [ "$scen" = churn ]; then
    wait_churn_settle
  fi
  SCENARIO=$scen wrk -t4 -c"$conns" -d2s -s "$LUA" \
    "http://127.0.0.1:$PORT/" >"$BIN/warmup.out" 2>&1 ||
    { stop_server; die "wrk warmup failed against $label ($scen)"; }
  run=1
  while [ "$run" -le "$WRK_RUNS" ]; do
    if [ "$scen" = churn ]; then
      wait_churn_settle
    fi
    rss_file=$BIN/rss_run.txt
    rss_init=$(rss_kb "$SERVER_PID")
    printf '%s\n' "$rss_init" > "$rss_file"
    sample_rss "$SERVER_PID" "$rss_file" "$rss_init" &
    # shellcheck disable=SC2034 # read by stop_rss_sampler in lib.sh
    RSS_SAMPLER_PID=$!
    if ! SCENARIO=$scen wrk -t4 -c"$conns" -d10s --latency -s "$LUA" \
         "http://127.0.0.1:$PORT/" >"$BIN/wrk.out" 2>&1; then
      stop_server
      die "wrk failed against $label ($scen)"
    fi
    stop_rss_sampler
    raw=$(cat "$BIN/wrk.out")
    reject_non2xx "$raw" "non-2xx responses from $label ($scen); refusing to record numbers"
    rps=$(printf '%s\n' "$raw" | awk '/Requests\/sec:/ {print $2}')
    [ -n "$rps" ] || { stop_server; die "wrk printed no Requests/sec for $label ($scen)"; }
    printf '%s\n' "$rps" > "$BIN/rps_$run"
    wrk_percentile "50%" "$raw" > "$BIN/p50_$run"
    wrk_percentile "99%" "$raw" > "$BIN/p99_$run"
    cp "$rss_file" "$BIN/rss_$run"
    sock=$(printf '%s\n' "$raw" | awk '/Socket errors:/ { sub(/^[ \t]+/, ""); print; exit }')
    [ -n "$sock" ] || sock="none"
    printf '\n=== %s / %s run %s/%s ===\nsocket errors: %s\n%s\n' \
      "$label" "$scen" "$run" "$WRK_RUNS" "$sock" "$raw" >> "$RAW"
    run=$((run+1))
  done
  # The median run is the one whose req/s sits in the middle once the runs
  # are sorted; its latency percentiles and RSS peak are the ones published.
  median_run=$({
    run=1
    while [ "$run" -le "$WRK_RUNS" ]; do
      printf '%s %s\n' "$run" "$(cat "$BIN/rps_$run")"
      run=$((run+1))
    done
  } | sort -k2 -n | awk -v m="$(( (WRK_RUNS + 1) / 2 ))" 'NR == m { print $1 }')
  stats=$({
    run=1
    while [ "$run" -le "$WRK_RUNS" ]; do
      cat "$BIN/rps_$run"
      run=$((run+1))
    done
  } | sort -n | awk '
    { v[NR] = $1 }
    END {
      mid = int((NR + 1) / 2)
      if (NR % 2 == 1) median = v[mid]
      else median = (v[mid] + v[mid + 1]) / 2
      printf "%.2f | %.2f | %.2f", median, v[1], v[NR]
    }')
  p50=$(cat "$BIN/p50_$median_run")
  p99=$(cat "$BIN/p99_$median_run")
  [ -n "$p50" ] || p50="-"
  [ -n "$p99" ] || p99="-"
  peak_rss=$(awk -v m="$(cat "$BIN/rss_$median_run")" '
    BEGIN {
      if (m + 0 > 0) printf "%.1f MB", m / 1024.0
      else printf "-"
    }')
  printf '| %s | %s | %s | %s | %s |\n' \
    "$scen" "$stats" "$p50" "$p99" "$peak_rss" >> "$TABLE"
  if [ "$scen" = churn ]; then
    # The next server's startup probes and verify curls need ephemeral ports
    # too; hand them a drained TIME_WAIT table, not this scenario's leftovers.
    wait_churn_settle
  fi
  stop_server
}

# measure_server <label> <command...>: all five scenarios against one server;
# the endpoints are verified with curl on the first scenario's start.
measure_server() {
  label=$1
  shift
  {
    printf '\n### %s\n\n' "$label"
    printf '| Scenario | Median req/s | Min | Max | p50 | p99 | Peak RSS |\n'
    printf '| --- | --- | --- | --- | --- | --- | --- |\n'
  } >> "$TABLE"
  verify=yes
  for scen in $SCENARIOS; do
    LOG=$BIN/server.log
    measure_scenario "$label" "$verify" "$scen" "$@"
    verify=no
  done
}

build_nim() {
  src=$1
  name=$2
  # Same flags as bench/run.sh: every benchmark build opts out of
  # -d:useMalloc explicitly so it measures Nim's per-thread TLSF allocator
  # (see the allocator notes in docs/benchmarks.md).
  nim c --hints:off -d:release --undef:useMalloc --mm:orc \
    --threads:on -o:"$BIN/$name" "$src" >>"$BIN/build.log" 2>&1
}

dir=$ROOT/bench/servers

if ! build_nim "$dir/srv_api_qummy.nim" api_qummy; then
  cat "$BIN/build.log" >&2 || true
  die "qummy api server failed to build; it is the subject of this suite"
fi

# measure_qummy <label> <inline:yes|no>: one qummy row in the given mode.
# QUMMY_IO_THREADS is passed through whenever BENCH_QUMMY_IO is set, in both
# modes, and recorded in the machine table below.
measure_qummy() {
  label=$1
  inline=$2
  set --
  if [ "$inline" = yes ]; then
    set -- "$@" QUMMY_INLINE=1
  fi
  if [ -n "${BENCH_QUMMY_IO:-}" ]; then
    set -- "$@" QUMMY_IO_THREADS="$BENCH_QUMMY_IO"
  fi
  if [ "$#" -gt 0 ]; then
    measure_server "$label" env "$@" "$BIN/api_qummy"
  else
    measure_server "$label" "$BIN/api_qummy"
  fi
}

case $QUMMY_MODE in
  dispatched) measure_qummy "qummy (dispatched)" no ;;
  inline) measure_qummy "qummy (inline)" yes ;;
  both)
    measure_qummy "qummy (dispatched)" no
    measure_qummy "qummy (inline)" yes
    ;;
esac

if command -v go >/dev/null 2>&1 &&
   (cd "$ROOT" && go build -o "$BIN/api_go" "$dir/srv_api_go.go") >>"$BIN/build.log" 2>&1; then
  measure_server "go" "$BIN/api_go"
else
  skip "go" "no working go toolchain here"
fi

if command -v node >/dev/null 2>&1; then
  measure_server "node" node "$dir/srv_api_node.js"
else
  skip "node" "no node here"
fi

# cargo caches the build, but the target dir lives under $BIN so the checkout
# stays clean. --locked builds the committed Cargo.lock (bench/opponents.lock)
# or fails, which skips the row.
if command -v cargo >/dev/null 2>&1 &&
   (cd "$dir/srv_api_axum" && CARGO_TARGET_DIR="$BIN/api-axum-target" cargo build --release --locked) >>"$BIN/build.log" 2>&1; then
  measure_server "axum" "$BIN/api-axum-target/release/srv_api_axum"
else
  skip "axum" "no working cargo toolchain here"
fi

# zig 0.17 vendors fetched packages into bench/servers/srv_api_zig/zig-pkg
# (gitignored); --cache-dir and --prefix keep every other artifact under $BIN.
if command -v zig >/dev/null 2>&1 &&
   (cd "$dir/srv_api_zig" && zig build -Doptimize=ReleaseFast \
      --cache-dir "$BIN/zig-cache" --prefix "$BIN/zig-out") >>"$BIN/build.log" 2>&1; then
  measure_server "zig" "$BIN/zig-out/bin/srv_api_zig"
else
  skip "zig" "no working zig toolchain here"
fi

# Optional opponents pinned in bench/opponents.lock. None of them is prefork;
# a prefork row must say so in its label. GOTOOLCHAIN=local stops go from
# downloading a newer toolchain than the one recorded below.
if command -v go >/dev/null 2>&1 &&
   (cd "$dir/srv_api_fasthttp" && GOTOOLCHAIN=local go build -mod=readonly \
      -o "$BIN/api_fasthttp" .) >>"$BIN/build.log" 2>&1; then
  measure_server "fasthttp" "$BIN/api_fasthttp"
else
  skip "fasthttp" "no go >= 1.26.0 with fasthttp v1.82.0 fetchable here"
fi

if command -v cargo >/dev/null 2>&1 &&
   (cd "$dir/srv_api_mayminihttp" && CARGO_TARGET_DIR="$BIN/api-mayminihttp-target" \
      cargo build --release --locked) >>"$BIN/build.log" 2>&1; then
  measure_server "may_minihttp" "$BIN/api-mayminihttp-target/release/srv_api_mayminihttp"
else
  skip "may_minihttp" "no working cargo toolchain here"
fi

if build_nim "$dir/srv_api_mummy.nim" api_mummy; then
  measure_server "mummy" "$BIN/api_mummy"
else
  skip "mummy" "mummy did not build; needs nimble install mummy 0.4.8"
fi

if build_nim "$dir/srv_api_httpbeast.nim" api_httpbeast; then
  measure_server "httpbeast" "$BIN/api_httpbeast"
else
  skip "httpbeast" "httpbeast did not build; needs nimble install httpbeast 0.4.1"
fi

# The fastify module must resolve from bench/servers (its node_modules or an
# ancestor's); the check runs from that directory so it resolves exactly what
# the ESM import in srv_api_fastify.mjs will.
if command -v node >/dev/null 2>&1 &&
   (cd "$dir" && node -e "require.resolve('fastify')") >/dev/null 2>&1; then
  measure_server "fastify" node "$dir/srv_api_fastify.mjs"
else
  skip "fastify" "no node with a resolvable fastify module here"
fi

# --- record the machine, then the tables -----------------------------------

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

go_version=$(go version 2>/dev/null || echo "not installed")
node_version=$(node --version 2>/dev/null || echo "not installed")
cargo_version=$(cargo --version 2>/dev/null || echo "not installed")
zig_version=$(zig version 2>/dev/null || echo "not installed")
loadavg_end=$(loadavg_now)

{
  echo "# API-mix benchmark results"
  echo
  echo "Generated by \`bench/run_api.sh\` at commit \`$SHA\`; the file is named"
  echo "after that commit and the run date. Do not edit by hand, re-run the"
  echo "script."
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
  echo "| loadavg at start | $LOADAVG_START (threshold $LOADAVG_MAX) |"
  echo "| loadavg at end | $loadavg_end |"
  [ -z "${BENCH_VIRT_NOTE:-}" ] || echo "| virtualization | $BENCH_VIRT_NOTE |"
  echo "| nim | $(nim -v 2>/dev/null | head -1) |"
  echo "| go | $go_version |"
  echo "| node | $node_version |"
  echo "| cargo | $cargo_version |"
  echo "| zig | $zig_version |"
  echo "| wrk | $(wrk --version 2>&1 | head -1) |"
  echo "| opponents.lock | $(git -C "$ROOT" hash-object bench/opponents.lock) |"
  echo "| command | PORT=$PORT WRK_RUNS=$WRK_RUNS BENCH_QUMMY_MODE=$QUMMY_MODE${BENCH_QUMMY_IO:+ BENCH_QUMMY_IO=$BENCH_QUMMY_IO}${QUMMY_WORKERS:+ QUMMY_WORKERS=$QUMMY_WORKERS} ./bench/run_api.sh |"
  echo "| qummy mode | $QUMMY_MODE |"
  [ -z "${BENCH_QUMMY_IO:-}" ] || echo "| qummy io threads | $BENCH_QUMMY_IO |"
  [ -z "${QUMMY_WORKERS:-}" ] || echo "| qummy workers | $QUMMY_WORKERS |"
  echo
  echo "## Method"
  echo
  echo "Every server answers the same three endpoints with byte-identical"
  echo "bodies (\`GET /\` 26 bytes, \`GET /json\` a fixed 961-byte JSON body,"
  echo "\`POST /echo\` returns the request body verbatim, anything else 404);"
  echo "the script curls and asserts each endpoint once per server before"
  echo "benchmarking it. Each scenario starts the server fresh, warms it up"
  echo "with a discarded 2 s wrk run, then drives $WRK_RUNS measured runs of"
  echo "\`wrk -t4 -c128 -d10s --latency\` (\`-c64\` for churn) through"
  echo "\`bench/api_mix.lua\`. The table shows the median req/s with its"
  echo "min-max spread, p50/p99 latency from the median run, and peak server"
  echo "RSS polled every 200 ms during the median run."
  echo
  echo "- \`hello\`: \`GET /\`. The syscall floor; same payload as bench/run.sh."
  echo "- \`json\`: \`GET /json\`. A typical API read with a ~1 KiB body."
  echo "- \`echo\`: \`POST /echo\` with a fixed 4 KiB JSON body. Request-body"
  echo "  framing and the write path."
  echo "- \`mix\`: counter-based 70/20/10 rotation of hello/json/echo per"
  echo "  connection (no \`math.random\`, so runs are reproducible)."
  echo "- \`pipeline\`: sixteen \`GET /\` requests pipelined per connection in"
  echo "  one write, so each wrk batch carries depth 16."
  echo "- \`churn\`: \`GET /\` with \`Connection: close\`. One connection per"
  echo "  request; measures connection setup, not steady-state throughput."
  echo "  On macOS each churn run first waits for the TIME_WAIT table to"
  echo "  drain below 2,000 entries, so every run starts with a fresh"
  echo "  ephemeral-port range."
  echo
  if [ -n "${BENCH_VIRT_NOTE:-}" ]; then
    echo "Numbers are loopback inside a container VM ($BENCH_VIRT_NOTE) and"
    echo "are not comparable to bare-metal Linux or to the macOS host files."
  else
    if [ "$(uname -s)" = Darwin ]; then os_name=macOS; else os_name=$(uname -s); fi
    echo "Numbers are loopback on one $os_name machine and are not comparable to"
    echo "the Linux container table in docs/benchmarks.md."
  fi
  echo
  echo "## Requests per second"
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
