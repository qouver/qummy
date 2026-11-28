import prologue, std/[os, strutils]

const body = "abcdefghijklmnopqrstuvwxyz"

proc hello*(ctx: Context) {.async.} =
  resp body

let app = newApp()
app.gScope.settings.debug = false
app.get("/", hello)
app.run()
