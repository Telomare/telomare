# Bounded arithmetic workspace

The [experimental arena](../arena/Backend/Arena/Machine.hs) now does arithmetic on fixed-width
words and a preallocated buffer. Only the boundary adapters convert to and
from Haskell Natural. A caller can set the scratch budget independently of
the value heap. Exceeding it returns `ScratchExhausted` without a partial
result. The existing `Exhausted` failure still means the value heap ran out.

**Recommendation** — keep the direct word path and the independent scratch
limit. The conservative default accommodates every numeral that the arena
can store, but costs more than the cell and collector arrays combined.
A smaller budget is useful when the caller can handle an inconclusive
prediction. Success on one input does not certify a width for other inputs.

## Try it

The optional last argument specifies 64-bit words **per bank**. These
commands increment 2^64−1. The first produces 2^64. The second runs out
of scratch even though its value heap has the same three slots.

```sh
printf 'step = <zero,id>\n' > /tmp/arena-succ.core
sh experiments/run-arena-study.sh eval 3 /tmp/arena-succ.core 18446744073709551615 2
sh experiments/run-arena-study.sh eval 3 /tmp/arena-succ.core 18446744073709551615 1
```

In Haskell, use `Arena.executeWithScratch mode cells wordsPerBank plan input`.
The existing `execute` entry point chooses the conservative default. A
zero-width budget allows operations that take the direct word path, along
with operations that only move existing pointers.

## Storage argument

[Workspace.hs](../arena/Backend/Arena/Workspace.hs) divides one unboxed array into four banks,
each with 2W base-2^32 digits. The payload is **32W bytes** for W words
per bank. Four Int lengths occupy another 32 bytes on a 64-bit host.
The same banks are reused across instructions. No collection traces the
buffer because its contents are integer digits. Result construction can
collect while the buffer is still live, so it is separate from the GC
worklist.

* A and B hold the operands. An ordinary prefix is counted with a machine
  word and added to its terminal numeral when measuring a spine. A dropped
  suffix inside the ordinary prefix can still share its original storage.
* Addition and saturated subtraction update A. The direct sum checks
  overflow even when both terminal numerals are immediate. Two extra
  ordinary pairs can push the sum of two maximum immediate numerals to 2^64.
* Schoolbook multiplication combines C and D for up to twice the input
  width. With base b = 2^32, the maximum multiply-add is
  (b−1)^2 + 2(b−1) = 2^64−1. Each step fits a Word64.
* Binary long division writes the quotient to C and the remainder to D.
  Before each subtraction the shifted remainder is bounded by the dividend
  prefix processed so far. One bank suffices. The arena handles a zero
  divisor before calling division. It subtracts the remainder from A to
  determine how far to drop when the dividend was a mixed tree.
* Numeral successor, tail projection and loop fuel decrement also use the
  buffer when necessary. A partial result's arena links remain collector
  roots during output construction.

For N arena cells let L = max(1,N). An existing numeral occupies at most
L words, including the immediate case. An ordinary prefix has at most N
pairs. Each length is below 2^(64L) + N, so a sum of two lengths fits L+1
words. Products fit twice that width. The default reserves W = L+1 for
addressable configurations. Array size checks reject invalid capacities.
These bounds cover the explicit data buffers. Compiler structures, Haskell
control and allocation overhead, and input and output conversions still
require host memory.

## Measurements

Run `sh experiments/run-workspace-study.sh > workspace.csv` and
`sh experiments/run-arena-study.sh > arena.csv` from the repository root.
[Recorded results](WorkspaceStudy.csv) use the existing five-batch CPU
median harness with GHC -O1. Each call includes arena initialization,
boundary conversions and execution. The [driver](WorkspaceStudy.hs)
searches for the smallest successful W and verifies the adjacent failure
when W is positive. For each bit size d the two operands are 2^d−1 and
2^(d/2)+3. The following rows use d = 4,096.

| Operation | Minimum scratch payload | CPU at minimum | Cumulative host allocation |
|---|---:|---:|---:|
| Addition | 2,080 B | 7.1 µs | 105 KB |
| Saturated subtraction | 2,048 B | 7.7 µs | 122 KB |
| Multiplication | 2,048 B | 25.1 µs | 295 KB |
| Less than | 2,048 B | 4.1 µs | 63 KB |
| Equality | 2,048 B | 4.1 µs | 63 KB |
| Division with remainder | 2,048 B | 1,144 µs | 13.1 MB |

The extra word for addition covers the final carry. These cases used
264 cells, so the default reserved 8,480 bytes. All eight recursive
predictor cases at 512 cells succeeded with zero scratch payload.
The default there reserves 16,416 bytes. Cumulative RTS allocation includes
temporary Haskell objects over the entire evaluation. It gives neither a
peak memory bound nor a measure of the scratch buffer alone.

## Checks and next step

The arithmetic study passed 43,896 comparisons against primVal with
collection forced at every execution allocation, including mixed trees,
carry chains, tag transitions and deterministic large operands. Additional
checks exercised exact scratch limits and reuse after a double-width
product. The original 36,960 small arena checks and capacity tests passed.
All non-timing fields from the original arena benchmark reproduced exactly.

Division is the strongest candidate for further arithmetic work. Compare
a quotient-digit algorithm with binary long division using the same
scratch limit, with particular attention to temporary host allocation.
A whole-backend memory guarantee also needs bounded control and explicit
input and output budgets. The production interpreter and its published
cost models are unchanged.
