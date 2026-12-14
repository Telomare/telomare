# Sharing the flat instruction loop

The arena machine and experimental workspace predictor now share the
implementation of each flat instruction. The predictor remains a study
tool. The public execution API and report schemas are unchanged.

## Shared instruction semantics

[Machine](../arena/Backend/Arena/Machine.hs) and the
[workspace predictor](../arena/Backend/Arena/Prediction.hs) both call the private
inline function `stepWith`. It handles the following decisions.

* Read operands before overwriting aliased destinations. Execute one
  selected branch and transfer its result to the join.
* Enter a loop only with nonempty fuel. Stop on a zero flag without
  decrementing. A continuing edge consumes fuel even on the last trip.
  Ignore stale fuel slots below inactive loops.
* Execute immediate fuel decrements directly. They allocate nothing
  and have no extra width charge. Pass the next state and active depth
  to the general decrement so a collecting execution retains both roots.
* Select the next program counter and return the result slot at halt.

Each caller retains its recursive driver and its own budget check before
each instruction. A small record of operations selects the caller's
allocation, arithmetic, metering and depth handling. Execution keeps its
existing safepoints, division cache and wide-fuel optimization. Prediction
uses staging allocation in a separate snapshot, where collection would
interpret the wrong root maps. It computes the logical cost even when an
execution optimization avoids a physical allocation.

The first version put even the immediate decrement behind a callback
returning a monadic value. The 2,048-trip back-edge control allocated
65,864 host bytes per call instead of 328, exactly 32 extra bytes per
trip. Moving that case into the shared loop removed the regression.
Keep this allocation control when changing GHC versions or optimization
settings.

## Differential checks

[The generator](SharedDispatchStudy.hs) builds deterministic combinations
of choices, repeats, nested loops, conditional stops, all six intrinsics
and wide fuel. The [six families](SharedDispatchGenerated.csv) contain
573 terms and 9,774 records. Across their static tapes, 3,860 instructions
have at least one overlapping input and destination. This is a static
count, not a count of distinct runtime alias patterns.

* Four configurations per record compare the old and new execution
  loops on value or failure, every arena counter and active depth.
  They include OnFull, collection at every allocation, eight cells with
  one bank word, and sixteen cells with zero bank words. Both large
  configurations also match the interpreter.
* Check execution at the forecast instruction count and one below.
  Compare the old and new workspace predictor's alternatives, fuel
  and peak occupancy. Require successful reuse at exact fuel after
  a refusal with one less.
* Check the boxed native prediction, the native dispatch estimator
  and the generated six-field core report. When staging is ambiguous,
  the core report must match one of the candidate alternatives.
  [The separate 168-record run](SharedDispatchPrediction.csv) also
  exercises the actual fallback and matches all non-timing columns of
  the [previous workspace study](PredictionMemory.csv).

All checks passed. The unchanged arena test suite passed against the
candidate, including rollback, forced collection, arithmetic and 472
fixture checks. At a 128 KiB runtime stack limit, the 100,000-deep tree
and million-iteration controls reproduced their previous counts.
The shared helper reduces opportunities for disagreement, but the
native dispatch estimator and original execution loop still provide
important independent comparisons.

## Performance

[Four rounds](SharedDispatchProfile.csv) used the existing
[execution harness](ExecutionProfile.hs) under GHC -O1, reversing execution
order between rounds. Each row below takes the median of four per-build
medians. Prepared CPU times are nanoseconds per dispatch. Allocation is
cumulative Haskell heap bytes per call and was identical at the median
for each workload in both builds.

| Workload | Original ns | Shared ns | Bytes |
|---|---:|---:|---:|
| Reverse 64 | 3,503.5 | 3,498.5 | 354 |
| Fibonacci 7 | 8,316 | 8,312 | 364 |
| Fibonacci 14 | 237,896 | 237,194.5 | 760 |
| Sum 16 | 2,739 | 2,709 | 1,150 |
| GCD | 593.5 | 588 | 345 |
| Counter | 47 | 47 | 344 |
| Wide GCD | 563 | 572 | 3,408 |
| Back edge | 9,508 | 9,241 | 328 |
| Compressed loop | 16,511.5 | 16,199.5 | 328 |
| Pair loop | 23,124 | 22,586 | 448 |

Prepared time changes ranged from −2.8% to +1.6%. Whole session changes
ranged from −2.5% to +3.8%, with the largest increase on the counter
(338.5 to 351.5 ns). The workspace route retained an 8.12× median
per-record advantage over core prediction on the 59 fixture records.
These are local measurements. The reason to share the loop is to keep
control flow consistent. Small timing changes may be noise.

## Reproduction

Run from the repository root. The shared builds use the integrated
sources. For generated comparisons and profiling, the script reverses
the [integration patch](SharedDispatch.patch) in a temporary directory
to recover the two independent loops.

~~~sh
experiments/run-shared-dispatch.sh check
experiments/run-shared-dispatch.sh generated
experiments/run-shared-dispatch.sh workspace
experiments/run-shared-dispatch.sh stress
experiments/run-shared-dispatch.sh profile
~~~

The [arithmetic study](ArithmeticStudy.md) verifies the charge rule now
shared by the host estimator, workspace predictor and core generator.
