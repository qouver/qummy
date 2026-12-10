import std/[asyncdispatch, os, strutils], jester, ./bench_shared, ./bench_async

settings:
  port = Port(parseInt(getEnv("PORT", "8080")))

routes:
  get "/":
    when defined(sleep10):
      await fdSleep()
    resp responseBody
