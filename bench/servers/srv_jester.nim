import jester, std/[os, strutils]

const body = "abcdefghijklmnopqrstuvwxyz"

settings:
  port = Port(parseInt(getEnv("PORT", "8080")))

routes:
  get "/":
    resp body
