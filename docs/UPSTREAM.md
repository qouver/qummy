# Upstream backlog decisions

Qummy is a fork of [Mummy](https://github.com/guzba/mummy). This page records
what the fork decided about each item left open upstream, so the next
maintainer does not re-litigate them. Upstream state, per the Re-check log below:
`guzba/mummy` master HEAD is `01deb1ff69` (2026-04-30), the fork point; no
upstream branch is newer. `CHANGELOG.md` dates the last upstream commit the
same way. The pre-release checklist re-checks this before each tag.

One date slip, recorded here rather than in `NOTICE` (a historical document):
`NOTICE` dates the fork point 2026-04-29; the commit is 2026-04-30 UTC.

Decisions: `implemented` (the fork answers it in code), `declined` (decided
against, reason given), `superseded` (answered differently), `out of scope`.

| Upstream | Title | Decision | Reason |
| --- | --- | --- | --- |
| issue #150 | WebSocket compression support | declined | No `Sec-WebSocket-Extensions` handling in `src/`; per-connection compression state is complexity and attack surface the fork does not want. The only open upstream WebSocket-compression request, with zero reactions as of 2026-12-02, so this is not a measured demand. Revisit if demand appears. |
| PR #149 | Multi address binding | declined | One address per server by design (`serve` in `src/qummy.nim` takes one address); run one server per address. No upstream discussion records this as a design decision. |
| PR #146 | Implement streaming operation based on websocket design | superseded | Not taken as proposed. Incremental responses exist as chunked streaming and SSE (`startStream`, `writeChunk`, `finish`, `sendEvent`). |
| issue #139 | IPv6 Support / Multiple Addresses | implemented in part | IPv6 and dual-stack: `serve(Port(8080), "::")`, `tests/test_ipv6.nim`. Multiple addresses per server: declined, same reason as #149. |
| PR #130 | Add multi routing support. | superseded | Answered differently: `router.mount(prefix, subRouter)` composes sub-routers (0.10.0, `tests/test_router_middleware.nim`). |
| issue #128 | Is it possible to listen on unix domain socket? | implemented | `server.serveUnix` shipped in 0.9.0; `tests/test_unix_socket.nim`. |
| issue #118 | Allow for custom management of "Invalid request URI" | declined | The server closes the connection on an invalid URI by design (`parseRequestLine` in `src/qummy/http_conn.nim` sets `status = prClose`). No upstream discussion records this as a design decision. |
| issue #113 | Improve support for static files | implemented | `static_files.nim`: `respondFile` (sendfile, ETag/304, Range), `staticDirHandler` with descriptor-based containment and precompressed sidecars. |
| issue #103 | [question] Simple server like `five-server-vscode` | out of scope | A development-tool server is not a library feature; no answer planned. |

Timing note: #146 (2026-05-19), #149 (2026-07-22) and #150 (2026-08-01) were
opened after the fork point on a repository whose HEAD never moved. They are
unanswered upstream requests, not items upstream left behind at fork time.
The other six predate the fork.

## Re-check log

- **2026-12-04:** `guzba/mummy` master HEAD still `01deb1ff69` (2026-04-30),
  the fork point; no branch newer (`dev` 2022-11, `experiments*` 2022-11/12,
  `ryan` 2026-04-27, `tmp` 2025-04-06). No issue or PR created or updated
  after 2026-11-30; open set unchanged (#113, #146, #149, #150). One item the
  2026-12-03 check did not record: PR #153 "Use moveMem for overlapping
  receive buffer shifts" (2026-11-28, closed unmerged 2026-11-30) duplicates
  the fork's 0.4.9 fix; all eight guarded sites present and mutation-gated
  here. Decision: implemented (0.4.9), no action.
- **2026-12-11:** `guzba/mummy` master HEAD still `01deb1ff69` (2026-04-30),
  the fork point; no new commits since the 2026-12-04 check. No action.
- **0.14.0 release:** re-check due at tagging; record the date and the
  `guzba/mummy` HEAD here when it is run.
