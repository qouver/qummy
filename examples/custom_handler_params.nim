import qummy, qummy/routers, qummy/helpers

## This example shows how to create custom handlers that take more parameters
## than just the Request object.
##
## To demonstrate, we define an AuthenticatedHandler type which represents
## a handler that is called with both the Request object and the userId
## of the authenticated user making the request.
##
## We can then create any number of handlers using the AuthenticatedHandler
## signature and have them all go through one authentication code path.
## Any number of parameters of any type works the same way.

type AuthenticatedHandler = proc(request: Request, userId: string) {.gcsafe.}

proc indexHandler(request: Request) =
  request.respond(200, @[("Content-Type", "text/plain")], "Hello, World!")

proc profileHandler(request: Request, userId: string) =
  # This is the authenticated endpoint for a user's profile.
  request.respond(200, @[("Content-Type", "text/plain")], "Hello " & userId)

proc settingsHandler(request: Request, userId: string) =
  # This is the authenticated endpoint for a user's settings.
  request.respond(200, @[("Content-Type", "text/plain")], "Settings for " & userId)

proc toHandler(wrapped: AuthenticatedHandler): RequestHandler =
  # Calling `toHandler` returns a simple RequestHandler proc for an
  # AuthenticatedHandler so it can be registered with a Router.
  return proc(request: Request) =
    # Runs before the AuthenticatedHandler: the authentication every one of them
    # expects. The token check is a stand-in; a real app would look the token up.
    if bearerToken(request) == "abc":
      wrapped(request, "User 123")
    else:
      request.respond(401, @[("Content-Type", "text/plain")], "Invalid token")

var router: Router
router.get("/", indexHandler)
router.get("/me", profileHandler.toHandler())
router.get("/me/settings", settingsHandler.toHandler())

let server = newServer(router)
echo "Serving on http://localhost:8080"
server.serve(Port(8080))

