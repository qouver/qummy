import prologue, std/[os, strutils], wrk_shared

proc hello*(ctx: Context) {.async.} =
  {.gcsafe.}:
    await fdSleep()
    resp responseBody

let app = newApp(settings = newSettings(port = Port(parseInt(getEnv("PORT", "8080")))))
app.gScope.settings.debug = false
app.get("/", hello)
app.run()
