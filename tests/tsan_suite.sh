#!/usr/bin/env bash
# Canonical ThreadSanitizer suite: the single source of truth for which
# tests run under TSan and with which flags. ci.yml's asan job calls this
# script; add a concurrency-touching test here, not inline in the workflow.
# test_read_drain is in the documented battery (EXECUTION-GUIDE section 2)
# and joined the CI list when this script became the source of truth.
set -euo pipefail

cd "$(dirname "$0")/.."

tests=(
  test_http
  test_websocket_never_reads
  test_max_connections
  test_router_middleware
  # The 0.9.0 concurrency surface: the sharded per-peer table (including
  # the cross-reactor handoff), the rate limiter's LRU, and the atomic
  # counters that `metrics()` reads without a lock.
  test_per_peer_limit
  test_rate_limit
  test_metrics
  test_read_drain
  # The 0.11.x lane surface: the steal scan and its enqueue
  # epoch, the per-lane condvar protocol, the batched queue
  # reservation, and the multi-reactor handoff under load.
  test_worker_lanes
  test_lane_stealing
  test_sleep
  test_max_queued_tasks
  test_multi_reactor
  test_handoff_wakeup_stress
  # The 0.12.0 protocol surface: stream serial registry and lifetime,
  # inline handler execution and WS handoff, WS upgrade/teardown race,
  # and graceful shutdown drain ordering.
  test_stream_lifetime
  test_inline_handler
  test_websocket_upgrade_race
  test_close_drain
  # The 0.13.0 Stage 0 stream/request guard surface: request generation
  # lifetime guard and inline stream backpressure under maxQueuedBytes.
  test_request_lifetime
  test_inline_stream_backpressure
)

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

for t in "${tests[@]}"; do
  nim c -r -d:useMalloc \
    --passC:-fsanitize=thread --passL:-fsanitize=thread \
    --nimcache:"$work/nimcache" \
    -o:"$work/tsan_$t" "tests/$t.nim"
done
