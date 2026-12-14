# Which descriptions should cross a repeat?

**Use BuiltState for the next experiment and retain WindowFuel as the
control.** Carrying child descriptions pays off when every iteration
builds a pair and the next one takes it apart. The four compiled examples
show little benefit. This gives us no reason to change the default engine.

## Results

Each entry counts instructions executed by the generated predictor with
a 32-cell allowance. The last four rows use compiled surface programs.
The three synthetic loops start with a 12-element list on the left and
zero on the right. Push prepends one to the right, swap exchanges sides,
and rebuild constructs a pair from the two projections.

| Program | WindowFuel | TrimState | ChildState | LeanState | BuiltState |
|---|---:|---:|---:|---:|---:|
| Grow 32 | 5,939 | 5,590 | 5,939 | 5,590 | 5,590 |
| Push 0 | 1,481 | 1,481 | 2,839 | 2,837 | 1,485 |
| Push 1 | 3,111 | 3,111 | 3,172 | 3,156 | 3,149 |
| Push 8 | 35,108 | 35,108 | 5,125 | 4,997 | 4,990 |
| Push 24 | 158,031 | 158,031 | 9,637 | 9,252 | 9,240 |
| Swap 24 | 62,281 | 62,281 | 8,287 | 8,095 | 8,085 |
| Rebuild 24 | 38,197 | 38,197 | 8,263 | 8,044 | 8,037 |
| Reverse | 46,612 | 46,612 | 51,451 | 51,439 | 46,612 |
| GCD | 4,695 | 4,695 | 4,985 | 4,974 | 4,695 |
| Sum | 97,444 | 97,444 | 104,705 | 96,124 | 97,444 |
| Fibonacci | 146,056 | 146,056 | 158,383 | 145,997 | 145,999 |

On push 24, BuiltState cut fresh cells from 36,290 to 2,531 and
collections at 4,096 cells from nine to zero. Its tape grew from 4,054
to 4,106 instructions and its high water under collection at every
allocation rose from 108 to 123 cells. The measured warm arena run
fell from 2.07 ms to 0.138 ms. Generation and preparation together took
about 23 ms, so reuse matters. These are local CPU measurements.
Fibonacci gained just 57 instructions while high water rose from 184 to
192 cells. The guarded strategy still costs a few instructions on short
loops.

## How the policies work

* [WindowFuel](RepeatStudy.md) carries the parent value, spine length,
  ordinary prefix, storage and logical node count.
* [TrimState](../arena/Backend/Arena/Planner/StatePlacement.hs) starts from fields read after the loop
  and always keeps parent storage for a possible Back refresh. It replaces
  other fields with zero, eliminates dead bindings and adds any fields
  read from the iteration parameter. It repeats until this set stops
  growing. The same mask applies on entry and return, including the stop
  path. Whole-record reads keep all fields. The analysis preserves the
  layout and can leave redundant packing or seed computation in place.
* ChildState carries full descriptions for directly demanded children
  through one level. [Demand](../arena/Backend/Arena/Planner/JoinPlan.hs) follows reads in both arms of
  a choice until the argument slot is overwritten. A missing description
  can require a survey on entry and again when returning the next state.
* LeanState combines child transfer with the field analysis. Up to
  fifteen fields participate. Even after trimming, a survey that moves
  from a conditional use to an unconditional return can be expensive.
* [BuiltState](BlockPrediction.hs) trims fields and limits transfer to
  loops where the last write to the returned state is a pair constructor.
  Both descriptions are then available at Back. Zero fuel skips preparing
  children. Only the parent description escapes the loop, so subsequent
  projections remain valid on that path. The parent value always remains
  distinct from its child metadata, including for zero and the pair of
  two zeros.

The next useful test is to **attribute predictor instructions to specific
surveys in compiled programs**. Measure the entry, body, branch and exit
costs separately before extending transfer through nested pairs or joins.
The gap between the synthetic and compiled cases makes deeper caching a
hypothesis worth testing.

## Reproduction

[The driver](StateStudy.hs) runs 10,944 comparisons across the four new
modes and three window configurations. It includes wide children, swapped
roles, zero trips, early stops, projections after exit and the nested fuel
checks from the repeat study. The 190 benchmark rows also check predicted
answers and accounting against the independent models, including tight
instruction limits. The [timing sample](StateTiming.csv) varies by run.

~~~sh
sh experiments/run-state-study.sh > /tmp/state.csv
diff -u experiments/StateStudy.csv /tmp/state.csv
sh experiments/run-state-study.sh space > /tmp/state-space.csv
diff -u experiments/StateSpace.csv /tmp/state-space.csv
sh experiments/run-state-study.sh timing > /tmp/state-timing.csv
~~~

The [traversal profile](ProfileStudy.md) measures this cost by site and iteration.
