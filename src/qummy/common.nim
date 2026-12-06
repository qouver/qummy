import std/typetraits

type
  QummyError* = object of CatchableError

  HttpVersion* = enum
    Http10, Http11

  LogLevel* = enum
    DebugLevel, InfoLevel, ErrorLevel

  LogHandler* = proc(level: LogLevel, args: varargs[string]) {.gcsafe.}

  PathParams* = distinct seq[(string, string)]

  RequestLocals* = object
    ## Narrow per-request key-value store for middleware and handlers.
    ## Does not expose a `toBase` converter so key uniqueness is preserved.
    entries: seq[(string, string)]

proc len*(locals: RequestLocals): int {.inline, raises: [], gcsafe.} =
  locals.entries.len

proc `[]`*(locals: RequestLocals, key: string): string {.raises: [], gcsafe.} =
  ## Returns the value for `key`, or an empty string if `key` is not present.
  for (k, v) in locals.entries:
    if k == key:
      return v

proc `[]=`*(locals: var RequestLocals, key, value: string) {.raises: [], gcsafe.} =
  ## Sets the value for `key`, updating in place if already present.
  for pair in locals.entries.mitems:
    if pair[0] == key:
      pair[1] = value
      return
  locals.entries.add((key, value))

proc contains*(locals: RequestLocals, key: string): bool {.raises: [], gcsafe.} =
  for pair in locals.entries:
    if pair[0] == key:
      return true

proc getOrDefault*(
  locals: RequestLocals,
  key, default: string
): string {.raises: [], gcsafe.} =
  for pair in locals.entries:
    if pair[0] == key:
      return pair[1]
  default

proc del*(locals: var RequestLocals, key: string) {.raises: [], gcsafe.} =
  for i in 0 ..< locals.entries.len:
    if locals.entries[i][0] == key:
      locals.entries.delete(i)
      return

proc clear*(locals: var RequestLocals) {.inline, raises: [], gcsafe.} =
  locals.entries.setLen(0)

iterator items*(locals: RequestLocals): (string, string) {.raises: [], gcsafe.} =
  ## Yields each `(key, value)` pair stored in `locals` in insertion order.
  for pair in locals.entries:
    yield pair

converter toBase*(pathParams: var PathParams): var seq[(string, string)] {.deprecated: "Use PathParams accessors; toBase will be removed in 0.14.0".} =
  pathParams.distinctBase

converter toBase*(pathParams: PathParams): lent seq[(string, string)] {.deprecated: "Use PathParams accessors; toBase will be removed in 0.14.0".} =
  pathParams.distinctBase

proc len*(pathParams: PathParams): int {.inline, raises: [], gcsafe.} =
  pathParams.distinctBase.len

iterator items*(pathParams: PathParams): (string, string) {.raises: [], gcsafe.} =
  ## Yields each `(key, value)` pair in `pathParams` in insertion order.
  for pair in pathParams.distinctBase:
    yield pair

proc clear*(pathParams: var PathParams) {.inline, raises: [], gcsafe.} =
  pathParams.distinctBase.setLen(0)

proc `[]`*(pathParams: PathParams, key: string): string =
  ## Returns the value for key, or an empty string if the key is not present.
  for (k, v) in pathParams.distinctBase:
    if k == key:
      return v

proc `[]=`*(pathParams: var PathParams, key, value: string) =
  ## Sets the value for the key. If the key is not present, this
  ## appends a new key-value pair to the end.
  for pair in pathParams.distinctBase.mitems:
    if pair[0] == key:
      pair[1] = value
      return
  pathParams.distinctBase.add((key, value))

proc contains*(pathParams: PathParams, key: string): bool =
  for pair in pathParams.distinctBase:
    if pair[0] == key:
      return true

proc getOrDefault*(pathParams: PathParams, key, default: string): string =
  for (k, v) in pathParams.distinctBase:
    if k == key:
      return v
  default

proc echoLogger*(level: LogLevel, args: varargs[string]) =
  ## The default `logHandler`: a synchronous write to stdout on whatever
  ## reactor or worker thread is logging. A stalled stdout (a blocked log
  ## collector, `docker logs` backpressure) stalls that IO thread mid-pass,
  ## and no timeout covers it. Production deployments should pass
  ## `newFileLogger(...).logHandler()` (a queued writer thread) or an async
  ## custom handler.
  if args.len == 1:
    echo args[0]
  else:
    var lineLen = 0
    for arg in args:
      lineLen += arg.len
    var line = newStringOfCap(lineLen)
    for arg in args:
      line.add(arg)
    echo line
