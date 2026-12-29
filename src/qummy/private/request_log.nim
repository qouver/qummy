## Request-level log accessor, kept out of the facade so bundled modules can use it.

import common, server_types

proc log*(request: Request, level: LogLevel, args: varargs[string]) {.raises: [], gcsafe.} =
  ## Sends a line to the log handler of the server that owns `request`, so
  ## add-ons log the same way the bundled ones do. A nil handler drops it.
  request.impl.server.log(level, args)
