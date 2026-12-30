#!/usr/bin/env bash
# Canonical ThreadSanitizer suite: single source of truth for TSan tests and
# flags. ci.yml's asan job calls this script; add concurrency tests here.
set -euo pipefail

cd "$(dirname "$0")/.."

tests=(
  test_http
  test_websocket_never_reads
  test_max_connections
  test_router_middleware
  # The concurrency surface: the sharded per-peer table (including
  # the cross-reactor handoff), the rate limiter's LRU, and the atomic
  # counters that `metrics()` reads without a lock.
  test_per_peer_limit
  test_rate_limit
  test_metrics
  test_read_drain
  # The lane surface: the steal scan and its enqueue
  # epoch, the per-lane condvar protocol, the batched queue
  # reservation, and the multi-reactor handoff under load.
  test_worker_lanes
  test_lane_stealing
  test_sleep
  test_max_queued_tasks
  test_multi_reactor
  test_handoff_wakeup_stress
  # The protocol surface: stream serial registry and lifetime,
  # inline handler execution and WS handoff, WS upgrade/teardown race,
  # and graceful shutdown drain ordering.
  test_stream_lifetime
  test_inline_handler
  test_websocket_upgrade_race
  test_close_drain
  test_websocket_shutdown_events
  # The stream/request guard surface: request generation lifetime
  # guard and inline stream backpressure under maxQueuedBytes.
  test_request_lifetime
  test_inline_stream_backpressure
  # Shutdown, signal, accept-backoff and overload paths: the
  # signal watcher's close(), destroy racing stuck workers, the WS queue
  # caps under websocketQueuesLock, and write/stream timeouts.
  test_accept_backoff
  test_sigterm
  test_server_lifecycle
  test_partial_init_destroy
  test_websocket_inbound_queue_bound
  test_websocket_awaiting_dispatch_cap
  test_websocket_queue_full_close
  test_websocket_yield_queue_full
  test_websocket_overflow_close
  test_streaming_response
  test_overload_shedding
  test_write_timeout
  # Detached requests: answers and streams from user threads racing for one
  # request, then the reactor's 503 timeout and a drain answer.
  test_detached
  test_detached_server
)

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

for t in "${tests[@]}"; do
  nim c -r -d:useMalloc \
    --passC:-fsanitize=thread --passL:-fsanitize=thread \
    --nimcache:"$work/nimcache" \
    -o:"$work/tsan_$t" "tests/$t.nim"
done
