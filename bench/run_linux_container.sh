#!/bin/sh
# bench/run.sh inside a Linux container, for a Linux table from a machine that
# does not run Linux, or with a toolchain set the host does not have.
#
#   ./bench/run_linux_container.sh
#
# Requires docker. The checkout is mounted read-only and copied into the
# container, so npm and cargo artifacts never land in the working tree; only
# the result file comes back, into bench/results/ as usual. The container
# installs the pinned Nim dependencies plus go, node with fastify, and a
# stable Rust toolchain, so every optional row in bench/run.sh has its
# toolchain. The Nim servers other than qummy and asynchttpserver need their
# own nimble packages and skip in the container. Honors the same WRK_ARGS,
# WRK_RUNS, PORT and QUMMY_WORKERS as bench/run.sh; BENCH_IMAGE overrides the
# base image.
set -eu

IMAGE=${BENCH_IMAGE:-nimlang/nim:2.4.2}
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)

command -v docker >/dev/null 2>&1 || {
  echo "bench: docker not found; install Docker or run ./bench/run.sh directly" >&2
  exit 1
}

mkdir -p "$ROOT/bench/results"

# A named volume keeps /root/.nimble between runs so the pinned packages
# compile once. WRK_ARGS/PORT empty means bench/run.sh applies its own
# defaults; srv_qummy treats an empty QUMMY_WORKERS the same way.
docker run --rm \
  -v "$ROOT:/src:ro" -v "$ROOT/bench/results:/results" \
  -v qummy-bench-nimble:/root/.nimble \
  -e WRK_ARGS="${WRK_ARGS:-}" -e WRK_RUNS="${WRK_RUNS:-}" \
  -e PORT="${PORT:-}" -e QUMMY_WORKERS="${QUMMY_WORKERS:-}" \
  "$IMAGE" sh -c '
    set -eu
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends \
      git wrk nodejs npm golang-go curl ca-certificates >/dev/null
    git config --global --add safe.directory /work
    curl -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal \
      --default-toolchain stable >/dev/null
    PATH=$HOME/.cargo/bin:$PATH
    export PATH
    cp -a /src /work
    cd /work
    nimble install -y "zippy@0.10.20" "webby@0.2.1" "crunchy@0.1.11" >/dev/null
    # The distro node is 18, so fastify stays on 4.x (5.x wants node 20+).
    npm --prefix bench/servers install --no-audit --no-fund \
      --loglevel=error fastify@4 >/dev/null
    ./bench/run.sh
    cp -a bench/results/. /results/
  '

echo "bench: container run finished; results in $ROOT/bench/results" >&2
