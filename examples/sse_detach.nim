## Server-sent events through `detach`. The handler detaches each /events
## request and starts its stream at once, so the worker returns to the pool
## while the stream stays open. One broadcaster thread sends a tick to every
## open stream each second and finishes the streams whose clients have gone.
##
## Run: nim r examples/sse_detach.nim
## Then: curl -N http://localhost:8080/events

import std/[locks, os, strformat]
import qummy, qummy/helpers

var
  sseLock: Lock
  sseStreams: seq[ResponseStream] # Guarded by sseLock; each stream has one writer.

proc broadcast() {.thread.} =
  var tick = 0
  while true:
    sleep(1000)
    inc tick
    {.cast(gcsafe).}:
      withLock sseLock:
        var open: seq[ResponseStream]
        for stream in sseStreams.mitems:
          if stream.sendEvent(&"tick {tick}"):
            open.add(move stream)
          else:
            stream.finish()
        sseStreams = move open

proc handler(request: Request) {.gcsafe.} =
  case request.path
  of "/events":
    var headers: HttpHeaders
    headers["Content-Type"] = "text/event-stream"
    headers["Cache-Control"] = "no-cache"
    headers["X-Accel-Buffering"] = "no"
    # The detached request outlives this handler; broadcast() writes its stream.
    let stream = request.detach().answerStream(200, headers)
    {.cast(gcsafe).}:
      withLock sseLock:
        sseStreams.add(stream)
  else:
    request.respond(404, body = "use /events")

proc main() =
  initLock(sseLock)
  var thread: Thread[void]
  createThread(thread, broadcast)
  let server = newServer(handler)
  server.serve(Port(8080))

main()
