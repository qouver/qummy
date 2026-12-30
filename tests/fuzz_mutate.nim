## Seeded byte mutations for the fuzz harnesses. A fixed seed gives the same
## mutants on every run, so a failing input reproduces on the next run.
import std/random

const
  MaxEdits* = 4 ## Upper bound on edits applied to one mutant.
  InterestingBytes = ['\r', '\n', ' ', ':', ',', ';', '"', '-', '0', '\t', '\0', '\xff']

proc randomByte(rng: var Rand): char =
  ## Protocol-significant bytes come up more often than uniform noise.
  if rng.rand(1) == 0:
    InterestingBytes[rng.rand(InterestingBytes.high)]
  else:
    rng.rand(255).char

proc mutate*(rng: var Rand, input, donor: string): string =
  ## Applies one to MaxEdits edits: bit flip, byte overwrite, insert, delete,
  ## splice from donor, or truncation.
  result = input
  for _ in 0 ..< rng.rand(1 .. MaxEdits):
    let last = max(result.len - 1, 0)
    case rng.rand(5)
    of 0:
      if result.len > 0:
        let pos = rng.rand(last)
        result[pos] = (result[pos].uint8 xor (1'u8 shl rng.rand(7))).char
    of 1:
      if result.len > 0:
        result[rng.rand(last)] = randomByte(rng)
    of 2:
      let pos = rng.rand(result.len)
      result = result[0 ..< pos] & randomByte(rng) & result[pos .. ^1]
    of 3:
      if result.len > 0:
        let pos = rng.rand(last)
        result = result[0 ..< pos] & result[pos + 1 .. ^1]
    of 4:
      if donor.len > 0:
        let
          start = rng.rand(donor.len - 1)
          count = rng.rand(1 .. min(64, donor.len - start))
          pos = rng.rand(result.len)
        result = result[0 ..< pos] & donor[start ..< start + count] & result[pos .. ^1]
    else:
      result.setLen(rng.rand(result.len))
