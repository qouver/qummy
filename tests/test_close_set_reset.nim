## The reactor's per-pass `needClosing` set must not keep the table a close
## burst grew: `clear()` walks every slot of it on every later pass.

import qummy/private/reactor {.all.}
import std/[importutils, nativesockets, sets]

privateAccess(HashSet) # reads the slot count, `data.len`

var needClosing: HashSet[SocketHandle]
let defaultSlots = block:
  var fresh: HashSet[SocketHandle]
  fresh.incl(SocketHandle(1))
  fresh.data.len

# A burst: one pass closes thousands of connections.
for fd in 0 ..< 5000:
  needClosing.incl(SocketHandle(fd))
needClosing.resetNeedClosing()
doAssert needClosing.len == 0
doAssert needClosing.data.len <= 2 * defaultSlots,
  "after a 5000-close burst the set keeps " & $needClosing.data.len &
  " slots, the default is " & $defaultSlots
echo "  5000-close burst: set back to ", needClosing.data.len, " slots"

# A small pass keeps its table and still empties it.
for fd in 0 ..< 10:
  needClosing.incl(SocketHandle(fd))
needClosing.resetNeedClosing()
doAssert needClosing.len == 0
doAssert SocketHandle(3) notin needClosing
needClosing.incl(SocketHandle(3))
doAssert SocketHandle(3) in needClosing
echo "  small pass: emptied and reusable"

echo "Done"
