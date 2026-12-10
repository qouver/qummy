import qummy, qummy/routers, qummy/helpers

proc firstHandler(request: Request) =
  # Responds with a 302 redirect
  request.redirect("/second")

proc secondHandler(request: Request) =
  request.respondText(200, "Hello, World!")

var router: Router
router.get("/", firstHandler)
router.get("/second", secondHandler)

let server = newServer(router)
echo "Serving on http://localhost:8080"
server.serve(Port(8080))
