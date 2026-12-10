import qummy, qummy/routers, qummy/helpers

## Routes: a fixed path, a path parameter, and a query parameter.
## http://localhost:8080/objects/abc
## http://localhost:8080/search?name=foo

proc indexHandler(request: Request) =
  request.respondText(200, "Hello, World!")

proc objectsHandler(request: Request) =
  request.respondText(200, "Object: " & request.pathParams["id"])

proc searchHandler(request: Request) =
  request.respondText(200, "Name: " & request.queryParams["name"])

var router: Router
router.get("/", indexHandler)
router.get("/objects/@id", objectsHandler)
router.get("/search", searchHandler)

let server = newServer(router)
echo "Serving on http://localhost:8080"
server.serve(Port(8080))
