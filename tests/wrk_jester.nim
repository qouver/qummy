import std/[asyncdispatch, os, strutils], jester, wrk_shared

settings:
  port = Port(parseInt(getEnv("PORT", "8080")))

routes:
  get "/":
    {.gcsafe.}:
      await fdSleep()
      resp responseBody
