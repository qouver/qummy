## API-mix benchmark server (GET /, GET /json, POST /echo) on httpbeast.
## The JSON body is a fixed literal so every server answers GET /json
## with identical bytes. One process; httpbeast runs one event loop per CPU
## thread, each on its own SO_REUSEPORT socket (threads, not prefork).

import httpbeast, std/[asyncdispatch, options, os, strutils]

const
  helloBody = "abcdefghijklmnopqrstuvwxyz"
  jsonBody = """[{"id":1,"name":"Ada Lovelace","email":"ada.lovelace@example.com","active":true,"score":1137},{"id":2,"name":"Alan Turing","email":"alan.turing@example.com","active":true,"score":1274},{"id":3,"name":"Grace Hopper","email":"grace.hopper@example.com","active":false,"score":1411},{"id":4,"name":"Edsger Dijkstra","email":"edsger.dijkstra@example.com","active":true,"score":1548},{"id":5,"name":"Margaret Hamilton","email":"margaret.hamilton@example.com","active":true,"score":1685},{"id":6,"name":"Donald Knuth","email":"donald.knuth@example.com","active":false,"score":1822},{"id":7,"name":"Frances Allen","email":"frances.allen@example.com","active":true,"score":1959},{"id":8,"name":"John Backus","email":"john.backus@example.com","active":true,"score":2096},{"id":9,"name":"Radia Perlman","email":"radia.perlman@example.com","active":false,"score":2233},{"id":10,"name":"Katherine Johnson","email":"katherine.johnson@example.com","active":true,"score":2370}]"""
  textHeaders = "Content-Type: text/plain"
  jsonHeaders = "Content-Type: application/json"

proc onRequest(req: Request): Future[void] =
  let meth = req.httpMethod
  case req.path.get("")
  of "/":
    if meth == some(HttpGet): req.send(Http200, helloBody, textHeaders)
    else: req.send(Http405)
  of "/json":
    if meth == some(HttpGet): req.send(Http200, jsonBody, jsonHeaders)
    else: req.send(Http405)
  of "/echo":
    if meth == some(HttpPost): req.send(Http200, req.body.get(""), jsonHeaders)
    else: req.send(Http405)
  else:
    req.send(Http404)

run(onRequest, initSettings(port = Port(parseInt(getEnv("PORT", "8090"))),
  bindAddr = "127.0.0.1"))
