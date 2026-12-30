#!/bin/sh
# Thread context switches per request for one server under wrk.
#
# A thread that sleeps once per request shows a per-thread share close to 1.0
# in the last column; a wake that is batched across requests stays far below
# it. The counts come from /proc (voluntary_ctxt_switches), so the probe adds no
# syscalls to the server itself. Throughput is printed for context only: the
# rps numbers that the repository publishes come from bench/paired_ab.sh.
#
#   ./bench/handoff_profile.sh <server-command> <connections> [label]
#
# The server command runs under `sh -c "exec ..."` with PORT set (default 8095,
# override with PORT=...). Example: ./bench/handoff_profile.sh \
#   'env QUMMY_INLINE=1 ./bench/servers/srv' 16 inline
set -eu

CMD=$1
CONNS=$2
LABEL=${3:-run}
PORT=${PORT:-8095}
DUR=${DUR:-10}
TMP=$(mktemp -d "${TMPDIR:-/tmp}/handoff-profile.XXXXXX")
SPID=

cleanup() {
  if [ -n "$SPID" ]; then
    kill "$SPID" 2>/dev/null || true
    wait "$SPID" 2>/dev/null || true
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT

command -v wrk >/dev/null 2>&1 || { echo "handoff_profile: wrk not found" >&2; exit 1; }

# snapshot <file>: "<tid> <voluntary switches>" for every thread of the server.
snapshot() {
  for dir in /proc/"$SPID"/task/*; do
    printf '%s %s\n' "${dir##*/}" \
      "$(awk '/^voluntary_ctxt_switches/ {print $2}' "$dir/status")"
  done > "$1"
}

PORT=$PORT sh -c "exec $CMD" >"$TMP/server.log" 2>&1 &
SPID=$!
i=0
while [ "$i" -lt 100 ]; do
  if curl -s -o /dev/null "http://127.0.0.1:$PORT/" 2>/dev/null; then break; fi
  i=$((i + 1))
  sleep 0.2
done

WRK_THREADS=4
if [ "$CONNS" -lt "$WRK_THREADS" ]; then WRK_THREADS=$CONNS; fi

snapshot "$TMP/before"
if ! wrk -t"$WRK_THREADS" -c"$CONNS" -d"${DUR}s" "http://127.0.0.1:$PORT/" \
    >"$TMP/wrk.out" 2>&1; then
  cat "$TMP/wrk.out" >&2
  echo "handoff_profile: wrk failed" >&2
  exit 1
fi
snapshot "$TMP/after"

REQ=$(awk '/requests in/ {print $1}' "$TMP/wrk.out")
RPS=$(awk '/Requests\/sec:/ {print $2}' "$TMP/wrk.out")
THREADS=$(ls /proc/"$SPID"/task | wc -l)
[ -n "$REQ" ] && [ "$REQ" -gt 0 ] 2>/dev/null || { echo "handoff_profile: no requests counted" >&2; exit 1; }

awk -v label="$LABEL" -v conns="$CONNS" -v req="$REQ" -v rps="$RPS" \
    -v threads="$THREADS" '
  FILENAME == ARGV[1] { before[$1] = $2; next }
  {
    d = $2 - before[$1]
    total += d
    if (d > busiest) busiest = d
  }
  END {
    printf "| %s | %d | %d | %d | %s | %.3f | %.3f |\n",
      label, conns, threads, req, rps, total / req, busiest / req
  }
' "$TMP/before" "$TMP/after"
