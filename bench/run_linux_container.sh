#!/bin/sh
# bench/run.sh (or, with BENCH_SUITE=api, bench/run_api.sh) inside a Linux
# container, for a Linux table from a machine that does not run Linux, or
# with a toolchain set the host does not have.
#
#   ./bench/run_linux_container.sh
#   BENCH_SUITE=api ./bench/run_linux_container.sh
#
# Requires docker, or a docker-compatible CLI named by CONTAINER_CLI (e.g.
# CONTAINER_CLI=kiri). The checkout is mounted read-only and copied into the
# container, so npm and cargo artifacts never land in the working tree; only
# the result file comes back, into bench/results/ as usual. The container
# installs the pinned Nim dependencies plus go, node with fastify, and a
# stable Rust toolchain, so every optional row in bench/run.sh has its
# toolchain; the api suite additionally installs the pinned Zig below. The
# Nim servers other than qummy and asynchttpserver need their own nimble
# packages and skip in the container. Honors the same WRK_ARGS, WRK_RUNS,
# PORT and QUMMY_WORKERS as the suite it runs, plus the api suite's
# BENCH_QUMMY_MODE and BENCH_QUMMY_IO; BENCH_IMAGE overrides the base image.
set -eu

# nimlang/nim publishes no arm64 image for 2.4.x (2.4.0/2.4 are amd64-only),
# so the default is the newest 2.2.x, below qummy.nimble's `nim >= 2.4.2`
# floor; set BENCH_IMAGE to a 2.4.2 image for a supported toolchain. The
# exact compiler version lands in the result file header.
IMAGE=${BENCH_IMAGE:-nimlang/nim:2.2.14}
SUITE=${BENCH_SUITE:-hello}
CLI=${CONTAINER_CLI:-docker}
# shellcheck disable=SC1007
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)

command -v "$CLI" >/dev/null 2>&1 || {
  echo "bench: $CLI not found; install Docker, set CONTAINER_CLI, or run ./bench/run.sh directly" >&2
  exit 1
}

case $SUITE in
  hello|api) ;;
  *) echo "bench: BENCH_SUITE must be hello or api, got '$SUITE'" >&2; exit 1 ;;
esac

# Record the VM context in the result file's machine table so container
# numbers cannot be mistaken for bare-metal Linux. Overridable for other
# setups; empty on non-Darwin hosts unless provided.
if [ -z "${BENCH_VIRT_NOTE:-}" ] && [ "$(uname -s)" = Darwin ]; then
  vcpus=$("$CLI" info --format '{{.NCPU}}' 2>/dev/null || echo '?')
  mem_gb=$("$CLI" info --format '{{.MemTotal}}' 2>/dev/null |
    awk '{ printf "%.0f", $1 / 1073741824 }')
  host_cpu=$(sysctl -n machdep.cpu.brand_string 2>/dev/null || echo 'unknown host')
  BENCH_VIRT_NOTE="$CLI VM (linux/$("$CLI" info --format '{{.Architecture}}' 2>/dev/null || echo '?'), ${vcpus} vCPU / ${mem_gb} GB) on $host_cpu"
fi
export BENCH_VIRT_NOTE

mkdir -p "$ROOT/bench/results"

# In a linked worktree, /work/.git is a file holding an absolute host path
# (the main checkout's .git/worktrees/<name>); mount the common git dir at
# that same path so git inside the container resolves the real commit. In a
# normal checkout this mounts ROOT/.git over itself, which nothing reads.
GIT_COMMON=$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir)

# A named volume keeps /root/.nimble between runs so the pinned packages
# compile once. WRK_ARGS/PORT empty means the suite applies its own defaults;
# srv_qummy treats an empty QUMMY_WORKERS the same way.
"$CLI" run --rm \
  -v "$ROOT:/src:ro" -v "$ROOT/bench/results:/results" \
  -v "$GIT_COMMON:$GIT_COMMON:ro" \
  -v qummy-bench-nimble:/root/.nimble \
  -e WRK_ARGS="${WRK_ARGS:-}" -e WRK_RUNS="${WRK_RUNS:-}" \
  -e PORT="${PORT:-}" -e QUMMY_WORKERS="${QUMMY_WORKERS:-}" \
  -e BENCH_QUMMY_MODE="${BENCH_QUMMY_MODE:-}" -e BENCH_QUMMY_IO="${BENCH_QUMMY_IO:-}" \
  -e BENCH_SUITE="$SUITE" -e BENCH_VIRT_NOTE="${BENCH_VIRT_NOTE:-}" \
  -e BENCH_LOADAVG_FORCE="${BENCH_LOADAVG_FORCE:-}" \
  "$IMAGE" sh -c '
    set -eu
    # deb.debian.org over plain http serves stale/403 pool files through some
    # CDN edges (seen as apt "Hash Sum mismatch" on bookworm-security debs);
    # https reaches a consistent edge and the image ships ca-certificates.
    sed -i "s|http://deb.debian.org|https://deb.debian.org|g" \
      /etc/apt/sources.list /etc/apt/sources.list.d/*.sources 2>/dev/null || true
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends \
      git wrk nodejs npm golang-go curl ca-certificates xz-utils procps >/dev/null
    git config --global --add safe.directory /work
    # rustup-init is the 1.29.3 archive build, checked against the pinned sha256
    # below (the unversioned path moves with each release). The toolchain is
    # pinned, not "stable".
    case $(uname -m) in
      aarch64)
        rustarch=aarch64
        rusthash=9f608c142e0e38a78957d0661ba1dfaf0b6fb37184cfaa4b9a0aa57af6184282
        ;;
      x86_64)
        rustarch=x86_64
        rusthash=b1c8cb14e30889e7e2999e6b69e62d9e9b9ffc0f4df8180564d306d9680e6c55
        ;;
      *)
        echo "bench: no pinned rustup-init for $(uname -m)" >&2
        exit 1
        ;;
    esac
    curl -sSfL "https://static.rust-lang.org/rustup/archive/1.29.3/$rustarch-unknown-linux-gnu/rustup-init" \
      -o /tmp/rustup-init
    echo "$rusthash  /tmp/rustup-init" | sha256sum -c - >/dev/null
    chmod +x /tmp/rustup-init
    /tmp/rustup-init -y --profile minimal --default-toolchain 1.100.1 >/dev/null
    rm /tmp/rustup-init
    PATH=$HOME/.cargo/bin:$PATH
    export PATH
    if [ "$BENCH_SUITE" = api ]; then
      # Zig for the srv_api_zig row. The expected sha256 values are the
      # official ones published at https://ziglang.org/download/0.17.1/
      # (index.json); a checksum-less download is not acceptable here.
      case $(uname -m) in
        aarch64)
          zigarch=aarch64
          zighash=a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795
          ;;
        x86_64)
          zigarch=x86_64
          zighash=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a
          ;;
        *)
          echo "bench: no pinned zig tarball for $(uname -m)" >&2
          exit 1
          ;;
      esac
      curl -sSfL "https://ziglang.org/download/0.17.1/zig-$zigarch-linux-0.17.1.tar.xz" \
        -o /tmp/zig.tar.xz
      echo "$zighash  /tmp/zig.tar.xz" | sha256sum -c - >/dev/null
      mkdir -p /opt/zig
      tar -xJf /tmp/zig.tar.xz -C /opt/zig --strip-components=1
      rm /tmp/zig.tar.xz
      PATH=/opt/zig:$PATH
      export PATH
    fi
    # nimble install must run outside /work: inside the checkout it loads
    # qummy.nimble and the solver fails on the local package instead of
    # installing the runtime pins (read from the one list CI installs, by
    # vetted commit: <name>@#<sha>).
    nimble install -y $(sed -n "s/^runtime \([a-z]*\)@[0-9.]* /\1@#/p" /src/.github/actions/setup-nim-deps/pins.txt) >/dev/null
    cp -a /src /work
    cd /work
    # The distro node is 18, so fastify stays on 4.x (5.x wants node 20+).
    npm --prefix bench/servers install --no-audit --no-fund \
      --loglevel=error fastify@4.29.1 >/dev/null
    # /work is a copy, so clearing its results cannot touch the host; only the
    # artifact of this run is copied back out.
    rm -rf bench/results && mkdir -p bench/results
    if [ "$BENCH_SUITE" = api ]; then
      ./bench/run_api.sh
    else
      ./bench/run.sh
    fi
    cp -a bench/results/. /results/
  '

echo "bench: container run finished; results in $ROOT/bench/results" >&2
