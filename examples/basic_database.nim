import qummy, qummy/routers, qummy/helpers, std/strutils, waterpark/sqlite

## This example demonstrates using a pool of SQLite connections to safely reuse
## connections in Qummy HTTP request handlers.
##
## See the Waterpark repo https://github.com/guzba/waterpark for more info about
## connection pools. This example needs the optional `waterpark` package
## (`nimble install waterpark`); the rest of Qummy needs nothing beyond the standard library.

let db = newSqlitePool(10, "example.sqlite3")

# For example purposes, set up a dummy table
# WAL lets readers run beside the writer; it persists in the database file.
db.withConnection conn:
  conn.exec(sql"pragma journal_mode = wal")
  conn.exec(sql"create table if not exists table1(id primary key, count int)")
  conn.exec(sql"insert or replace into table1 values (0, 0)")

# A request to /get will return the count
proc getHandler(request: Request) =
  var count: int
  db.withConnection conn:
    conn.exec(sql"pragma busy_timeout = 5000") # per connection, so set on each borrow
    count = parseInt(conn.getValue(sql"select count from table1 limit 1"))

  request.respondText(200, "Count: " & $count & "\n")

# A POST to /inc will increase the count by 1. It changes state, so it is not a GET.
proc incHandler(request: Request) =
  db.withConnection conn:
    conn.exec(sql"pragma busy_timeout = 5000")
    conn.exec(sql"update table1 set count = count + 1")

  request.respondText(200, "Done")

var router: Router
router.get("/get", getHandler)
router.post("/inc", incHandler)

let server = newServer(router)
echo "Serving on http://localhost:8080"
server.serve(Port(8080))
