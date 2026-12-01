## Bookkeeping for the adversarial corpus. A case whose fix is owned by a row
## that has not landed is driven with the same raw bytes but reported instead
## of asserted, so the corpus can be green on the stack while the owning row
## still shows up as a known red. When that row lands the case reports XPASS
## with the row name: promote it to a strict assertion and delete the call.
## Not a test file: `nimble test` only runs tests/test*.nim.

var
  xfailCount*: int
  xpassCount*: int

proc xfail*(name, owner: string, stillBroken: bool) =
  ## `stillBroken` true means the deviation is still there, so the case is a
  ## known red and this file stays green.
  if stillBroken:
    inc xfailCount
    echo "  xfail (", owner, "): ", name
  else:
    inc xpassCount
    echo "  XPASS (", owner, " has landed, make this a strict case): ", name

proc summarize*() =
  echo "  xfail=", xfailCount, " xpass=", xpassCount
  if xpassCount > 0:
    echo "  promote the XPASS cases above before the corpus can claim them"
