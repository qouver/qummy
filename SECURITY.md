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

We confirm the bug against `master`, write a regression test that fails before
the fix, and land the fix through a pull request that passes the full CI
matrix. The fix is published in the GitHub security advisory for this
repository, and a released version follows the process in
[CONTRIBUTING.md](CONTRIBUTING.md).

Qummy has no paid bounty program. We credit reporters in the advisory unless
asked not to.

## Supported versions

Only the latest minor release gets security fixes: at the time of writing,
`0.6.x`. An older line is told to upgrade, not patched. Upstream Mummy 0.4.8
and earlier are not maintained by us, and upstream is unmaintained.

Upgrade with:

```
nimble install "https://github.com/qouver/qummy@0.6.1"
```

## Scope

In scope: the HTTP/1.1 parser, the WebSocket handshake and frame handling, the
multipart parser, the router, `src/qummy/fileloggers.nim`, and the receive
buffer handling that production relies on.

Out of scope: findings that need a modified `src/qummy.nim`, a build without
`--threads:on`, denial of service that requires the operator to disable timeouts
and size limits we document, and anything that is only reproducible on upstream
Mummy without Qummy installed.

## For maintainers

- The repository is public. Never commit a secret, token, `.env` file or
  connection string, and never put one in a workflow. Secret scanning and push
  protection are enabled; a leak is public the moment it is pushed.
- `master` requires the full check set and rejects force-pushes. Tags under
  `0.*` are protected against deletion and force-move.
- Every action in `.github/workflows` is pinned to a commit SHA, and the
  release workflow keeps write permission on the `publish` job only.
- Do not change [LICENSE](LICENSE). It is Mummy's MIT notice under Ryan
  Oldenburg's name; our modifications are recorded in [NOTICE](NOTICE).
