# Security Hotspot Review: `0.9.x`

> Historical: frozen 0.9.x sign-off, not maintained; see SECURITY.md for current scope.

Security review across five untrusted-input categories. A "hotspot" here is a
place where the code handles something the caller does not control; the
question for each one is not "is it safe" in the abstract but "what does this
do when the input is hostile".

Scope: the `0.9.0` feature surface and the `0.9.1` security hardenings layered
on top of `0.8.0`.

| Category | Where | Verdict |
| :--- | :--- | :---: |
| I/O and paths | `static_files.nim`, `response_io.nim` (sendfile), `listener.nim` | PASS |
| Auth / CORS / cookies | `middlewares.nim`, `cookies.nim`, `trusted_proxy.validateOrigin` | PASS |
| Untrusted headers and IPs | `http_conn.nim`, `trusted_proxy.nim`, `ip_limits.nim` | PASS |
| Resource bounds | `ratelimit.nim`, `ip_limits.nim`, `ws_conn.nim`, `server_types.nim` (`maxQueuedEventBytes`), `static_files.nim` (`EMFILE`) | PASS |
| Concurrency and locks | `ip_limits.nim`, `ratelimit.nim`, `server_types.nim` (atomic counters), `fileloggers.nim` | PASS |

## 1. I/O and paths

**Hotspot: a URL segment turned into a filesystem path.**

`staticDirHandler` uses the single-decoded `request.path` (without re-decoding
`%xx` sequences a second time, preventing double-encoded ACL bypasses and
preserving literal `%` filenames), opens the target safely, and validates
containment on the open descriptor via `readlink` on `/proc/self/fd/N` (Linux,
rejecting truncated reads) or `fcntl(F_GETPATH)` (macOS), comparing against the
canonical root. This means:

- `..` and symlinks are resolved by the kernel, not by string surgery, so
  traversal attempts and symlinks planted inside the root pointing outside are
  rejected.
- When `allowDotfiles` is `false`, dotfile segments are checked both on the
  request path and on the resolved canonical relative path, so an in-root
  symlink cannot expose hidden files such as `.env`.
- Containment is verified on the open descriptor rather than on a path string,
  closing TOCTOU directory-swap races.
- A path that cannot be validated answers 404, never a fallback file.

**Hotspot: untrusted conditional-request dates (`If-Modified-Since`, `If-Range`).**

`parseHttpDate` parses the 29-byte IMF-fixdate format directly without calling
`std/times.parse`, avoiding stdlib bounds/overflow defects on malformed inputs.
`serveOpenedFile` guards the opened file descriptor with a `defer` cleanup until
ownership transfers to `respondFileFd`, so no error path can leak an open FD.

**Hotspot: a file changing size while it is being sent.**

`respondFileFd` records the length at open and sends exactly that many bytes with
`sendfile`. A file truncated mid-transfer makes `sendfile` return fewer bytes;
that closes the connection rather than emitting a short body under a long
`Content-Length`.

**Hotspot: descriptor exhaustion as a denial of service.**

`EMFILE` on open answers 503. `EMFILE` on `accept` is counted in
`acceptFailures` and the listener keeps running.

## 2. Auth, CORS, cookies

**Hotspot: a WebSocket `Origin` check that a prefix match or duplicate header would defeat.**

`validateOrigin` requires a single `Origin` header (failing closed if duplicate
`Origin` headers are present) and compares the whole header value
case-insensitively. A prefix comparison accepts
`https://app.example.com.evil.test`; an exact comparison does not. The check is
opt-in: `upgradeToWebSocket` does not require `Origin`, because a non-browser
client sends none and the server is not the place to decide whether a CLI is
allowed.

**Hotspot: a cookie attribute that silently means "not secure".**

`SameSite=None` without `Secure` is rejected at format time, not written out and
left for the browser to ignore. `__Host-` and `__Secure-` prefixes are enforced
case-insensitively per RFC 6265bis (`Secure`, `Path=/`, no `Domain` for
`__Host-`). Values containing `;`, a comma, a control byte, non-ASCII bytes in
attribute values, or a newline are rejected so a cookie cannot break out of its
header line. Multi-line `Cookie` request headers are parsed across all `Cookie`
header entries, and `Cookie.maxAge` defaults to `-1` (session cookie) rather
than `0`.

**Hotspot: CORS answering `*` next to credentials or poisoning caches.**

`corsMiddleware` refuses to emit `Access-Control-Allow-Origin: *` when
credentials are enabled, and echoes the request origin only when it is in the
allowlist. It ensures `Vary: Origin` is emitted whenever response headers vary
on `Origin` (and handles wildcard CORS without conditional headerless cache
poisoning), so a cache cannot serve one origin's answer to another.

## 3. Untrusted headers and IPs

**Hotspot: `X-Forwarded-For`, which the client writes.**

`resolveClientIp` reads the header only when the transport peer is inside
`trustedProxies`, and walks it **right to left**: each proxy appends, so the
rightmost entry is the one nearest this server, and the walk stops at the first
entry the server does not trust. A value the client prepended is never reached.

An empty, leading-zero IPv4 (`010.0.0.1`), or otherwise unparseable entry
anywhere in the chain fails closed to the transport peer. Skipping garbage and
trusting the next value would trust something an attacker wrote, and rejecting
leading-zero IPv4 octets eliminates octal-parsing differentials across proxies.
`parseCidr` validates IPv4-mapped IPv6 CIDRs against IPv6 prefix lengths
(`96..128`), preventing misinterpretation as broad IPv4 prefixes. Only
`X-Forwarded-For` is read; `Forwarded` (RFC 7239) is not, and its absence is
documented rather than half-supported.

**Hotspot: the peer key used for a per-peer limit.**

`normalizePeerKey` truncates IPv6 to its `/64` by the address's own bits, not its
text, so `2001:0db8::1` and `2001:db8::1` are one key and one host cannot walk
its own `/64` for a fresh allowance. IPv4-mapped IPv6 collapses to the IPv4
address, so a dual-stack peer does not get two budgets.

## 4. Resource bounds

**Hotspot: an unbounded key table or hash-collision attack in a rate limiter.**

`ratelimit` keeps at most `maxKeys` buckets, evicting the least recently used.
Insert, promote, and evict are all O(1): there is no sweep on insert, so a flood
of unique keys costs one allocation and one eviction each, never a scan.
`maxKeys < 32` is rejected at construction, `burst` is capped to stay exact in
`float64`, and shard hashing is keyed with a per-instance random seed from
`std/sysrand` so an attacker cannot target a single shard for eviction or lock
contention. Token refill checks `now > lastRefill` under the shard lock so
concurrent timestamps cannot rewind `lastRefill` and mint extra tokens.

**Hotspot: per-connection memory during a burst.**

`maxConnectionsPerPeer` is sharded 64 ways with a per-instance random seed from
`std/sysrand`, so the accept path takes a lock on one shard rather than a global
lock and resists targeted shard collisions. A rejected peer is answered 503 and
closed; `countedInPeerTable` is false for that connection, so teardown cannot
double-release a slot.

**Hotspot: WebSocket send and receive queues.**

`maxQueuedEventBytes` bounds retained bytes per connection, charging both
payload length and per-event `sizeof(WebSocketUpdate)` overhead so 0-byte frame
floods cannot grow inbound queues without bound. `retainedEventBytes` is an
atomic so `metrics()` reads it without taking `websocketQueuesLock` (taking it
from a metrics scrape would block the reactor).

## 5. Concurrency and locks

**Hotspot: a lock held across a syscall.**

No lock in `0.9.x` is held across a `read`, `write`, `sendfile`, or `accept`.
`ratelimit` and `ip_limits` take a shard lock for a table update only.

**Hotspot: the file logger's two locks and shutdown lifecycle.**

`queueLock` guards the deque, `writeLock` guards the `File`. They are never taken
in the opposite order, so a queued error flush cannot deadlock against the writer
thread. `log()` checks `destroyCalled` under `queueLock` and signals the
condition variable while holding `queueLock`; `destroy()` joins the writer
thread, then acquires `writeLock` before closing and nil-ing `logger.file`,
guarding against `nil` and double-close calls. `jsonEscape` runs on the caller's
thread before the line is enqueued, so the writer thread does no work whose cost
depends on the payload beyond the `write` itself.

**Hotspot: atomics that a reader sees mid-update.**

`ServerMetrics` takes one relaxed load per field, so two fields can disagree by
one event. This is documented as weak consistency rather than fixed: a snapshot
that took a lock would stall the accept path for a scrape.

## Residual risks accepted for `0.9.x`

1. `metricsHandler` is unauthenticated. Mounting it on a public listener exposes
   the counters. The docstring says so; the server does not enforce it.
2. `X-Forwarded-For` is the only forwarding header. A deployment that only emits
   `Forwarded` gets the transport peer, which fails closed rather than open.
3. `AF_UNIX` peer identification: every connection over the socket is `"unix"`.
   Callers that want per-client limits behind a local proxy must use the rate
   limiter with their own key extractor.
4. The rate limiter's clock is monotonic per process; a `SIGSTOP` longer than a
   bucket's refill produces a full bucket, not a burst the caller could exploit
   (the bucket caps at `burst`).

Reviewed against the `0.9.x` release tree (covering `0.9.0` and `0.9.1`).
