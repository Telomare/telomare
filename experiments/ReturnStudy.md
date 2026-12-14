# Carrying child descriptions through conditional loop returns

**Use RelayBuilt for the next experiment.** It eliminated the largest
scan in compiled reverse and improved predictor dispatch on sum and
Fibonacci. Keep PrefixLeft for comparison where live storage matters.
Across 69 workloads, RelayBuilt improved dispatch on 13, tied on 51
and regressed on five. The production engines and CLI are unchanged.

## What was lost

In reverse, the state is the remaining list paired with the accumulator.
The continuing arm builds the next state and wraps it in a pair with
the continuation flag. The stopping arm returns a zero flag and the
answer. After the choice, the scheduled code projects the flag and
the state. The [previous generator](PrefixStudy.md) could carry the
children of a directly constructed state around a loop. Here the last
write to the state was a projection. It lost the two descriptions
already available in the continuing arm.

The [profile](ReturnProfile.csv) shows the effect on reverse 16.
PrefixLeft site 1179 executed 16 scans for 78,693 instructions. That
scan disappeared. The second scan still ran 15 times, costing 12,852
instructions in both versions. Net savings were 78,563 instructions.
On reverse 32 the removed site accounted for 553,803 instructions.

## Measurements

These [dispatch counts](ReturnStudy.csv) are for running the generated
predictor with capacity 65,536 and allowance 32. The last column is
[peak cells](ReturnSpace.csv) with collection at every allocation.

| Program | PrefixLeft | RelayBuilt | Change in dispatch | Peak cells before → after |
|---|---:|---:|---:|---:|
| Reverse 0 | 500 | 526 | +5.2% | 67 → 74 |
| Reverse 1 | 1,251 | 1,166 | −6.8% | 101 → 121 |
| Reverse 8 | 20,320 | 8,060 | −60.3% | 122 → 147 |
| Reverse 16 | 108,189 | 29,626 | −72.6% | 146 → 163 |
| Reverse 32 | 699,846 | 146,271 | −79.1% | 194 → 199 |
| Sum 12 | 125,386 | 119,036 | −5.1% | 201 → 211 |
| Fibonacci 7 | 160,259 | 147,395 | −8.0% | 192 → 207 |
| GCD | 4,623 | 4,764 | +3.0% | 101 → 121 |

On reverse 32, fresh cells fell from 141,518 to 30,470 and collections
at 4,096 cells fell from 35 to seven. Live storage rose because the
return carries more fields. The prepared tape shrank from 6,916 to
6,659 instructions. Warm arena execution of the predictor fell from 8.25 to 1.80 ms in
the local sample. Generation and preparation took about 56 ms.
The list inputs use consecutive integers starting
at one, so length and element sizes both increase.

Besides GCD and empty reverse, the losses were six instructions on
zero fuel with an explicit pair seed, 24 on an immediate stop with
that seed, and 66 on a stop returning a wide numeral. Setup and
execution are measured separately in the [local CPU sample](ReturnTiming.csv).
The instruction reductions apply to the predictor. They do not imply
the same reductions for the source program or for cold execution.

## Return policies

The [planner](../arena/Backend/Arena/Planner/JoinPlan.hs) recognizes a choice followed by exactly
the two projections that supply the body flag and next state. The
first projection must preserve the source slot. The [generator](BlockPrediction.hs)
keeps both scheduled operations, including any numeric decrement
charge on the second projection. A selected arm can forward the
descriptions of the next state's children alongside the wrapper,
flag and next state. A zero flag omits those children. They are used
only on re-entry and discarded on exit, including the zero-fuel path.

* RelayState handles direct pair returns from the two arms.
  RelayNested also follows choices in final position inside an arm.
  On the nested swap probe this changed 80,860 instructions to 14,145.
  Preparing uncached children separately can be expensive. On testHead
  both approaches increased dispatch from 3,055 instructions
  to over 5,700.
* RelayReady requires both seed children to be available already.
  RelaySplit instead derives missing children with the left-prefix
  scan. Both allow field pruning at the outer join. On 12 iterations
  of the continue probe, RelayReady kept the original 53,596
  instructions and RelaySplit needed 11,861.
* RelayBuilt adds a static check before using RelaySplit. It traces
  each return through physical slot overwrites and requires at least
  one possible continuation. Every possible continuation must construct
  a state pair. A provably zero flag allows any final answer. This
  avoids preparing children for stop-only choices such as testHead.
  Unknown flags still receive a runtime zero check.
* RelayLean uses the same check. When both children are demanded, it
  carries only the left description and reconstructs the right at
  iteration entry from the parent and left totals. A compressed
  parent requires a fresh width calculation. On reverse 16 this used
  29,488 instructions and 151 peak cells. On the wide stop probe it
  took 6,278 instructions versus 4,855 with RelayBuilt and 4,789 with
  PrefixLeft. The extra width work makes this a useful space comparison.

## Verification and follow-up

The [driver](ReturnStudy.hs) checks nested returns, dynamic flags,
projections after exit, empty seeds, wide numeric answers and zero
through multiple iterations. The six new modes passed 20,826 serialized
comparisons. All 455 profiled totals matched their corresponding
benchmark rows, and the 59 overlapping PrefixLeft rows reproduced
exactly. The full benchmark includes 483 rows with independent answer,
accounting and instruction-limit checks.

The next target is the remaining prefix scan on reverse 32. It took
79,302 instructions across 31 calls. Trace whether the predictor
already knows enough about the remaining list's heads to avoid
rediscovering their shape. Include nested lists, zero heads and wide
numerals before relying on a shortcut.
The [list head study](FlatStudy.md) tests this shortcut and its limits.

~~~sh
sh experiments/run-return-study.sh > /tmp/returns.csv
diff -u experiments/ReturnStudy.csv /tmp/returns.csv
sh experiments/run-return-study.sh profile > /tmp/return-profile.csv
diff -u experiments/ReturnProfile.csv /tmp/return-profile.csv
sh experiments/run-return-study.sh space > /tmp/return-space.csv
diff -u experiments/ReturnSpace.csv /tmp/return-space.csv
sh experiments/run-return-study.sh timing > /tmp/return-timing.csv
~~~
