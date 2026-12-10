import qummy, qummy/multipart, std/strutils, ./raw_tcp

block:
  let request = newTestRequest()
  defer: freeTestRequest(request)
  doAssertRaises QummyError:
    discard request.decodeMultipart()

block:
  let request = newTestRequest()
  defer: freeTestRequest(request)
  request.body = "--123--"

  request.headers["Content-Type"] = "multipart/form-data; boundary=123"
  discard request.decodeMultipart()

  doAssertRaises QummyError:
    request.headers["Content-Type"] = "asdf; boundary=123"
    discard request.decodeMultipart()

  doAssertRaises QummyError:
    request.headers["Content-Type"] = "multipart/form-data; boundary="
    discard request.decodeMultipart()

  doAssertRaises QummyError:
    request.headers["Content-Type"] = "multipart/form-data; boundary=456"
    discard request.decodeMultipart()

  request.headers["Content-Type"] = "MULTIPART/FoRm-DaTa; boundary=123"
  discard request.decodeMultipart()

  request.headers["Content-Type"] = "multipart/form-data;boundary=123"
  discard request.decodeMultipart()

  request.headers["Content-Type"] = "multipart/form-data; boundary=\"123\""
  discard request.decodeMultipart()

  request.body = "--123--\r\n"
  discard request.decodeMultipart()

block:
  let request = newTestRequest()
  defer: freeTestRequest(request)
  request.headers["Content-Type"] = "multipart/form-data; boundary=123"

  block:
    request.body = "--123\r\nContent-Disposition: form-data; name=\"abc\"\r\n\r\n\r\n--123--"
    let entries = request.decodeMultipart()
    doAssert entries.len == 1
    doAssert entries[0].name == "abc"
    doAssert not entries[0].data.isSome
    doAssert entries[0].headers == @[("Content-Disposition", "form-data; name=\"abc\"")]

  block:
    request.body = "--123\r\nContent-Disposition: form-data; name=abc\r\n\r\n\r\n--123--"
    let entries = request.decodeMultipart()
    doAssert entries.len == 1
    doAssert entries[0].name == "abc"
    doAssert not entries[0].data.isSome

  block:
    request.body = "--123\r\nContent-Disposition: form-data; name=abc;zzz\r\n\r\n\r\n--123--"
    let entries = request.decodeMultipart()
    doAssert entries.len == 1
    doAssert entries[0].name == "abc"
    doAssert not entries[0].data.isSome

  block:
    request.body = "--123\r\nContent-Disposition: form-data; name=abc\r\n--123--"
    doAssertRaises QummyError:
      discard request.decodeMultipart()

  block:
    request.body = "--123\r\nContent-Disposition: name=\"abc\"\r\n\r\n\r\n--123--"
    doAssertRaises QummyError:
      discard request.decodeMultipart()

  block:
    request.body = "--123\r\n\r\n--123--"
    doAssertRaises QummyError:
      discard request.decodeMultipart()

  block:
    request.body = "--123\r\nContent-Disposition: form-data; name=abc\r\n\r\n--123--"
    doAssertRaises QummyError:
      discard request.decodeMultipart()

  block:
    request.body = "--123\r\nContent-Disposition: form-data; \r\n\r\n--123--"
    doAssertRaises QummyError:
      discard request.decodeMultipart()

  block:
    request.body = "--123\r\nContent-Disposition: form-data; name=\"abc\"\r\n\r\ndef\r\n--123--"
    let entries = request.decodeMultipart()
    doAssert entries.len == 1
    doAssert entries[0].name == "abc"
    doAssert not entries[0].filename.isSome
    doAssert entries[0].data.isSome
    let (start, last) = entries[0].data.get
    doAssert request.body[start .. last] == "def"

  block:
    request.body = "--123\r\nContent-Disposition: form-data; name=\"abc\";filename=\"file.txt\";\r\nContent-Type: text/plain\r\n\r\ndef\r\n--123\r\nContent-Disposition: form-data; name=\"ghi\"\r\nDummy-Header-1: 1\r\nDummy-Header-2: 2\r\nBroken-Header\r\n\r\njkl\r\n--123--"
    let entries = request.decodeMultipart()

    doAssert entries.len == 2
    doAssert entries[0].name == "abc"
    doAssert entries[0].filename == some("file.txt")
    doAssert entries[0].headers.len == 2
    doAssert entries[0].headers["Content-Type"] == "text/plain"
    doAssert entries[0].data.isSome
    block:
      let (start, last) = entries[0].data.get
      doAssert request.body[start .. last] == "def"

    doAssert entries[1].name == "ghi"
    doAssert entries[1].data.isSome
    block:
      let (start, last) = entries[1].data.get
      doAssert request.body[start .. last] == "jkl"
    doAssert entries[1].headers == @[
      ("Content-Disposition", "form-data; name=\"ghi\""),
      ("Dummy-Header-1", "1"),
      ("Dummy-Header-2", "2"),
      ("Broken-Header", "")
    ]

block: # Content-Disposition parameter parsing (AUD-SEC-07)
  let request = newTestRequest()
  defer: freeTestRequest(request)
  request.headers["Content-Type"] = "multipart/form-data; boundary=123"

  template partWith(disp: string): string =
    "--123\r\nContent-Disposition: " & disp & "\r\n\r\nval\r\n--123--"

  block: # filename before name must not hijack name
    request.body = partWith("form-data; filename=\"evil.txt\"; name=\"real_field\"")
    let entries = request.decodeMultipart()
    doAssert entries.len == 1
    doAssert entries[0].name == "real_field"
    doAssert entries[0].filename == some("evil.txt")

  block: # Quoted value containing ';' and 'name=' must stay inside that parameter
    request.body = partWith("form-data; filename=\"foo; name=bar\"; name=\"real\"")
    let entries = request.decodeMultipart()
    doAssert entries.len == 1
    doAssert entries[0].name == "real"
    doAssert entries[0].filename == some("foo; name=bar")

  block: # Quoted value containing escaped quotes around name=
    request.body = partWith("form-data; filename=\"foo; name=\\\"bar\\\"\"; name=\"real\"")
    let entries = request.decodeMultipart()
    doAssert entries.len == 1
    doAssert entries[0].name == "real"
    doAssert entries[0].filename == some("foo; name=\"bar\"")

  block: # Escaped backslash right before closing quote
    request.body = partWith("form-data; filename=\"dir\\\\\"; name=\"real\"")
    let entries = request.decodeMultipart()
    doAssert entries.len == 1
    doAssert entries[0].name == "real"
    doAssert entries[0].filename == some("dir\\")

  block: # Spoofed name= only inside quoted filename must be rejected
    request.body = partWith("form-data; filename=\"foo; name=bar\"")
    doAssertRaises QummyError:
      discard request.decodeMultipart()

  block: # Quoted name containing ';' and 'filename=' must not create a filename
    request.body = partWith("form-data; name=\"a;filename=b\"")
    let entries = request.decodeMultipart()
    doAssert entries.len == 1
    doAssert entries[0].name == "a;filename=b"
    doAssert not entries[0].filename.isSome

  block: # Custom params ending in name= / filename= must not match token boundaries
    request.body = partWith("form-data; othername=\"fake\"; myfilename=\"fake.txt\"; name=\"real\"")
    let entries = request.decodeMultipart()
    doAssert entries.len == 1
    doAssert entries[0].name == "real"
    doAssert not entries[0].filename.isSome

  block: # Custom param othername= alone must not satisfy required name
    request.body = partWith("form-data; othername=\"fake\"")
    doAssertRaises QummyError:
      discard request.decodeMultipart()

  block: # Case-insensitive disposition type and parameter names
    request.body = partWith("FORM-DATA; FILENAME=\"doc.pdf\"; NAME=\"upload\"")
    let entries = request.decodeMultipart()
    doAssert entries.len == 1
    doAssert entries[0].name == "upload"
    doAssert entries[0].filename == some("doc.pdf")

  block: # OWS around ';' and '=' with unquoted values
    request.body = partWith("form-data ;  name = unquoted_field ; filename = report.txt ")
    let entries = request.decodeMultipart()
    doAssert entries.len == 1
    doAssert entries[0].name == "unquoted_field"
    doAssert entries[0].filename == some("report.txt")

  block: # Tab OWS around ';' and '=' with quoted values
    request.body = partWith("form-data\t;\tfilename\t=\t\"a.txt\"\t;\tname\t=\t\"b\"")
    let entries = request.decodeMultipart()
    doAssert entries.len == 1
    doAssert entries[0].name == "b"
    doAssert entries[0].filename == some("a.txt")

  block: # Empty quoted filename is preserved (browsers send this for empty file inputs)
    request.body = partWith("form-data; name=\"upload\"; filename=\"\"")
    let entries = request.decodeMultipart()
    doAssert entries.len == 1
    doAssert entries[0].name == "upload"
    doAssert entries[0].filename == some("")

  block: # Empty unquoted name is rejected
    request.body = partWith("form-data; name=")
    doAssertRaises QummyError:
      discard request.decodeMultipart()

    request.body = partWith("form-data; name= ; filename=\"a.txt\"")
    doAssertRaises QummyError:
      discard request.decodeMultipart()

  block: # Missing closing quotes and trailing junk after closing quote are rejected
    for bad in [
      "form-data; name=\"unclosed",
      "form-data; name=\"abc\"; filename=\"unclosed",
      "form-data; filename=\"unclosed; name=\"real\"",
      "form-data; name=\"abc\\\"",
      "form-data; name=\"abc\"trailing",
      "form-data; name=\"abc\"; other=\"unclosed"
    ]:
      request.body = partWith(bad)
      doAssertRaises QummyError:
        discard request.decodeMultipart()

block: # Boundary search and per-part header bounds (AUD-SEC-13)
  let request = newTestRequest()
  defer: freeTestRequest(request)
  request.headers["Content-Type"] = "multipart/form-data; boundary=123"

  block: # Mid-line --boundary, leading --boundary, bare CR/LF, and NUL bytes inside binary payload
    let payload = "--123start\x00mid--123--mid\r--123\n--123end\xFF"
    request.body =
      "--123\r\n" &
      "Content-Disposition: form-data; name=\"bin\"; filename=\"blob.bin\"\r\n" &
      "\r\n" &
      payload &
      "\r\n--123\r\n" &
      "Content-Disposition: form-data; name=\"after\"\r\n" &
      "\r\n" &
      "ok\r\n" &
      "--123--"
    let entries = request.decodeMultipart()
    doAssert entries.len == 2
    doAssert entries[0].name == "bin"
    doAssert entries[0].filename == some("blob.bin")
    doAssert entries[0].data.isSome
    let (s0, e0) = entries[0].data.get
    doAssert request.body[s0 .. e0] == payload
    doAssert entries[1].name == "after"
    doAssert entries[1].data.isSome
    let (s1, e1) = entries[1].data.get
    doAssert request.body[s1 .. e1] == "ok"

  block: # Empty part bodies back-to-back and CRLF-only part body
    request.body =
      "--123\r\nContent-Disposition: form-data; name=\"e1\"\r\n\r\n\r\n" &
      "--123\r\nContent-Disposition: form-data; name=\"e2\"\r\n\r\n\r\n" &
      "--123\r\nContent-Disposition: form-data; name=\"crlf\"\r\n\r\n\r\n\r\n" &
      "--123--"
    let entries = request.decodeMultipart()
    doAssert entries.len == 3
    doAssert entries[0].name == "e1" and not entries[0].data.isSome
    doAssert entries[1].name == "e2" and not entries[1].data.isSome
    doAssert entries[2].name == "crlf" and entries[2].data.isSome
    let (s2, e2) = entries[2].data.get
    doAssert request.body[s2 .. e2] == "\r\n"

  block: # Truncated right after headers raises QummyError
    request.body = "--123\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n"
    doAssertRaises QummyError:
      discard request.decodeMultipart()

  block: # Per-part header line count cap: 64 passes (per part), 65 raises BadRequestError
    proc partWithHeaders(name: string, count: int): string =
      result = "--123\r\nContent-Disposition: form-data; name=\"" & name & "\"\r\n"
      for idx in 1 ..< count:
        result &= "X-H" & $idx & ": 1\r\n"
      result &= "\r\nval\r\n"

    request.body = partWithHeaders("a", 64) & partWithHeaders("b", 64) & "--123--"
    let entries = request.decodeMultipart()
    doAssert entries.len == 2
    doAssert entries[0].headers.len == 64
    doAssert entries[1].headers.len == 64

    request.body = partWithHeaders("too_many", 65) & "--123--"
    doAssertRaises BadRequestError:
      discard request.decodeMultipart()

  block: # Per-part header byte cap: 8192 passes (per part), 8193 raises BadRequestError
    proc partWithHeaderBytes(name: string, totalBytes: int): string =
      let first = "Content-Disposition: form-data; name=\"" & name & "\"\r\n"
      let prefix = "X-Pad: "
      let padLen = totalBytes - first.len - prefix.len - 2
      doAssert padLen >= 0
      result = "--123\r\n" & first & prefix & repeat('a', padLen) & "\r\n\r\nval\r\n"

    request.body =
      partWithHeaderBytes("a", 8 * 1024) &
      partWithHeaderBytes("b", 8 * 1024) &
      "--123--"
    let entries = request.decodeMultipart()
    doAssert entries.len == 2
    doAssert entries[0].name == "a"
    doAssert entries[1].name == "b"

    request.body = partWithHeaderBytes("over", 8 * 1024 + 1) & "--123--"
    doAssertRaises BadRequestError:
      discard request.decodeMultipart()

    # Unterminated oversized header line without CRLF also fails with BadRequestError
    request.body = "--123\r\nX-Big: " & repeat('a', 9 * 1024)
    doAssertRaises BadRequestError:
      discard request.decodeMultipart()

block: # RFC 2046/7578 Content-Type boundary parameter parsing (P1-11)
  let request = newTestRequest()
  defer: freeTestRequest(request)
  request.body = "--abc123\r\nContent-Disposition: form-data; name=\"k\"\r\n\r\nv\r\n--abc123--"

  for validCt in [
    "multipart/form-data; boundary=abc123; charset=utf-8",
    "multipart/form-data; charset=utf-8; BOUNDARY=abc123",
    "multipart/form-data ;  boundary = \"abc123\" ; charset=utf-8",
    "  multipart/form-data\t;\tfoo=\"boundary=fake\"; boundary=abc123",
    "multipart/form-data; notboundary=fake; boundary=abc123",
  ]:
    request.headers["Content-Type"] = validCt
    let entries = request.decodeMultipart()
    doAssert entries.len == 1 and entries[0].name == "k", validCt

  # Quoted boundary containing semicolon
  request.body = "--a;b\r\nContent-Disposition: form-data; name=\"k\"\r\n\r\nv\r\n--a;b--"
  request.headers["Content-Type"] = "multipart/form-data; boundary=\"a;b\"; charset=utf-8"
  doAssert request.decodeMultipart().len == 1

  # Reject empty, missing, spoofed-only, or unclosed-quote boundaries
  request.body = "--abc123--"
  for badCt in [
    "multipart/form-data; boundary=\"\"",
    "multipart/form-data; boundary=\"abc123",
    "multipart/form-data; foo=\"boundary=abc123\"",
    "multipart/form-data; notboundary=abc123",
    "multipart/form-data; boundary=   ; charset=utf-8",
  ]:
    request.headers["Content-Type"] = badCt
    doAssertRaises QummyError:
      discard request.decodeMultipart()

