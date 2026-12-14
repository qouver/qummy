#!/bin/sh
# Paired interleaved A/B benchmark for a noisy host.
#
# A/B comparisons on this machine swing +/-15% with background load, so cell
# medians from separate sittings do not resolve differences under ~15%. This
# script interleaves the two sides (every pair runs both sides back to back,
# order alternating per pair) and reports the per-pair delta distribution
# (median, min, max), which cancels slow drift that a cell median cannot.
#
#   ./bench/paired_ab.sh --label-a base --label-b danger \
#     --a '/tmp/bench/api_qummy_base' --b '/tmp/bench/api_qummy_danger' \
#     --scenario hello --lua bench/api_mix.lua --verify api --pairs 6
#
# Each side is a full command string run via `sh -c` with PORT set, so the two
# sides may differ in binary, env (QUMMY_WORKERS=...), or both. The server is
# started fresh for every run, verified with curl (--verify), warmed up with a
# discarded wrk run, then measured once; peak RSS is sampled while wrk runs.
# Output is a markdown file under bench/results/ with the per-pair table, the
# pair-delta summary and the raw wrk outputs; nothing is typed by hand.
#
# Host guards (a file is only quotable from a quiet host):
# - Start: 1-minute loadavg >= BENCH_LOADAVG_MAX (4) refuses the run and
#   writes nothing; BENCH_LOADAVG_FORCE=1 writes a file labelled NOT
#   QUOTABLE. BENCH_LOADAVG_FAKE=<n> (self-check only) fakes the reading.
# - Each pair waits up to BENCH_PAIR_SETTLE (120) s for the load to fall
#   under the threshold, else it is discarded (forced runs only record it).
# - A pair whose window holds a sleep/wake in `pmset -g log` is discarded
#   (macOS; skipped elsewhere, and the file says so).
# - A pair where a side falls BENCH_COLLAPSE_PCT (40) % below that side's
#   median is discarded as a collapse. Fewer than half the pairs left: no file.
set -eu

PAIRS=6
PORT=8093
THREADS=4
CONNS=128
DUR=10
WARMUP=2
SCENARIO=hello
LUA=
VERIFY=hello
LABEL_A=A
LABEL_B=B
CMD_A=
CMD_B=
OUT=

export BENCH_TAG=paired_ab
. "$(dirname -- "$0")/lib.sh"

PAIR_SETTLE=${BENCH_PAIR_SETTLE:-120}
COLLAPSE_PCT=${BENCH_COLLAPSE_PCT:-40}

usage() {
  sed -n '2,31p' "$0" >&2
  exit 64
}

while [ $# -gt 0 ]; do
  case $1 in
    --*) [ $# -ge 2 ] || die "$1 needs a value" ;;
  esac
  case $1 in
    --pairs) PAIRS=$2; shift 2 ;;
    --port) PORT=$2; shift 2 ;;
    --threads) THREADS=$2; shift 2 ;;
    --conns) CONNS=$2; shift 2 ;;
    --dur) DUR=$2; shift 2 ;;
    --warmup) WARMUP=$2; shift 2 ;;
    --scenario) SCENARIO=$2; shift 2 ;;
    --lua) LUA=$2; shift 2 ;;
    --verify) VERIFY=$2; shift 2 ;;
    --label-a) LABEL_A=$2; shift 2 ;;
    --label-b) LABEL_B=$2; shift 2 ;;
    --a) CMD_A=$2; shift 2 ;;
    --b) CMD_B=$2; shift 2 ;;
    --out) OUT=$2; shift 2 ;;
    *) usage ;;
  esac
done

[ -n "$CMD_A" ] || die "--a command is required"
[ -n "$CMD_B" ] || die "--b command is required"
[ -z "$LUA" ] || [ -f "$LUA" ] || die "--lua file not found: $LUA"
case $VERIFY in api|hello|none) ;; *) die "--verify must be api, hello or none" ;; esac
case $PAIRS in ''|*[!0-9]*) die "--pairs must be a positive integer" ;; esac
[ "$PAIRS" -ge 1 ] || die "--pairs must be at least 1"
for flag_value in "$PORT" "$THREADS" "$CONNS" "$DUR" "$WARMUP" "$PAIR_SETTLE" "$COLLAPSE_PCT"; do
  case $flag_value in ''|*[!0-9]*) die "numeric flag expected, got '$flag_value'" ;; esac
done

command -v wrk >/dev/null 2>&1 || die "wrk not found"
command -v curl >/dev/null 2>&1 || die "curl not found"

# shellcheck disable=SC1007
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SHA=$(git -C "$ROOT" rev-parse HEAD)
BIN=${TMPDIR:-/tmp}/qummy-paired-$$
CSV=$BIN/pairs.csv
RAW=$BIN/raw.txt
GONE=$BIN/discarded.csv
HOST=$BIN/host.txt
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

mkdir -p "$BIN" "$ROOT/bench/results"
: > "$CSV"
: > "$RAW"
: > "$GONE"
: > "$HOST"
: > "$BIN/windows.csv"
if [ -z "$OUT" ]; then
  OUT=$ROOT/bench/results/paired-$SHA-$(date -u '+%Y%m%d')-$$.md
fi

verify_hello() {
  label=$1
  hello=$(curl -sS "http://127.0.0.1:$PORT/") || die "$label: GET / failed"
  [ "$hello" = "abcdefghijklmnopqrstuvwxyz" ] ||
    die "$label: GET / body mismatch, expected the 26-byte alphabet"
}

# settle_if_churn: connection-close churn exhausts the macOS ephemeral-port
# range between back-to-back runs, so drain TIME_WAIT before every churn run.
settle_if_churn() {
  [ "$SCENARIO" = churn ] || return 0
  wait_churn_settle
}

# run_side <pair> <side>: one fresh server, one warmup, one measured run.
# Appends "pair,side,rps,p50,p99,rss_kb" to the CSV.
run_side() {
  pair=$1
  side=$2
  if [ "$side" = A ]; then
    cmd=$CMD_A
    label=$LABEL_A
  else
    cmd=$CMD_B
    label=$LABEL_B
  fi
  LOG=$BIN/server_$side.log
  PORT=$PORT sh -c "exec $cmd" >"$LOG" 2>&1 &
  SERVER_PID=$!
  if ! wait_port_open; then
    cat "$LOG" >&2 || true
    die "$label (pair $pair): server never opened port $PORT"
  fi
  case $VERIFY in
    api) verify_api "$label" ;;
    hello) verify_hello "$label" ;;
  esac
  lua_args=
  if [ -n "$LUA" ]; then
    lua_args="-s $LUA"
  fi
  settle_if_churn
  # shellcheck disable=SC2086
  if ! SCENARIO=$SCENARIO wrk -t"$THREADS" -c"$CONNS" -d"${WARMUP}s" \
       $lua_args "http://127.0.0.1:$PORT/" >"$BIN/warmup.out" 2>&1; then
    stop_server
    die "$label (pair $pair): wrk warmup failed"
  fi
  settle_if_churn
  # shellcheck disable=SC2086
  SCENARIO=$SCENARIO wrk -t"$THREADS" -c"$CONNS" -d"${DUR}s" --latency \
    $lua_args "http://127.0.0.1:$PORT/" >"$BIN/wrk.out" 2>&1 &
  WRK_PID=$!
  peak=0
  while kill -0 "$WRK_PID" 2>/dev/null; do
    rss=$(rss_kb "$SERVER_PID")
    [ "$rss" -le "$peak" ] || peak=$rss
    sleep 0.2
  done
  wait "$WRK_PID" || { stop_server; die "$label (pair $pair): wrk failed"; }
  settle_if_churn
  raw=$(cat "$BIN/wrk.out")
  reject_non2xx "$raw" "$label (pair $pair): non-2xx responses; refusing to record numbers"
  rps=$(printf '%s\n' "$raw" | awk '/Requests\/sec:/ {print $2}')
  [ -n "$rps" ] || { stop_server; die "$label (pair $pair): no Requests/sec"; }
  p50=$(wrk_percentile "50%" "$raw")
  p99=$(wrk_percentile "99%" "$raw")
  printf '%s,%s,%s,%s,%s,%s\n' "$pair" "$side" "$rps" "${p50:--}" "${p99:--}" "$peak" >> "$CSV"
  printf '\n=== pair %s side %s (%s) ===\n%s\n' "$pair" "$side" "$label" "$raw" >> "$RAW"
  stop_server
}

echo "paired_ab: $LABEL_A vs $LABEL_B, $PAIRS pairs, scenario=$SCENARIO c$CONNS ${DUR}s" >&2
load_gate_start
echo "paired_ab: start loadavg $LOADAVG_START" >&2

# settle_load: wait up to PAIR_SETTLE s for the 1-minute load to fall under
# the threshold (the previous pair's own wrk and server raise it). Prints the
# load the pair starts at; fails if the host never settles.
settle_load() {
  waited=0
  while :; do
    now=$(loadavg_now)
    load_busy "$now" || { printf '%s' "$now"; return 0; }
    if [ "${BENCH_LOADAVG_FORCE:-}" = 1 ] || [ "$waited" -ge "$PAIR_SETTLE" ]; then
      printf '%s' "$now"
      return 1
    fi
    sleep 5
    waited=$((waited+5))
  done
}

pair=1
while [ "$pair" -le "$PAIRS" ]; do
  pair_load_ok=yes
  pair_load=$(settle_load) || pair_load_ok=no
  pair_start=$(date '+%Y-%m-%d %H:%M:%S')
  # Alternate the order per pair so slow drift does not favour one side.
  if [ $((pair % 2)) -eq 1 ]; then
    run_side "$pair" A
    run_side "$pair" B
  else
    run_side "$pair" B
    run_side "$pair" A
  fi
  pair_end=$(date '+%Y-%m-%d %H:%M:%S')
  printf 'pair %s: %s .. %s, loadavg at pair start %s\n' \
    "$pair" "$pair_start" "$pair_end" "$pair_load" >> "$HOST"
  printf '%s,%s,%s\n' "$pair" "$pair_start" "$pair_end" >> "$BIN/windows.csv"
  if [ "$pair_load_ok" = no ]; then
    if [ "${BENCH_LOADAVG_FORCE:-}" = 1 ]; then
      NOT_QUOTABLE="${NOT_QUOTABLE:+$NOT_QUOTABLE; }pair $pair started at loadavg $pair_load"
    else
      printf '%s,busy host: loadavg %s after %ss settle\n' "$pair" "$pair_load" "$PAIR_SETTLE" >> "$GONE"
    fi
  fi
  echo "paired_ab: pair $pair/$PAIRS done (start load $pair_load)" >&2
  pair=$((pair+1))
done

# Sleep guard: a pair whose window contains a sleep or wake event measured a
# host that stopped; pmset logs local time, as `date` above does.
if [ "$(uname -s)" = Darwin ] && command -v pmset >/dev/null 2>&1; then
  sleep_check="pmset -g log, sleep/wake/clamshell events inside each pair window"
  pmset -g log 2>/dev/null |
    awk '$1 ~ /^[0-9][0-9][0-9][0-9]-/ && ($4 ~ /^(Sleep|Wake|DarkWake)$/ || /Clamshell/) {
           print $1 " " $2 "," $4 }' > "$BIN/power.csv" || true
  awk -F, 'FILENAME == ARGV[1] { t[++n] = $1; ev[n] = $2; next }
    { for (i = 1; i <= n; i++)
        if (t[i] >= $2 && t[i] <= $3) { printf "%s,host %s at %s\n", $1, ev[i], t[i]; break } }' \
    "$BIN/power.csv" "$BIN/windows.csv" >> "$GONE"
else
  sleep_check="skipped (no pmset: not macOS)"
fi

# --- summary ---------------------------------------------------------------

# Per-pair delta: (B - A) / A * 100, A always the baseline side regardless of
# run order. Pairs already discarded (load, sleep) are dropped first; then a
# pair where either side fell COLLAPSE_PCT % below that side's median is
# dropped as a collapse. Median, min, max of the kept deltas; medians of each
# side's rps and RSS. median() sorts a copy, so min and max are tracked
# separately and never depend on sort order.
stats=$(awk -F, -v collapse="$COLLAPSE_PCT" '
  function median(src, n,    v, i, j, x, mid) {
    for (i = 1; i <= n; i++) v[i] = src[i]
    for (i = 2; i <= n; i++) {
      x = v[i]; j = i - 1
      while (j >= 1 && v[j] > x) { v[j+1] = v[j]; j-- }
      v[j+1] = x
    }
    mid = int((n + 1) / 2)
    return (n % 2 == 1) ? v[mid] : (v[mid] + v[mid + 1]) / 2
  }
  FILENAME == ARGV[1] { if (!($1 in gone)) gone[$1] = $2; next }
  { if ($1 + 0 > max_p) max_p = $1 + 0
    if ($2 == "A") { a[$1] = $3; rssA[$1] = $6 } else { b[$1] = $3; rssB[$1] = $6 } }
  END {
    m = 0
    for (p = 1; p <= max_p; p++)
      if ((p in a) && (p in b) && !(p in gone)) { m++; sa[m] = a[p]; sb[m] = b[p] }
    if (m > 0) {
      floor = 1 - collapse / 100
      amid = median(sa, m); bmid = median(sb, m)
      for (p = 1; p <= max_p; p++)
        if ((p in a) && (p in b) && !(p in gone) && (a[p] < floor * amid || b[p] < floor * bmid))
          gone[p] = sprintf("collapse: A=%.0f B=%.0f vs side medians %.0f / %.0f", a[p], b[p], amid, bmid)
    }
    n = 0; dropped = 0
    for (p = 1; p <= max_p; p++) {
      if (!((p in a) && (p in b))) continue
      if (p in gone) {
        dropped++
        printf "pair %s: A=%.2f B=%.2f DISCARDED (%s)\n", p, a[p], b[p], gone[p] > "/dev/stderr"
        continue
      }
      n++
      d[n] = (b[p] - a[p]) / a[p] * 100
      if (n == 1 || d[n] < dmin) dmin = d[n]
      if (n == 1 || d[n] > dmax) dmax = d[n]
      ra[n] = a[p]; rb[n] = b[p]
      ma[n] = rssA[p]; mb[n] = rssB[p]
      printf "pair %s: A=%.2f B=%.2f delta=%+.2f%%\n", p, a[p], b[p], d[n] > "/dev/stderr"
    }
    if (n == 0) { printf "0|%d", dropped; exit }
    printf "%d|%+.2f|%+.2f|%+.2f|%.2f|%.2f|%.1f|%.1f|%d", n, median(d, n), dmin, dmax,
      median(ra, n), median(rb, n), median(ma, n) / 1024.0, median(mb, n) / 1024.0, dropped
  }' "$GONE" "$CSV" 2>"$BIN/pairs.txt")

n=$(printf '%s' "$stats" | cut -d'|' -f1)
if [ "$n" -eq 0 ] || [ $((n * 2)) -lt "$PAIRS" ]; then
  cat "$BIN/pairs.txt" >&2
  [ "$n" -gt 0 ] && [ "${BENCH_LOADAVG_FORCE:-}" = 1 ] ||
    die "only $n of $PAIRS pairs survived the host guards; refusing to record"
  NOT_QUOTABLE="${NOT_QUOTABLE:+$NOT_QUOTABLE; }only $n of $PAIRS pairs survived the host guards"
fi
dropped=$(printf '%s' "$stats" | cut -d'|' -f9)
dmed=$(printf '%s' "$stats" | cut -d'|' -f2)
dmin=$(printf '%s' "$stats" | cut -d'|' -f3)
dmax=$(printf '%s' "$stats" | cut -d'|' -f4)
armed=$(printf '%s' "$stats" | cut -d'|' -f5)
brmed=$(printf '%s' "$stats" | cut -d'|' -f6)
amed=$(printf '%s' "$stats" | cut -d'|' -f7)
bmed=$(printf '%s' "$stats" | cut -d'|' -f8)

cpu=
if [ "$(uname -s)" = Darwin ]; then
  cpu=$(sysctl -n machdep.cpu.brand_string 2>/dev/null || true)
else
  cpu=$(awk -F': ' '/model name/ {print $2; exit}' /proc/cpuinfo 2>/dev/null || true)
fi
loadavg=$(loadavg_now)
if [ -n "$(git -C "$ROOT" status --porcelain --untracked-files=no 2>/dev/null)" ]; then
  tree_state=dirty
else
  tree_state=clean
fi

{
  echo "# Paired A/B: $LABEL_A vs $LABEL_B"
  echo
  echo "Generated by \`bench/paired_ab.sh\` at commit \`$SHA\`. Do not edit by"
  echo "hand, re-run the script."
  echo
  quotable_banner
  echo "| Field | Value |"
  echo "| --- | --- |"
  echo "| date | $(date -u '+%Y-%m-%dT%H:%M:%SZ') |"
  echo "| commit | $SHA |"
  echo "| tree | $tree_state |"
  echo "| cpu | ${cpu:-unknown} |"
  echo "| loadavg at start | $LOADAVG_START (threshold $LOADAVG_MAX) |"
  echo "| loadavg at end | $loadavg |"
  echo "| sleep check | $sleep_check |"
  echo "| nim | $(nim -v 2>/dev/null | head -1) |"
  echo "| wrk | $(wrk --version 2>&1 | head -1) |"
  echo "| side A ($LABEL_A) | \`$CMD_A\` |"
  echo "| side B ($LABEL_B) | \`$CMD_B\` |"
  echo "| scenario | $SCENARIO (lua: ${LUA:-none}) |"
  echo "| wrk | -t$THREADS -c$CONNS -d${DUR}s --latency, warmup ${WARMUP}s |"
  echo "| verify | $VERIFY |"
  echo "| pairs | $n kept of $PAIRS, $dropped discarded (order alternates per pair) |"
  echo
  echo "Pair delta is (B - A) / A per pair; the pair is the unit of comparison,"
  echo "so slow host drift cancels. Read the median with the min-max spread:"
  echo "a median whose spread straddles the decision threshold is not a result."
  echo
  echo "## Per-pair deltas"
  echo
  echo '```'
  cat "$BIN/pairs.txt"
  echo '```'
  echo
  echo "## Host state per pair"
  echo
  echo '```'
  cat "$HOST"
  echo '```'
  echo
  echo "## Summary"
  echo
  echo "| Metric | Value |"
  echo "| --- | --- |"
  echo "| pair-delta median | ${dmed}% |"
  echo "| pair-delta min | ${dmin}% |"
  echo "| pair-delta max | ${dmax}% |"
  echo "| median req/s $LABEL_A | $armed |"
  echo "| median req/s $LABEL_B | $brmed |"
  echo "| median peak RSS $LABEL_A | ${amed} MB |"
  echo "| median peak RSS $LABEL_B | ${bmed} MB |"
  echo
  echo "## Raw wrk output"
  echo
  echo '```'
  cat "$RAW"
  echo '```'
} > "$OUT.tmp"
mv "$OUT.tmp" "$OUT"
echo "paired_ab: wrote $OUT" >&2
echo "paired_ab: $LABEL_A vs $LABEL_B: pair-delta median ${dmed}% (min ${dmin}%, max ${dmax}%, n=$n)" >&2
[ -z "$NOT_QUOTABLE" ] || echo "paired_ab: file labelled NOT QUOTABLE: $NOT_QUOTABLE" >&2
