#!/usr/bin/env python3
"""Qummy stability soak: one phase per stability row, plus a chaos mix.

    python3 tests/soak.py            # run all ten
    python3 tests/soak.py --strict   # same run; the mode the PR quotes

The weekly `.github/workflows/soak.yml` run is the one CI use: it is not a
required check on any pull request, and `--duration` shortens the chaos phase
there so it fits the job timeout.

Exit 0 only when all ten phases were measured and passed. A phase that fails
prints the number that failed it; a phase that could not be measured prints why
and is not a pass. `--skip` exists to iterate on one phase, and exit 0 is
impossible with any phase skipped, so a subset run can never be mistaken for a
green one. `--strict` refuses `--skip` outright.

Phases, in run order:

  1 churn        20k short connections, half completed, half aborted mid-header;
                 measures RSS and TCP fd growth (verified clean, keeps it clean)
  2 idle-deadline  250 silent and half-sent connections plus 5 idle keep-alive
                 sockets; measures how many the server is still holding after
                 --idle-wait seconds (stability row 1: no idle/read timeout)
  3 accept-cap   two runs, because the two halves of row 2 are reached at
                 different times: 200 keep-alive clients under a 48 fd limit
                 (QSOAK_ACCEPT_FD_LIMIT; multi-reactor legs raise it),
                 which measures whether an accept-failure line reached the log
                 and that the server recovers; then clients past a live
                 maxConnections of 20, which measures how many got 503 and
                 whether the rejection reached the log (stability row 2)
  4 queued-cap   5,000 concurrent /slow requests into a tight task-queue
                 bound; measures how many were answered 503 and RSS growth
                 (stability row 2)
  5 sweep-scale  thousands of idle held connections plus wrk on /fast; measures
                 whether the deadline sweep per select pass costs throughput
                 (stability row 7)
  6 sweep-burst  one burst of 10,000 connections; measures how many the server
                 accepts and how many get an answer instead of a reset, which
                 is the same defect from the accept side (stability row 7)
  7 ws-cap       5 WebSocket clients that never read; measures RSS growth and
                 whether a close frame arrives (stability row 3: unbounded send
                 queue)
  8 close-drain  a slow request in flight when close() is called at +300ms;
                 measures bytes the client received and how long the process
                 took to exit (stability row 4: close() discards responses)
  9 half-close   a complete request followed by shutdown(SHUT_WR), 20 times;
                 measures how many got a 200 (stability row 5: EOF is treated
                 as abort)
 10 chaos      24 threads mixing five request shapes (fast, big, `sendfile`
                 dropped after 8KB, slow handler, request aborted mid-header)
                for --duration seconds; measures peak RSS against
                --max-rss-mb, growth against --max-growth-mb from a
                post-warm-up baseline, and whether the open fd count returns

Every phase owns its own server process, started from tests/soak_server.nim,
so one phase cannot leave state for the next. Build output goes to a temp
directory; the repo is not written to.

Environment: measured on macOS arm64 with Nim 2.4.2. Production runs Alpine
musl, where the accept path is different code (accept4) and the allocator is
musl's. A pass here is not a pass there. Budget: the whole run is a few
minutes on this machine; the 20k churn phase dominates.

Nothing here is a required check and it must not become one: it binds local
ports, sleeps by design, and its thresholds are a regression net, not a gate.
"""
import argparse
import os
import resource
import select
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time

TESTS = os.path.dirname(os.path.abspath(__file__))
PROBE_SRC = os.path.join(TESTS, "soak_server.nim")

# Thresholds. A change here is a change to what the soak promises.
CHURN_CONNECTIONS = 20_000
CHURN_RSS_LIMIT_MB = 32  # measured clean growth is 1MB
CHURN_FD_SLACK = 4  # measured clean is 0 net fds
IDLE_CONNECTIONS = 250
IDLE_KEEPALIVE = 5
ACCEPT_CLIENTS = 200
# Calibrated for one reactor: the listener, the selector and the wakeup
# events leave ~45 connection slots under 48 fds, so 200 keep-alive clients
# reach EMFILE. Every extra reactor holds its own listener, selector and
# wakeup events, so a multi-reactor leg (QSOAK_IO > 1) must raise the limit
# proportionally or the server exhausts the rlimit before the first
# connection; the ioThreads=4 CI leg runs with 64. The phase stays
# meaningful as long as the limit leaves fewer slots than ACCEPT_CLIENTS.
ACCEPT_FD_LIMIT = int(os.environ.get("QSOAK_ACCEPT_FD_LIMIT", "48"))
# The connection cap the accept-cap phase runs with. It has to be below what the
# fd limit allows to be reached at all: at 48 fds the server accepts about 45
# connections, so a cap of 4096 would never answer 503 in this phase.
ACCEPT_MAX_CONN = 20
# The queued-requests phase. 5,000 is the number stability row 2 measured at
# 94MB. The queue bound is tight on purpose, far below the 4096 default, so one
# burst of a few thousand reaches it; the connection cap is above the burst, so
# the queue is what answers and not the cap.
QUEUE_REQUESTS = 5000
QUEUE_MAX_QUEUE = 256
QUEUE_MAX_CONN = 6000
QUEUE_READ_DEADLINE_S = 3.0
QUEUE_RSS_LIMIT_MB = 64
# The sweep-scale phase holds idle connections and measures /fast throughput.
# Stability row 7 quotes 20,000; that is not reachable from one client host,
# and measuring it proved it: the ephemeral port range here is 49152-65535, so
# ~16.4k outbound connections exist at all, and at 16,333 held the wrk run could
# not connect a single client (0 req/s, all socket errors). 10,000 is the
# fallback the row allows, and it is enough to see the defect: the unfixed sweep
# is 4x down at 10,000 on Putri's numbers and 0.56x here.
# The floor keeps a phase that held almost nothing (port exhaustion left by an
# earlier phase) from passing by accident. 6,000 is still enough to see the
# defect: the unfixed sweep runs at 66% of baseline at that count here.
SWEEP_HOLD_TARGET = 10_000  # this host runs out of ephemeral ports before 20,000
SWEEP_HOLD_FLOOR = 6_000
SWEEP_RATIO = 0.95  # held throughput must stay within 5% of the baseline
SWEEP_WRK_SECONDS = 5
SWEEP_WRK_ROUNDS = 2
# The connect burst. 10,000 is the number the defect dropped to about half at
# the accept stage (main: ~5,200 connected, the rest refused). One in ten is the
# slack for the listen backlog on a busy host; the unfixed tree is far outside
# it.
SWEEP_BURST_CONNECTIONS = 10_000
SWEEP_BURST_FLOOR = 9_000
WS_CLIENTS = 5
WS_RSS_LIMIT_MB = 128
WS_DRAIN_LIMIT = 32 * 1024 * 1024  # per client, for close-frame detection
WS_SAMPLE_INTERVAL_S = 0.2  # the queue peaked and drained inside one reading
# Reading starts this far into the window. Earlier and the queue never builds;
# later and the 10 s close deadline fires before the frame can be written, so
# the phase measures the deadline instead of the cap.
WS_DRAIN_AT_S = 3.0
WS_DRAIN_TIMEOUT_S = 12.0
# The Close frame a server sends when it stops reading to protect itself:
# opcode 0x8, length 2, code 1013 (Try Again Later) big-endian.
WS_CLOSE_1013 = b"\x88\x02\x03\xf5"
# The chaos phase. One mixed workload, meant to be run for minutes on a
# machine that is not this one: RSS may not cross the ceiling, may not grow
# past the warm-up baseline, and the open fd count has to come back. Defaults
# are the numbers the PR quotes; the flags exist so the weekly CI run can be
# shorter than a hand-run soak.
CHAOS_THREADS = 24
CHAOS_WARMUP_S = 5.0
CHAOS_FILE_MB = 4
CHAOS_MAX_RSS_MB = 256
CHAOS_MAX_GROWTH_MB = 16
CHAOS_FD_SLACK = 8
CLOSE_DRAIN_MS = 300
CLOSE_EXIT_DEADLINE_S = 11.0  # row 4 promises deadline + 1s
HALF_CLOSE_RUNS = 20

results = []  # (phase, verdict, detail), verdict in PASS / FAIL / SKIP


def record(phase, ok, detail, skipped=False):
    verdict = "SKIP" if skipped else ("PASS" if ok else "FAIL")
    results.append((phase, verdict, detail))
    print(f"  [{verdict}] {phase}: {detail}", flush=True)
    return ok


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def server_rss_mb(pid):
    out = subprocess.run(
        ["ps", "-o", "rss=", "-p", str(pid)],
        capture_output=True, text=True, check=True,
    ).stdout.strip()
    return int(out) // 1024


def server_tcp_fds(pid):
    proc = subprocess.run(
        ["lsof", "-nP", "-p", str(pid)],
        capture_output=True, text=True,
    )
    if proc.returncode not in (0, 1):
        raise subprocess.CalledProcessError(
            proc.returncode, proc.args, proc.stdout, proc.stderr,
        )
    return sum(1 for line in proc.stdout.splitlines()[1:] if "TCP" in line)


def server_open_fds(pid):
    """Total open descriptors for `pid`, including regular files (`sendfile`)."""
    proc_fd = f"/proc/{pid}/fd"
    if os.path.isdir(proc_fd):
        return len(os.listdir(proc_fd))
    out = subprocess.run(
        ["lsof", "-nP", "-p", str(pid)],
        capture_output=True, text=True, check=True,
    ).stdout
    # lsof prints one header line followed by one line per open entry.
    return max(0, len(out.splitlines()) - 1)


class Probe:
    """One server process from tests/soak_server.nim."""

    def __init__(self, binary, workdir, env=None, fd_limit=None, workers=0,
                 arm_close_ms=None, max_conn=None, max_queue=None,
                 no_timeouts=False):
        self.binary = binary
        self.workdir = workdir
        self.env = dict(os.environ)
        for name in ("QSOAK_ARM_MS", "QSOAK_WORKERS", "QSOAK_MAX_CONN",
                     "QSOAK_MAX_QUEUE", "QSOAK_FILE"):
            self.env.pop(name, None)
        if env:
            self.env.update(env)
        if workers:
            self.env["QSOAK_WORKERS"] = str(workers)
        if arm_close_ms is not None:
            self.env["QSOAK_ARM_MS"] = str(arm_close_ms)
        if max_conn is not None:
            self.env["QSOAK_MAX_CONN"] = str(max_conn)
        if max_queue is not None:
            self.env["QSOAK_MAX_QUEUE"] = str(max_queue)
        if no_timeouts:
            self.env["QSOAK_NO_TIMEOUTS"] = "1"
        self.fd_limit = fd_limit
        self.port = free_port()
        self.log_path = os.path.join(workdir, f"probe-{self.port}.log")
        self.proc = None

    def __enter__(self):
        log = open(self.log_path, "wb")
        preexec = None
        if self.fd_limit is not None:
            limit = self.fd_limit

            def preexec():  # noqa: E306 - runs in the child after fork
                resource.setrlimit(resource.RLIMIT_NOFILE, (limit, limit))

        self.proc = subprocess.Popen(
            [self.binary, str(self.port)],
            stdout=log, stderr=subprocess.STDOUT,
            env=self.env, preexec_fn=preexec,
        )
        log.close()  # the child holds the descriptor
        self._wait_ready()
        return self

    def _wait_ready(self, timeout=20.0):
        deadline = time.time() + timeout
        while time.time() < deadline:
            if self.proc.poll() is not None:
                raise RuntimeError(
                    f"probe server exited {self.proc.returncode}: "
                    + self.log_tail()
                )
            try:
                with socket.create_connection(("127.0.0.1", self.port),
                                              timeout=0.5):
                    return
            except OSError:
                time.sleep(0.05)
        raise RuntimeError(f"probe server never accepted on {self.port}")

    def log_text(self):
        try:
            with open(self.log_path, "rb") as f:
                return f.read().decode("utf-8", "replace")
        except FileNotFoundError:
            return ""

    def log_tail(self, lines=5):
        return "\n".join(self.log_text().strip().splitlines()[-lines:])

    def __exit__(self, *exc):
        if self.proc.poll() is None:
            self.proc.terminate()
        try:
            self.proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait(timeout=10)
        return False


def connect(port, timeout=5.0):
    return socket.create_connection(("127.0.0.1", port), timeout=timeout)


def read_response(sock, timeout=30.0):
    """Return (status_line, body_length) or ("", 0) on EOF."""
    sock.settimeout(timeout)
    buf = b""
    while b"\r\n\r\n" not in buf:
        try:
            chunk = sock.recv(65536)
        except socket.timeout:
            return b"", 0, buf
        if not chunk:
            return b"", 0, buf
        buf += chunk
    head, rest = buf.split(b"\r\n\r\n", 1)
    length = 0
    for line in head.split(b"\r\n")[1:]:
        if line.lower().startswith(b"content-length:"):
            length = int(line.split(b":", 1)[1].strip())
    while len(rest) < length:
        try:
            chunk = sock.recv(65536)
        except socket.timeout:
            break
        if not chunk:
            break
        rest += chunk
    return head.split(b"\r\n")[0], len(rest), rest


def is_open(sock):
    """A connection is still held by the server unless we see EOF."""
    sock.settimeout(0.2)
    try:
        data = sock.recv(1)
        return data != b""
    except socket.timeout:
        return True
    except OSError:
        return False


def ws_upgrade(port, path="/ws", timeout=5.0):
    import base64
    key = base64.b64encode(os.urandom(16)).decode()
    sock = connect(port, timeout=timeout)
    try:
        sock.sendall(
            f"GET {path} HTTP/1.1\r\nHost: soak\r\nUpgrade: websocket\r\n"
            f"Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\n"
            f"Sec-WebSocket-Version: 13\r\n\r\n".encode()
        )
        buf = b""
        while b"\r\n\r\n" not in buf:
            chunk = sock.recv(4096)
            if not chunk:
                raise RuntimeError(f"no upgrade response: {buf[:40]!r}")
            buf += chunk
        if not buf.startswith(b"HTTP/1.1 101"):
            raise RuntimeError(f"upgrade rejected: {buf[:40]!r}")
    except Exception:
        sock.close()
        raise
    return sock


def scan_for_close_frame(sock, budget):
    """Drain up to budget bytes of unmasked server frames, return True if one
    had opcode 0x8. A server frame header is 2 bytes plus 0/2/8 extended."""
    total = 0
    buf = b""
    sock.settimeout(2.0)
    while total < budget:
        try:
            chunk = sock.recv(min(65536, budget - total))
        except socket.timeout:
            break
        except OSError:
            break
        if not chunk:
            break
        total += len(chunk)
        buf += chunk
        while len(buf) >= 2:
            opcode = buf[0] & 0x0F
            length = buf[1] & 0x7F
            offset = 2
            if length == 126:
                if len(buf) < 4:
                    break
                length = int.from_bytes(buf[2:4], "big")
                offset = 4
            elif length == 127:
                if len(buf) < 10:
                    break
                length = int.from_bytes(buf[2:10], "big")
                offset = 10
            if len(buf) < offset + length:
                break
            if opcode == 0x8:
                return True
            buf = buf[offset + length:]
    return False


# --- phases ---------------------------------------------------------------


def phase_churn(probe):
    base_rss = server_rss_mb(probe.proc.pid)
    base_fds = server_tcp_fds(probe.proc.pid)
    t0 = time.time()
    for i in range(CHURN_CONNECTIONS):
        s = connect(probe.port)
        try:
            if i % 2 == 0:
                s.sendall(b"GET /fast HTTP/1.1\r\nHost: soak\r\n"
                          b"Connection: close\r\n\r\n")
                while s.recv(65536):
                    pass
            else:
                s.sendall(b"GET /big HTTP/1.1\r\nHost: soak\r\n")
        finally:
            s.close()
    time.sleep(2)
    growth = server_rss_mb(probe.proc.pid) - base_rss
    fd_growth = server_tcp_fds(probe.proc.pid) - base_fds
    dt = time.time() - t0
    ok = growth <= CHURN_RSS_LIMIT_MB and fd_growth <= CHURN_FD_SLACK
    return record(
        "churn",
        ok,
        f"{CHURN_CONNECTIONS} connections in {dt:.1f}s, "
        f"RSS +{growth}MB (limit {CHURN_RSS_LIMIT_MB}MB), "
        f"TCP fds +{fd_growth} (limit +{CHURN_FD_SLACK})",
    )


def phase_idle_deadline(probe, wait):
    silent = []
    half_sent = []
    keepalive = []
    try:
        for _ in range(IDLE_CONNECTIONS - 50):
            silent.append(connect(probe.port))
        for _ in range(50):
            s = connect(probe.port)
            s.sendall(b"GET /fast HTTP/1.1\r\nHost: soak\r\n")
            half_sent.append(s)
        for _ in range(IDLE_KEEPALIVE):
            s = connect(probe.port)
            s.sendall(b"GET /fast HTTP/1.1\r\nHost: soak\r\n\r\n")
            read_response(s, timeout=10)
            keepalive.append(s)

        time.sleep(wait)

        held = sum(1 for s in silent + half_sent if is_open(s))
        held_ka = sum(1 for s in keepalive if is_open(s))
    finally:
        for s in silent + half_sent + keepalive:
            s.close()
    ok = held == 0 and held_ka == 0
    return record(
        "idle-deadline",
        ok,
        f"{held}/{IDLE_CONNECTIONS} silent or half-sent connections and "
        f"{held_ka}/{IDLE_KEEPALIVE} idle keep-alive sockets still held after "
        f"{wait:g}s (want 0 and 0)",
    )


def _accept_cap_fd_exhaustion(binary, workdir):
    """200 clients under a 48 fd limit: accept() has to fail, out loud.

    Every client sends a keep-alive request and stays open, so the accepted
    sockets hold the descriptors until the limit is reached. That is the state
    the row is about: accept fails and there is no socket to answer, so the only
    record is the counter and one rate-limited log line.
    """
    with Probe(binary, workdir, fd_limit=ACCEPT_FD_LIMIT, workers=4) as probe:
        socks = []
        try:
            for _ in range(ACCEPT_CLIENTS):
                try:
                    s = connect(probe.port, timeout=2.0)
                except OSError:
                    continue
                socks.append(s)
                try:
                    s.sendall(b"GET /fast HTTP/1.1\r\nHost: soak\r\n\r\n")
                    read_response(s, timeout=2.0)
                except OSError:
                    pass

            time.sleep(0.5)
            log = probe.log_text().lower()
            # One log line when accept() fails, per stability row 2. A normal
            # request echo contains "GET /fast" and never these words, so both
            # halves are required before the line counts.
            accept_lines = sum(
                1 for line in log.splitlines()
                if "accept" in line
                and ("fail" in line or "error" in line or "exhaust" in line)
            )
        finally:
            for s in socks:
                s.close()

        time.sleep(1.0)
        recovered = False
        try:
            s = connect(probe.port, timeout=5.0)
            s.sendall(b"GET /fast HTTP/1.1\r\nHost: soak\r\n"
                      b"Connection: close\r\n\r\n")
            status, _, _ = read_response(s, timeout=5.0)
            recovered = status.startswith(b"HTTP/1.1 200")
            s.close()
        except OSError:
            recovered = False
    return accept_lines, recovered


def _accept_cap_connection_bound(binary, workdir):
    """Clients past maxConnections are answered 503, and no handler sees them.

    Every client stays open until the cap has been measured, so what holds a
    slot is the live cap and not a response: the first maxConnections are
    served, the rest get 503. The rejection is logged too, once per interval,
    which is the only record a client that never reads sees.
    """
    with Probe(binary, workdir, workers=4, max_conn=ACCEPT_MAX_CONN) as probe:
        socks = []
        answered_200 = answered_503 = no_answer = 0
        try:
            for _ in range(ACCEPT_CLIENTS):
                try:
                    socks.append(connect(probe.port, timeout=2.0))
                except OSError:
                    no_answer += 1
            for s in socks:
                try:
                    s.sendall(b"GET /fast HTTP/1.1\r\nHost: soak\r\n\r\n")
                except OSError:
                    no_answer += 1
                    continue
                try:
                    status, _, _ = read_response(s, timeout=5.0)
                except OSError:
                    status = b""
                if status.startswith(b"HTTP/1.1 200"):
                    answered_200 += 1
                elif status.startswith(b"HTTP/1.1 503"):
                    answered_503 += 1
                else:
                    no_answer += 1
            reject_lines = probe.log_text().count("at maxConnections ")
        finally:
            for s in socks:
                s.close()
    return answered_200, answered_503, no_answer, reject_lines


def phase_accept_cap(binary, workdir):
    try:
        accept_lines, recovered = _accept_cap_fd_exhaustion(binary, workdir)
        (answered_200, answered_503, no_answer,
         reject_lines) = _accept_cap_connection_bound(binary, workdir)
    except RuntimeError as e:
        return record("accept-cap", False, f"could not measure: {e}",
                      skipped=True)
    # Two separate runs, because the two halves of the row cannot be reached at
    # the same time: filling the descriptor table is what makes accept fail, and
    # a cap below that table is what makes 503 reachable.
    ok = (accept_lines > 0 and recovered and answered_503 > 0
          and reject_lines > 0)
    return record(
        "accept-cap",
        ok,
        f"{ACCEPT_CLIENTS} clients at {ACCEPT_FD_LIMIT} fds: {accept_lines} "
        f"accept-failure log lines, recovered after release: "
        f"{'yes' if recovered else 'no'}; at maxConnections "
        f"{ACCEPT_MAX_CONN}: {answered_200} got 200, {answered_503} got 503, "
        f"{no_answer} got no answer or EOF, {reject_lines} rejection log lines",
    )


def phase_queued_cap(binary, workdir):
    """5,000 concurrent /slow requests into a bounded task queue.

    Before row 2 the queue had no bound at all: the same burst held all 5,000
    requests and 94MB. This phase runs the queue cap tight on purpose (a few
    hundred, not the 4,096 default) so the bound is reachable in one short
    burst, and measures that the excess is answered 503 and that RSS stays
    inside a limit the unbounded queue blew through.
    """
    try:
        with Probe(binary, workdir, max_queue=QUEUE_MAX_QUEUE,
                   max_conn=QUEUE_MAX_CONN) as probe:
            base_rss = server_rss_mb(probe.proc.pid)
            socks = []
            answered_200 = answered_503 = no_answer = 0
            try:
                for _ in range(QUEUE_REQUESTS):
                    try:
                        s = connect(probe.port, timeout=5.0)
                    except OSError:
                        no_answer += 1
                        continue
                    socks.append(s)
                    try:
                        s.sendall(b"GET /slow HTTP/1.1\r\nHost: soak\r\n"
                                  b"Connection: close\r\n\r\n")
                    except OSError:
                        no_answer += 1
                peak_rss = server_rss_mb(probe.proc.pid)

                # Only the promptly answered requests are counted: the 503s and
                # the few the pool picked up before the queue filled. The rest
                # are still waiting and are closed below; they are not a pass.
                # poll, not select: 5,000 descriptors is past FD_SETSIZE.
                poller = select.poll()
                for s in socks:
                    poller.register(s, select.POLLIN)
                by_fd = {s.fileno(): s for s in socks}
                pending = len(socks)
                deadline = time.time() + QUEUE_READ_DEADLINE_S
                while pending and time.time() < deadline:
                    for fd, _ in poller.poll(50):
                        s = by_fd[fd]
                        try:
                            status, _, _ = read_response(s, timeout=0.5)
                        except OSError:
                            status = b""
                        poller.unregister(fd)
                        pending -= 1
                        if status.startswith(b"HTTP/1.1 200"):
                            answered_200 += 1
                        elif status.startswith(b"HTTP/1.1 503"):
                            answered_503 += 1
                        else:
                            no_answer += 1
                    peak_rss = max(peak_rss, server_rss_mb(probe.proc.pid))
                no_answer += pending
            finally:
                for s in socks:
                    s.close()
            growth = peak_rss - base_rss
    except RuntimeError as e:
        return record("queued-cap", False, f"could not measure: {e}",
                      skipped=True)
    # The excess has to be answered, and what stays queued has to fit in the
    # limit. An unbounded queue fails both: no 503, and 94MB of growth.
    ok = answered_503 > 0 and growth <= QUEUE_RSS_LIMIT_MB
    return record(
        "queued-cap",
        ok,
        f"{QUEUE_REQUESTS} concurrent /slow requests into a "
        f"{QUEUE_MAX_QUEUE}-deep queue: {answered_200} got 200, "
        f"{answered_503} got 503, {no_answer} unanswered inside "
        f"{QUEUE_READ_DEADLINE_S:g}s, RSS +{growth}MB "
        f"(limit {QUEUE_RSS_LIMIT_MB}MB)",
    )


def _wrk_requests_per_second(port, seconds):
    """wrk against /fast on an already-running probe; None if wrk is missing."""
    out = subprocess.run(
        ["wrk", "-t2", "-c64", "-d", f"{seconds}s",
         f"http://127.0.0.1:{port}/fast"],
        capture_output=True, text=True,
    )
    for line in out.stdout.splitlines():
        if line.strip().startswith("Requests/sec:"):
            return float(line.split(":")[1])
    return None


def _wrk_best_of(port, seconds, rounds):
    """The best of several identical wrk runs.

    The defect this phase measures is a 4x drop, so the best run cannot hide it;
    taking the best removes scheduler noise from a single 5s window, which on
    this machine moves a run by up to 6% and would make a 5% threshold flaky.
    """
    best = None
    for _ in range(rounds):
        rps = _wrk_requests_per_second(port, seconds)
        if rps is None:
            return None
        best = rps if best is None else max(best, rps)
    return best


def connect_for_hold(port):
    """A held socket that leaves no TIME_WAIT when closed.

    The hold population is closed by this script, and thousands of ordinary
    closes would sit in TIME_WAIT long enough to exhaust the ephemeral port
    range for the next phase. SO_LINGER 0 sends an RST instead, which frees the
    port at close.
    """
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER,
                 struct.pack("ii", 1, 0))
    s.settimeout(5.0)
    s.connect(("127.0.0.1", port))
    return s


def phase_sweep_scale(binary, workdir):
    """Idle held connections must not cost throughput (stability row 7).

    The initial sweep closed every silent connection on every pass of the select
    loop, so 20,000 idle sockets took a /fast wrk run from 74.9k to 10.4k req/s
    (10,000: 18.7k). This phase measures the same build twice, once with nothing
    held and once with thousands of idle sockets, and fails when the held number
    is more than 5% below the baseline. Both deadlines and the connection cap are
    disabled in the probe: the population has to survive the measurement, and
    the sweep is still the code under measurement (it walks clientSockets either
    way).
    """
    if shutil.which("wrk") is None:
        return record("sweep-scale", False, "could not measure: wrk not found",
                      skipped=True)
    try:
        # max_conn=0 disables row 2's cap, no_timeouts disables both sweeps that
        # would otherwise empty the population inside the measurement window.
        with Probe(binary, workdir, workers=0, max_conn=0,
                   no_timeouts=True) as probe:
            baseline = _wrk_best_of(
                probe.port, SWEEP_WRK_SECONDS, SWEEP_WRK_ROUNDS)
            if baseline is None:
                raise RuntimeError("wrk printed no Requests/sec line")

            soft_nofile, _ = resource.getrlimit(resource.RLIMIT_NOFILE)
            if soft_nofile == resource.RLIM_INFINITY:
                hold_target = SWEEP_HOLD_TARGET
            else:
                hold_target = min(SWEEP_HOLD_TARGET, max(0, soft_nofile - 512))
            held = []
            consecutive_failures = 0
            try:
                for _ in range(hold_target):
                    try:
                        held.append(connect_for_hold(probe.port))
                        consecutive_failures = 0
                    except OSError:
                        # Port exhaustion is the real limit here, and retrying
                        # 10,000 times against it just burns the budget: give
                        # the wrk clients their ports back.
                        consecutive_failures += 1
                        if consecutive_failures >= 20:
                            break
                time.sleep(0.5)
                held_rps = _wrk_best_of(
                    probe.port, SWEEP_WRK_SECONDS, SWEEP_WRK_ROUNDS)
                if held_rps is None:
                    raise RuntimeError("wrk printed no Requests/sec line")
            finally:
                for s in held:
                    s.close()
    except RuntimeError as e:
        return record("sweep-scale", False, f"could not measure: {e}",
                      skipped=True)

    enough = len(held) >= SWEEP_HOLD_FLOOR
    ratio = held_rps / baseline if baseline else 0.0
    ok = enough and ratio >= SWEEP_RATIO
    hold_note = (
        f"held {len(held)}" if enough else
        f"held only {len(held)} (floor {SWEEP_HOLD_FLOOR})"
    )
    return record(
        "sweep-scale",
        ok,
        f"wrk /fast {baseline:,.0f} req/s alone, {held_rps:,.0f} req/s with "
        f"{hold_note} idle connections ({ratio:.0%} of baseline, want >= "
        f"{SWEEP_RATIO:.0%})",
    )


def _burst_connect(port, count, batch=400):
    """Open `count` sockets as fast as the kernel allows, return (socks, failed).

    Non-blocking connect in batches of a few hundred, so the count reflects the
    server's accept rate and backlog rather than this script's speed. Every
    socket has SO_LINGER 0: closed at the end of the phase it sends an RST
    instead of parking thousands of ports in TIME_WAIT for the next phase.
    """
    socks, failed, pending, queue = [], 0, [], count
    deadline = time.time() + 120
    while (queue > 0 or pending) and time.time() < deadline:
        while queue > 0 and len(pending) < batch and time.time() < deadline:
            s = None
            try:
                s = socket.socket()
                s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER,
                             struct.pack("ii", 1, 0))
                s.setblocking(False)
                err = s.connect_ex(("127.0.0.1", port))
            except OSError:
                if s is not None:
                    s.close()
                failed += 1
                queue -= 1
                continue
            if err not in (0, 36, 115):  # EINPROGRESS on macOS and Linux
                s.close()
                failed += 1
            else:
                pending.append(s)
            queue -= 1
        if not pending:
            continue
        poller = select.poll()
        for s in pending:
            poller.register(s, select.POLLOUT)
        for fd, _ in poller.poll(200):
            s = next((x for x in pending if x.fileno() == fd), None)
            if s is None:
                continue
            pending.remove(s)
            if s.getsockopt(socket.SOL_SOCKET, socket.SO_ERROR) == 0:
                socks.append(s)
            else:
                failed += 1
                s.close()
    if queue > 0 or pending:
        failed += queue + len(pending)
        for s in pending:
            s.close()
    return socks, failed


def phase_sweep_burst(binary, workdir):
    """A 10,000-connection burst: accepted and answered, not refused.

    At the unfixed tree the sweep per select pass starved the accept loop, so a
    10,000 burst got about 5,200 connections and the rest were refused at
    connect (or reset right after). This is the same cost as sweep-scale seen
    from the accept side. Every connection sends one /fast request and has to
    get 200 back.
    """
    try:
        with Probe(binary, workdir, max_conn=0, no_timeouts=True) as probe:
            socks, refused = _burst_connect(
                probe.port, SWEEP_BURST_CONNECTIONS)
            request = (b"GET /fast HTTP/1.1\r\nHost: soak\r\n"
                       b"Connection: close\r\n\r\n")
            for s in socks:
                s.setblocking(True)
                s.settimeout(10.0)
                try:
                    s.sendall(request)
                except OSError:
                    pass
            ok = reset = other = 0
            poller = select.poll()
            by_fd = {}
            for s in socks:
                try:
                    poller.register(s, select.POLLIN)
                    by_fd[s.fileno()] = s
                except OSError:
                    pass
            done = set()
            deadline = time.time() + 30
            while len(done) < len(by_fd) and time.time() < deadline:
                for fd, _ in poller.poll(200):
                    if fd in done:
                        continue
                    s = by_fd[fd]
                    try:
                        data = s.recv(65536)
                    except OSError:
                        reset += 1
                        done.add(fd)
                        continue
                    if not data:
                        reset += 1
                    elif data.startswith(b"HTTP/1.1 200"):
                        ok += 1
                    else:
                        other += 1
                    done.add(fd)
            no_answer = len(by_fd) - len(done)
            for s in socks:
                s.close()
    except RuntimeError as e:
        return record("sweep-burst", False, f"could not measure: {e}",
                      skipped=True)

    ok_burst = (ok >= SWEEP_BURST_FLOOR and reset == 0 and other == 0
                and no_answer == 0)
    return record(
        "sweep-burst",
        ok_burst,
        f"{SWEEP_BURST_CONNECTIONS} connections: {ok} got 200, {reset} reset "
        f"or EOF, {other} other, {no_answer} no answer, {refused} refused at "
        f"connect (want >= {SWEEP_BURST_FLOOR} answered and 0 reset)",
    )


def phase_ws_cap(probe, wait):
    base_rss = server_rss_mb(probe.proc.pid)
    clients = []
    threads = []
    seen_close = []
    detail = []
    try:
        for _ in range(WS_CLIENTS):
            clients.append(ws_upgrade(probe.port))
        seen_close = [False] * len(clients)
        detail = [""] * len(clients)

        def drain(sock, index):
            """Read this peer until it closes or stops sending, and report
            whether the Close frame with code 1013 (Try Again Later) arrived.

            The frame is matched by its four bytes on the wire instead of by
            walking frame headers: a peer that is cut at the close deadline
            ends in the middle of a data frame, and a header walk then cannot
            reach the Close frame behind it even though it arrived.
            """
            buf = b""
            total = 0
            # Long enough to cover the server's 10 s close deadline. A peer the
            # server cuts at the deadline ends with EOF, and that is a pass as
            # long as the Close frame was in the capture.
            sock.settimeout(WS_DRAIN_TIMEOUT_S)
            while total < WS_DRAIN_LIMIT:
                try:
                    chunk = sock.recv(min(65536, WS_DRAIN_LIMIT - total))
                except (socket.timeout, OSError) as e:
                    detail[index] = f"{type(e).__name__} at {total}"
                    break
                if not chunk:
                    detail[index] = f"EOF at {total}"
                    break
                total += len(chunk)
                buf += chunk
                if WS_CLOSE_1013 in buf:
                    seen_close[index] = True
                    detail[index] = f"close at {total}"
                    return
            else:
                detail[index] = f"budget at {total}"
            if WS_CLOSE_1013 in buf:
                seen_close[index] = True
                detail[index] = f"close at {total}"

        # One reading after the sleep missed the queue entirely: the bytes are
        # written out and the heap released within a second or two, so the
        # window end only shows a few MB even when the peak was hundreds. The
        # whole window is sampled and the peak is what the threshold judges.
        peak = end = base_rss
        started = time.time()
        drained = False
        while time.time() - started < wait:
            time.sleep(WS_SAMPLE_INTERVAL_S)
            rss = server_rss_mb(probe.proc.pid)
            peak = max(peak, rss)
            end = rss
            if not drained and time.time() - started >= WS_DRAIN_AT_S:
                drained = True
                for index, sock in enumerate(clients):
                    thread = threading.Thread(
                        target=drain, args=(sock, index), daemon=True
                    )
                    thread.start()
                    threads.append(thread)
        if not drained:
            for index, sock in enumerate(clients):
                thread = threading.Thread(
                    target=drain, args=(sock, index), daemon=True
                )
                thread.start()
                threads.append(thread)
        for thread in threads:
            thread.join(timeout=WS_DRAIN_TIMEOUT_S + 5)
        peak_growth = peak - base_rss
        end_growth = end - base_rss
        close_frames = sum(1 for seen in seen_close if seen)
    finally:
        for s in clients:
            s.close()
    ok = peak_growth < WS_RSS_LIMIT_MB and close_frames == WS_CLIENTS
    return record(
        "ws-cap",
        ok,
        f"RSS peak +{peak_growth}MB, end +{end_growth}MB for {WS_CLIENTS} "
        f"non-reading clients (limit {WS_RSS_LIMIT_MB}MB), {close_frames}/"
        f"{WS_CLIENTS} got a close frame (" + ", ".join(detail) + ")",
    )


def phase_close_drain(binary, workdir):
    try:
        with Probe(binary, workdir, arm_close_ms=CLOSE_DRAIN_MS) as probe:
            s = connect(probe.port, timeout=5.0)
            # The clock starts at the request that arms close(): /slow runs,
            # the watcher closes 300ms later, the handler answers at 1s.
            t0 = time.time()
            s.sendall(b"GET /slow HTTP/1.1\r\nHost: soak\r\n"
                      b"Connection: close\r\n\r\n")
            status, body_len, partial = read_response(s, timeout=15.0)
            s.close()
            exit_at = None
            while time.time() - t0 < CLOSE_EXIT_DEADLINE_S + 5:
                if probe.proc.poll() is not None:
                    exit_at = time.time() - t0
                    break
                time.sleep(0.02)
    except RuntimeError as e:
        return record("close-drain", False, f"could not measure: {e}",
                      skipped=True)
    got_200 = status.startswith(b"HTTP/1.1 200") and body_len == len(b"slow")
    within = exit_at is not None and exit_at <= CLOSE_EXIT_DEADLINE_S
    ok = got_200 and within
    exit_note = f"exited at +{exit_at:.1f}s" if exit_at else "did not exit"
    return record(
        "close-drain",
        ok,
        f"client got {len(partial)} bytes, status "
        f"{status.decode('latin-1') or 'none'}, {exit_note} after close() at "
        f"+{CLOSE_DRAIN_MS}ms (want 200 'slow' and exit <= "
        f"{CLOSE_EXIT_DEADLINE_S:g}s)",
    )


def phase_half_close(probe):
    ok_runs = 0
    for _ in range(HALF_CLOSE_RUNS):
        try:
            s = connect(probe.port, timeout=5.0)
            s.sendall(b"GET /fast HTTP/1.1\r\nHost: soak\r\n"
                      b"Connection: close\r\n\r\n")
            s.shutdown(socket.SHUT_WR)
            status, _, _ = read_response(s, timeout=5.0)
            if status.startswith(b"HTTP/1.1 200"):
                ok_runs += 1
            s.close()
        except OSError:
            pass
    return record(
        "half-close",
        ok_runs == HALF_CLOSE_RUNS,
        f"{ok_runs}/{HALF_CLOSE_RUNS} complete requests followed by "
        f"shutdown(SHUT_WR) got 200 (want {HALF_CLOSE_RUNS})",
    )



def _chaos_worker(port, stop, counters, idx):
    """One of five shapes, cycled by thread index, until `stop` is set.

    The mix is the point: a fast body, a large in-memory body, a `sendfile`
    the client stops reading, a slow handler, and a request aborted mid-header.
    Each of those leaves the server in a different state, and the phase fails
    if any combination of them grows RSS or leaks a descriptor.
    """
    i = idx
    while not stop.is_set():
        shape = i % 5
        i += 1
        try:
            if shape == 0:
                s = connect(port, timeout=5.0)
                s.sendall(b"GET /fast HTTP/1.1\r\nHost: soak\r\n"
                          b"Connection: close\r\n\r\n")
                while s.recv(65536):
                    pass
                s.close()
                counters["ok"] += 1
            elif shape == 1:
                s = connect(port, timeout=5.0)
                s.sendall(b"GET /big HTTP/1.1\r\nHost: soak\r\n"
                          b"Connection: close\r\n\r\n")
                while s.recv(65536):
                    pass
                s.close()
                counters["ok"] += 1
            elif shape == 2:
                # A `sendfile` response read 8KB and dropped: the server has to
                # notice the closed socket and release the file, every time.
                s = connect(port, timeout=5.0)
                s.sendall(b"GET /file HTTP/1.1\r\nHost: soak\r\n"
                          b"Connection: close\r\n\r\n")
                try:
                    s.recv(8192)
                except OSError:
                    pass
                s.close()
                counters["slowread"] += 1
            elif shape == 3:
                s = connect(port, timeout=5.0)
                s.sendall(b"GET /slow HTTP/1.1\r\nHost: soak\r\n"
                          b"Connection: close\r\n\r\n")
                read_response(s, timeout=10.0)
                s.close()
                counters["ok"] += 1
            else:
                s = connect(port, timeout=5.0)
                s.sendall(b"GET /fast HTTP/1.1\r\nHost: soak\r\n")
                s.close()
                counters["aborted"] += 1
        except OSError:
            counters["error"] += 1
        if i % 17 == 0:
            try:
                sock = ws_upgrade(port)
                sock.close()
            except (OSError, RuntimeError):
                counters["error"] += 1


def phase_chaos(args):
    """Mixed workload for `--duration` seconds under RSS, growth, and fd bounds.

    The growth bound is measured from a baseline taken after `CHAOS_WARMUP_S`,
    not from process start: a first pass through every request shape allocates
    buffers the server keeps, and counting that as a leak would fail a healthy
    server. The fd check is at the end and after a settle, because a descriptor
    is freed by the reactor, not by the client's close.
    """
    def run():
        with Probe(args.binary, args.workdir, env={"QSOAK_FILE": args.file}) as probe:
            # Baseline before any load: the fd question is "did the server give
            # every descriptor back", including regular files from `sendfile`,
            # which only a quiet baseline of total open FDs can answer.
            idle_fds = server_open_fds(probe.proc.pid)
            stop = threading.Event()
            counters = {"ok": 0, "aborted": 0, "slowread": 0, "error": 0}
            threads = [threading.Thread(target=_chaos_worker,
                                        args=(probe.port, stop, counters, i),
                                        daemon=True)
                       for i in range(CHAOS_THREADS)]
            for t in threads:
                t.start()
            peak = 0
            warm_done = time.time() + CHAOS_WARMUP_S
            warm_baseline = None
            deadline = time.time() + args.duration
            while time.time() < deadline:
                rss = server_rss_mb(probe.proc.pid)
                peak = max(peak, rss)
                if warm_baseline is None and time.time() >= warm_done:
                    warm_baseline = rss
                time.sleep(0.25)
            stop.set()
            for t in threads:
                t.join(timeout=5.0)
            time.sleep(2.0)
            final_rss = server_rss_mb(probe.proc.pid)
            final_fds = server_open_fds(probe.proc.pid)
            peak = max(peak, final_rss)
            if warm_baseline is None:
                warm_baseline = final_rss
            growth = peak - warm_baseline
            fd_growth = final_fds - idle_fds
            ok = (peak <= args.max_rss_mb and growth <= args.max_growth_mb
                  and fd_growth <= CHAOS_FD_SLACK)
            return record(
                "chaos",
                ok,
                f"{args.duration:g}s mixed load: peak RSS {peak}MB "
                f"(limit {args.max_rss_mb}MB), growth after warm-up {growth}MB "
                f"(limit {args.max_growth_mb}MB), open fds +{fd_growth} "
                f"(limit +{CHAOS_FD_SLACK}); "
                f"{counters['ok']} ok, {counters['slowread']} sendfile "
                f"dropped, {counters['aborted']} aborted, "
                f"{counters['error']} errors",
            )

    return run

# --- driver ---------------------------------------------------------------


def build_probe(workdir):
    binary = os.path.join(workdir, "soak_server")
    # Own nimcache: two soak runs at once must not race on the shared default
    # cache, which Nim keys by project name alone.
    nimcache = os.path.join(workdir, "nimcache")
    cmd = ["nim", "c", "-d:release", "--hints:off", "--warnings:off",
           f"--nimcache:{nimcache}", f"-o:{binary}", PROBE_SRC]
    started = time.time()
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        sys.stderr.write(proc.stdout + proc.stderr)
        raise SystemExit("soak: probe server failed to build")
    print(f"built tests/soak_server.nim in {time.time() - started:.1f}s "
          f"({binary})", flush=True)
    return binary


def main():
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("--strict", action="store_true",
                   help="a phase that could not be measured is a failure")
    p.add_argument("--idle-wait", type=float, default=15.0,
                   help="seconds the idle phase holds its connections before "
                        "checking (default 15; the landed deadline must be "
                        "under this)")
    p.add_argument("--ws-wait", type=float, default=15.0,
                   help="seconds the ws phase holds its non-reading clients "
                        "(default 15)")
    p.add_argument("--duration", type=float, default=60.0,
                   help="seconds the chaos phase holds its mixed load "
                        "(default 60; CI runs it shorter)")
    p.add_argument("--max-rss-mb", type=int, default=CHAOS_MAX_RSS_MB,
                   help=f"chaos peak RSS ceiling in MB "
                        f"(default {CHAOS_MAX_RSS_MB})")
    p.add_argument("--max-growth-mb", type=int, default=CHAOS_MAX_GROWTH_MB,
                   help=f"chaos RSS growth after warm-up in MB "
                        f"(default {CHAOS_MAX_GROWTH_MB})")
    p.add_argument("--skip", action="append", default=[], metavar="PHASE",
                   help="skip a phase by name (repeatable); a skipped phase "
                        "fails --strict")
    args = p.parse_args()
    if args.strict and args.skip:
        # --strict is the mode the PR quotes. It refuses to run a subset: a
        # phase left out is exactly the one that would have caught the
        # regression, so it is an error before the first measurement, not a
        # line in the report.
        p.error("--strict does not take --skip; run every phase")

    started = time.time()
    workdir = tempfile.mkdtemp(prefix="qummy-soak-")
    binary = build_probe(workdir)
    args.binary = binary
    args.workdir = workdir
    # The 4MB file the chaos phase's `sendfile` shape reads and drops. Written
    # once: rewriting it per iteration would measure the disk, not the server.
    args.file = os.path.join(workdir, "chaos.bin")
    with open(args.file, "wb") as f:
        f.write(os.urandom(1024) * (CHAOS_FILE_MB * 1024))

    def in_probe(fn, **kwargs):
        def run():
            with Probe(binary, workdir, **kwargs) as probe:
                return fn(probe)
        return run

    phases = [
        ("churn", in_probe(phase_churn)),
        ("idle-deadline",
         in_probe(lambda probe: phase_idle_deadline(probe, args.idle_wait))),
        ("accept-cap", lambda: phase_accept_cap(binary, workdir)),
        ("queued-cap", lambda: phase_queued_cap(binary, workdir)),
        ("sweep-scale", lambda: phase_sweep_scale(binary, workdir)),
        ("sweep-burst", lambda: phase_sweep_burst(binary, workdir)),
        ("ws-cap",
         in_probe(lambda probe: phase_ws_cap(probe, args.ws_wait))),
        ("close-drain", lambda: phase_close_drain(binary, workdir)),
        ("half-close", in_probe(phase_half_close)),
        ("chaos", phase_chaos(args)),
    ]
    for name, run in phases:
        print(f"phase {name}", flush=True)
        if name in args.skip:
            record(name, False, "skipped by --skip", skipped=True)
            continue
        try:
            run()
        except Exception as e:  # a phase that blows up is not a pass
            record(name, False, f"could not measure: {type(e).__name__}: {e}",
                   skipped=True)

    elapsed = time.time() - started
    failed = [name for name, verdict, _ in results if verdict == "FAIL"]
    skipped = [name for name, verdict, _ in results if verdict == "SKIP"]
    print(f"\nran {len(results)} phases in {elapsed:.1f}s", flush=True)
    if skipped:
        # Exit 0 needs every phase measured and passing. A skipped phase is not a
        # pass: --strict changes only the wording, so no run can look green by
        # dropping the phase that would have caught the regression.
        print(f"not measured: {', '.join(skipped)}", flush=True)
    if failed or skipped:
        print("RESULT:", "FAIL " + ", ".join(failed + skipped), flush=True)
        return 1
    print("RESULT: PASS", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
