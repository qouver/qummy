import prologue, std/[os, strutils], ./bench_shared, ./bench_async

proc hello*(ctx: Context) {.async.} =
  when defined(sleep10):
    await fdSleep()
  resp responseBody

let app = newApp(settings = newSettings(port = Port(parseInt(getEnv("PORT", "8080")))))
app.gScope.settings.debug = false
app.get("/", hello)
app.run()
