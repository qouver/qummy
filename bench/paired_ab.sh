#!/bin/sh
# Paired interleaved A/B benchmark for a noisy host.
#
# A/B comparisons on this machine swing +/-15% with background load, so cell
# medians from separate sittings do not resolve differences under ~15%. This
# script interleaves the two sides — every pair runs both sides back to back,
# order alternating per pair — and reports the per-pair delta distribution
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

die() {
  echo "paired_ab: $*" >&2
  exit 1
}

usage() {
  sed -n '2,20p' "$0" >&2
  exit 64
}

while [ $# -gt 0 ]; do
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
case $VERIFY in api|hello|none) ;; *) die "--verify must be api, hello or none" ;; esac
case $PAIRS in ''|*[!0-9]*) die "--pairs must be a positive integer" ;; esac
[ "$PAIRS" -ge 1 ] || die "--pairs must be at least 1"

command -v wrk >/dev/null 2>&1 || die "wrk not found"
command -v curl >/dev/null 2>&1 || die "curl not found"

# shellcheck disable=SC1007
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SHA=$(git -C "$ROOT" rev-parse HEAD)
BIN=${TMPDIR:-/tmp}/qummy-paired-$$
CSV=$BIN/pairs.csv
RAW=$BIN/raw.txt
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
if [ -z "$OUT" ]; then
  OUT=$ROOT/bench/results/paired-$SHA-$(date -u '+%Y%m%d')-$$.md
fi

rss_kb() {
  ps -o rss= -p "$1" 2>/dev/null | awk '
    NF && $1 ~ /^[0-9]+$/ { v = $1; exit }
    END { print (v != "" ? v : 0) }'
}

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
  die "port $PORT still open, quitting"
}

stop_server() {
  if [ -n "$SERVER_PID" ]; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
    SERVER_PID=
  fi
  wait_port_closed
}

# verify_api: the byte-checks from bench/run_api.sh; a server that answers the
# wrong body never reaches the table.
verify_api() {
  label=$1
  hello=$(curl -sS "http://127.0.0.1:$PORT/") || die "$label: GET / failed"
  [ "$hello" = "abcdefghijklmnopqrstuvwxyz" ] ||
    die "$label: GET / body mismatch, expected the 26-byte alphabet"
  json_len=$(curl -sS "http://127.0.0.1:$PORT/json" | wc -c | tr -d ' ')
  [ "$json_len" = "961" ] ||
    die "$label: GET /json returned $json_len bytes, expected 961"
  big_len=$(head -c 4096 /dev/zero | tr '\000' 'e' | curl -sS -X POST \
    -H 'Content-Type: application/json' --data-binary @- \
    "http://127.0.0.1:$PORT/echo" | wc -c | tr -d ' ')
  [ "$big_len" = "4096" ] ||
    die "$label: POST /echo returned $big_len bytes for a 4096-byte body"
}

verify_hello() {
  label=$1
  hello=$(curl -sS "http://127.0.0.1:$PORT/") || die "$label: GET / failed"
  [ "$hello" = "abcdefghijklmnopqrstuvwxyz" ] ||
    die "$label: GET / body mismatch, expected the 26-byte alphabet"
}

# wait_churn_settle: same settle as bench/run_api.sh. Connection-close churn
# exhausts the macOS ephemeral-port range between back-to-back runs (closed
# tuples sit in TIME_WAIT for 30 s), so wait for the table to drain before
# every churn run. Darwin-only: Linux loopback reuses tuples without this.
wait_churn_settle() {
  [ "$SCENARIO" = churn ] || return 0
  [ "$(uname -s)" = Darwin ] || return 0
  i=0
  while [ "$i" -lt 90 ]; do
    tw=$(netstat -an 2>/dev/null | grep -c TIME_WAIT || true)
    [ "$tw" -lt 2000 ] && return 0
    i=$((i+1))
    sleep 1
  done
  echo "paired_ab: TIME_WAIT still ${tw:-unknown} after 90s, running anyway" >&2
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
  PORT=$PORT sh -c "$cmd" >"$LOG" 2>&1 &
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
  wait_churn_settle
  # shellcheck disable=SC2086
  if ! SCENARIO=$SCENARIO wrk -t"$THREADS" -c"$CONNS" -d"${WARMUP}s" \
       $lua_args "http://127.0.0.1:$PORT/" >"$BIN/warmup.out" 2>&1; then
    stop_server
    die "$label (pair $pair): wrk warmup failed"
  fi
  wait_churn_settle
  # shellcheck disable=SC2086
  SCENARIO=$SCENARIO wrk -t"$THREADS" -c"$CONNS" -d"${DUR}s" --latency \
    $lua_args "http://127.0.0.1:$PORT/" >"$BIN/wrk.out" 2>&1 &
  WRK_PID=$!
  peak=0
  while kill -0 "$WRK_PID" 2>/dev/null; do
    rss=$(rss_kb "$SERVER_PID")
    [ "$rss" -le "$peak" ] || peak=$rss
    sleep 1
  done
  wait "$WRK_PID" || { stop_server; die "$label (pair $pair): wrk failed"; }
  wait_churn_settle
  raw=$(cat "$BIN/wrk.out")
  # api_mix.lua reports "N non-2xx or 3xx responses in scenario X" on stderr;
  # wrk itself prints "Non-2xx or 3xx responses: N" when N is non-zero. Either
  # line means the run measured errors, not the server.
  if printf '%s\n' "$raw" | grep -qiE 'non-2xx( or 3xx)? responses'; then
    stop_server
    die "$label (pair $pair): non-2xx responses; refusing to record numbers"
  fi
  rps=$(printf '%s\n' "$raw" | awk '/Requests\/sec:/ {print $2}')
  [ -n "$rps" ] || { stop_server; die "$label (pair $pair): no Requests/sec"; }
  p50=$(wrk_percentile "50%" "$raw")
  p99=$(wrk_percentile "99%" "$raw")
  printf '%s,%s,%s,%s,%s,%s\n' "$pair" "$side" "$rps" "${p50:--}" "${p99:--}" "$peak" >> "$CSV"
  printf '\n=== pair %s side %s (%s) ===\n%s\n' "$pair" "$side" "$label" "$raw" >> "$RAW"
  stop_server
}

echo "paired_ab: $LABEL_A vs $LABEL_B, $PAIRS pairs, scenario=$SCENARIO c$CONNS ${DUR}s" >&2
pair=1
while [ "$pair" -le "$PAIRS" ]; do
  # Alternate the order per pair so slow drift does not favour one side.
  if [ $((pair % 2)) -eq 1 ]; then
    run_side "$pair" A
    run_side "$pair" B
  else
    run_side "$pair" B
    run_side "$pair" A
  fi
  echo "paired_ab: pair $pair/$PAIRS done" >&2
  pair=$((pair+1))
done

# --- summary ---------------------------------------------------------------

# Per-pair delta: (B - A) / A * 100, A always the baseline side regardless of
# run order. Median, min, max of the deltas; medians of each side's rps.
stats=$(awk -F, '
  { if ($1 + 0 > max_p) max_p = $1 + 0
    if ($2 == "A") { a[$1] = $3; rssA[$1] = $6 } else { b[$1] = $3; rssB[$1] = $6 } }
  END {
    n = 0
    for (p = 1; p <= max_p; p++) {
      if (!(p in b)) continue
      n++
      d[n] = (b[p] - a[p]) / a[p] * 100
      ra[n] = a[p]; rb[n] = b[p]
      ma[n] = rssA[p]; mb[n] = rssB[p]
      printf "pair %s: A=%.2f B=%.2f delta=%+.2f%%\n", p, a[p], b[p], d[n] > "/dev/stderr"
    }
    if (n == 0) { print "no complete pairs"; exit 1 }
    # insertion sort
    for (i = 2; i <= n; i++) {
      v = d[i]; j = i - 1
      while (j >= 1 && d[j] > v) { d[j+1] = d[j]; j-- }
      d[j+1] = v
    }
    mid = int((n + 1) / 2)
    if (n % 2 == 1) dmed = d[mid]; else dmed = (d[mid] + d[mid + 1]) / 2
    for (i = 2; i <= n; i++) {
      v = ra[i]; j = i - 1
      while (j >= 1 && ra[j] > v) { ra[j+1] = ra[j]; j-- }
      ra[j+1] = v
      v = rb[i]; j = i - 1
      while (j >= 1 && rb[j] > v) { rb[j+1] = rb[j]; j-- }
      rb[j+1] = v
      v = ma[i]; j = i - 1
      while (j >= 1 && ma[j] > v) { ma[j+1] = ma[j]; j-- }
      ma[j+1] = v
      v = mb[i]; j = i - 1
      while (j >= 1 && mb[j] > v) { mb[j+1] = mb[j]; j-- }
      mb[j+1] = v
    }
    amid = int((n + 1) / 2)
    if (n % 2 == 1) {
      armed = ra[amid]; brmed = rb[amid]; amed = ma[amid]; bmed = mb[amid]
    } else {
      armed = (ra[amid] + ra[amid + 1]) / 2; brmed = (rb[amid] + rb[amid + 1]) / 2
      amed = (ma[amid] + ma[amid + 1]) / 2; bmed = (mb[amid] + mb[amid + 1]) / 2
    }
    printf "%d|%.2f|%.2f|%.2f|%.2f|%.2f|%.1f|%.1f", n, dmed, d[1], d[n], armed, brmed, amed / 1024.0, bmed / 1024.0
  }' "$CSV" 2>"$BIN/pairs.txt")

n=$(printf '%s' "$stats" | cut -d'|' -f1)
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
loadavg=$(sysctl -n vm.loadavg 2>/dev/null || cat /proc/loadavg 2>/dev/null || echo unknown)

{
  echo "# Paired A/B: $LABEL_A vs $LABEL_B"
  echo
  echo "Generated by \`bench/paired_ab.sh\` at commit \`$SHA\`. Do not edit by"
  echo "hand, re-run the script."
  echo
  echo "| Field | Value |"
  echo "| --- | --- |"
  echo "| date | $(date -u '+%Y-%m-%dT%H:%M:%SZ') |"
  echo "| commit | $SHA |"
  echo "| cpu | ${cpu:-unknown} |"
  echo "| loadavg at end | $loadavg |"
  echo "| nim | $(nim -v 2>/dev/null | head -1) |"
  echo "| wrk | $(wrk --version 2>&1 | head -1) |"
  echo "| side A ($LABEL_A) | \`$CMD_A\` |"
  echo "| side B ($LABEL_B) | \`$CMD_B\` |"
  echo "| scenario | $SCENARIO (lua: ${LUA:-none}) |"
  echo "| wrk | -t$THREADS -c$CONNS -d${DUR}s --latency, warmup ${WARMUP}s |"
  echo "| verify | $VERIFY |"
  echo "| pairs | $n (order alternates per pair) |"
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