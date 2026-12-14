// One source for both workloads: BENCH_SLEEP_MS, set by bench/run.sh, is the
// sleep10 workload (10 ms per request); empty is the plain workload.
const http = require('http')

const body = "abcdefghijklmnopqrstuvwxyz"
const sleepMs = parseInt(process.env.BENCH_SLEEP_MS || "0", 10)

http.createServer(function (req, res) {
  if (sleepMs > 0) {
    setTimeout(function () {
      res.writeHead(200)
      res.end(body)
    }, sleepMs)
  } else {
    res.writeHead(200)
    res.end(body)
  }
}).listen(process.env.PORT || 8080, '127.0.0.1')
