# Security policy

Qummy is a network server: it parses untrusted HTTP/1.1 and WebSocket input on
every connection. Treat a parsing bug here as a security bug, not a
correctness bug.

## Reporting a vulnerability

Use GitHub's private vulnerability reporting on this repository:

<https://github.com/qouver/qummy/security/advisories/new>

That channel is enabled and is the only place a vulnerability should go. Do not
open a public issue, and do not paste a working exploit into an issue or a
pull request.

A useful report tells us:

- the Qummy version and the commit you tested, from `git rev-parse HEAD`
- how the server is built: Nim version, `--mm:arc` or `--mm:orc`, glibc or
  musl, and whether it runs in a container
- the smallest input that triggers the problem, as a script or a captured
  request rather than a description
- what happens: crash, memory unsafety under AddressSanitizer, hang, memory
  growth, or a response the client should not have received

## What we do with a report

We confirm the bug against `main`, write a regression test that fails before
the fix, and land the fix through a pull request that passes the full CI
matrix. The fix is published in the GitHub security advisory for this
repository, and a released version follows the process in
[CONTRIBUTING.md](CONTRIBUTING.md).

Qummy has no paid bounty program. We credit reporters in the advisory unless
asked not to.

## Supported versions

Only the latest minor release gets security fixes: at the time of writing,
`0.13.x`. An older line is told to upgrade, not patched. Upstream Mummy 0.4.8
and earlier are not maintained by us, and upstream is unmaintained.

Last reviewed: 2026-12-06.

Upgrade with:

```
nimble install qummy@0.13.0
```

## Scope

In scope: `src/qummy.nim` and every module under `src/qummy/*.nim`, including
the server runtime, listener, reactor, worker pool, HTTP/WebSocket connection
and response I/O (`reactor.nim`, `listener.nim`, `lifecycle.nim`,
`workers.nim`, `http_conn.nim`, `ws_conn.nim`, `response_io.nim`,
`stream_registry.nim`, `server_types.nim`, `internal.nim`, `common.nim`), protocol parsers and codecs (`http_parse.nim`, `ws_frames.nim`,
`compression.nim`, `multipart.nim`), and the routing, logging, and security/DX
modules (`routers.nim`, `fileloggers.nim`, `static_files.nim`,
`static_encoding.nim`, `trusted_proxy.nim`, `ip_limits.nim`, `ratelimit.nim`,
`middlewares.nim`, `cookies.nim`, `helpers.nim`, `health.nim`,
`metrics.nim`).

`staticDirHandler`'s path containment is one of these security boundaries, not
a convenience: it runs on the open descriptor on Linux (`/proc/self/fd`) and
macOS (`F_GETPATH`); on FreeBSD, OpenBSD and NetBSD the component-wise
`openat` walk from a pinned root descriptor is itself the containment proof,
so since 0.10.0 no canonical-path re-verification runs there. A symlink or
dotfile escape out of the configured root is a vulnerability on every
supported target, on every one of those paths.

Evidence level for the BSD claim: the containment code is compile-gated for
FreeBSD via `nim check` (the `bsd-check` workflow), but
no CI job runs on a BSD, so the walk has never executed on one. A runtime BSD
runner is an open item.

Out of scope: findings that require a modified Qummy source tree, a build
without `--threads:on`, denial of service that requires the operator to disable
timeouts and size limits we document, and anything that is only reproducible on
upstream Mummy without Qummy installed.

## Deployment boundary

Qummy is a plaintext HTTP/1.1 + WebSocket server by design: TLS terminates
at a reverse proxy in front of it. That boundary has security consequences
worth stating plainly:

- The framework never sees the external scheme, so it cannot set the
  `Secure` cookie attribute or decide HSTS for you: set `Secure` on
  session cookies explicitly, and deliver `Strict-Transport-Security`
  from the proxy or via `securityHeadersMiddleware` (browsers ignore it
  over plaintext). Redirects must build absolute URLs themselves;
  `helpers.redirect` deliberately ignores `X-Forwarded-Proto`/`-Host`.
- Client IP attribution trusts only `X-Forwarded-For`, and only from peers
  listed in `trustedProxies` (walked right to left against spoofed
  prepends). The RFC 7239 `Forwarded` header and the PROXY protocol are
  not implemented: an L4 passthrough topology has no client-IP recovery
  at all. Without `trustedProxies`, every client collapses into the
  proxy's address and the per-IP rate limit and connection cap become one
  global bucket. The config lives in
  [docs/RUNBOOK.md](docs/RUNBOOK.md#running-behind-a-reverse-proxy).
- Malformed requests the parser can identify as HTTP get a `400`; capacity
  rejections get a `503` with `Retry-After`; handler failures get a `500`;
  requests too malformed to identify (or over `maxHeadersLen`) are closed
  silently with no response. The silent half is intentional hardening (no
  oracle for probers) and is logged at Debug level only; the full table
  is in the runbook section linked above.

## For maintainers

- The repository is public. Never commit a secret, token, `.env` file or
  connection string, and never put one in a workflow. Provider-pattern secret
  scanning and push protection are enabled by GitHub; generic patterns and
  validity checks are a paid GitHub feature this organization does not have, so
  the `test` job runs gitleaks over the tree instead. A leak is public the
  moment it is pushed. `.gitleaksignore` carries fingerprints of known test
  fixtures, never a whole file.
- That gap is a setting, not a missing step, and it was re-checked on
  2026-11-30: the settings API accepts the change request with admin rights and
  the read-back stays `disabled`, so do not spend time retrying it. The
  compensating control is proven, though: on that date a planted generic token
  in a scratch copy of the tree failed `gitleaks dir . --redact --exit-code 1`,
  and the unmodified tree passed it. The command in the workflow is the same
  one.
- `main` requires the full check set and rejects force-pushes and deletion.
  Protection is checks-only: zero required reviews, and there is no
  `CODEOWNERS` file, so a change under `.github/workflows/` merges on the five
  checks alone. That is the accurate description of a one-maintainer
  repository, and it is why the workflow files are reviewed by reading the diff
  rather than by a review rule that cannot be satisfied. Tags under `0.*` are
  protected against deletion and force-move.
- Every action in `.github/workflows` is pinned to a commit SHA, and the
  release workflow keeps write permission on the `publish` job only.
- Do not change [LICENSE](LICENSE). It is Mummy's MIT notice under Ryan
  Oldenburg's name; our modifications are recorded in [NOTICE](NOTICE).
