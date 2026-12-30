## Post-build step for the gh-pages API reference.
##
## Run it after `nim doc` has written the public module pages into the site
## directory. It publishes index.html from qummy.html, removes pages for
## modules that are not public, drops the sidebar Index link (the site builds
## no index page), and keeps cross references to unpublished modules as plain
## text. Every edit expects the text of a fresh build and stops when that text
## is missing, so run `nim doc` again before a second pass.
##
## Usage: nim r --hints:off scripts/site_postbuild.nim <site-dir> <src-dir>

import std/[os, sets, strutils]

proc fail(msg: string) {.noreturn.} =
  stderr.writeLine "site_postbuild: " & msg
  quit 1

proc readText(path: string): tuple[text: string, crlf: bool] =
  ## Reads a file with LF line endings. CRLF files are converted back on write.
  let raw = readFile(path)
  result.crlf = "\r\n" in raw
  result.text = if result.crlf: raw.replace("\r\n", "\n") else: raw

proc writeText(path, text: string, crlf: bool) =
  writeFile(path, if crlf: text.replace("\n", "\r\n") else: text)

proc replaceExact(text, old, by: string, count = 1, what = ""): string =
  ## Replaces exactly `count` occurrences; anything else means the input is not a fresh build.
  let found = text.count(old)
  if found != count:
    fail "expected " & $count & " occurrence(s) of " & what & ", found " &
      $found & " (run nim doc again first)"
  result = text.replace(old, by)

proc closeDiv(text: string, start: int): int =
  ## Index of the `</div>` that closes the `<div` opened at `start`.
  var depth = 0
  var pos = start
  while true:
    let open = text.find("<div", pos)
    let close = text.find("</div>", pos)
    if close < 0:
      fail "unbalanced div"
    if open >= 0 and open < close:
      inc depth
      pos = open + 4
    else:
      dec depth
      if depth == 0:
        return close
      pos = close + 6

proc swapBlock(text, openOld, openNew, tagNew: string): string =
  ## Replaces the opening tag and the closing `</div>` of one block with another element.
  let s = text.find(openOld)
  if s < 0 or text.find(openOld, s + 1) >= 0:
    fail "block not unique: " & openOld
  let e = closeDiv(text, s)
  result = text[0 ..< s] & openNew & text[s + openOld.len ..< e] &
    "</" & tagNew & ">" & text[e + 6 .. ^1]

proc unlinkPrivate(text: string, pages: HashSet[string]): string =
  ## Turns links to pages that are not published into plain text.
  var pos = 0
  while true:
    let s = text.find("<a ", pos)
    if s < 0:
      break
    let gt = text.find('>', s)
    let tag = text[s .. gt]
    var target = ""
    let h = tag.find("href=\"")
    if h >= 0:
      let v = tag[h + 6 .. ^1]
      let href = v[0 ..< v.find('"')]
      let page = href.split('#')[0]
      if page.endsWith(".html"):
        target = page[0 ..< page.len - 5]
    if target.len > 0 and target notin pages:
      let close = text.find("</a>", gt)
      result.add text[pos ..< s]
      result.add text[gt + 1 ..< close]
      pos = close + 4
    else:
      result.add text[pos .. gt]
      pos = gt + 1
  result.add text[pos .. ^1]

proc publicPages(srcDir: string): HashSet[string] =
  result.incl "qummy"
  for path in walkFiles(srcDir / "qummy" / "*.nim"):
    result.incl splitFile(path).name

proc publishPage(path: string, pages: HashSet[string]) =
  var (text, crlf) = readText(path)
  # The sidebar Index link points at theindex.html, which no build produces.
  let g = text.find("<div id=\"global-links\">")
  if g < 0:
    fail path & ": no global links block"
  let ge = closeDiv(text, g)
  let after = if text[ge + 6] == '\n': ge + 7 else: ge + 6
  if "indexLink" notin text[g ..< after]:
    fail path & ": global links block has no Index link"
  text = text[0 ..< g] & text[after .. ^1]
  text = unlinkPrivate(text, pages)
  writeText(path, text, crlf)

proc localRefs(text: string): seq[string] =
  for attr in ["href=\"", "src=\""]:
    var pos = 0
    while true:
      let s = text.find(attr, pos)
      if s < 0:
        break
      let v0 = s + attr.len
      let e = text.find('"', v0)
      result.add text[v0 ..< e]
      pos = e + 1

proc validate(siteDir: string) =
  for path in walkFiles(siteDir / "*.html"):
    let text = readFile(path)
    if "theindex" in text:
      fail path & ": link to theindex.html remains"
    for v in localRefs(text):
      if v.len == 0 or v[0] == '#' or v.startsWith("http") or
          v.startsWith("data:") or v.startsWith("mailto:"):
        continue
      let file = v.split({'?', '#'})[0]
      if file.len > 0 and not fileExists(siteDir / file):
        fail path & ": unresolved " & v

proc main() =
  let args = commandLineParams()
  if args.len != 2:
    fail "usage: site_postbuild <site-dir> <src-dir>"
  let siteDir = args[0]
  let srcDir = args[1]
  if not fileExists(srcDir / "qummy.nim"):
    fail "no qummy.nim under " & srcDir
  let pages = publicPages(srcDir)
  for name in pages:
    if not fileExists(siteDir / (name & ".html")):
      fail "missing page " & name & ".html (run nim doc first)"
  var stale: seq[string]
  for path in walkFiles(siteDir / "*.html"):
    let name = splitFile(path).name
    if name != "index" and name notin pages:
      stale.add path
  for path in stale:
    removeFile path
    echo "removed ", extractFilename(path)
  copyFile(siteDir / "qummy.html", siteDir / "index.html")
  var published = pages
  published.incl "index"
  for name in published:
    publishPage(siteDir / (name & ".html"), pages)
  validate(siteDir)
  echo "site_postbuild: ", published.len, " pages published"

when isMainModule:
  main()
