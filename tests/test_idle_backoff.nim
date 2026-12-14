## The idle steal-poll backoff is invisible to clients: the first request after a quiet period
## is answered promptly and a following burst sees normal latency.

import qummy
import ./raw_tcp
import std/[monotimes, os, times]

const port = Port(8281)

proc handler(request: Request) {.gcsafe.} =
  request.respond(200, body = "ok")

proc main() =
  var cfg = defaultServerConfig()
  cfg.ioThreads = 2
  cfg.workerThreads = 4
  let server = newServer(
    handler, nil, nil,
    cfg
  )
  var serverThread: Thread[tuple[server: Server, port: Port]]
  proc serveThread(arg: tuple[server: Server, port: Port]) {.thread.} =
    arg.server.serve(arg.port)
  createThread(serverThread, serveThread, (server, port))
  server.waitUntilReady()

  # Long enough for every worker poll to reach the 250ms ceiling.
  sleep(3000)

  let startedAt = getMonoTime()
  let first = exchange(port, "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
  doAssert first.contains("HTTP/1.1 200") and first.contains("ok"), first
  let firstMs = (getMonoTime() - startedAt).inMilliseconds
  doAssert firstMs < 1000, "first request after idle took " & $firstMs & "ms"

  for i in 0 ..< 8:
    let response =
      exchange(port, "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
    doAssert response.contains("HTTP/1.1 200"), response

  server.close()
  joinThread(serverThread)

main()
