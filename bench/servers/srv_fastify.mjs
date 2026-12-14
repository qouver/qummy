// One source for both workloads: BENCH_SLEEP_MS, set by bench/run.sh, is the
// sleep10 workload (10 ms per request); empty is the plain workload.
// Requires the `fastify` npm module resolvable from this directory; run.sh
// records a Skipped row when it is absent.
import Fastify from 'fastify'

const body = "abcdefghijklmnopqrstuvwxyz"
const sleepMs = parseInt(process.env.BENCH_SLEEP_MS || "0", 10)

const app = Fastify({ logger: false })

if (sleepMs > 0) {
  app.get('/', async () => {
    await new Promise(function (resolve) { setTimeout(resolve, sleepMs) })
    return body
  })
} else {
  app.get('/', (req, reply) => { reply.send(body) })
}

app.listen({ port: parseInt(process.env.PORT || "8080", 10), host: '127.0.0.1' })
