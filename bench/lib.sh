#!/bin/sh
# Shared plumbing for bench/run.sh, bench/run_api.sh and bench/paired_ab.sh.
#
# Sourced, never executed. Callers set BIN, PORT, ROOT, SERVER_PID,
# RSS_SAMPLER_PID and SKIPPED, and may set BENCH_TAG to prefix die() messages.

die() {
  echo "${BENCH_TAG:-bench}: $*" >&2
  exit 1
}

# cleanup: EXIT trap body. Stops the server and the RSS sampler, then removes
# the scratch directory.
cleanup() {
  stop_rss_sampler
  if [ -n "$SERVER_PID" ]; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  rm -rf "$BIN"
}

stop_rss_sampler() {
  if [ -n "${RSS_SAMPLER_PID:-}" ]; then
    kill "$RSS_SAMPLER_PID" 2>/dev/null || true
    wait "$RSS_SAMPLER_PID" 2>/dev/null || true
    RSS_SAMPLER_PID=
  fi
}

rss_kb() {
  ps -o rss= -p "$1" 2>/dev/null | awk '
    NF && $1 ~ /^[0-9]+$/ { v = $1; exit }
    END { print (v != "" ? v : 0) }'
}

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
  stop_rss_sampler
  if [ -n "${SERVER_PID:-}" ]; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
    SERVER_PID=
  fi
  wait_port_closed
}

# wait_churn_settle: a real Connection: close churn run burns one client
# port per request, and macOS holds the closed tuples in TIME_WAIT for 30 s;
# back-to-back churn runs collapse once the 16k-port ephemeral range is spent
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
  echo "${BENCH_TAG:-bench}: TIME_WAIT still ${tw:-unknown} after 90s, running anyway" >&2
}

# reject_non2xx <wrk output> <die message>: wrk prints "Non-2xx or 3xx
# responses: N" only when N > 0 and api_mix.lua reports "N non-2xx or 3xx
# responses in scenario X" on stderr. Either line means the run measured an
# error page, not the server, so stop the server and refuse to record it.
reject_non2xx() {
  if printf '%s\n' "$1" | grep -qiE 'non-2xx( or 3xx)? responses'; then
    stop_server
    die "$2"
  fi
}

skip() {
  printf '| %s | %s |\n' "$1" "$2" >> "$SKIPPED"
}

# build_nim <src> <name> <mm> <threads> [define...]: one benchmark build into
# $BIN. Always opts out of -d:useMalloc so the run measures Nim's per-thread
# allocator; httpbeast 0.4.1 also dies at startup under it.
build_nim() {
  src=$1
  name=$2
  mm=$3
  threads=$4
  shift 4
  nim c --hints:off -d:release "$@" --undef:useMalloc --mm:"$mm" \
    --threads:"$threads" -o:"$BIN/$name" "$src" >>"$BIN/build.log" 2>&1
}

# cpu_model: the CPU brand string for the machine table, or "unknown".
cpu_model() {
  cpu=
  if [ "$(uname -s)" = Darwin ]; then
    cpu=$(sysctl -n machdep.cpu.brand_string 2>/dev/null || true)
  else
    cpu=$(awk -F': ' '/model name/ {print $2; exit}' /proc/cpuinfo 2>/dev/null || true)
  fi
  printf '%s\n' "${cpu:-unknown}"
}

# cpu_count: the online CPU count for the machine table.
cpu_count() {
  nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo unknown
}

# worktree_state: "dirty" when a benchmark input has uncommitted changes.
worktree_state() {
  if [ -z "$(git -C "$ROOT" status --porcelain -- src tests qummy.nimble bench/servers bench/api_mix.lua bench/lib.sh)" ]; then
    echo clean
  else
    echo dirty
  fi
}

# --- host load guard -------------------------------------------------------
#
# AGENTS.md: numbers only count from a quiet machine (1-minute loadavg < 4).
#   BENCH_LOADAVG_MAX    threshold, default 4.
#   BENCH_LOADAVG_FORCE  1 writes the file on a busy host anyway; the file is
#                        then labelled NOT QUOTABLE.
#   BENCH_LOADAVG_FAKE   self-check only: every 1-minute reading becomes this
#                        value, so the guard can be tripped on a quiet host.
#                        Any file written with it set is labelled NOT QUOTABLE.
LOADAVG_MAX=${BENCH_LOADAVG_MAX:-4}
NOT_QUOTABLE=

# loadavg_now: "l1 l5 l15" from sysctl (macOS) or /proc (Linux), or "unknown".
# BENCH_LOADAVG_FAKE replaces l1 and is named in the output.
loadavg_now() {
  { sysctl -n vm.loadavg 2>/dev/null || cat /proc/loadavg 2>/dev/null || true; } |
    tr -d '{}' | awk -v fake="${BENCH_LOADAVG_FAKE:-}" '
      NF >= 3 && !done {
        if (fake != "") printf "%s %s %s (l1 faked by BENCH_LOADAVG_FAKE, real %s)", fake, $2, $3, $1
        else printf "%s %s %s", $1, $2, $3
        done = 1
      }
      END { if (!done) printf "unknown" }'
}

# load_busy <loadavg_now output>: true when l1 is at or above the threshold
# (an unreadable load counts as busy: fail closed).
load_busy() {
  printf '%s\n' "$1" | awk -v max="$LOADAVG_MAX" '
    { l = $1 } END { exit !(l == "unknown" || l + 0 >= max + 0) }'
}

# load_gate_start: the start-of-run guard. Sets LOADAVG_START; refuses the
# run (exit 1, nothing written) on a busy host unless BENCH_LOADAVG_FORCE=1,
# and sets NOT_QUOTABLE whenever an override is in play.
load_gate_start() {
  LOADAVG_START=$(loadavg_now)
  [ -z "${BENCH_LOADAVG_FAKE:-}" ] ||
    NOT_QUOTABLE="BENCH_LOADAVG_FAKE=$BENCH_LOADAVG_FAKE (self-check)"
  if load_busy "$LOADAVG_START"; then
    [ "${BENCH_LOADAVG_FORCE:-}" = 1 ] ||
      die "start loadavg $LOADAVG_START >= $LOADAVG_MAX; refusing to record (BENCH_LOADAVG_FORCE=1 writes a NOT QUOTABLE file)"
    NOT_QUOTABLE="${NOT_QUOTABLE:+$NOT_QUOTABLE; }start loadavg $LOADAVG_START >= $LOADAVG_MAX, written under BENCH_LOADAVG_FORCE=1"
    echo "${BENCH_TAG:-bench}: busy host forced; the file will be labelled NOT QUOTABLE" >&2
  fi
}

# quotable_banner: the label printed under a result file's title.
quotable_banner() {
  if [ -n "$NOT_QUOTABLE" ]; then
    echo "**NOT QUOTABLE**: $NOT_QUOTABLE. Do not cite a number from this file."
  else
    echo "Quotable: started at 1-minute loadavg < $LOADAVG_MAX, no override set."
  fi
  echo
}

# verify_api <label>: curls every endpoint once and asserts the byte
# counts, so a server that answers the wrong body never reaches the table.
verify_api() {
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
