// API-mix workload server: the same three endpoints as srv_api_qummy.nim and
// srv_api_go.go, byte for byte. The JSON body is a fixed literal so every
// server answers GET /json with identical bytes.
const http = require('http')

const helloBody = "abcdefghijklmnopqrstuvwxyz"
const jsonBody = '[{"id":1,"name":"Ada Lovelace","email":"ada.lovelace@example.com","active":true,"score":1137},{"id":2,"name":"Alan Turing","email":"alan.turing@example.com","active":true,"score":1274},{"id":3,"name":"Grace Hopper","email":"grace.hopper@example.com","active":false,"score":1411},{"id":4,"name":"Edsger Dijkstra","email":"edsger.dijkstra@example.com","active":true,"score":1548},{"id":5,"name":"Margaret Hamilton","email":"margaret.hamilton@example.com","active":true,"score":1685},{"id":6,"name":"Donald Knuth","email":"donald.knuth@example.com","active":false,"score":1822},{"id":7,"name":"Frances Allen","email":"frances.allen@example.com","active":true,"score":1959},{"id":8,"name":"John Backus","email":"john.backus@example.com","active":true,"score":2096},{"id":9,"name":"Radia Perlman","email":"radia.perlman@example.com","active":false,"score":2233},{"id":10,"name":"Katherine Johnson","email":"katherine.johnson@example.com","active":true,"score":2370}]'

http.createServer(function (req, res) {
  const path = req.url.split('?')[0]
  if (path === '/' && req.method === 'GET') {
    res.writeHead(200, { 'Content-Type': 'text/plain' })
    res.end(helloBody)
  } else if (path === '/json' && req.method === 'GET') {
    res.writeHead(200, { 'Content-Type': 'application/json' })
    res.end(jsonBody)
  } else if (path === '/echo' && req.method === 'POST') {
    const chunks = []
    req.on('data', function (chunk) { chunks.push(chunk) })
    req.on('end', function () {
      res.writeHead(200, { 'Content-Type': 'application/json' })
      res.end(Buffer.concat(chunks))
    })
  } else if (path === '/' || path === '/json' || path === '/echo') {
    res.writeHead(405)
    res.end()
  } else {
    res.writeHead(404)
    res.end()
  }
}).listen(process.env.PORT || 8090, '127.0.0.1')
