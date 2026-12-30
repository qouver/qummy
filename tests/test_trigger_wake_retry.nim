## A wake-up trigger that fails must not leave the response event armed. An
## armed flag with no event in flight suppresses every later wake-up on that
## reactor, so the next queued response would wait for a timer sweep.

import qummy {.all.}, qummy/private/[reactor {.all.}, server_types, stream_registry]
import std/[atomics, locks]

proc noop(request: Request) {.gcsafe.} =
  request.respond(200)

var cfg = defaultServerConfig()
cfg.workerThreads = 1
let server = newServer(noop, config = cfg)
let ioReactor = server.impl.reactors[0]

# Wake-ups are only sent to a reactor that is inside its select call.
ioReactor.ioInSelect.store(true, moSequentiallyConsistent)

injectTriggerFailure = true
ioReactor.enqueueResponse(OutgoingBuffer())
injectTriggerFailure = false
doAssert not ioReactor.responseEventArmed,
  "a failed wake-up left the response event armed"

# The reactor drains the queue between the two responses.
withLock ioReactor.responseQueueLock:
  ioReactor.responseQueue.setLen(0)
ioReactor.enqueueResponse(OutgoingBuffer())
doAssert ioReactor.responseEventArmed,
  "the response after a failed wake-up did not re-arm the wake-up"

ioReactor.ioInSelect.store(false, moSequentiallyConsistent)
server.close()
echo "  a failed wake-up is retried by the next response"
echo "Done"
