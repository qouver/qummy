import qummy, qummy/multipart
import std/[algorithm, os]

proc replayCorpus(request: Request) =
  ## Replay every committed seed before the deterministic sweep, so an input
  ## that once found a bug runs again on every CI run.
  let dir = currentSourcePath().parentDir / "corpus" / "multipart"
  doAssert dirExists(dir), "missing corpus directory: " & dir
  var paths: seq[string]
  for path in walkFiles(dir / "*"):
    paths.add path
  paths.sort()
  doAssert paths.len > 0, "empty corpus directory: " & dir
  for path in paths:
    echo "Replaying multipart corpus seed: ", path.extractFilename
    request.body = readFile(path)
    try:
      discard request.decodeMultipart()
    except QummyError:
      discard # Rejecting malformed multipart is the contract.

let valid = "--123\r\nContent-Disposition: form-data; name=\"abc\";filename=\"file.txt\";\r\nContent-Type: text/plain\r\n\r\ndef\r\n--123\r\nContent-Disposition: form-data; name=\"ghi\"\r\nDummy-Header-1: 1\r\nDummy-Header-2: 2\r\nBroken-Header\r\n\r\njkl\r\n--123--"

let request = cast[Request](allocShared0(sizeof(RequestObj)))
request.headers["Content-Type"] = "multipart/form-data; boundary=123"

replayCorpus(request)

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
