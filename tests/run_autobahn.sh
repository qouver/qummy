#!/usr/bin/env bash
# Reproducible pre-release Autobahn|Testsuite RFC 6455 WebSocket conformance
# runner for Qummy.
#
# Builds tests/autobahn_echo.nim in release mode with 16 MB message / 32 MB
# queue limits, launches it locally, runs Autobahn's fuzzingclient in Docker
# against it, and fails if any test case fails, any NON-STRICT case lacks
# behaviorClose == OK, or fewer than 300 cases executed.
#
# Usage:
#   tests/run_autobahn.sh
#
# Environment overrides:
#   AUTOBAHN_IMAGE        Docker image (default: crossbario/autobahn-testsuite:25.10.1)
#   AUTOBAHN_PORT         Local TCP port (default: auto-selected free port)
#   AUTOBAHN_BIND         Local bind address (default: 0.0.0.0)
#   AUTOBAHN_HOST         Target hostname from container (default: host.docker.internal)
#   AUTOBAHN_WORKDIR      Parent dir for temp workdir (default: $HOME/.cache on macOS, $TMPDIR or /tmp elsewhere)
#   AUTOBAHN_KEEP_REPORTS Optional destination directory to copy reports into
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$script_dir/.." && pwd)"

AUTOBAHN_IMAGE="${AUTOBAHN_IMAGE:-crossbario/autobahn-testsuite:25.10.1@sha256:519915fb568b04c9383f70a1c405ae3ff44ab9e35835b085239c258b6fac3074}"
AUTOBAHN_BIND="${AUTOBAHN_BIND:-0.0.0.0}"
AUTOBAHN_HOST="${AUTOBAHN_HOST:-host.docker.internal}"
AUTOBAHN_PORT="${AUTOBAHN_PORT:-}"
AUTOBAHN_KEEP_REPORTS="${AUTOBAHN_KEEP_REPORTS:-}"

if ! command -v docker >/dev/null 2>&1; then
  echo "ERROR: 'docker' is not installed or not in PATH." >&2
  echo "Install Docker (https://docs.docker.com/get-docker/) to run Autobahn|Testsuite." >&2
  exit 1
fi

if ! command -v nim >/dev/null 2>&1; then
  echo "ERROR: 'nim' is not installed or not in PATH." >&2
  exit 1
fi

if ! command -v python3 >/dev/null 2>&1; then
  echo "ERROR: 'python3' is not installed or not in PATH." >&2
  exit 1
fi

if ! docker info >/dev/null 2>&1; then
  echo "ERROR: Docker daemon is not running or not reachable." >&2
  echo "Start Docker and re-run tests/run_autobahn.sh." >&2
  exit 1
fi

# Colima on macOS mounts $HOME into the VM by default, not /var/folders ($TMPDIR),
# so a temp directory under $TMPDIR is invisible to Docker bind mounts.
if [ "$(uname -s)" = "Darwin" ]; then
  work_base="${AUTOBAHN_WORKDIR:-$HOME/.cache}"
else
  work_base="${AUTOBAHN_WORKDIR:-${TMPDIR:-/tmp}}"
fi
mkdir -p "$work_base"
work="$(mktemp -d "${work_base%/}/qummy-autobahn.XXXXXX")"
server_pid=""

cleanup() {
  if [ -n "$server_pid" ] && kill -0 "$server_pid" 2>/dev/null; then
    kill "$server_pid" 2>/dev/null || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      if ! kill -0 "$server_pid" 2>/dev/null; then
        break
      fi
      sleep 0.1
    done
    if kill -0 "$server_pid" 2>/dev/null; then
      kill -9 "$server_pid" 2>/dev/null || true
    fi
    wait "$server_pid" 2>/dev/null || true
  fi
  rm -rf "$work" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

mkdir -p "$work/config" "$work/reports/servers"
chmod 755 "$work/config" "$work/reports" "$work/reports/servers"

port="$(python3 - "$AUTOBAHN_PORT" "$work/config/fuzzingclient.json" "$AUTOBAHN_HOST" <<'PY'
import json
import socket
import sys

port_arg, config_path, host = sys.argv[1], sys.argv[2], sys.argv[3]
if port_arg:
    port = int(port_arg)
else:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("0.0.0.0", 0))
        port = s.getsockname()[1]

config = {
    "outdir": "/reports/servers",
    "servers": [{"agent": "Qummy", "url": f"ws://{host}:{port}"}],
    "cases": ["*"],
    "exclude-cases": ["12.*", "13.*"],
    "exclude-agent-cases": {},
}
with open(config_path, "w", encoding="utf-8") as fh:
    json.dump(config, fh, indent=2)
    fh.write("\n")
print(port)
PY
)"

echo "==> Building Qummy Autobahn echo server (release)..."
nim c -d:release --hints:off \
  --nimcache:"$work/nimcache" \
  -o:"$work/autobahn_echo" "$repo_root/tests/autobahn_echo.nim"

echo "==> Starting echo server on ${AUTOBAHN_BIND}:${port}..."
"$work/autobahn_echo" "$port" "$AUTOBAHN_BIND" >"$work/server.log" 2>&1 &
server_pid=$!

if ! python3 - "$server_pid" "$port" <<'PY'
import os
import sys
import time
import urllib.request

pid, port = int(sys.argv[1]), int(sys.argv[2])
deadline = time.monotonic() + 10.0
while time.monotonic() < deadline:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        print("ERROR: Echo server exited early.", file=sys.stderr)
        sys.exit(1)
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/health", timeout=0.5) as resp:
            if resp.status == 200:
                sys.exit(0)
    except Exception:
        pass
    time.sleep(0.1)
print(f"ERROR: Echo server did not respond on port {port}.", file=sys.stderr)
sys.exit(1)
PY
then
  echo "Server log:" >&2
  cat "$work/server.log" >&2 || true
  exit 1
fi

docker_args=(
  run --rm
  --add-host=host.docker.internal:host-gateway
  -v "$work/config:/config:ro"
  -v "$work/reports:/reports"
)

echo "==> Running Autobahn|Testsuite (${AUTOBAHN_IMAGE}) against ws://${AUTOBAHN_HOST}:${port}..."
docker "${docker_args[@]}" "$AUTOBAHN_IMAGE" \
  wstest -m fuzzingclient -s /config/fuzzingclient.json

if [ -n "$AUTOBAHN_KEEP_REPORTS" ]; then
  mkdir -p "$AUTOBAHN_KEEP_REPORTS"
  cp -R "$work/reports/." "$AUTOBAHN_KEEP_REPORTS/"
  echo "==> Saved Autobahn reports to $AUTOBAHN_KEEP_REPORTS"
fi

report_json="$work/reports/servers/index.json"
echo "==> Verifying Autobahn results from reports/servers/index.json..."
python3 - "$report_json" <<'PY'
import json
import os
import sys

MIN_CASES = 300
report_path = sys.argv[1]

if not os.path.isfile(report_path):
    print(f"FAIL: Autobahn report not found at {report_path}", file=sys.stderr)
    sys.exit(1)

with open(report_path, "r", encoding="utf-8") as fh:
    data = json.load(fh)

if not isinstance(data, dict) or not data:
    print("FAIL: Autobahn report index.json is empty or malformed", file=sys.stderr)
    sys.exit(1)

agent = "Qummy" if "Qummy" in data else next(iter(data))
cases = data[agent]
if not isinstance(cases, dict):
    print(f"FAIL: Autobahn report for agent '{agent}' is malformed", file=sys.stderr)
    sys.exit(1)


def case_sort_key(case_id: str):
    parts = []
    for part in case_id.split("."):
        try:
            parts.append((0, int(part)))
        except ValueError:
            parts.append((1, part))
    return tuple(parts)


counts = {
    "OK": 0,
    "NON-STRICT": 0,
    "INFORMATIONAL": 0,
    "UNIMPLEMENTED": 0,
    "FAILED": 0,
}
failed_cases = []
non_strict_bad_close = []

for case_id in sorted(cases.keys(), key=case_sort_key):
    entry = cases[case_id]
    behavior = entry.get("behavior", "UNKNOWN") if isinstance(entry, dict) else "UNKNOWN"
    behavior_close = entry.get("behaviorClose") if isinstance(entry, dict) else None

    if behavior == "OK":
        counts["OK"] += 1
    elif behavior == "NON-STRICT":
        counts["NON-STRICT"] += 1
        if behavior_close != "OK":
            non_strict_bad_close.append((case_id, behavior, behavior_close))
    elif behavior == "INFORMATIONAL":
        counts["INFORMATIONAL"] += 1
    elif behavior == "UNIMPLEMENTED":
        counts["UNIMPLEMENTED"] += 1
    else:
        counts["FAILED"] += 1
        failed_cases.append((case_id, behavior, behavior_close))

total = len(cases)
print(f"Autobahn|Testsuite summary (agent: {agent}, total: {total}):")
print(f"  OK:            {counts['OK']}")
if counts["NON-STRICT"] > 0 and not non_strict_bad_close:
    print(f"  NON-STRICT:    {counts['NON-STRICT']} (all behaviorClose == OK)")
else:
    print(f"  NON-STRICT:    {counts['NON-STRICT']} ({len(non_strict_bad_close)} with behaviorClose != OK)")
print(f"  INFORMATIONAL: {counts['INFORMATIONAL']}")
print(f"  UNIMPLEMENTED: {counts['UNIMPLEMENTED']}")
print(f"  FAILED:        {counts['FAILED']}")

errors = []
if failed_cases:
    print("Failed cases:", file=sys.stderr)
    for case_id, behavior, behavior_close in failed_cases:
        print(
            f"  - {case_id}: behavior={behavior}, behaviorClose={behavior_close}",
            file=sys.stderr,
        )
    errors.append(f"FAILED={counts['FAILED']} (> 0)")

if non_strict_bad_close:
    print("NON-STRICT cases without behaviorClose == OK:", file=sys.stderr)
    for case_id, behavior, behavior_close in non_strict_bad_close:
        print(
            f"  - {case_id}: behavior={behavior}, behaviorClose={behavior_close}",
            file=sys.stderr,
        )
    errors.append(
        f"{len(non_strict_bad_close)} NON-STRICT case(s) had behaviorClose != OK"
    )

if total < MIN_CASES:
    errors.append(f"total cases={total} (< {MIN_CASES})")

if errors:
    print("FAIL: " + "; ".join(errors), file=sys.stderr)
    sys.exit(1)

print("PASS: Autobahn|Testsuite conformance check passed.")
PY
