# Native admission without a fallback program

The experimental [admission engine](Admission.hs) now supports a native
session with one shared step tape. Open it with `prepareNative` and call
`advance` with a work limit, space limit and native prediction fuel.
The session never prepares or dispatches a portable predictor. It keeps
a separate scratch heap for simulation. The core-only and hybrid paths
remain available for comparison. Public forecasts and the CLI are unchanged.

## Where the ambiguity came from

For a numeric result, staging uses the limb width of its node count.
For an ordinary pair, the portable generator checks whether its result
description still contains the left child. If so, it allows the child's
counting cost. Otherwise it allows the whole result's storage times the
limb width of its node count. The two choices can yield different space
budgets on the same runtime value. A final pair constructor is sufficient
evidence for the first choice, but projections and joins can also
preserve that description.

The [hybrid experiment](HybridAdmissionStudy.md) computed both alternatives
and ran the generated program when they differed. The new path decides
which one applies as follows.

1. The [requirements planner](../arena/Backend/Arena/Planner.hs) selects
   child staging immediately when the last instruction constructs the
   result pair. Otherwise the same match on the left child produces
   the portable charge and the native decision. The
   [builder](../arena/Backend/Arena/Planner/PlanBuild.hs) scopes let
   bindings around expressions and carries the tree separately. Native
   preparation consumes only the tree, skipping compilation of the predictor.
2. Only a final choice whose destination is the block result forwards
   terminal status to its arms. Earlier choices rejoin before the
   terminal decision. A repeat has one statically described exit even
   when it takes zero trips. Its body does not add a terminal fork.
3. [Tape lowering](../arena/Backend/Arena/Machine.hs) records the
   program counter at each terminal test as it emits the instruction.
   The two arm links assign addresses recursively. A leaf at a terminal
   choice or a fork at a plain return fails preparation. The
   [control checks](../test/arena/ControlChecks.hs) cover these mismatches,
   nested tests, earlier choices and loop bodies.
4. Follow the successor PC selected by the shared instruction dispatcher.
   Each reached terminal test selects exactly one subtree. By induction
   on terminal choices, reaching halt selects the same leaf as the core
   generator for the executed path. No condition is reevaluated. Failed
   linkage, an unresolved fork or incomplete simulation declines the
   attempt. The gate never guesses a report or retries with more fuel.

This argument covers the selection of the allowance, assuming the common
description pass and the dispatcher’s zero-arm fallthrough convention. It does not prove equivalence
of every native measurement or the physical guarantees of §15.1.

## Checks

All [168 admission records](TerminalStudy.csv) matched the
core oracle on six report fields and the interpreter on output. Native
fuel and peak occupancy matched the hybrid run. The four earlier
fallback cases now take zero core ticks, including both projections
and both conditional results. The same refusal and rollback controls
run on native sessions. The native gate accepts a single prediction fuel
limit and runs zero core instructions.

[Generated checks](TerminalStudy.hs) reuse the [dispatch families](DispatchFamilies.hs)
and add wide terminal choices, nested choices, projections after a join
and loop exits. Several arms return identical values through different
descriptions. Each trial checks exact budgets and one-unit shortfalls.
The extracted planner's accounting term is compared structurally with
the original for every generated program. Its staging tree must also
match the experimental generator. The [summary](TerminalGenerated.csv)
covers 641 terms and 10,302 records, all passing with zero fallback
ticks. It groups results by the root of the decision tree.

## Opening costs

[Measurements](TerminalProfile.csv) cover opening from a compiled step
term, including planning and both mutable heaps. The [driver](TerminalProfile.hs)
warms each variant and takes five samples per program in alternating
order. Times use a monotonic clock. Allocation uses GHC RTS statistics.
The table takes the median across the 26 repository fixture programs,
excluding 13 synthetic cases.

| Metric | Hybrid | Native |
|---|---:|---:|
| Opening time | 38.46 ms | 7.69 ms |
| Predictor array payload | 96,275 B | 26,304 B |
| Host allocation during opening | 240,341,896 B | 6,896,332 B |

All 26 opened faster locally. The median of individual time ratios was
4.60×. The largest case, ok_tree.surface, still took 352 ms and allocated
246 MB cumulatively while opening. There is still work in the survey
probe and description planning. These figures do not measure throughput
or peak resident memory.

The native session uses 1,024 prediction cells and 16 bank words. With the
immutable tape shared, its additional array payload is 25 bytes per cell,
32 per bank word and eight per register, fuel slot and each of 17 fixed
entries. As in previous studies this excludes diagnostic counters,
boxed metadata (including the route), compilation and GC overhead.

## Reproduction

~~~sh
experiments/run-terminal-study.sh check
experiments/run-terminal-study.sh generated
experiments/run-terminal-study.sh profile
~~~

The check and profile commands use the integrated sources. The generated
comparison reverses the [planner patch](TerminalStage.patch) in a temporary
directory to recover the earlier core generator as a structural oracle.

The [checked session review](CheckedStudy.md) tests a typed admission
gate with serialized seeds, exact execution limits, cancellation and
concurrent callers.
