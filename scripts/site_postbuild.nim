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

const
  NavToggleOld = "<input type=\"checkbox\" id=\"nav-toggle\" hidden>"
  NavToggleNew = "<input type=\"checkbox\" id=\"nav-toggle\" hidden autocomplete=\"off\" " &
    "onchange=\"document.getElementById('nav-burger').setAttribute('aria-expanded', this.checked); " &
    "if (this.checked) document.getElementById('theme-select').focus();\">"
  NavOpenerOld = "<label for=\"nav-toggle\" id=\"nav-burger\">&#9776;</label>"
  NavOpenerNew = "<button type=\"button\" id=\"nav-burger\" aria-label=\"Menu\" " &
    "aria-controls=\"module-panel\" aria-expanded=\"false\" " &
    "onclick=\"document.getElementById('nav-toggle').click()\">&#9776;</button>"

proc stripDecorativeEmoji(text: string): string =
  ## Removes the emoji that prefix the three theme option labels.
  result = text
  for value in ["auto", "dark", "light"]:
    let key = "<option value=\"" & value & "\">"
    let k = result.find(key)
    if k < 0 or result[k + key.len] < '\x80':
      fail "theme option " & value & " has no emoji prefix (run nim doc again first)"
    let space = result.find(' ', k + key.len)
    result = result[0 ..< k + key.len] & result[space + 1 .. ^1]

proc patchPage(path: string) =
  ## Accessibility and styling template changes applied to one generated page.
  var (text, crlf) = readText(path)
  # Fonts come from the system stack; the Google Fonts links are dropped.
  let f0 = text.find("<!-- Google fonts -->")
  let f1 = text.find("<!-- Favicon -->")
  if f0 < 0 or f1 < f0 or text[f0 ..< f1].count("fonts.googleapis.com") != 2:
    fail path & ": font links block not found (run nim doc again first)"
  text = text[0 ..< f0] & text[f1 .. ^1]
  text = stripDecorativeEmoji(text)
  let t0 = text.find("<h1 class=\"title\">")
  let t1 = text.find("</h1>", t0)
  if t0 < 0 or t1 < 0:
    fail path & ": title heading not found"
  text = text[0 ..< t0] & "<header>" & text[t0 .. t1 + 4] & "</header>" & text[t1 + 5 .. ^1]
  text = replaceExact(text, NavToggleOld, NavToggleNew, 1, "module panel checkbox")
  text = replaceExact(text, NavOpenerOld, NavOpenerNew, 1, "module panel opener")
  text = swapBlock(text, "<div class=\"three columns\">",
    "<nav class=\"three columns\" id=\"module-panel\" aria-label=\"Modules\">", "nav")
  text = replaceExact(text, "Search: <input type=\"search\" id=\"searchInput\"",
    "<label for=\"searchInput\">Search:</label> <input type=\"search\" id=\"searchInput\"", 1, "search label")
  text = replaceExact(text, "Group by:\n  <select onchange=\"groupBy(this.value)\">",
    "<label for=\"groupBy\">Group by:</label>\n  <select id=\"groupBy\" onchange=\"groupBy(this.value)\">",
    1, "group by label")
  text = swapBlock(text, "<div class=\"nine columns\" id=\"content\">",
    "<main class=\"nine columns\" id=\"content\">", "main")
  text = swapBlock(text, "<div class=\"twelve-columns footer\">",
    "<footer class=\"twelve-columns footer\">", "footer")
  let heads = text.count("<h1><a class=\"toc-backref\"")
  if heads == 0 or heads != text.count("</a></h1>"):
    fail path & ": section headings do not pair up"
  text = text.replace("<h1><a class=\"toc-backref\"", "<h2><a class=\"toc-backref\"")
  text = text.replace("</a></h1>", "</a></h2>")
  if text.count("<h1") != 1:
    fail path & ": expected one h1 (the page title)"
  writeText(path, text, crlf)

proc patchStylesheet(path: string) =
  ## Contrast, focus, layout and font changes for the generated stylesheet.
  var (css, crlf) = readText(path)
  css = replaceExact(css, ".copyToClipBoardBtn {\n  visibility: hidden;\n  position: absolute;",
    ".copyToClipBoardBtn {\n  opacity: 0;\n  pointer-events: none;\n  position: absolute;", 1, "copy button")
  css = replaceExact(css, ".copyToClipBoard:hover .copyToClipBoardBtn {\n  visibility: visible;\n}",
    ".copyToClipBoard:hover .copyToClipBoardBtn,\n.copyToClipBoardBtn:focus-visible {\n" &
    "  opacity: 1;\n  pointer-events: auto;\n}", 1, "copy button hover")
  css = replaceExact(css, "    transform: translateX(-110%);\n    transition: transform 0.25s ease;",
    "    transform: translateX(-110%);\n    visibility: hidden;\n" &
    "    transition: transform 0.25s ease, visibility 0.25s ease;", 1, "closed module panel")
  css = replaceExact(css, "  #nav-toggle:checked ~ .container .three.columns {\n    transform: translateX(0);\n  }",
    "  #nav-toggle:checked ~ .container .three.columns {\n    transform: translateX(0);\n" &
    "    visibility: visible;\n  }", 1, "open module panel")
  css = replaceExact(css, "    width: 1.6rem;\n    height: 1.6rem;", "    width: 2.75rem;\n    height: 2.75rem;", 1, "menu opener size")
  css = replaceExact(css, "    user-select: none;\n    opacity: 0.55;",
    "    padding: 0;\n    font-family: inherit;\n    user-select: none;\n    opacity: 1;", 1, "menu opener opacity")
  css = replaceExact(css, "  --keyword: #5e8f60;", "  --keyword: #527c54;", 1, "light keyword")
  css = replaceExact(css, "  --anchor-focus: #607c9f;", "  --anchor-focus: #5d789a;", 1, "light anchor focus")
  css = replaceExact(css, "--comment: #6272a4;", "--comment: #7886b1;", 2, "dark comment")
  css = replaceExact(css, "\n  --input-focus: #1fa0eb;\n",
    "\n  --input-focus: #1e9be4;\n  --field-border: #94949f;\n", 1, "light focus border")
  css = replaceExact(css, "\n  --input-focus: #8be9fd;\n",
    "\n  --input-focus: #8be9fd;\n  --field-border: #6a6b6d;\n", 1, "dark field border")
  css = replaceExact(css, "\n    --input-focus: #8be9fd;\n",
    "\n    --input-focus: #8be9fd;\n    --field-border: #6a6b6d;\n", 1, "auto dark field border")
  css = replaceExact(css, "input {\n  -moz-appearance: none;\n  background-color: var(--secondary-background);\n" &
    "  color: var(--text);\n  border: 1px solid var(--border);",
    "input {\n  -moz-appearance: none;\n  background-color: var(--secondary-background);\n" &
    "  color: var(--text);\n  border: 1px solid var(--field-border);", 1, "input border")
  css = replaceExact(css, "select {\n  -moz-appearance: none;\n  background-color: var(--secondary-background);\n" &
    "  color: var(--text);\n  border: 1px solid var(--border);",
    "select {\n  -moz-appearance: none;\n  background-color: var(--secondary-background);\n" &
    "  color: var(--text);\n  border: 1px solid var(--field-border);", 1, "select border")
  css = replaceExact(css, "  h1 {\n    page-break-before: always; }", "  .section > h2 {\n    page-break-before: always; }", 1, "print section heading")
  css = replaceExact(css, "  .nine.columns h1:first-of-type {", "  .nine.columns h2:first-of-type {", 1, "print first heading")
  css = replaceExact(css, "\nh1 {\n  font-size: 1.8em;", "\n.section > h2 {\n  font-size: 1.8em;", 1, "section heading")
  css = replaceExact(css, "  h1 {\n    font-size: 1.5em;", "  .section > h2 {\n    font-size: 1.5em;", 1, "small screen heading")
  css = replaceExact(css, "\"Lato\", \"Helvetica Neue\", \"HelveticaNeue\", Helvetica, Arial, sans-serif",
    "-apple-system, BlinkMacSystemFont, \"Segoe UI\", \"Helvetica Neue\", \"HelveticaNeue\", Helvetica, Arial, sans-serif",
    3, "sans-serif font stack")
  css = replaceExact(css, "\"Source Code Pro\", Monaco, Menlo, Consolas, \"Courier New\", monospace",
    "ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, \"Liberation Mono\", \"Courier New\", monospace",
    3, "monospace font stack")
  writeText(path, css, crlf)

proc patchScript(path: string) =
  ## Copy button name and an index lookup guard. The script is not regenerated by nim doc,
  ## so these edits are skipped when already present.
  var js = readFile(path)
  if "button.setAttribute(\"aria-label\", \"Copy code\")" notin js:
    js = replaceExact(js, "          button.classList.add(\"copyToClipBoardBtn\")\n",
      "          button.classList.add(\"copyToClipBoardBtn\")\n" &
      "          button.setAttribute(\"aria-label\", \"Copy code\")\n", 1, "copy button")
  if "document.getElementById(\"indexLink\") == null" notin js:
    js = replaceExact(js, "async function loadIndex__dochack_u928() {\n  var result_587203490 = null;\n",
      "async function loadIndex__dochack_u928() {\n  var result_587203490 = null;\n" &
      "  if (document.getElementById(\"indexLink\") == null) {\n    return result_587203490;\n  }\n",
      1, "index loader")
  writeFile(path, js)

proc validate(siteDir: string) =
  for path in walkFiles(siteDir / "*.html"):
    let text = readFile(path)
    if "theindex" in text or "indexLink" in text:
      fail path & ": index link remains"
    if "googleapis" in text:
      fail path & ": external font request remains"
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
    patchPage(siteDir / (name & ".html"))
  patchStylesheet(siteDir / "nimdoc.out.css")
  if not fileExists(siteDir / "dochack.js"):
    fail "dochack.js missing from the site directory"
  patchScript(siteDir / "dochack.js")
  validate(siteDir)
  echo "site_postbuild: ", published.len, " pages published"

when isMainModule:
  main()
