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
set -eu

WRK_RUNS=${WRK_RUNS:-3}
PORT=${PORT:-8090}
export PORT
SCENARIOS="hello json echo mix churn"
# shellcheck disable=SC1007
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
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

stop_rss_sampler() {
  if [ -n "$RSS_SAMPLER_PID" ]; then
    kill "$RSS_SAMPLER_PID" 2>/dev/null || true
    wait "$RSS_SAMPLER_PID" 2>/dev/null || true
    RSS_SAMPLER_PID=
  fi
}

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

die() {
  echo "bench: $*" >&2
  exit 1
}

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

mkdir -p "$BIN" "$ROOT/bench/results"
: > "$RAW"
: > "$SKIPPED"
: > "$TABLE"

# rss_kb <pid>: resident set size in KiB (`ps` reports KiB on macOS and Linux).
rss_kb() {
  ps -o rss= -p "$1" 2>/dev/null | awk '
    NF && $1 ~ /^[0-9]+$/ { v = $1; exit }
    END { print (v != "" ? v : 0) }'
}

# sample_rss <pid> <out> <initial_peak>: polls server RSS while alive and keeps
# the highest KiB observed in <out>.
sample_rss() {
  pid=$1
  out=$2
  peak=$3
  while kill -0 "$pid" 2>/dev/null; do
    rss=$(rss_kb "$pid")
    if [ "$rss" -gt "$peak" ]; then
      peak=$rss
      printf '%s\n' "$peak" > "$out.tmp" 2>/dev/null &&
        mv -f "$out.tmp" "$out" 2>/dev/null || true
    fi
    sleep 0.2
  done
}

# wrk_percentile <pct> <wrk_output>: extracts latency token (e.g. "1.23ms") for
# <pct> ("50%" / "99%") from wrk's Latency Distribution block, or empty when
# --latency was not passed.
wrk_percentile() {
  printf '%s\n' "$2" | awk -v pct="$1" '
    /Latency Distribution/ { in_dist = 1; next }
    in_dist && $1 == pct { print $2; exit }
    in_dist && NF != 2 { in_dist = 0 }'
}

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
  stop_rss_sampler
  if [ -n "$SERVER_PID" ]; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
    SERVER_PID=
  fi
  wait_port_closed
}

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

# verify_server <label>: curls every endpoint once and asserts the byte
# counts, so a server that answers the wrong body never reaches the table.
verify_server() {
  label=$1
  hello=$(curl -sS "http://127.0.0.1:$PORT/") ||
    die "$label: GET / failed"
  [ "$hello" = "abcdefghijklmnopqrstuvwxyz" ] ||
    die "$label: GET / body mismatch, expected the 26-byte alphabet"
  json_len=$(curl -sS "http://127.0.0.1:$PORT/json" | wc -c | tr -d ' ')
  [ "$json_len" = "961" ] ||
    die "$label: GET /json returned $json_len bytes, expected 961"
  probe='{"probe":"qummy-api-mix-roundtrip"}'
  resp=$(printf '%s' "$probe" | curl -sS -X POST \
    -H 'Content-Type: application/json' --data-binary @- \
    "http://127.0.0.1:$PORT/echo") ||
    die "$label: POST /echo failed"
  [ "$resp" = "$probe" ] ||
    die "$label: POST /echo round-trip mismatch"
  big_len=$(head -c 4096 /dev/zero | tr '\000' 'e' | curl -sS -X POST \
    -H 'Content-Type: application/json' --data-binary @- \
    "http://127.0.0.1:$PORT/echo" | wc -c | tr -d ' ')
  [ "$big_len" = "4096" ] ||
    die "$label: POST /echo returned $big_len bytes for a 4096-byte body"
  code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/nope")
  [ "$code" = "404" ] ||
    die "$label: GET /nope returned $code, expected 404"
  echo "bench: $label verified (26B /, 961B /json, echo round-trip, 404)" >&2
}

# wait_churn_settle: a real Connection: close churn run burns one client
# port per request, and macOS holds the closed tuples in TIME_WAIT for 30 s;
# back-to-back churn runs collapse once the 16k-port ephemeral range is spent
# (the pre-fix suite never noticed: its churn rows were keep-alive hello).
# Wait for the table to drain so every churn run starts fresh. Darwin-only:
# the Linux container's loopback reuses tuples without this.
wait_churn_settle() {
  [ "$(uname -s)" = Darwin ] || return 0
  i=0
  while [ "$i" -lt 90 ]; do
    tw=$(netstat -an 2>/dev/null | grep -c TIME_WAIT || true)
    [ "$tw" -lt 2000 ] && return 0
    i=$((i+1))
    sleep 1
  done
  echo "bench: TIME_WAIT still ${tw:-unknown} after 90s, running anyway" >&2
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
    verify_server "$label"
  fi
  if [ "$scen" = churn ]; then
    wait_churn_settle
  fi
  SCENARIO=$scen wrk -t4 -c"$conns" -d2s -s "$LUA" \
    "http://127.0.0.1:$PORT/" -- "$scen" >"$BIN/warmup.out" 2>&1 ||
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
    RSS_SAMPLER_PID=$!
    if ! SCENARIO=$scen wrk -t4 -c"$conns" -d10s --latency -s "$LUA" \
         "http://127.0.0.1:$PORT/" -- "$scen" >"$BIN/wrk.out" 2>&1; then
      stop_server
      die "wrk failed against $label ($scen)"
    fi
    stop_rss_sampler
    raw=$(cat "$BIN/wrk.out")
    if printf '%s\n' "$raw" | grep -q 'non-2xx responses'; then
      stop_server
      die "non-2xx responses from $label ($scen); refusing to record numbers"
    fi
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

skip() {
  printf '| %s | %s |\n' "$1" "$2" >> "$SKIPPED"
}

build_nim() {
  src=$1
  name=$2
  # Same flags as bench/run.sh: httpbeast 0.4.1 dies with SIGSEGV at startup
  # under -d:useMalloc, so every benchmark build opts out explicitly.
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
# stays clean; the lock file cargo writes next to Cargo.toml is gitignored.
if command -v cargo >/dev/null 2>&1 &&
   (cd "$dir/srv_api_axum" && CARGO_TARGET_DIR="$BIN/api-axum-target" cargo build --release) >>"$BIN/build.log" 2>&1; then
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
[ -z "$(git -C "$ROOT" status --porcelain -- src tests qummy.nimble)" ] || tree=dirty

go_version=$(go version 2>/dev/null || echo "not installed")
node_version=$(node --version 2>/dev/null || echo "not installed")
cargo_version=$(cargo --version 2>/dev/null || echo "not installed")
zig_version=$(zig version 2>/dev/null || echo "not installed")

{
  echo "# API-mix benchmark results"
  echo
  echo "Generated by \`bench/run_api.sh\` at commit \`$SHA\`; the file is named"
  echo "after that commit and the run date. Do not edit by hand, re-run the"
  echo "script."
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
  [ -z "${BENCH_VIRT_NOTE:-}" ] || echo "| virtualization | $BENCH_VIRT_NOTE |"
  echo "| nim | $(nim -v 2>/dev/null | head -1) |"
  echo "| go | $go_version |"
  echo "| node | $node_version |"
  echo "| cargo | $cargo_version |"
  echo "| zig | $zig_version |"
  echo "| wrk | $(wrk --version 2>&1 | head -1) |"
  echo "| command | PORT=$PORT WRK_RUNS=$WRK_RUNS BENCH_QUMMY_MODE=$QUMMY_MODE${BENCH_QUMMY_IO:+ BENCH_QUMMY_IO=$BENCH_QUMMY_IO} ./bench/run_api.sh |"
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
    echo "Numbers are loopback on one macOS machine and are not comparable to"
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
