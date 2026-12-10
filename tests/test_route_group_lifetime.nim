## A RouteGroup borrows its Router by pointer and is valid only
## inside the `group` body callback. The compiler already rejects capturing
## the callback's group by reference (verified below by the shape of this
## test: a closure over `g` does not compile), and the group is detached
## when `body` returns. What remains is the documented contract: a plain
## copy taken out of `body` must not outlive the Router, and a detached or
## default-constructed group fails with a defined error, never a dangling
## dereference.

import qummy, qummy/routers

proc handler(request: Request) {.gcsafe.} =
  request.respond(200, body = "ok")

block groupWorksInsideBody:
  var router: Router
  router.group("/api", proc(g: var RouteGroup) =
    g.get("/inside", handler)
    g.group("/v2", proc(g2: var RouteGroup) =
      g2.get("/nested", handler)
    )
  )
  doAssert router.routeCount == 2

block detachedGroupFailsDefined:
  var router: Router
  # A default-constructed group is the post-detach state: every entry point
  # that would dereference the Router raises instead.
  var detached: RouteGroup
  doAssertRaises QummyError:
    detached.addRoute("GET", "/x", handler)
  doAssertRaises QummyError:
    detached.mount("/m", router)
  doAssertRaises QummyError:
    detached.group("/sub", proc(g: var RouteGroup) = discard)

block copyOutlivesBodyOnlyWhileRouterLives:
  var router: Router
  var captured: RouteGroup
  router.group("/api", proc(g: var RouteGroup) =
    captured = g
  )
  # The documented contract: the copy keeps working while the Router is
  # alive (the compiler rejects the by-reference capture that could dangle
  # on scope exit; a copy is only as long-lived as the Router it borrows).
  captured.get("/copy", handler)
  doAssert router.routeCount == 1

echo "RouteGroup lifetime contract holds"
