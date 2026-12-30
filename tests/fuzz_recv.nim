when not defined(qummyNoWorkers):
  {.error: "Requires -d:qummyNoWorkers".}

include qummy
import qummy/private/[http_parse, http_conn, ws_conn]
import std/[algorithm, deques, os, random, tables]
import fuzz_mutate
from std/strutils import toLowerAscii
from std/times import getTime, toUnix

let seed = getTime().toUnix
randomize(seed)
echo "fuzz_recv seed: ", seed

const iterations = 1000

proc inlineConfig(): ServerConfig =
  ## Passes validate() without worker threads. Requests run inline, so no
  ## lane queue is left to read.
  result = defaultServerConfig()
  result.workerThreads = 0
  result.inlineHandler = true

proc newLaneServer(
  handler: RequestHandler,
  websocketHandler: WebSocketHandler = nil
): Server =
  ## Zero workers with requests queued on the lane, so the fuzzer drives the
  ## queue by hand. validate() rejects this shape by design, so the harness
  ## builds the server directly. Single-threaded here, so no lane lock is needed.
  var config = defaultServerConfig()
  config.workerThreads = 0
  allocServer(handler, websocketHandler, nil, config)

proc popLaneTask(server: Server): WorkerTask =
  server.impl.lanes[0].queue.popFirst()

proc afterRecvHttp(
  server: Server,
  clientSocket: SocketHandle,
  dataEntry: DataEntry
): bool {.raises: [].} =
  ## Drives reactor 0, the reactor this harness runs against.
  let reactor = server.impl.reactors[0]
  var pendingTasks: seq[PendingRequest]
  result = reactor.afterRecvHttp(clientSocket, dataEntry, pendingTasks)
  reactor.flushPendingTasks(pendingTasks)

proc afterRecvWebSocket(
  server: Server,
  clientSocket: SocketHandle,
  dataEntry: DataEntry
): bool {.raises: [IOSelectorsException].} =
  ## Drives reactor 0, the reactor this harness runs against.
  server.impl.reactors[0].afterRecvWebSocket(clientSocket, dataEntry)

proc replayHandler(request: Request) =
  discard

proc corpusPaths(): seq[string] =
  let dir = currentSourcePath().parentDir / "corpus" / "recv"
  doAssert dirExists(dir), "missing corpus directory: " & dir
  for path in walkFiles(dir / "*"):
    result.add path
  result.sort()
  doAssert result.len > 0, "empty corpus directory: " & dir

proc feedRecv(input: string) =
  ## One receive pass through the HTTP entry point, shared by replay and mutation.
  let dataEntry = DataEntry(kind: ClientSocketEntry)
  dataEntry.recvBuf = input
  dataEntry.bytesReceived = input.len
  let server = newServer(replayHandler, config = inlineConfig())
  discard server.afterRecvHttp(1.SocketHandle, dataEntry)
  server.close()

proc replayCorpus() =
  ## Replay every committed seed before the random loops, so an input that
  ## once found a bug runs again on every CI run.
  for path in corpusPaths():
    echo "Replaying recv corpus seed: ", path.extractFilename
    feedRecv(readFile(path))

const
  MutationSeed = 126'i64 ## Fixed, so a failing mutant reproduces on the next run.
  MutantsPerSeed = 256

proc mutateCorpus() =
  ## Feed seeded mutants of every committed seed to the same entry point, so
  ## inputs a few edits away from a seed run on every CI run.
  var seeds: seq[string]
  for path in corpusPaths():
    seeds.add readFile(path)
  var rng = initRand(MutationSeed)
  echo "Mutating recv corpus seeds: ", MutantsPerSeed, " per seed"
  for input in seeds:
    for _ in 0 ..< MutantsPerSeed:
      let donor = seeds[rng.rand(seeds.high)]
      feedRecv(rng.mutate(input, donor))

proc randomWhitespace(): string =
  let len = rand(0 ..< 10)
  for i in 0 ..< len:
    result &= ' '

proc randomAsciiString(): string =
  let len = rand(0 ..< 20)
  for i in 0 ..< len:
    result &= rand(33 .. 126).char

replayCorpus()
mutateCorpus()

block:
  echo "Fuzzing headerContainsToken"

  proc randomToken(): string =
    let len = rand(0 ..< 10)
    for i in 0 ..< len:
      var c: char
      while true:
        c = rand(33 .. 126).char
        if c != ','.char:
          break
      result &= c.char

  for i in 0 ..< iterations:
    var tokens: seq[seq[string]]
    tokens.setLen(10)

    var headers: HttpHeaders
    for i in 0 ..< 10:
      let numTokens = rand(0 ..< 10)
      if numTokens > 0:
        var v: string
        for j in 0 ..< numTokens:
          let token = randomToken()
          tokens[i].add(token)
          if j > 0:
            v &= randomWhitespace() & ','
          v &= randomWhitespace() & token
        headers[$i] = v
      else:
        let v = randomToken()
        tokens[i].add(v)
        headers[$i] = v

    for i in 0 ..< tokens.len:
      for j in 0 ..< tokens[i].len:
        if tokens[i][j].len > 0 and
          not headers.headerContainsToken($i, toLowerAscii(tokens[i][j])):
          echo "header: ", headers[$i]
          echo "token: ", tokens[i][j]
          doAssert false

block:
  echo "Fuzzing afterRecvHttp"

  proc randomHeader(): string =
    let len = rand(0 ..< 10)
    for i in 0 ..< len:
      var c: char
      while true:
        c = rand(33 .. 126).char
        if c != ':':
          break
      result &= c.char

  proc handler(request: Request) =
    discard

  block:
    echo "Headers"

    for i in 0 ..< iterations:
      let dataEntry = DataEntry(kind: ClientSocketEntry)

      var
        httpMethod = randomAsciiString()
        uri = randomAsciiString()
      dataEntry.recvBuf.add(httpMethod)
      dataEntry.recvBuf.add(' ')
      dataEntry.recvBuf.add(uri)
      dataEntry.recvBuf.add(' ')
      var isHttp11: bool
      case rand(0 .. 2):
      of 0:
        dataEntry.recvBuf.add(http10)
      of 1:
        dataEntry.recvBuf.add(http11)
        isHttp11 = true
      else:
        dataEntry.recvBuf.add(randomAsciiString())
      dataEntry.recvBuf.add("\r\n")

      var headers: seq[string]
      if isHttp11:
        # RFC 9112 3.2: an HTTP/1.1 request carries exactly one Host
        headers.add("Host")
      for i in 0 ..< rand(1 ..< 10):
        headers.add(randomHeader())
      let numHeaders = headers.len
      for header in headers:
        dataEntry.recvBuf.add(header)
        dataEntry.recvBuf.add(":")
        dataEntry.recvBuf.add(randomWhitespace())
        dataEntry.recvBuf.add(randomAsciiString())
        dataEntry.recvBuf.add(randomWhitespace())
        dataEntry.recvBuf.add("\r\n")
      dataEntry.recvBuf.add("\r\n")

      dataEntry.bytesReceived = dataEntry.recvBuf.len

      let
        server = newLaneServer(handler)
        clientSocket = 1.SocketHandle
        closingConnection = server.afterRecvHttp(
          clientSocket,
          dataEntry
        )
      if not closingConnection and not dataEntry.httpRejected:
        let request = server.popLaneTask().request
        doAssert request.httpMethod == httpMethod
        doAssert request.uri == uri
        doAssert request.headers.len == numHeaders
        for i in 0 ..< numHeaders:
          doAssert headers[i] in request.headers
      server.close()

  block:
    echo "Transfer-Encoding: chunked"

    for i in 0 ..< iterations:
      let dataEntry = DataEntry(kind: ClientSocketEntry)

      dataEntry.recvBuf.add("GET / HTTP/1.1\r\n")
      dataEntry.recvBuf.add("Host: localhost\r\n")
      dataEntry.recvBuf.add("Transfer-Encoding: chunked\r\n")
      dataEntry.recvBuf.add("\r\n")

      var body: string
      for i in 0 ..< rand(1 ..< 1000):
        body &= randomAsciiString()

      var
        pos: int
        encoded: string
      while true:
        let chunkLen = min(rand(1 ..< 4096), body.len - pos)
        encoded &= toHexWithoutLeadingZeroes(chunkLen)
        encoded &= "\r\n"
        encoded &= body[pos ..< pos + chunkLen]
        encoded &= "\r\n"
        pos += chunkLen
        if chunkLen == 0:
          break

      dataEntry.recvBuf.add(encoded)

      dataEntry.recvBuf.setLen(dataEntry.recvBuf.len + rand(0 ..< 10))

      dataEntry.bytesReceived = dataEntry.recvBuf.len

      let
        server = newLaneServer(handler)
        clientSocket = 1.SocketHandle
        closingConnection = server.afterRecvHttp(
          clientSocket,
          dataEntry
        )
      doAssert not closingConnection
      let request = server.popLaneTask().request
      doAssert request.headers.headerContainsToken(
        "Transfer-Encoding", "chunked"
      )
      doAssert request.body == body
      server.close()

  block:
    echo "Content-Length"

    for i in 0 ..< iterations:
      let dataEntry = DataEntry(kind: ClientSocketEntry)

      var body: string
      for i in 0 ..< rand(1 ..< 1000):
        body &= randomAsciiString()

      dataEntry.recvBuf.add("GET / HTTP/1.1\r\n")
      dataEntry.recvBuf.add("Host: localhost\r\n")
      dataEntry.recvBuf.add("Content-Length: " & $body.len & "\r\n")
      dataEntry.recvBuf.add("\r\n")
      dataEntry.recvBuf.add(body)

      dataEntry.recvBuf.setLen(dataEntry.recvBuf.len + rand(0 ..< 10))

      dataEntry.bytesReceived = dataEntry.recvBuf.len

      block:
        # Not truncated
        let
          server = newLaneServer(handler)
          clientSocket = 1.SocketHandle
          closingConnection = server.afterRecvHttp(
            clientSocket,
            dataEntry
          )
        if not closingConnection:
          let request = server.popLaneTask().request
          doAssert request.headers.headerContainsToken(
            "Content-Length", $body.len
          )
          doAssert request.body == body
          dec dataEntry.requestCounter
        server.close()

      block:
        # Truncated
        if dataEntry.recvBuf.len > 0:
          dataEntry.recvBuf.setLen(rand(0 ..< dataEntry.recvBuf.len))

        dataEntry.bytesReceived = dataEntry.recvBuf.len

        let
          server = newServer(handler, config = inlineConfig())
          clientSocket = 1.SocketHandle
        discard server.afterRecvHttp(
          clientSocket,
          dataEntry
        )
        server.close()

block:
  echo "Fuzzing afterRecvWebSocket"

  proc handler(request: Request) =
    discard

  proc websocketHandler(
    websocket: WebSocket,
    event: WebSocketEvent,
    message: Message
  ) =
    discard

  block:
    echo "Frame header"

    var frameHeader = encodeFrameHeader(0x1, 0)
    frameHeader[1] = (frameHeader[1].uint8 or 0b10000000).char # Set masking bit

    for i in 0 ..< 1000:
      let dataEntry = DataEntry(kind: ClientSocketEntry)

      let
        v0 = rand(0 ..< frameHeader.len)
        v1 = rand(0 ..< 8)
      var frame = frameHeader
      frame[v0] = (frame[v0].uint8 xor (1.uint8 shl v1)).char
      frame.add("    ") # Empty mask

      dataEntry.recvBuf.add(frame)

      dataEntry.recvBuf.setLen(dataEntry.recvBuf.len + rand(0 ..< 10))

      dataEntry.bytesReceived = dataEntry.recvBuf.len

      let
        server = newLaneServer(handler, websocketHandler)
        clientSocket = 1.SocketHandle
        websocket = initWebSocket(WebSocketInternalObj(server: server, clientSocket: clientSocket))

      server.impl.websocketQueues[websocket] = initDeque[WebSocketUpdate]()
      server.impl.websocketClaimed[websocket] = false

      let closingConnection = server.afterRecvWebSocket(
          clientSocket,
          dataEntry
        )
      if not closingConnection:
        if server.impl.lanes[0].queue.len > 0:
          let websocket = server.popLaneTask().websocket
          doAssert websocket.impl.server == server
          doAssert websocket.impl.clientSocket == clientSocket
      server.close()

  block:
    echo "Continuations"

    for i in 0 ..< iterations:
      let dataEntry = DataEntry(kind: ClientSocketEntry)

      let
        server = newLaneServer(handler, websocketHandler)
        clientSocket = 1.SocketHandle
        websocket = initWebSocket(WebSocketInternalObj(server: server, clientSocket: clientSocket))

      server.impl.websocketQueues[websocket] = initDeque[WebSocketUpdate]()
      server.impl.websocketClaimed[websocket] = false

      var combined: string

      let numContinuations = rand(2 ..< 10)
      for j in 0 ..< numContinuations:
        var payload = randomAsciiString()

        combined &= payload

        let mask = [
          rand(0 .. 255).uint8,
          rand(0 .. 255).uint8,
          rand(0 .. 255).uint8,
          rand(0 .. 255).uint8
        ]

        for i in 0 ..< payload.len:
          let j = i mod 4
          payload[i] = (payload[i].uint8 xor mask[j]).char

        var frame = encodeFrameHeader(
          if j == 0: 0x1 else: 0x0,
          payload.len
        )
        if j < numContinuations - 1:
          frame[0] = (frame[0].uint8 and 0b01111111).char # Clear fin
        frame[1] = (frame[1].uint8 or 0b10000000).char # Set masking bit
        frame.add(mask[0].char)
        frame.add(mask[1].char)
        frame.add(mask[2].char)
        frame.add(mask[3].char)
        frame.add(payload)

        dataEntry.recvBuf.setLen(dataEntry.bytesReceived)

        dataEntry.recvBuf.add(frame)

        dataEntry.bytesReceived = dataEntry.recvBuf.len

        let closingConnection = server.afterRecvWebSocket(
            clientSocket,
            dataEntry
          )
        if closingConnection:
          doAssert false

      # The initial frame + continuations have been received

      let task = server.popLaneTask()

      doAssert task.websocket == websocket

      let update = server.impl.websocketQueues[websocket].popFirst()

      doAssert update.event == MessageEvent
      doAssert update.message.kind == TextMessage
      doAssert update.message.data == combined

      server.close()
