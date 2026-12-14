# Reusing loop state to account for active fuel

**Use LinkFuel for subsequent experiments.** Across 91 workloads it
reduced generated predictor dispatch on 24 and tied on 67 against
[QuickHeads](FlatStudy.md). On reverse 32 it removed both cuts and both
surveys in the loop, saving 70% of predictor instructions. The production
engines and CLI are unchanged.

## Why the descriptions agree

Compiled reverse starts with fuel (0, input) and state (input, 0).
On every continuing edge, both fuel and the left state field advance
by one right projection. Consequently the next fuel is exactly the
current left field, even for nested heads and compressed numbers.
The initial extra head can be any value. A second useful case starts
with fuel equal to the left field, so they stay equal at every entry.

The [generator](BlockPrediction.hs) checks identity of named bindings
at entry, requires a carried left description and uses the existing
[return analysis](../arena/Backend/Arena/Planner/JoinPlan.hs) to prove that every possible continuation
advances the left field. Equal lengths alone give no such guarantee.
An unrelated fuel or an unproved update retains the previous code.

* LagFuel handles the one-link delay. It retains the fuel value,
  ordinary prefix and storage. On continuation it copies prefix and
  storage from the current left field.
* LinkFuel drops the redundant fuel value in that case. When both
  values start equal, it drops the entire extra description and reads
  the next left field on continuation. The core repeat still controls
  exhaustion using the actual fuel.

A body refresh still counts active fuel separately from the state.
An ordinary link incurs no decrement allocation. On a numeric decrement,
old storage supplies the scratch width and next storage supplies the
allocation charge. A stop requires neither a next child nor a decrement.

## Measurements

[Predictor dispatch](LinkStudy.csv) uses capacity 65,536 and allowance
32. Peak cells come from [collecting at every allocation](LinkSpace.csv).

| Workload | QuickHeads | LagFuel | LinkFuel | Peak cells before → after |
|---|---:|---:|---:|---:|
| Reverse 0 | 535 | 529 | 528 | 75 → 72 |
| Reverse 8 | 4,488 | 4,498 | 4,465 | 149 → 146 |
| Reverse 16 | 13,065 | 8,421 | 8,355 | 165 → 162 |
| Reverse 32 | 54,040 | 16,222 | 16,091 | 201 → 194 |
| Nested last | 33,667 | 28,333 | 28,267 | 167 → 164 |

The [profile](LinkProfile.csv) attributes 37,768 removed instructions
to the cuts and surveys on reverse 32. Small cases without those scans
save much less. With identical fuel and list, the nested probe fell
from 34,139 to 28,048 instructions. All three independent-fuel probes
were unchanged.

On reverse 32 the prepared tape shrank from 6,966 to 3,851 instructions.
Fresh cells fell from 12,334 to 4,345 and collections at 4,096 cells
fell from three to one. In the [local CPU sample](LinkTiming.csv),
generation through preparation fell from 65.8 to 38.0 ms and warm arena
execution of the predictor fell from 0.749 to 0.262 ms. These figures
measure forecasting, separate from executing the source program.

## Length and element size

The [scaling profiles](LinkScale.csv) separate consecutive elements
starting at one from repeated ones.

| Length | Ascending QuickHeads | Ascending LinkFuel | Ones LinkFuel |
|---|---:|---:|---:|
| 32 | 54,040 | 16,091 | 16,091 |
| 63 | 364,019 | 31,100 | 31,100 |
| 64 | 427,979 | 82,163 | 31,579 |
| 96 | 1,386,562 | 160,457 | 47,081 |
| 128 | 3,214,016 | 260,789 | 62,583 |

At 64 the quick input survey rejects the first head with spine length
64 and restarts with a full head survey. At 128 that survey alone costs
194,472 instructions, about 75% of the total. The next investigation
should test a wider immediate-value check and measure its cost on short
lists, genuine wide numerals, zero runs and nested inputs. The current
cutoff is a conservative shortcut, independent of the actual limb boundary.
The [numeric head survey](FrontStudy.md) compares four ways to extend it.

## Verification

The [driver](LinkStudy.hs) passed 10,794 serialized comparisons across
three window configurations. Controls include replacing the list,
independent lengths, early stops and numeric decrements around powers
of two at 64 and 128 bits. All 79 shared QuickHeads rows reproduced
exactly. All 261 overlapping profile totals matched the benchmark.
The scaling runs also check answers and instruction limits.

~~~sh
sh experiments/run-link-study.sh > /tmp/links.csv
diff -u experiments/LinkStudy.csv /tmp/links.csv
sh experiments/run-link-study.sh profile > /tmp/link-profile.csv
sh experiments/run-link-study.sh scale > /tmp/link-scale.csv
sh experiments/run-link-study.sh space > /tmp/link-space.csv
sh experiments/run-link-study.sh timing > /tmp/link-timing.csv
~~~
