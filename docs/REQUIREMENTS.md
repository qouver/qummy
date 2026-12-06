# Requirements registry

One canonical row per requirement ID cited anywhere in the repository: test
file headers, inline test citations, and `CHANGELOG.md`. IDs are cited in
tests and release notes; the definitions live here, so an ID resolves inside
the repository that uses it (TRC-01). Seeded 2026-12-02 from the corrected
traceability inventory.

Counts are definition-dependent. Under the plan-family whitelist
(`SEC|DX|PERF|QW|QUM`), the corrected inventory counts 37 distinct IDs
(SEC 14, PERF 10, DX 5, QW 4, QUM 4); counting every family tests cite adds
`ARCH`, `BK`, `OPS`, `STB`, `SLOW`, `FAST`, `QG`, `X`, and `REL`. This
registry lists one row per requirement actually cited, in every family.

## Rules

- **Aliases map spellings of the same requirement only.** The zero-padded
  variant (`SEC-01` for `SEC-1`) is an alias where no other row claims that
  string. A padded spelling that would collide with a different requirement
  is not an alias.
- **Known collisions, recorded and not merged.** Changelog `SEC-4`/`SEC-5`
  are trusted-proxy rules; test `AUD-SEC-04`/`AUD-SEC-05` are RFC 9112
  request-target and Host rules. Different requirements, near-identical
  strings. `PERF-7` (serveUnix) and `AUD-PERF-07` (WebSocket unmask) are
  likewise different.
- **ID-less tests are intentional.** Tests for planned work carry an ID;
  opportunistic regression tests carry none (TRC-04). Under the all-family
  count, 37 of 108 `test_*.nim` files carry an ID and 71 carry none; under the
  plan-family-only count the split is 24 and 84. Both figures are stated
  because the totals are definition-dependent. (Re-derived 2026-12-06 for
  0.13.0: `test_request_lifetime.nim`, `test_inline_stream_backpressure.nim`,
  and `test_delivery_port.nim` added since 0.12.0 cite no registry ID, so the
  ID-bearing counts remain 37 / 24; `TS-` markers such as
  test_lane_stealing's are test-suite finding labels, not registry families.)
- **Enforcement is one-directional.** `tests/requirements_lint.py` fails when
  a test header cites an ID absent from this table (aliases resolve). It
  never requires an ID on a test, and existing headers are not renamed.

## Plan families

### SEC (security requirements)

| ID | Aliases | Statement | Source | Proving test |
| --- | --- | --- | --- | --- |
| SEC-1 | SEC-01 | `trustedProxies` CIDR parsing and a fail-closed `clientIp()` that walks `X-Forwarded-For` right to left, stopping at the first untrusted entry. | 0.9.0 changelog | `tests/test_trusted_proxy.nim` |
| SEC-2 | SEC-02 | `maxConnectionsPerPeer` caps simultaneous connections per transport peer, with IPv6 `/64` grouping and IPv4-mapped collapse. | 0.9.0 changelog | `tests/test_per_peer_limit.nim` |
| SEC-3 | | Token-bucket rate limiter with an O(1) LRU bound and a `429` middleware carrying `Retry-After`. | 0.9.0 changelog | `tests/test_rate_limit.nim` |
| SEC-4 | | Trusted-proxy rule set: spoofed `X-Forwarded-For` entries prepended by a client are never honored. Distinct from `AUD-SEC-04`. | 0.9.0 changelog | `tests/test_trusted_proxy.nim` |
| SEC-5 | | Trusted-proxy rule set including the opt-in exact-match WebSocket `Origin` check (`validateOrigin`). Distinct from `AUD-SEC-05`. | 0.9.0 changelog | `tests/test_trusted_proxy.nim` |
| SEC-6 | SEC-06 | Deterministic PRNG smoke pass over every parser that takes client-controlled bytes: nothing crashes, hangs, or violates its contract. | Test header | `tests/smoke_parsers.nim` |
| AUD-SEC-03 | AUD-SEC-3 | RFC 9112 §3 request-line parsing rules. | Test header | `tests/test_rfc9112_3_request_line.nim` |
| AUD-SEC-04 | AUD-SEC-4 | RFC 9112 §3.2 request-target rules. Distinct from `SEC-4`. | Test header | `tests/test_rfc9112_3_request_line.nim` |
| AUD-SEC-05 | AUD-SEC-5 | RFC 9112 §3.2 Host validation: invalid ports and malformed IPv6 literals answer 400. Distinct from `SEC-5`. | Inline test citation | `tests/test_rfc9112_3_2_host.nim` |
| AUD-SEC-07 | AUD-SEC-7 | Multipart `Content-Disposition` parameter parsing hardening. | Inline test citation | `tests/test_multipart.nim` |
| AUD-SEC-08 | AUD-SEC-8 | RFC 6455 §7.4 close-frame rules. | Test header | `tests/test_rfc6455_7_4_close_frame.nim` |
| AUD-SEC-09 | AUD-SEC-9 | RFC 6455 §4.2.2 handshake validation: non-GET, HTTP/1.0, or a non-16-byte key answers 400, never 101 or 500. | Inline test citation | `tests/test_rfc6455_4_2_2_handshake.nim` |
| AUD-SEC-10 | AUD-SEC-10 | RFC 6455 §5.2 opcode rules. | Test header | `tests/test_rfc6455_5_2_opcodes.nim` |
| AUD-SEC-12 | AUD-SEC-12 | `Accept-Encoding` q-value negotiation per RFC 9110 §12.5.3. | Inline test citation | `tests/test_response_compression.nim` |
| AUD-SEC-13 | AUD-SEC-13 | Multipart boundary search and per-part header bounds. | Inline test citation | `tests/test_multipart.nim` |
| AUD-SEC-14 | AUD-SEC-14 | RFC 9112 §7.1.1 chunk extensions: BWS only before `;`, bare trailing whitespace rejected. | Inline test citation | `tests/test_rfc9112_7_1_chunked.nim` |

### DX (developer experience)

| ID | Aliases | Statement | Source | Proving test |
| --- | --- | --- | --- | --- |
| DX-1 | | Composable `Router` middleware. | 0.8.0 changelog | `tests/test_router_middleware.nim` |
| DX-2 | | `request.responseHeaders` merging with correct multi-value rules (`Set-Cookie` separate, `Vary` token-merged, explicit header wins). | 0.9.0 changelog | `tests/test_middlewares.nim` |
| DX-3 | | Nested route groups with prefix normalization. | 0.8.0 changelog | `tests/test_router_middleware.nim` |
| DX-4 | | Opt-in middleware suite: `corsMiddleware`, `securityHeadersMiddleware`, `requestIdMiddleware`, `recoveryMiddleware`. | 0.9.0 changelog | `tests/test_middlewares.nim` |
| DX-5 | | `qummy/cookies`: RFC 6265 parsing and formatting with `__Host-`/`__Secure-` prefix enforcement. Test proves the claim but cites no ID (TRC-02). | 0.9.0 changelog | `tests/test_cookies.nim` |
| DX-6 | | `qummy/helpers`: `respondText`/`respondHtml`/`respondJson`, `redirect`, SSE helpers. Test proves the claim but cites no ID (TRC-02). | 0.9.0 changelog | `tests/test_helpers.nim` |
| DX-7 | | `routeCount()`, prefix normalization, and RFC 9110 §15.5.6 `405 Allow` on the router surface. | Test header | `tests/test_router_middleware.nim` |

### PERF (performance)

| ID | Aliases | Statement | Source | Proving test |
| --- | --- | --- | --- | --- |
| PERF-1 | PERF-01 | Kernel-assisted `sendfile` file responses with `ETag`/`304`, `Range`/`206`/`416`, and descriptor-validated containment. | 0.9.0 changelog | `tests/test_sendfile.nim` |
| PERF-2 | PERF-02 | A file truncated mid-transfer closes the connection instead of spinning on the promised `Content-Length`. | Inline test citation | `tests/test_sendfile.nim` |
| PERF-7 | | `serveUnix` listens on an `AF_UNIX` stream socket with safe replace and ownership-checked unlink. Distinct from `AUD-PERF-07`. | 0.9.0 changelog | `tests/test_unix_socket.nim` |
| PERF-8 | PERF-08 | Portable UTF-8 fast path validating ASCII eight bytes at a time, differential-tested against the byte-wise oracle. | 0.9.0 changelog | `tests/test_utf8_fastpath.nim` |
| AUD-PERF-07 | AUD-PERF-7 | 64-bit word XOR WebSocket payload unmasking across lengths and alignments. Distinct from `PERF-7`. | Test header | `tests/test_ws_unmask.nim` |
| AUD-PERF-09 | AUD-PERF-9 | Batched task dispatch, O(1) queue swap, coalesced `SelectEvent` wakeups, and SIGPIPE-safe scatter-gather writes under stress. | Test header | `tests/test_handoff_wakeup_stress.nim` |
| AUD-PERF-10 | AUD-PERF-10 | Opt-in `inlineHandler` dispatch on the reactor thread. | Test header | `tests/test_inline_handler.nim` |
| AUD-PERF-11 | AUD-PERF-11 | Multi-reactor `ioThreads` scaling. | Test header | `tests/test_multi_reactor.nim` |

### QW (0.10.0 cross-language quick wins)

The defining plan file was gitignored and never committed (TRC-05); the
statements below are reconstructed from the 0.10.0 changelog and the proving
files, which is the mapping TRC-05 asks this registry to carry.

| ID | Aliases | Statement | Source | Proving test |
| --- | --- | --- | --- | --- |
| QW-1 | | `accessLogMiddleware` logging each request as text or JSON, query strings off by default. | Test citation, 0.10.0 changelog | `tests/test_middlewares.nim` |
| QW-2 | | Kubernetes-style probes: `healthHandler` liveness and drain-aware `readinessHandler`. | Test header, 0.10.0 changelog | `tests/test_health.nim` |
| QW-3 | | `bodyLimitMiddleware` enforcing a per-route `413` ceiling under the global `maxBodyLen`. | Test citation, 0.10.0 changelog | `tests/test_middlewares.nim` |
| QW-4 | | Precompressed `.br`/`.gz` sidecars served through the containment path with `Vary: Accept-Encoding` and per-encoding `ETag`s. | 0.10.0 changelog (reconstructed) | `tests/test_static_files.nim` |
| QW-5 | | Typed request helpers: `paramInt`, `queryInt`, `bearerToken`, `respondProblem`, `respondNoContent`. | 0.10.0 changelog (reconstructed) | `tests/test_helpers.nim` |
| QW-6 | | `router.mount` with composed middleware and opt-in `autoHead`. | Test citation, 0.10.0 changelog | `tests/test_routers.nim`, `tests/test_router_middleware.nim` |
| QW-7 | | Cross-language benchmark rows (`axum`, `fastify`) as optional comparison servers. Exact QW-7/QW-8 split reconstructed. | 0.10.0 changelog (reconstructed) | `bench/servers/` |
| QW-8 | | Cross-language benchmark rows (`axum`, `fastify`) as optional comparison servers. Exact QW-7/QW-8 split reconstructed. | 0.10.0 changelog (reconstructed) | `bench/servers/` |

### QUM (server quality)

| ID | Aliases | Statement | Source | Proving test |
| --- | --- | --- | --- | --- |
| QUM-012 | QUM-12 | IPv6 and dual-stack listeners. | Test header | `tests/test_ipv6.nim` |
| QUM-013 | QUM-13 | Chunked streaming and SSE responses. | Test header | `tests/test_streaming_response.nim` |
| QUM-023 | QUM-23 | Opt-in `inlineHandler` running handlers on the reactor thread. | Test header | `tests/test_inline_handler.nim` |
| QUM-024 | QUM-24 | Multi-reactor `ioThreads` accept distribution. | Test header | `tests/test_multi_reactor.nim` |

### REL (release gates)

| ID | Aliases | Statement | Source | Proving test |
| --- | --- | --- | --- | --- |
| REL-0 | | Line coverage of the gated `src/qummy/` modules (the twelve 0.9.0/0.10.0 modules plus the 0.11.x `workers.nim` and `reactor.nim`) stays at or above each module's floor in `tests/coverage_gate.sh` (default `--min-pct 80`; the 0.11.x modules entered with measured lower floors recorded in the script, which only ratchet up). Coverage of `src/qummy.nim` and the remaining modules is not gated. | 0.10.0 plan, gate script header | `tests/coverage_gate.sh` |

## Non-plan families

Cited by tests and the changelog but outside the plan whitelist; recorded so
every cited ID resolves.

### ARCH (architecture invariants)

| ID | Aliases | Statement | Source | Proving test |
| --- | --- | --- | --- | --- |
| ARCH-2 | | Narrow `RequestLocals` API with no seq-converter leak. | Test header | `tests/test_duplicate_respond.nim` |
| ARCH-3 | | Explicit `ResponseState` transitions per the invariants contract. | Test header | `tests/test_duplicate_respond.nim` |
| ARCH-4 | | Full `RequestObj` pool reset between requests. | Test header | `tests/test_duplicate_respond.nim` |
| ARCH-5 | | `ServerConfig` defaults, `serverConfig()` constructor, fail-closed `validate()` bounds, unambiguous `newServer()`. | Test header | `tests/test_server_config.nim` |

### BK (breaking-change contracts, 0.8.0)

| ID | Aliases | Statement | Source | Proving test |
| --- | --- | --- | --- | --- |
| BK-01 | | `ServerConfig` replaces the 18 `newServer` tuning kwargs; simple call sites are unchanged. | 0.8.0 changelog | `tests/test_server_config.nim` |
| BK-02 | | Duplicate `respond()` after a non-1xx response is a logged no-op, protecting keep-alive pipelining. | 0.8.0 changelog | `tests/test_duplicate_respond.nim` |
| BK-03 | | `Router.routes` is private (`routeCount()` instead) and default `405` responses emit `Allow`. | 0.8.0 changelog | `tests/test_router_middleware.nim` |

### OPS (operations)

| ID | Aliases | Statement | Source | Proving test |
| --- | --- | --- | --- | --- |
| OPS-1 | | Prometheus 0.0.4 metrics (`metricsHandler`, `prometheusMetrics`) and overload shedding with `Retry-After` on every 503. | 0.9.0 changelog | `tests/test_metrics.nim`, `tests/test_overload_shedding.nim` |
| OPS-2 | | Status-class counters (`2xx`..`5xx`) exposing the response mix under shedding. | 0.9.0 changelog | `tests/test_overload_shedding.nim` |
| OPS-4 | | `LogFormat.lfJson` writes one RFC 8259 object per line, sanitising invalid UTF-8 to U+FFFD. | 0.9.0 changelog | `tests/test_fileloggers.nim` |

### STB (stability audit)

| ID | Aliases | Statement | Source | Proving test |
| --- | --- | --- | --- | --- |
| AUD-STB-02 | AUD-STB-2 | A slow reader whose outgoing buffers make no progress past `writeTimeout` is closed instead of pinning its connection slot. | Test header | `tests/test_write_timeout.nim` |
| AUD-STB-03 | AUD-STB-3 | Idle timeout closes quiet keep-alive connections. | Test header | `tests/test_idle_timeout.nim` |
| AUD-STB-04 | AUD-STB-4 | `trySendHead` distinguishes progress (`srSent`), transient backpressure (`srWouldBlock`), and real socket errors (`srError`). | Test header | `tests/test_send_result.nim` |
| AUD-STB-06 | AUD-STB-6 | Destroy after partial initialization is safe. | Test header | `tests/test_partial_init_destroy.nim` |
| AUD-STB-07 | AUD-STB-7 | `websocketIdleTimeout` sweeps silent WebSockets while active peers stay open; `beginShutdownDrain` sends a `1001` Close frame first. | Test header | `tests/test_websocket_idle_and_drain.nim` |
| AUD-STB-08 | AUD-STB-8 | Atomic server lifecycle makes concurrent `close()` idempotent and TSan-clean. | Test header | `tests/test_server_lifecycle.nim` |
| AUD-STB-09 | AUD-STB-9 | `destroy(true)` returns after its worker join grace window instead of hanging on a stuck worker thread. | Test header | `tests/test_server_lifecycle.nim` |
| AUD-STB-10 | AUD-STB-10 | `waitUntilReady()` measures its timeout with monotonic wall-clock time, not `cpuTime()`. | Test header | `tests/test_wait_until_ready.nim` |

### SLOW / FAST (pipelining order)

| ID | Aliases | Statement | Source | Proving test |
| --- | --- | --- | --- | --- |
| SLOW-1 | | A slow handler's response is not overtaken by later pipelined responses. | Inline test marker | `tests/test_pipelined_ordering.nim` |
| FAST-2 | | A fast handler's response keeps wire order behind a slow predecessor on the same connection. | Inline test marker | `tests/test_pipelined_ordering.nim` |

### QG (quality gate)

| ID | Aliases | Statement | Source | Proving test |
| --- | --- | --- | --- | --- |
| QG-3 | | Canary proving `--warningAsError:UnusedImport` fails the build on an unused import. | Test docstring | `tests/test_quality_gate.py` |

### X (cross-cutting)

| ID | Aliases | Statement | Source | Proving test |
| --- | --- | --- | --- | --- |
| X-6 | | Downstream public API facade compile gate: every documented public symbol compiles through `import qummy` alone, internals never leak. | Test header | `tests/test_public_api_facade.nim` |
