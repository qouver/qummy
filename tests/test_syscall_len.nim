## SEC4-06: `syscallLen` bounds every send/recv syscall length so the `.cint`
## conversion cannot wrap negative for buffers past 2 GiB (maxBodyLen and
## handler response bodies are not capped below that). The wrapped conversion
## failed the syscall and closed the connection, looking like a network
## fault; the clamp makes a >2 GiB buffer go out in `cint.high` steps.

import qummy/response_io

doAssert syscallLen(0) == 0
doAssert syscallLen(1) == 1
doAssert syscallLen(64 * 1024) == 64 * 1024
doAssert syscallLen(int(cint.high)) == cint.high

when sizeof(int) == 8:
  doAssert syscallLen(int(cint.high) + 1) == cint.high
  doAssert syscallLen(int(cint.high) * 2) == cint.high
  doAssert syscallLen(high(int) - 1) == cint.high

echo "syscallLen clamps at cint.high"
