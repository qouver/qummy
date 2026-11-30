import prologue, std/[os, strutils]

const body = "abcdefghijklmnopqrstuvwxyz"

proc hello*(ctx: Context) {.async.} =
  resp body

let app = newApp(settings = newSettings(port = Port(parseInt(getEnv("PORT", "8080")))))
app.gScope.settings.debug = false
app.get("/", hello)
app.run()
