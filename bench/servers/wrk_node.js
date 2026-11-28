const http = require('http')
const body = "abcdefghijklmnopqrstuvwxyz"

http.createServer(function (req, res) {
  res.writeHead(200)
  res.end(body)
}).listen(process.env.PORT || 8080)
