## `syscallLen` clamps every send/recv length so the `.cint` conversion cannot wrap negative;
## a buffer over 2 GiB goes out in `cint.high` steps.

import qummy/private/response_io

doAssert syscallLen(0) == 0
doAssert syscallLen(1) == 1
doAssert syscallLen(64 * 1024) == 64 * 1024
doAssert syscallLen(int(cint.high)) == cint.high

when sizeof(int) == 8:
  doAssert syscallLen(int(cint.high) + 1) == cint.high
  doAssert syscallLen(int(cint.high) * 2) == cint.high
  doAssert syscallLen(high(int) - 1) == cint.high

echo "syscallLen clamps at cint.high"
