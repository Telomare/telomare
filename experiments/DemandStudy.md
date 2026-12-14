# Which child descriptions does a branch need?

**Use GuardTail as the next experimental baseline and keep PairSurvey
as a space comparison.** GuardTail improved predictor dispatch on 10
of 41 workloads, tied on 30 and regressed on one. It avoided all three
regressions on the earlier [branch probes](JointStudy.md). ArmTail
ran slightly faster on sum and Fibonacci but introduced a larger loss
on a branch that sometimes needed just the head.

## Results

[Predictor instructions](DemandStudy.csv) at capacity 65,536 with a
32-cell allowance include preparation inside the generated predictor.
The list inputs contain consecutive numbers starting at one.

| Input | PairSurvey | BranchSurvey | ArmSurvey | ArmTail | GuardTail |
|---|---:|---:|---:|---:|---:|
| Reverse 8 | 33,820 | 29,879 | 29,879 | 29,879 | 29,879 |
| Reverse 16 | 194,024 | 162,861 | 162,861 | 162,861 | 162,861 |
| Sum 6 | 71,936 | 64,641 | 69,298 | 64,725 | 65,673 |
| Sum 12 | 357,778 | 307,216 | 337,390 | 307,372 | 315,076 |
| Fibonacci 5 | 112,854 | 103,458 | 108,395 | 103,274 | 105,092 |
| Fibonacci 7 | 438,035 | 388,756 | 412,418 | 388,204 | 397,835 |
| GCD | 4,623 | 4,619 | 4,619 | 4,619 | 4,623 |
| Test head | 3,069 | 6,626 | 3,069 | 3,055 | 3,055 |
| Test tail | 5,229 | 6,621 | 5,229 | 5,229 | 5,229 |
| Opposite arms, head selected | 3,523 | 4,444 | 3,523 | 3,523 | 3,523 |
| Mixed arms, head selected | 5,041 | 6,404 | 6,404 | 6,404 | 5,041 |
| Mixed arms, both selected | 7,650 | 6,408 | 6,408 | 6,408 | 7,650 |
| Two lists, tail selected | 11,928 | 12,230 | 11,928 | 12,230 | 12,230 |

The two mixed rows run the same program. One arm swaps children and the
other returns the head. GuardTail gives up the possible swap saving to
avoid a 27% penalty on the head-only path. The [profile](DemandProfile.csv)
shows that path using a 2,005-instruction suffix count in place of a
3,368-instruction joint traversal.

The remaining loss is **2.5% on twoTrees**. Both children are 24-element
lists. Only the right child needs metadata. A joint traversal visits the
left to finish the right description, and the extra bookkeeping costs
more than separate counting and surveying here. Peak live storage rose
from 117 to 128 cells.

## How the decision works

The [generator](BlockPrediction.hs) first builds an analysis copy with
joint surveys at candidate sites. It marks child prefix, storage and
node-count reads and preserves their dependencies. A zero test can
read a child value without requesting any of these fields. The analysis
models a numeric tail decrement using the width of its result, so this
charge alone does not request a survey. The emitted predictor uses the
ordinary accounting rules.

After dead bindings and unused loop fields are removed, the
[demand analysis](../arena/Backend/Arena/Planner/SurveyDemand.hs) collects surviving reads by position
in the scheduled block tree. The generator builds a fresh, unmarked
predictor using those decisions. No tags or lookup tables run in the
predictor. This second generation pass adds setup work. The analysis
guides profitability only, and every choice has a complete description
available through the existing fallback.

* LiveSurvey permits sharing when both sides have a surviving read,
  even in opposite arms. It repeats the 4,444-instruction result on
  the opposite-arm head probe.
* ArmSurvey combines reads from a test and either arm, or from two
  expressions evaluated together. Reads confined to opposite arms cannot
  justify sharing on their own. It conservatively treats separate tests
  as independent and allows a repeat body to execute zero times.
* StorageSurvey omits node-count markers. Its dispatch matched ArmSurvey
  on these inputs, so this sample gives no evidence for dropping the
  node-count information in general.
* ArmTail also handles sites with only right-side metadata demand.
  The parent's ordinary prefix identifies a numeric tail without a
  traversal. For an ordinary tail, the joint survey supplies its
  node count and storage together.
* GuardTail additionally rejects a joint plan when a path can require
  left metadata without right metadata. A right read is unavoidable
  across a choice only if the test requires it or both arms do.

## Storage and setup

| Input | Dispatch saved | Fresh cells, PairSurvey → GuardTail | Peak cells, PairSurvey → GuardTail |
|---|---:|---:|---:|
| Reverse 16 | 16.1% | 43,104 → 36,015 | 169 → 191 |
| Sum 12 | 11.9% | 81,602 → 71,123 | 233 → 233 |
| Fibonacci 7 | 9.2% | 108,510 → 97,405 | 209 → 209 |

[Peak cells](DemandSpace.csv) use collection at every allocation.
The [timing sample](DemandTiming.csv) separates generation and printing,
parsing and preparation, and warmed execution. Local CPU times vary.
The dispatch reductions apply to running a generated predictor. They
do not establish a speedup for a single generation and execution.
On Fibonacci 7, setup rose from 316 to 382 ms while the warm arena
run fell from 6.88 to 6.20 ms. At those rates, recovering the extra
setup cost would take roughly 100 executions of the same predictor.

## Checks and follow-up

The [driver](DemandStudy.hs) checks seven decision examples, including
opposite arms, an optional loop body and distinct sites. It runs 14,100
serialized comparisons over five new strategies and three window
configurations. The 287 benchmark rows check answers and accounting
against the independent models and exercise tight instruction limits.
The profiler covers 259 of those rows. Production behavior is unchanged.

Next, test a traversal dedicated to **right-child metadata**. Its prefix
is available from the parent. The remaining task is to compute the node
count and storage without maintaining an unused left description.
Keep twoTrees, the numeric shortcuts and reverse's peak live storage as
explicit checks.

~~~sh
sh experiments/run-demand-study.sh > /tmp/demand.csv
diff -u experiments/DemandStudy.csv /tmp/demand.csv
sh experiments/run-demand-study.sh profile > /tmp/demand-profile.csv
diff -u experiments/DemandProfile.csv /tmp/demand-profile.csv
sh experiments/run-demand-study.sh space > /tmp/demand-space.csv
diff -u experiments/DemandSpace.csv /tmp/demand-space.csv
sh experiments/run-demand-study.sh timing > /tmp/demand-timing.csv
~~~

The [right-child study](RightStudy.md) tests selecting one child and stopping early.
