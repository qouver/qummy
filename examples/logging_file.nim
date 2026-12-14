import qummy, qummy/fileloggers, std/os

## This example shows filtering logs based on level and then writing them
## to a file using Qummy's FileLogger.
##
## The log file is named after the current PID and placed in the temp
## directory, so each run gets a new log file automatically.
##
## You can monitor the logs with: tail -f <logfile>

let
  pid = getCurrentProcessId()
  logFile = joinPath(getTempDir(), $pid & ".txt")
  logger = newFileLogger(logFile)

echo "Logging to " & logFile

proc handler(request: Request) =
  logger.debug(request.httpMethod, " ", request.path)
  if request.path == "/info":
    logger.info("Info!")
  elif request.path == "/error":
    logger.error("Error!")
  request.respond(200)

proc main() =
  # Close the logger on every exit path, so a SIGTERM drain keeps queued lines.
  defer: logger.close()
  let server = newServer(handler, logHandler = logger.logHandler(InfoLevel))
  echo "Serving on http://localhost:8080"
  server.serve(Port(8080))

main()
