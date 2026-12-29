import qummy, qummy/multipart
import std/[algorithm, os, random]
import fuzz_mutate

proc corpusPaths(): seq[string] =
  let dir = currentSourcePath().parentDir / "corpus" / "multipart"
  doAssert dirExists(dir), "missing corpus directory: " & dir
  for path in walkFiles(dir / "*"):
    result.add path
  result.sort()
  doAssert result.len > 0, "empty corpus directory: " & dir

proc feedMultipart(request: Request, body: string) =
  ## One decode pass over the body, shared by replay and mutation.
  request.body = body
  try:
    discard request.decodeMultipart()
  except QummyError:
    discard # Rejecting malformed multipart is the contract.

proc replayCorpus(request: Request) =
  ## Replay every committed seed before the deterministic sweep, so an input
  ## that once found a bug runs again on every CI run.
  for path in corpusPaths():
    echo "Replaying multipart corpus seed: ", path.extractFilename
    feedMultipart(request, readFile(path))

const
  MutationSeed = 126'i64 ## Fixed, so a failing mutant reproduces on the next run.
  MutantsPerSeed = 256

proc mutateCorpus(request: Request) =
  ## Feed seeded mutants of every committed seed to the same decoder, so bodies
  ## a few edits away from a seed run on every CI run.
  var seeds: seq[string]
  for path in corpusPaths():
    seeds.add readFile(path)
  var rng = initRand(MutationSeed)
  echo "Mutating multipart corpus seeds: ", MutantsPerSeed, " per seed"
  for input in seeds:
    for _ in 0 ..< MutantsPerSeed:
      let donor = seeds[rng.rand(seeds.high)]
      feedMultipart(request, rng.mutate(input, donor))

let valid = "--123\r\nContent-Disposition: form-data; name=\"abc\";filename=\"file.txt\";\r\nContent-Type: text/plain\r\n\r\ndef\r\n--123\r\nContent-Disposition: form-data; name=\"ghi\"\r\nDummy-Header-1: 1\r\nDummy-Header-2: 2\r\nBroken-Header\r\n\r\njkl\r\n--123--"

let request = cast[Request](allocShared0(sizeof(RequestObj)))
request.headers["Content-Type"] = "multipart/form-data; boundary=123"

replayCorpus(request)
mutateCorpus(request)

for i in 0 ..< valid.len:
  request.body = valid[0 .. i]
  try:
    discard request.decodeMultipart()
  except QummyError:
    discard # Rejecting malformed multipart is the contract.

for i in 0 ..< valid.len:
  request.body = valid[i .. ^1]
  try:
    discard request.decodeMultipart()
  except QummyError:
    discard # Rejecting malformed multipart is the contract.

`=destroy`(request[])
deallocShared(request)
