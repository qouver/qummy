## `request.rawPath` returns the target path undecoded, with `%2F` and dot
## segments intact, while `request.path` stays decoded. No server needed.

import qummy, ./raw_tcp

proc rawPathOf(uri: string): string =
  let request = newTestRequest()
  defer: freeTestRequest(request)
  request.uri = uri
  request.rawPath

doAssert rawPathOf("/a%2F..%2Fb?x=1#f") == "/a%2F..%2Fb"
doAssert rawPathOf("/files/../etc/passwd") == "/files/../etc/passwd"
doAssert rawPathOf("http://h.example:8080/a%2Fb?q") == "/a%2Fb"
doAssert rawPathOf("http://h.example") == ""
doAssert rawPathOf("*") == "*"
doAssert rawPathOf("/") == "/"
echo "Done"
