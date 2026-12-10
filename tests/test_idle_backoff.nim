## The idle steal-poll backoff (workers.nim) must be invisible to clients. After several seconds of quiet the worker poll has backed off to
## its 250ms ceiling; the first request afterwards must still be answered
## promptly (the owner lane's condvar is signalled directly, and any enqueue
## bumps the epoch, which resets the poll), and a following burst must see
## normal latency.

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
