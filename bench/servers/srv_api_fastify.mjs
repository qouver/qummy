// API-mix benchmark server (GET /, GET /json, POST /echo).
// The JSON body is a fixed literal so every server answers GET /json
// with identical bytes.
// Requires the `fastify` npm module resolvable from this directory; run_api.sh
// records a Skipped row when it is absent.
import Fastify from 'fastify'

const helloBody = "abcdefghijklmnopqrstuvwxyz"
const jsonBody = '[{"id":1,"name":"Ada Lovelace","email":"ada.lovelace@example.com","active":true,"score":1137},{"id":2,"name":"Alan Turing","email":"alan.turing@example.com","active":true,"score":1274},{"id":3,"name":"Grace Hopper","email":"grace.hopper@example.com","active":false,"score":1411},{"id":4,"name":"Edsger Dijkstra","email":"edsger.dijkstra@example.com","active":true,"score":1548},{"id":5,"name":"Margaret Hamilton","email":"margaret.hamilton@example.com","active":true,"score":1685},{"id":6,"name":"Donald Knuth","email":"donald.knuth@example.com","active":false,"score":1822},{"id":7,"name":"Frances Allen","email":"frances.allen@example.com","active":true,"score":1959},{"id":8,"name":"John Backus","email":"john.backus@example.com","active":true,"score":2096},{"id":9,"name":"Radia Perlman","email":"radia.perlman@example.com","active":false,"score":2233},{"id":10,"name":"Katherine Johnson","email":"katherine.johnson@example.com","active":true,"score":2370}]'

const app = Fastify({ logger: false })

app.get('/', async (req, reply) => {
  reply.header('Content-Type', 'text/plain')
  return helloBody
})

app.get('/json', async (req, reply) => {
  reply.header('Content-Type', 'application/json')
  return jsonBody
})

// The suite contract is a verbatim echo, like every other server: take the
// raw buffer instead of fastify's default JSON parse, which would reject
// non-JSON bodies and re-serialize (not byte-preserve) valid ones.
app.addContentTypeParser('application/json', { parseAs: 'buffer' },
  function (req, body, done) { done(null, body) })

app.post('/echo', async (req, reply) => {
  reply.header('Content-Type', 'application/json')
  return req.body
})

app.setNotFoundHandler(async (req, reply) => {
  reply.code(404)
  return ''
})

app.listen({ port: parseInt(process.env.PORT || "8090", 10), host: '127.0.0.1' })
