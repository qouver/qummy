import qummy, qummy/routers, qummy/helpers, qummy/multipart, std/strutils

## This example shows how to handle a multipart/form-data POST body.

## Example curls to test multipart POST requests:
## curl -v -F key1="abc" -F key2="def" http://localhost:8080/multipart
## curl -v -F upload=@<FILE_PATH> http://localhost:8080/multipart

proc multipartHandler(request: Request) =
  var multipartEntries: seq[MultipartEntry]
  try:
    multipartEntries = request.decodeMultipart()
  except BadRequestError:
    # A malformed multipart body is the client's error. Uncaught, it already
    # maps to a plain 400; catch it only to customize the answer.
    request.respond(400, body = "Malformed multipart body")
    return
  # Describe each part in the response. Field names are client input, so they
  # are returned to the client rather than printed from a worker thread.
  var lines: seq[string]
  for entry in multipartEntries:
    if entry.data.isSome:
      let (start, last) = entry.data.get
      # request.body[start .. last] copies the bytes; toOpenArray avoids the copy.
      lines.add entry.name & ": " & $(last - start + 1) & " bytes"
    else:
      lines.add entry.name & ": no data"

  request.respondText(200, lines.join("\n"))

var router: Router
router.post("/multipart", multipartHandler)

let server = newServer(router)
echo "Serving on http://localhost:8080"
server.serve(Port(8080))
