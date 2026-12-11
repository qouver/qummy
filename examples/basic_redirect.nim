import qummy, qummy/routers, qummy/helpers

## This example shows a redirect from / to /second using a router.
## Run: nim c -r --threads:on --mm:orc examples/basic_redirect.nim

proc firstHandler(request: Request) =
  request.redirect("/second")

proc secondHandler(request: Request) =
  request.respondText(200, "Hello, World!")

var router: Router
router.get("/", firstHandler)
router.get("/second", secondHandler)

let server = newServer(router)
echo "Serving on http://localhost:8080"
server.serve(Port(8080))
