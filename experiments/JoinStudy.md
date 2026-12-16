# Preserving child descriptions across joins

**Use Ready as the next experimental baseline.** It reuses a child
description when both arms select the same incoming child. When they
differ, it transfers requested fields if both arms can supply them
directly. It leaves other projections to the existing exact calculation.

Ready reduced predictor dispatch in 19 of 25 cases and matched
[Pruned](BranchStudy.md) in the other six. On four successive choices
that reconstruct a nested boundary it took 7,083 instructions, down
from 64,380. The tape shrank from 5,508 to 2,326 instructions. Fresh
allocation fell from 14,425 to 1,690 cells, avoiding three collections
in the 4,096-cell arena.

## Which changes helped?

[Dispatch counts](JoinStudy.csv) are for the generated predictor.
The last two columns show warmed [arena CPU time](JoinTiming.csv)
in microseconds. The rows below select the nonzero arm.

| Case | Pruned | Common | Carry | Hybrid | Ready | Pruned µs | Ready µs |
|---|---:|---:|---:|---:|---:|---:|---:|
| Four reconstructions | 64,380 | 7,083 | 7,231 | 7,083 | 7,083 | 808.1 | 91.6 |
| Swap children | 24,035 | 24,035 | 6,835 | 6,835 | 6,835 | 305.3 | 88.4 |
| Shared first child | 54,501 | 37,999 | 22,459 | 22,449 | 22,449 | 677.1 | 286.6 |
| Only the right child used | 12,135 | 12,135 | 6,761 | 6,761 | 6,761 | 149.9 | 87.4 |
| Zero or pair | 13,365 | 13,365 | 6,887 | 6,887 | 6,887 | 165.5 | 88.9 |
| Wide swap | 4,636 | 4,636 | 3,163 | 3,163 | 3,163 | 281.3 | 189.2 |
| Project a selected suffix | 31,382 | 31,382 | 38,217 | 38,217 | 31,382 | 395.9 | 394.5 |

* **Common** traces child origins through the scheduled arms. It can
  recognize an incoming projection that already has its own slot by
  comparing the names of the generated value bindings.
* **Carry** returns the immediate children read by the continuation,
  computing missing descriptions in each arm. Only the selected arm
  executes. The existing pruning pass now handles child fields as well
  as the parent description.
* **Hybrid** tries Common first for each side and otherwise uses Carry.
* **Ready** limits the fallback to children available from an existing
  description, a constructed pair or a known zero. This avoids forcing
  a traversal solely for the transfer. It is conservative. When the
  state itself is selected in the suffix case, Hybrid improves on
  Pruned (28,864 versus 34,813 instructions) and Ready gives up that
  improvement to avoid the regression on the other arm.

## What crosses the join

The [planner](../arena/Backend/Arena/Planner/JoinPlan.hs) traces each arm from the same pre-test
frame. An incoming path consists of a slot and a sequence of projections.
Two arm-local writes to the same physical slot establish no equality.
The parent value always follows the actual choice. Zero and the pair
(0, 0) have identical projections, but only the latter is nonzero.
Rebuilding a pair from projections therefore cannot justify replacing
the parent.

Demand covers direct projections and arithmetic operands, including
reads nested inside later choices. The scan observes reads on the
instruction that overwrites the slot, then stops. Each side is
independent. Other consumers can still project from the ordinary exact
description. The [generator](BlockPrediction.hs) never duplicates
the continuation or removes accounting for original operations.
[Field pruning](../arena/Backend/Arena/Planner/BranchPlacement.hs) retains fields conservatively when
an entire description is consumed.

On small inputs the Ready tapes for one, two, four and eight choices
had 1,116, 1,518, 2,326 and 3,942 instructions. Pruned reached 11,360
at eight. These sample sizes support roughly linear growth for this
family. The untaken eight-tail arm still cost 76 instructions overall.

[Peak occupied cells](JoinSpace.csv) include input loading and use
collection before every dispatch allocation. Four reconstructions
fell from 92 to 77 cells and eight small choices from 34 to 15.
On the zero-state reconstruction test the two paths rose from 9 to
11 and from 11 to 12 cells. Timing used collection on exhaustion,
including setup, loading and decoding, with five warmed batches in
fixed order. Small timing differences are inconclusive.

## Verification and next step

The [driver](JoinStudy.hs) checked 21,504 serialized cases across
four new modes, 28 steps including a [surface program](BranchStep.surface),
64 boundaries and three window settings. Results and resource reports
were compared on the intrinsic interpreter and flat arena against the
Haskell predictors. Small probes also ran without intrinsics. All 125
benchmark rows check allocation bounds, bank sufficiency and the
predicted instruction limit with refusal one instruction below. The
space runs check answers separately under forced collection.

The predictor still assumes valid boundary counts and rejects general
repeats. Production execution and admission remain unchanged.

The [repeat study](RepeatStudy.md) now carries exact state descriptions
and accounting totals through loops. It tests early exit, exhaustion,
wide fuel and the live roots of nested repeats.

~~~sh
sh experiments/run-join-study.sh > /tmp/joins.csv
diff -u experiments/JoinStudy.csv /tmp/joins.csv
sh experiments/run-join-study.sh space > /tmp/join-space.csv
diff -u experiments/JoinSpace.csv /tmp/join-space.csv
sh experiments/run-join-study.sh timing > /tmp/join-timing.csv
~~~
