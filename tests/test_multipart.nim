import qummy, qummy/multipart

block:
  let request = cast[Request](allocShared0(sizeof(RequestObj)))
  doAssertRaises QummyError:
    discard request.decodeMultipart()

block:
  let request = cast[Request](allocShared0(sizeof(RequestObj)))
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
  let request = cast[Request](allocShared0(sizeof(RequestObj)))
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
      echo request.decodeMultipart()

  block:
    request.body = "--123\r\nContent-Disposition: form-data; \r\n\r\n--123--"
    doAssertRaises QummyError:
      echo request.decodeMultipart()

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
  let request = cast[Request](allocShared0(sizeof(RequestObj)))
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
