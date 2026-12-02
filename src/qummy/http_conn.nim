## Internal HTTP/1.1 connection parser, request materialization, and receive
## dispatch.

import common, http_parse, internal, response_io, server_types, workers,
  std/nativesockets, webby/[httpheaders, urls]

from std/strutils import find, cmpIgnoreCase

proc popRequest*(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry
): Request {.inline, raises: [], gcsafe.} =
  ## Pops the completed HttpRequest from the socket and resets the parse state.
  result = reactor.acquireRequest()
  result.server = reactor.server
  result.clientSocket = clientSocket
  result.clientId = dataEntry.clientId
  result.reactorIdx = reactor.id
  result.reqClose = dataEntry.requestState.reqClose
  result.reqKeepAlive = dataEntry.requestState.reqKeepAlive
  result.remoteAddress = dataEntry.remoteAddress
  result.httpVersion = dataEntry.requestState.httpVersion
  result.httpMethod = move dataEntry.requestState.httpMethod
  result.uri = move dataEntry.requestState.uri
  result.path = move dataEntry.requestState.path
  result.queryParams = move dataEntry.requestState.queryParams
  result.headers = move dataEntry.requestState.headers
  result.body = move dataEntry.requestState.body
  result.body.setLen(dataEntry.requestState.contentLength)
  dataEntry.requestState = IncomingRequestState()
  dataEntry.phaseStartedAt =
    if dataEntry.bytesReceived > 0: reactor.loopNow() else: 0
  inc dataEntry.requestCounter


proc parseRequests*(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  parsedRequest: var Request
): ParseResult {.raises: [], gcsafe.} =
  ## Parses at most one request out of `recvBuf` and dispatches it when it is
  ## complete. `afterRecvHttp` calls this again while it returns
  ## `prDispatched`, so bytes that arrived in one Read and carry several
  ## requests are answered in the same pass.
  let server = reactor.server
  if dataEntry.httpRejected:
    # The rejection response is queued; anything else this client sends is
    # dropped until the response is sent and the connection is closed.
    dataEntry.bytesReceived = 0
    return prWaitForData

  if dataEntry.requestCounter > 0:
    # RFC 9112 9.3.2: keep at most one request in flight per connection so a
    # second TCP segment never races Response 1 or interleaves mid-stream.
    return prWaitForData

  # Have we completed parsing the headers?
  if not dataEntry.requestState.headersParsed:
    # Not done with headers yet, look for the end of the headers
    let headersEnd = findHeaderEnd(
      dataEntry.recvBuf,
      min(dataEntry.bytesReceived, server.maxHeadersLen) - 1 # Inclusive
    )
    if headersEnd < 0: # Headers end not found
      if dataEntry.bytesReceived > server.maxHeadersLen:
        server.log(DebugLevel, "Dropped connection, headers too long")
        return prClose # Headers too long or malformed, close the connection
      return prWaitForData # Try again after receiving more bytes

    if headersEnd == 0:
      return prClose # Empty request line, close the connection

    # We have the headers, now to parse them (avoiding excess allocations)

    var lineNum, lineStart: int
    while lineStart < headersEnd:
      var lineEnd = findCrLf(
        dataEntry.recvBuf,
        lineStart,
        headersEnd
      )
      if lineEnd == -1:
        lineEnd = headersEnd

      var lineLen = lineEnd - lineStart
      if lineNum == 0:
        # RFC 9112 3: do not trim leading or trailing whitespace on the
        # request-line; trimming creates parser differentials with proxies.
        if lineLen == 0 or dataEntry.recvBuf[lineStart] in whitespace or
          dataEntry.recvBuf[lineStart + lineLen - 1] in whitespace:
          server.log(DebugLevel, "Dropped connection, invalid request line whitespace")
          discard reactor.rejectHttp(clientSocket, dataEntry, 400)
          return prRejected
      else:
        if lineLen > 0 and dataEntry.recvBuf[lineStart] in whitespace:
          # RFC 9112 5.2: obs-fold is obsolete, and a server must either reject
          # the message or replace the fold with SP. A parser that trims instead
          # invents a field of its own, which is neither.
          server.log(DebugLevel, "Dropped connection, obs-fold in headers")
          discard reactor.rejectHttp(clientSocket, dataEntry, 400)
          return prRejected
        while lineLen > 0 and dataEntry.recvBuf[lineStart] in whitespace:
          inc lineStart
          dec lineLen
        while lineLen > 0 and
          dataEntry.recvBuf[lineStart + lineLen - 1] in whitespace:
          dec lineLen

      if lineNum == 0: # This is the request line
        let space1 = dataEntry.recvBuf.find(
          ' ',
          lineStart,
          lineStart + lineLen - 1
        )
        if space1 <= lineStart:
          return prClose # Invalid request line, close the connection
        # RFC 9110 9.1: method = token = 1*tchar.
        for i in lineStart ..< space1:
          if dataEntry.recvBuf[i] notin tchar:
            server.log(DebugLevel, "Dropped connection, invalid request method")
            discard reactor.rejectHttp(clientSocket, dataEntry, 400)
            return prRejected
        dataEntry.requestState.httpMethod = dataEntry.recvBuf[lineStart ..< space1]
        let
          remainingLen = lineLen - (space1 + 1 - lineStart)
          space2 = dataEntry.recvBuf.find(
            ' ',
            space1 + 1,
            space1 + 1 + remainingLen - 1
          )
        if space2 == -1:
          return prClose # Invalid request line, close the connection
        if space2 <= space1 + 1:
          server.log(DebugLevel, "Dropped connection, empty request target")
          discard reactor.rejectHttp(clientSocket, dataEntry, 400)
          return prRejected
        let uriLen = space2 - (space1 + 1)
        var simplePath =
          uriLen > 0 and dataEntry.recvBuf[space1 + 1] == '/' and
          (uriLen == 1 or dataEntry.recvBuf[space1 + 2] != '/')
        for i in space1 + 1 ..< space2:
          let c = dataEntry.recvBuf[i]
          if c < ' ' or c == '\x7F':
            server.log(DebugLevel, "Dropped connection, control character in request URI")
            discard reactor.rejectHttp(clientSocket, dataEntry, 400)
            return prRejected
          if c in {'?', '%', '#'}:
            simplePath = false
        dataEntry.requestState.uri = dataEntry.recvBuf[space1 + 1 ..< space2]
        if simplePath:
          dataEntry.requestState.path = dataEntry.requestState.uri
        else:
          try:
            var url = parseUrl(dataEntry.requestState.uri)
            dataEntry.requestState.path = move url.path
            dataEntry.requestState.queryParams = move url.query
          except CatchableError:
            # A malformed URI from the client, never a Defect: parseUrl raises
            # CatchableError for bad input, while a Defect out of it (an
            # out-of-bounds read under `--mm` bounds checking, say) is a parser
            # bug that must surface instead of being answered with a closed
            # connection.
            server.log(
              DebugLevel,
              "Dropped connection, invalid request URI: " &
              dataEntry.requestState.uri
            )
            return prClose # Invalid request URI, close the connection
        if dataEntry.recvBuf.find(
          ' ',
          space2 + 1,
          lineStart + lineLen - 1
        ) != -1:
          return prClose # Invalid request line, close the connection
        let httpVersionLen = lineLen - (space2 + 1 - lineStart)
        if httpVersionLen != 8:
          return prClose # Invalid request line, close the connection
        {.gcsafe.}:
          if equalMem(
            dataEntry.recvBuf[space2 + 1].addr,
            http11[0].unsafeAddr,
            8
          ):
            dataEntry.requestState.httpVersion = Http11
          elif equalMem(
            dataEntry.recvBuf[space2 + 1].addr,
            http10[0].unsafeAddr,
            8
          ):
            dataEntry.requestState.httpVersion = Http10
          else:
            return prClose # Unsupported HTTP version, close the connection
      else: # This is a header
        let splitAt = dataEntry.recvBuf.find(
          ':',
          lineStart,
          lineStart + lineLen - 1
        )
        if splitAt == -1:
          # RFC 9112 5.1: every field line requires a colon separating
          # field-name and field-value. Accepting colon-less lines bypassed
          # both field-name and CTL/bare-LF validation.
          server.log(DebugLevel, "Dropped connection, header line missing colon")
          discard reactor.rejectHttp(clientSocket, dataEntry, 400)
          return prRejected
        else:
          # RFC 9112 5.1: field-name = token, and nothing else may sit
          # between it and the colon. Whitespace before the colon is the shape
          # that lets a front-end and this parser disagree about where the
          # next field, and the body, begins (CVE-2021-22960, CVE-2023-4527).
          var nameOk = splitAt > lineStart
          if nameOk:
            for i in lineStart ..< splitAt:
              if dataEntry.recvBuf[i] notin tchar:
                nameOk = false
                break
          if not nameOk:
            server.log(DebugLevel, "Dropped connection, invalid field name")
            discard reactor.rejectHttp(clientSocket, dataEntry, 400)
            return prRejected

          var
            leftStart = lineStart
            leftLen = splitAt - leftStart
            rightStart = splitAt + 1
            rightLen = lineStart + lineLen - rightStart

          while leftLen > 0 and
            dataEntry.recvBuf[leftStart] in whitespace:
            inc leftStart
            dec leftLen
          while leftLen > 0 and
            dataEntry.recvBuf[leftStart + leftLen - 1] in whitespace:
            dec leftLen
          while rightLen > 0 and
            dataEntry.recvBuf[rightStart] in whitespace:
            inc rightStart
            dec rightLen
          while rightLen > 0 and
            dataEntry.recvBuf[rightStart + rightLen - 1] in whitespace:
            dec rightLen

          # RFC 9112 5.5: a field value carries no control character, and a bare
          # CR or LF in one is followed by whatever the client puts next
          for i in rightStart ..< rightStart + rightLen:
            if (dataEntry.recvBuf[i] < ' ' and dataEntry.recvBuf[i] != '\t') or
              dataEntry.recvBuf[i] == '\x7F':
              server.log(
                DebugLevel,
                "Dropped connection, control character in header value"
              )
              discard reactor.rejectHttp(clientSocket, dataEntry, 400)
              return prRejected

          dataEntry.requestState.headers.add((
            dataEntry.recvBuf[leftStart ..< leftStart + leftLen],
            dataEntry.recvBuf[rightStart ..< rightStart + rightLen]
          ))

      lineStart = lineEnd + 2
      inc lineNum

    var
      foundContentLength, foundTransferEncoding: bool
      foundExpect, unknownExpect: bool
      hostCount: int
      hostValue: string
    for (k, v) in dataEntry.requestState.headers:
      if cmpIgnoreCase(k, "Host") == 0:
        inc hostCount
        hostValue = v
      elif cmpIgnoreCase(k, "Content-Length") == 0:
        if foundContentLength:
          # This is a second Content-Length header, not valid
          return prClose # Close the connection
        foundContentLength = true
        # RFC 9110 8.6: Content-Length is 1*DIGIT (non-negative, leading zeros legal).
        if v.len == 0 or v[0] == '-':
          return prClose
        var clStart = 0
        while clStart < v.len - 1 and v[clStart] == '0':
          inc clStart
        if v[clStart] notin {'0'..'9'}:
          return prClose
        try:
          dataEntry.requestState.contentLength =
            strictParseInt(v.toOpenArray(clStart, v.len - 1))
        except ValueError:
          # strictParseInt raises ValueError only; a Defect here is our bug and
          # must surface rather than be answered with a closed connection.
          return prClose # Parsing Content-Length failed, close the connection
      elif cmpIgnoreCase(k, "Transfer-Encoding") == 0:
        if dataEntry.requestState.httpVersion == Http10:
          # RFC 9112 6.1: HTTP/1.0 does not define Transfer-Encoding.
          server.log(
            DebugLevel,
            "Dropped connection, Transfer-Encoding on HTTP/1.0"
          )
          discard reactor.rejectHttp(clientSocket, dataEntry, 400)
          return prRejected
        if foundTransferEncoding:
          # This is a second Transfer-Encoding header, not valid
          return prClose # Close the connection
        foundTransferEncoding = true
        if not transferEncodingIsChunkedOnly(v):
          # RFC 9112 6.1: reading a coding we do not decode as identity framing
          # is what lets the bytes behind the body be served as a second request
          server.log(
            DebugLevel,
            "Dropped connection, unsupported Transfer-Encoding: ", v
          )
          discard reactor.rejectHttp(clientSocket, dataEntry, 400)
          return prRejected
        dataEntry.requestState.chunked = true
      elif cmpIgnoreCase(k, "Connection") == 0:
        if valueContainsToken(v, "close"):
          dataEntry.requestState.reqClose = true
        elif valueContainsToken(v, "keep-alive"):
          dataEntry.requestState.reqKeepAlive = true
      elif cmpIgnoreCase(k, "Expect") == 0:
        foundExpect = true
        if cmpIgnoreCase(v, "100-continue") != 0:
          unknownExpect = true

    if foundContentLength and foundTransferEncoding:
      # Found both Transfer-Encoding and Content-Length headers
      return prClose # Close the connection

    if hostCount > 1 or
      (dataEntry.requestState.httpVersion == Http11 and hostCount == 0):
      # RFC 9112 3.2: HTTP/1.1 requires exactly one Host; duplicate Host is
      # rejected on HTTP/1.0 as well.
      server.log(DebugLevel, "Dropped connection, Host count is ", $hostCount)
      discard reactor.rejectHttp(clientSocket, dataEntry, 400)
      return prRejected

    if hostCount == 1 and not validHost(hostValue):
      # RFC 9112 3.2: Host is uri-host[:port] (RFC 3986 3.2.2). An empty value
      # is a legal empty reg-name to RFC 9110 4.2.3, but there is nothing to
      # route on, so it is refused here on purpose.
      server.log(DebugLevel, "Dropped connection, malformed Host: ", hostValue)
      discard reactor.rejectHttp(clientSocket, dataEntry, 400)
      return prRejected

    if dataEntry.requestState.contentLength < 0:
      return prClose # Invalid Content-Length, close the connection

    if unknownExpect:
      server.log(DebugLevel, "Rejected connection, unsupported Expect header")
      discard reactor.rejectHttp(clientSocket, dataEntry, 417)
      return prRejected

    if dataEntry.requestState.contentLength > server.maxBodyLen:
      server.log(DebugLevel, "Rejected connection, body too long")
      discard reactor.rejectHttp(clientSocket, dataEntry, 413)
      return prRejected

    # Remove the headers from the receive buffer
    # We do this so we can hopefully just move the receive buffer at the end
    # instead of always copying a potentially huge body
    let bodyStart = headersEnd + 4
    if dataEntry.bytesReceived == bodyStart:
      dataEntry.bytesReceived = 0
    else:
      # This could be optimized away by having [0] be [head] where head can move
      # without having to copy the headers out
      # Preferring to copy the headers out to avoid the worst case of copying
      # huge bodies
      moveMem( # overlap-shift-guard
        dataEntry.recvBuf[0].addr,
        dataEntry.recvBuf[bodyStart].addr,
        dataEntry.bytesReceived - bodyStart
      )
      dataEntry.bytesReceived -= bodyStart

    # One of three possible states for request body:
    # 1) We received a Content-Length header, so we know the content length
    # 2) We received a Transfer-Encoding: chunked header
    # 3) Neither, so we assume a content length of 0

    # RFC 9110 10.1.1: send 100 Continue on HTTP/1.1 when body bytes are still
    # awaited after header validation succeeds.
    if foundExpect and dataEntry.requestState.httpVersion == Http11 and
      ((dataEntry.requestState.chunked and dataEntry.bytesReceived == 0) or
        (not dataEntry.requestState.chunked and
          dataEntry.requestState.contentLength > 0 and
          dataEntry.bytesReceived < dataEntry.requestState.contentLength)):
      var cont = OutgoingBuffer()
      cont.clientSocket = clientSocket
      cont.clientId = dataEntry.clientId
      cont.isStreamContinuation = true
      cont.buffer1 = "HTTP/1.1 100 Continue\r\n\r\n"
      reactor.enqueueResponse(move cont)

    # Mark that headers have been parsed, must end this block
    dataEntry.requestState.headersParsed = true
    dataEntry.phaseStartedAt = reactor.loopNow()

  # Headers have been parsed, now for the body

  if dataEntry.requestState.chunked: # Chunked request
    # Process as many chunks as we have
    while true:
      if dataEntry.requestState.inTrailer:
        # The trailer-section after the last-chunk is zero or more field lines
        # ended by an empty line, which ends the request body (RFC 9112 7.1.1).
        # The cumulative trailer section is bounded by `maxHeadersLen` so a
        # peer cannot stream trailer lines indefinitely on one request.
        let remainingBudget =
          server.maxHeadersLen - dataEntry.requestState.trailerBytes
        if remainingBudget < 2:
          server.log(DebugLevel, "Dropped connection, trailer too long")
          return prClose # Trailer-section too long, close the connection
        if dataEntry.bytesReceived < 2:
          return prWaitForData # Need to receive more bytes
        let trailerLineEnd = findCrLf(
          dataEntry.recvBuf,
          0,
          min(dataEntry.bytesReceived, remainingBudget) - 1
        )
        if trailerLineEnd < 0:
          if dataEntry.bytesReceived >= remainingBudget:
            server.log(DebugLevel, "Dropped connection, trailer too long")
            return prClose # Trailer-section too long, close the connection
          return prWaitForData # Try again after receiving more bytes

        if trailerLineEnd > 0:
          let colon = dataEntry.recvBuf.find(':', 0, trailerLineEnd - 1)
          if colon <= 0:
            server.log(DebugLevel, "Dropped connection, invalid trailer field line")
            return prClose
          for i in 0 ..< colon:
            if dataEntry.recvBuf[i] notin tchar:
              server.log(DebugLevel, "Dropped connection, invalid trailer field name")
              return prClose
          for i in colon + 1 ..< trailerLineEnd:
            let c = dataEntry.recvBuf[i]
            if (c < ' ' and c != '\t') or c == '\x7F':
              server.log(
                DebugLevel,
                "Dropped connection, control character in trailer"
              )
              return prClose # Control character or bare CR/LF in trailer line

        let
          consumed = trailerLineEnd + 2
          bytesRemaining = dataEntry.bytesReceived - consumed
        if bytesRemaining > 0:
          moveMem( # overlap-shift-guard
            dataEntry.recvBuf[0].addr,
            dataEntry.recvBuf[consumed].addr,
            bytesRemaining
          )
        dataEntry.bytesReceived = bytesRemaining
        dataEntry.requestState.trailerBytes += consumed

        if trailerLineEnd == 0: # Empty line, the request is complete
          parsedRequest = reactor.popRequest(clientSocket, dataEntry)
          return prDispatched
        continue

      if dataEntry.bytesReceived < 3:
        return prWaitForData # Need to receive more bytes

      # Look for the end of the chunk-size line. A chunk extension may follow
      # the size, separated by ';', and is skipped (RFC 9112 7.1.1)
      let chunkLenEnd = findCrLf(
        dataEntry.recvBuf,
        0,
        min(dataEntry.bytesReceived - 1, server.maxHeadersLen)
      )
      if chunkLenEnd < 0: # Chunk length end not found
        if dataEntry.bytesReceived > server.maxHeadersLen:
          server.log(DebugLevel, "Dropped connection, chunk size line too long")
          return prClose # We should have found it, close the connection
        return prWaitForData # Try again after receiving more bytes

      # After we know we've seen the end of the chunk length, parse it
      let semiIdx = dataEntry.recvBuf.find(';', 0, chunkLenEnd - 1)
      var sizeEnd: int
      if semiIdx >= 0:
        for i in semiIdx ..< chunkLenEnd:
          let c = dataEntry.recvBuf[i]
          if (c < ' ' and c != '\t') or c == '\x7F':
            server.log(
              DebugLevel,
              "Dropped connection, control character in chunk extension"
            )
            return prClose
        sizeEnd = semiIdx
        # RFC 9112 7.1.1: chunk-ext allows BWS (SP / HTAB) strictly before `;`.
        while sizeEnd > 0 and dataEntry.recvBuf[sizeEnd - 1] in whitespace:
          dec sizeEnd
      else:
        sizeEnd = chunkLenEnd
      if sizeEnd == 0:
        return prClose # No chunk size before the extension, close the connection

      # Leading zeros are legal in chunk-size (RFC 9112 7.1: 1*HEXDIG)
      var sizeStart = 0
      while sizeStart < sizeEnd - 1 and dataEntry.recvBuf[sizeStart] == '0':
        inc sizeStart

      var chunkLen: int
      try:
        chunkLen =
          strictParseHex(dataEntry.recvBuf.toOpenArray(sizeStart, sizeEnd - 1))
      except ValueError:
        # strictParseHex raises ValueError only; see the Content-Length case.
        return prClose # Parsing chunk length failed, close the connection

      if dataEntry.requestState.contentLength > server.maxBodyLen or
        chunkLen > server.maxBodyLen - dataEntry.requestState.contentLength:
        server.log(DebugLevel, "Rejected connection, body too long")
        discard reactor.rejectHttp(clientSocket, dataEntry, 413)
        return prRejected

      let chunkStart = chunkLenEnd + 2
      if chunkLen == 0: # A chunk of len 0 marks the end of the request body
        # Only the chunk-size line is consumed: the trailer-section follows
        let bytesRemaining = dataEntry.bytesReceived - chunkStart
        if bytesRemaining > 0:
          moveMem( # overlap-shift-guard
            dataEntry.recvBuf[0].addr,
            dataEntry.recvBuf[chunkStart].addr,
            bytesRemaining
          )
        dataEntry.bytesReceived = bytesRemaining
        dataEntry.requestState.inTrailer = true
        continue

      if dataEntry.bytesReceived - chunkStart < 2 or
        chunkLen > dataEntry.bytesReceived - chunkStart - 2:
        return prWaitForData # Need to receive more bytes

      # RFC 9112 7.1: every chunk-data is terminated by CRLF. Skipping that
      # check lets a malformed delimiter desynchronise framing with a front-end.
      if dataEntry.recvBuf[chunkStart + chunkLen] != '\r' or
        dataEntry.recvBuf[chunkStart + chunkLen + 1] != '\n':
        server.log(DebugLevel, "Dropped connection, missing CRLF after chunk")
        return prClose # Invalid chunk termination, close the connection

      # Make room in the body buffer for this chunk
      let newContentLength = dataEntry.requestState.contentLength + chunkLen
      if dataEntry.requestState.body.len < newContentLength:
        let newLen = max(dataEntry.requestState.body.len * 2, newContentLength)
        dataEntry.requestState.body.setLen(newLen)

      copyMem(
        dataEntry.requestState.body[dataEntry.requestState.contentLength].addr,
        dataEntry.recvBuf[chunkStart].addr,
        chunkLen
      )
      dataEntry.requestState.contentLength += chunkLen

      # Remove this chunk from the receive buffer
      let
        nextChunkStart = chunkLenEnd + 2 + chunkLen + 2
        bytesRemaining = dataEntry.bytesReceived - nextChunkStart
      if bytesRemaining > 0:
        moveMem( # overlap-shift-guard
          dataEntry.recvBuf[0].addr,
          dataEntry.recvBuf[nextChunkStart].addr,
          bytesRemaining
        )
      dataEntry.bytesReceived = bytesRemaining
  else:
    if dataEntry.requestState.contentLength > server.maxBodyLen:
      server.log(DebugLevel, "Rejected connection, body too long")
      discard reactor.rejectHttp(clientSocket, dataEntry, 413)
      return prRejected

    if dataEntry.bytesReceived < dataEntry.requestState.contentLength:
      return prWaitForData # Need to receive more bytes

    # We have the entire request body

    # If this request has a body
    if dataEntry.requestState.contentLength > 0:
      # If the receive buffer only has the body in it, just move it and leave
      # recvBuf empty until the next Read acquires one from the pool
      if dataEntry.requestState.contentLength == dataEntry.bytesReceived:
        dataEntry.requestState.body = move dataEntry.recvBuf
        dataEntry.bytesReceived = 0
      else:
        # Copy the body out of the buffer
        dataEntry.requestState.body.setLen(dataEntry.requestState.contentLength)
        copyMem(
          dataEntry.requestState.body[0].addr,
          dataEntry.recvBuf[0].addr,
          dataEntry.requestState.contentLength
        )
        # Remove this request from the receive buffer
        let bytesRemaining =
          dataEntry.bytesReceived - dataEntry.requestState.contentLength
        moveMem( # overlap-shift-guard
          dataEntry.recvBuf[0].addr,
          dataEntry.recvBuf[dataEntry.requestState.contentLength].addr,
          bytesRemaining
        )
        dataEntry.bytesReceived = bytesRemaining
        # Plan-performance row 5: the buffer grew to hold this body and would
        # otherwise stay that large for the life of a keep-alive connection.
        # `setLen` alone does not give the allocation back, so the remainder is
        # copied into a fresh initial-size buffer and the grown one is dropped.
        # Only when the remainder is small enough to fit in one such buffer:
        # anything larger is the next request, and copying it out of a buffer
        # that fits it would be the hot path paying for a saving it does not get.
        if dataEntry.recvBuf.len > recvBufReclaimThreshold and
          bytesRemaining <= initialRecvBufLen:
          if bytesRemaining > 0:
            var fresh = reactor.acquireRecvBuf()
            copyMem(fresh[0].addr, dataEntry.recvBuf[0].addr, bytesRemaining)
            dataEntry.recvBuf = move fresh
          else:
            dataEntry.recvBuf = ""

    parsedRequest = reactor.popRequest(clientSocket, dataEntry)
    return prDispatched

proc afterRecvHttp*(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry,
  pendingTasks: var seq[PendingRequest]
): bool {.raises: [], gcsafe.} =
  ## Parses one request out of `recvBuf` and either executes it inline
  ## (`inlineHandler = true`) or appends it to `pendingTasks` for batched
  ## enqueueing at the end of the pass.
  var parsedRequest: Request
  case reactor.parseRequests(clientSocket, dataEntry, parsedRequest)
  of prClose:
    dataEntry.markClose(crParserClose)
    true
  of prDispatched:
    if reactor.server.inlineHandler:
      return reactor.executeInlineRequest(clientSocket, dataEntry, parsedRequest)
    pendingTasks.add(PendingRequest(
      clientSocket: clientSocket,
      dataEntry: dataEntry,
      request: parsedRequest
    ))
    false
  of prWaitForData, prRejected:
    false

proc afterRecvHttp*(
  reactor: Reactor,
  clientSocket: SocketHandle,
  dataEntry: DataEntry
): bool {.raises: [], gcsafe.} =
  ## Immediate-dispatch overload used by direct parser tests/fuzzers.
  var parsedRequest: Request
  case reactor.parseRequests(clientSocket, dataEntry, parsedRequest)
  of prClose:
    dataEntry.markClose(crParserClose)
    true
  of prDispatched:
    if reactor.server.inlineHandler:
      return reactor.executeInlineRequest(clientSocket, dataEntry, parsedRequest)
    reactor.dispatch(clientSocket, dataEntry, parsedRequest)
    false
  of prWaitForData, prRejected:
    false

proc afterRecvHttp*(
  server: Server,
  clientSocket: SocketHandle,
  dataEntry: DataEntry
): bool {.raises: [].} =
  ## Direct-test overload used by `tests/fuzz_recv.nim`.
  server.reactors[0].afterRecvHttp(clientSocket, dataEntry)

