## Socket-free tests for detached requests. The delivery port stands in for the
## reactor: exactly one answer wins when many threads race for it, a late answer
## writes nothing (not even into a request slot the pool has since reused), and
## a detached stream writes from another thread through its handle.

import qummy/private/[common, detached, response_io, server_types],
  std/atomics

const racers = 8

var
  delivered: Atomic[int]
  wins: Atomic[int]

proc countDelivery(
  request: Request,
  encodedResponse: sink OutgoingBuffer
) {.raises: [], gcsafe.} =
  delivered.atomicInc()

proc newDetachTestRequest(path: string): Request =
  result = cast[Request](allocShared0(sizeof(RequestObj)))
  result.httpVersion = Http11
  result.httpMethod = "GET"
  result.uri = path
  result.path = path
  result.impl.deliverResponse = countDelivery

proc raceAnswer(handle: DetachedRequest) {.thread.} =
  if handle.answer(200, body = "racer"):
    wins.atomicInc()

proc streamFromThread(stream: ResponseStream) {.thread.} =
  var writer = stream
  for i in 1 .. 3:
    discard writer.writeChunk("tick " & $i)
  writer.finish()

# Many threads answer one detached request at once: exactly one answer is
# delivered, and exactly one caller sees true.
block firstAnswerWinsAcrossThreads:
  delivered.store(0)
  wins.store(0)
  let handle = newDetachTestRequest("/race").detach()
  var threads: array[racers, Thread[DetachedRequest]]
  for i in 0 ..< racers:
    createThread(threads[i], raceAnswer, handle)
  joinThreads(threads)
  doAssert wins.load() == 1, "winners: " & $wins.load()
  doAssert delivered.load() == 1, "deliveries: " & $delivered.load()

# A late answer returns false and writes nothing, even after the request slot
# has been recycled for another request.
block lateAnswerLeavesRecycledSlotAlone:
  delivered.store(0)
  let slot = newDetachTestRequest("/late")
  defer:
    `=destroy`(slot[])
    deallocShared(slot)
  let handle = slot.detach()
  doAssert handle.answer(200, body = "first")
  doAssert delivered.load() == 1
  # The pool hands the same slot to another request.
  slot.responseStatus = 0
  slot.impl.responseState = rsFresh
  slot.impl.requestGeneration = 42
  doAssert not handle.answer(500, body = "late")
  doAssert handle.answerStream(200).impl.closed
  doAssert delivered.load() == 1, "late answer delivered: " & $delivered.load()
  doAssert slot.responseStatus == 0
  doAssert slot.impl.responseState == rsFresh

# `respond` on a detached request is ignored, and a zero handle answers nothing.
block respondAfterDetachIsIgnored:
  delivered.store(0)
  let req = newDetachTestRequest("/ignored")
  defer:
    `=destroy`(req[])
    deallocShared(req)
  let handle = req.detach()
  req.respond(200, body = "direct")
  doAssert delivered.load() == 0
  var zeroHandle: DetachedRequest
  doAssert not zeroHandle.answer(200)
  doAssert handle.answer(200, body = "via handle")
  doAssert delivered.load() == 1

# A request that already responded cannot be detached.
block detachRefusedAfterRespond:
  delivered.store(0)
  let req = newDetachTestRequest("/done")
  defer:
    `=destroy`(req[])
    deallocShared(req)
  req.respond(200, body = "done")
  doAssert delivered.load() == 1
  let handle = req.detach()
  doAssert not handle.answer(200, body = "again")
  doAssert delivered.load() == 1

# A detached stream writes its chunks from another thread, and a second
# answer after the stream started is refused.
block detachedStreamWritesFromThread:
  delivered.store(0)
  let req = newDetachTestRequest("/events")
  defer:
    `=destroy`(req[])
    deallocShared(req)
  let handle = req.detach()
  let stream = handle.answerStream(200)
  doAssert not stream.impl.closed
  doAssert delivered.load() == 1, "stream head: " & $delivered.load()
  var writer: Thread[ResponseStream]
  createThread(writer, streamFromThread, stream)
  joinThread(writer)
  # Head, three chunks, and the terminating chunk.
  doAssert delivered.load() == 5, "stream deliveries: " & $delivered.load()
  doAssert not handle.answer(200, body = "after stream")
  doAssert handle.answerStream(200).impl.closed
