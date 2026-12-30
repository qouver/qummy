## A failed response wake-up is retried, so the reactor is woken and the flag
## stays armed until the reactor drains the event. When every attempt fails the
## flag is cleared, so the next response wakes the reactor again instead of
## finding it armed with no event in flight.

import qummy {.all.}, qummy/private/[server_types, stream_registry]
import std/[atomics, locks, selectors]

proc noop(request: Request) {.gcsafe.} =
  request.respond(200)

var cfg = defaultServerConfig()
cfg.workerThreads = 1
let server = newServer(noop, config = cfg)
let ioReactor = server.impl.reactors[0]

proc wakeFired(): bool =
  ## True when the response event is readable on the reactor's selector.
  for key in ioReactor.selector.select(0):
    if User in key.events: return true

# Wake-ups are only sent to a reactor that is inside its select call.
ioReactor.ioInSelect.store(true, moSequentiallyConsistent)

# One failed attempt: the retry wakes the reactor, so the flag stays armed.
injectTriggerFailures = 1
ioReactor.enqueueResponse(OutgoingBuffer())
injectTriggerFailures = 0
doAssert ioReactor.responseEventArmed,
  "the retry did not leave the response event armed after a failed attempt"
doAssert wakeFired(),
  "the response event was not delivered after a failed attempt"

# The reactor drains the event and the queue between the two cases.
withLock ioReactor.responseQueueLock:
  ioReactor.responseQueue.setLen(0)
  ioReactor.responseEventArmed = false

# Every attempt fails: the flag is cleared rather than left armed.
injectTriggerFailures = 100
ioReactor.enqueueResponse(OutgoingBuffer())
injectTriggerFailures = 0
doAssert not ioReactor.responseEventArmed,
  "every wake-up failed but the response event stayed armed"

# The next response wakes the reactor again.
withLock ioReactor.responseQueueLock:
  ioReactor.responseQueue.setLen(0)
ioReactor.enqueueResponse(OutgoingBuffer())
doAssert ioReactor.responseEventArmed and wakeFired(),
  "the response after every failed attempt did not wake the reactor"

ioReactor.ioInSelect.store(false, moSequentiallyConsistent)
server.close()
echo "  a failed response wake-up is retried, and a fully failed one is re-armed"
echo "Done"
